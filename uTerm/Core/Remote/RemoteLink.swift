import CryptoKit
import Foundation
@preconcurrency import Network

/// 一条远控连接：分帧、握手、逐帧加解密。两端共用：手机发起（initiator），Mac 接受（responder）。
///
/// 所有状态只在 `queue` 上读写，回调也都在 `queue` 上发出，要不要跳回主线程由接收方决定。
/// Mac 端的输出合并直接跑在这条队列上（见 `RemoteHostConnection`），省掉一次线程切换。
nonisolated final class RemoteLink: @unchecked Sendable {
    struct Established: Sendable {
        let peer: RemoteHello
        let verificationCode: String
    }

    let queue: DispatchQueue
    private let transport: any RemoteTransport

    private var frames = RemoteFrameBuffer()
    private var sendCipher: RemoteCipher?
    private var receiveCipher: RemoteCipher?
    /// 公网路径上包住握手帧的密钥（见 `RemoteHandshakeKeys`）。局域网为 nil，握手帧是明文。
    private var handshakeSendCipher: RemoteCipher?
    private var handshakeReceiveCipher: RemoteCipher?
    private var pingSentAt: DispatchTime?
    /// 最近一次 ping 的往返时间（秒，只在 `queue` 上读）。
    private(set) var latestRoundTrip: TimeInterval?
    /// 最近几次 ping 的往返（存活判定用其中最小的，见 `pathRoundTrip`）。
    private var recentRoundTrips: [TimeInterval] = []
    /// 传输层从数据报回执量到的往返下限（只有直连有）。
    private var transportRoundTrip: TimeInterval?
    /// 开着屏幕时按哪个往返放宽等待：两者取小。ping 走控制通道，拥塞时排在视频后面，连最小值都能到 2 s；
    /// 传输层的下限不受这层排队影响。
    private var pathRoundTrip: TimeInterval {
        [recentRoundTrips.min(), transportRoundTrip].compactMap { $0 }.min() ?? 0
    }
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var helloWaiter: CheckedContinuation<Data, Error>?
    private var isReady = false
    private var isEstablished = false
    private var isClosed = false
    private var closeError: Error?
    private var onMessage: (@Sendable (RemoteMessage) -> Void)?
    private var onClose: (@Sendable (Error?) -> Void)?
    private var onWritable: (@Sendable () -> Void)?
    private var flowDrainHandlers: [UInt32: @Sendable () -> Void] = [:]

    /// 已交给网络栈、还没发完的字节数（只在 `queue` 上读）。启用了链路排队时也算上排着的。
    private(set) var inflightBytes = 0

    /// 链路层排队与端到端计量（两端都声明 `link-flow` 才有，见 `RemoteLinkFlow`）。nil = 消息直接交给网络栈。
    private var flow: RemoteLinkFlow?
    /// 排着的消息交出去之后要回调的完成，以及它计入 `inflightBytes` 的字节数。
    private var flowCompletions: [Int: (count: Int, completion: (@Sendable (Error?) -> Void)?)] = [:]
    private var nextFlowToken = 0
    /// 收方的 `linkAck` 已经约好了。
    private var ackScheduled = false

    /// 指定通道在 `RemoteLinkFlow` 本地闸门前是否还积压着未交给网络栈的字节（只在 `queue` 上读）。
    func hasQueuedFlowBytes(on channel: UInt32) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return (flow?.queuedBytes(for: channel) ?? 0) > 0
    }

    /// 公网严苛低延迟背压：本地闸门前已有排队，或在途字节已占满 BDP 闸门预算的 75% 以上时暂缓提前编码下一帧，
    /// 等对端 `linkAck` 排空管道至水位以下再经 `onFlowDrain` 即时取最新采集帧送硬编（既防 bufferbloat 又不把 5G/Wi-Fi 中继卡死在半帧）。
    func isFlowBacklogged(on channel: UInt32, strictInternet: Bool) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let flow else { return false }
        if flow.queuedBytes(for: channel) > 0 { return true }
        if strictInternet, flow.inPipe * 4 >= flow.budget * 3 { return true }
        return false
    }

    func setFlowDrainHandler(channel: UInt32 = 0, _ handler: (@Sendable () -> Void)?) {
        dispatchPrecondition(condition: .onQueue(queue))
        flowDrainHandlers[channel] = handler
    }

    /// 启用了链路排队（诊断和测试用，只在 `queue` 上读）。
    var usesLinkFlow: Bool { flow != nil }
    /// 链路排队的读数（诊断和测试用，只在 `queue` 上读）。
    var linkFlowState: (inPipe: Int, budget: Int, queued: Int, rate: Double?, roundTripNanos: UInt64?)? {
        guard let flow else { return nil }
        return (flow.inPipe, flow.budget, flow.queuedBytes, flow.deliveryRate, flow.minimumRoundTripNanos)
    }

    // 局域网伴随 UDP 媒体通道（`companionProbe` 只在 `queue` 上读写；`companionVideo` 经 `companionLock` 跨线程可读）。
    private let companionLock = NSLock()
    private var companionVideo: RemoteP2PTransport?
    /// 伴随 UDP 已经交给过桌面流用（`videoChannel` 拿走过）：之后它断了只能整条连接重来，流不会自己换回 TCP。
    private var companionInUse = false
    /// 通了之后它的探测器留着当心跳（只在 `queue` 上读写）。
    private var companionProbe: RemoteLANCompanionProbe?
    private var companionSilentTicks = 0
    private var pendingPeerUDPPort: UInt16?
    private var companionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    // 存活判定（只在 `queue` 上读写）。
    private var lastReceived = DispatchTime.now()
    /// 上一次真的收到对端的东西。和 `lastReceived` 的区别：App 刚从挂起回来时心跳会把 `lastReceived` 拨到现在
    ///（挂起期间收不到东西不算链路死了），这只钟不拨。回前台的那次探测看它：探测发出后要真有回音才算活着，
    /// 否则那一拨会让探测永远「收到过」，判死退回心跳的 20 秒。
    private var lastArrival = DispatchTime.now()
    /// 上一次收到「Mac 听得见我们」的证据：pong（回 ping）或 linkAck（确认收到我们发的字节）。单向断（Mac → 手机通、
    /// 手机 → Mac 断）时数据报（尤其不等确认的声音）会一直到，Mac 的控制消息也照发不误——它不知道我们听不见回音，
    /// KCP 窗口没满就一直送（光标、换声音档的格式通知……），每一条都会把「控制通道收到字节」的钟拨回去。
    /// 只有对端对我们的回应才证明反方向通（2026-11-09：换档通知在断开 3.5 s 后到达，判死从 5.9 s 拖到 7.8 s）。
    /// 只在数据报路径上这么认（`seesDatagrams`）：字节流（局域网、中继）上视频也走这条流，pong 会排在视频后面，
    /// 拥塞的中继往返十几秒，只认回应会误判；字节流也不会出现「这头一直有数据到、那头却断了」。
    private var lastReplyReceived = DispatchTime.now()
    /// 传输报过数据报活动（直连）。字节流传输从不报。
    private var seesDatagrams = false
    private var lastSent = DispatchTime.now()
    /// 同一时刻，但按设备睡眠时也照走的时钟记（只在 `queue` 上读写）。`DispatchTime` 在设备睡着时停表，
    /// 量不出 App 挂起了多久；回前台判断 Mac 是不是早已断开要用这个（见 `checkAfterResume`）。
    private var lastSentWall = ContinuousClock.now
    /// 上次发 ping 的时刻（只在 `queue` 上读写）；还没发过是 0，心跳第一拍就会问一声，连上就有往返读数。
    private var lastPingSent = DispatchTime(uptimeNanoseconds: 0)
    private var livenessTimer: DispatchSourceTimer?
    /// 开着远程桌面：数据本该一直在走，静默断开要几秒内发现，不能等 20 秒判死（见 `expectSteadyTraffic`）。
    /// 按调用方令牌计数，多路并发桌面流时关掉其中一路不会误关其余流的快判据。
    private static let defaultSteadyTrafficToken = UUID()
    private var steadyTrafficTokens: Set<UUID> = []
    private var steadyTraffic: Bool { !steadyTrafficTokens.isEmpty }
    /// 配对授权通过后由被控端开启：收到 `.ping` 直接在 `link.queue` 上回 `.pong`，不经主线程，消除主线程繁忙引起的往返抖动与误判重连。
    private var autoPong = false
    private var heartbeatConfig: RemoteHeartbeat?

    /// 终端流量很小又讲究回显延迟，远程桌面确认与键鼠输入同样走这条连接：关 Nagle（`noDelay`），
    /// 标 `interactiveVideo`（Wi-Fi WMM `AC_VI` 交互视频优先级，抑制无线驱动后台聚合延迟），并开 keepalive 及早发现对端消失。
    /// `requiredInterfaceType` 用于局域网有线 / 雷电桥（`.wiredEthernet`）优先试连，避免系统服务顺序把直连流量导回 Wi-Fi。
    /// `prohibitTunnels` 为 true 时禁走蜂窝与虚拟隧道（`.other`，如本机透明代理 `utun`），防止异网段私网 IP 被假 SYN-ACK 劫持。
    static func parameters(requiredInterfaceType: NWInterface.InterfaceType? = nil,
                           prohibitTunnels: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 8
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        if let requiredInterfaceType {
            params.requiredInterfaceType = requiredInterfaceType
        }
        if prohibitTunnels {
            params.prohibitedInterfaceTypes = [.cellular, .other]
        }
        return params
    }

    init(transport: any RemoteTransport, label: String = "com.uozi.uTerm.remote.link") {
        self.transport = transport
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        transport.onAuthenticatedActivity { [weak self] trip in self?.noteTransportActivity(pathTrip: trip) }
    }

    /// 传输层收到了对端发来的、验过的数据报（直连的视频、纠错、链路报告）：对端还在。
    /// 只刷新「收到任何东西」那只钟；兜底的「控制通道多久没消息」不动（见 `steadyTick`）。
    private func noteTransportActivity(pathTrip: TimeInterval?) {
        queue.async { [self] in
            guard !isClosed else { return }
            lastReceived = .now()
            lastArrival = lastReceived
            seesDatagrams = true
            if let pathTrip { transportRoundTrip = pathTrip }
        }
    }

    convenience init(connection: NWConnection, label: String = "com.uozi.uTerm.remote.link") {
        self.init(transport: RemoteNWTransport(connection: connection), label: label)
    }

    /// 回调都在 `queue` 上执行。必须在 `establish` 之前设好。
    func setHandlers(
        onMessage: @escaping @Sendable (RemoteMessage) -> Void,
        onClose: @escaping @Sendable (Error?) -> Void,
        onWritable: (@Sendable () -> Void)? = nil
    ) {
        queue.sync {
            self.onMessage = onMessage
            self.onClose = onClose
            self.onWritable = onWritable
        }
    }

    // MARK: - 握手

    /// 建立连接并完成握手。超时、版本不符、对端公钥无效都抛错，连接随之关闭。
    func establish(
        role: RemoteKeySchedule.Role,
        hello: RemoteHello,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey,
        handshakeKeys: RemoteHandshakeKeys? = nil
    ) async throws -> Established {
        if let handshakeKeys {
            queue.sync {
                handshakeSendCipher = RemoteCipher(key: handshakeKeys.send)
                handshakeReceiveCipher = RemoteCipher(key: handshakeKeys.receive)
            }
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(RemoteConstants.handshakeTimeout.components.seconds * 1000))) {
            [weak self] in
            guard let self, !self.isEstablished else { return }
            self.fail(RemoteProtocolError.timeout)
        }
        do {
            try await start()
            let helloBytes = try JSONEncoder().encode(hello)
            let remoteBytes: Data
            switch role {
            case .initiator:
                try sendPlain(helloBytes)
                remoteBytes = try await nextPlainFrame()
            case .responder:
                remoteBytes = try await nextPlainFrame()
                try sendPlain(helloBytes)
            }
            guard let remote = try? JSONDecoder().decode(RemoteHello.self, from: remoteBytes) else {
                throw RemoteProtocolError.handshakeFailed(String(localized: "对端握手消息无效"))
            }
            guard remote.version == RemoteConstants.protocolVersion else {
                throw RemoteProtocolError.versionMismatch(remote.version)
            }
            let transcript = role == .initiator ? helloBytes + remoteBytes : remoteBytes + helloBytes
            let keys = try RemoteKeySchedule.derive(role: role, localStatic: staticKey, localEphemeral: ephemeralKey,
                                                    remoteHello: remote, transcript: transcript)
            try queue.sync {
                if let closeError = self.closeError ?? (self.isClosed ? RemoteProtocolError.closed : nil) {
                    throw closeError
                }
                self.sendCipher = RemoteCipher(key: keys.send)
                self.receiveCipher = RemoteCipher(key: keys.receive)
                // 两端从第一条密文起各自计数，口径一致（见 `RemoteLinkFlow`）。
                if hello.supports(RemoteFeature.linkFlow) && remote.supports(RemoteFeature.linkFlow) {
                    self.flow = RemoteLinkFlow()
                }
                (self.transport as? RemoteP2PTransport)?.installMediaKeys(
                    .media(sessionSend: keys.send, sessionReceive: keys.receive))
                self.isEstablished = true
                if handshakeKeys == nil,
                   hello.supports(RemoteFeature.lanMediaDatagrams),
                   remote.supports(RemoteFeature.lanMediaDatagrams),
                   let nw = self.transport as? RemoteNWTransport,
                   let endpoints = nw.localAndRemoteEndpoints {
                    self.startLANCompanion(endpoints: endpoints, sessionSend: keys.send, sessionReceive: keys.receive)
                }
                // 对端可能在我们装好密钥之前就发来了第一帧密文，它们还躺在缓冲里。
                self.processFrames()
            }
            return Established(peer: remote, verificationCode: keys.verificationCode)
        } catch {
            close(error)
            throw error
        }
    }

    private func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if self.isClosed {
                    continuation.resume(throwing: self.closeError ?? RemoteProtocolError.closed)
                    return
                }
                self.readyWaiter = continuation
                self.transport.start(queue: self.queue) { [weak self] event in
                    self?.handleEvent(event)
                }
            }
        }
    }

    private func handleEvent(_ event: RemoteTransportEvent) {
        switch event {
        case .ready:
            guard !isReady else { return }
            isReady = true
            readyWaiter?.resume()
            readyWaiter = nil
            receiveNext()
        case .failed(let error):
            fail(error)
        case .waiting(let error):
            // 没有建立过的连接卡在 waiting（对端不在、网络不可达）就别傻等到超时。
            if !isReady { fail(error) }
        case .cancelled:
            fail(closeError)
        }
    }

    private func nextPlainFrame() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                if self.isClosed {
                    continuation.resume(throwing: self.closeError ?? RemoteProtocolError.closed)
                    return
                }
                self.helloWaiter = continuation
                self.processFrames()
            }
        }
    }

    private func openHandshakeFrame(_ frame: Data) throws -> Data {
        guard handshakeReceiveCipher != nil else { return frame }
        return try handshakeReceiveCipher!.open(frame)
    }

    private func sendPlain(_ data: Data) throws {
        queue.async { [self] in
            do {
                let content = self.handshakeSendCipher != nil ? try self.handshakeSendCipher!.seal(data) : data
                let framed = try RemoteFrameBuffer.frame(content)
                self.transport.send(framed) { [weak self] error in
                    if let error { self?.fail(error) }
                }
            } catch {
                self.fail(error)
            }
        }
    }

    // MARK: - 收发

    /// 发一条消息（任意线程可调，按调用顺序发出）。
    func send(_ message: RemoteMessage, completion: (@Sendable (Error?) -> Void)? = nil) {
        queue.async { self.sendOnQueue(message, completion: completion) }
    }

    /// 在 `queue` 上直接发，不再跳一次队列。
    /// - Parameters:
    ///   - countsTowardBackpressure: 计入 `canSendMore` 的在途量吗。视频有自己的流控，不计：一个关键帧就有几百 KB，
    ///     算进来的话终端会以为链路堵了，改发快照。
    ///   - completion: 链路接走这段数据后在 `queue` 上调用。
    func sendOnQueue(_ message: RemoteMessage, countsTowardBackpressure: Bool = true,
                     completion: (@Sendable (Error?) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed, sendCipher != nil else {
            completion?(RemoteProtocolError.closed)
            return
        }
        if message.kind == .ping {
            let now = DispatchTime.now()
            pingSentAt = now
            lastPingSent = now
        }
        if flow != nil {
            enqueueOnFlow(message, countsTowardBackpressure: countsTowardBackpressure, completion: completion)
            return
        }
        let framed: Data
        do {
            framed = try RemoteFrameBuffer.frame(try sendCipher!.seal(message.encoded()))
        } catch {
            fail(error)
            return
        }
        let count = countsTowardBackpressure ? framed.count : 0
        lastSent = .now()
        lastSentWall = .now
        inflightBytes += count
        transport.send(framed) { [weak self] error in
            defer { completion?(error) }
            guard let self else { return }
            let wasBlocked = self.inflightBytes > RemoteConstants.maxInflightBytes
            self.inflightBytes -= count
            if let error {
                self.fail(error)
            } else if wasBlocked && self.inflightBytes <= RemoteConstants.maxInflightBytes {
                self.onWritable?()
            }
        }
    }

    // MARK: - 链路排队（`link-flow`）

    private func enqueueOnFlow(_ message: RemoteMessage, countsTowardBackpressure: Bool,
                               completion: (@Sendable (Error?) -> Void)?) {
        // 整条消息封装后放不进一帧的，和不分片时一样在发方就失败：分了片对端拼回来照样超限，只是改由对端断开。
        let sealed = RemoteMessage.headerSize + message.payload.count + 16
        guard sealed <= RemoteConstants.maxFrameBytes else {
            completion?(RemoteProtocolError.frameTooLarge(sealed))
            fail(RemoteProtocolError.frameTooLarge(sealed))
            return
        }
        // 计入背压的口径与直接发时一致：封装后的帧长（长度前缀 4 + 密文，密文比明文多 16 字节的校验）。
        let count = countsTowardBackpressure ? sealed + 4 : 0
        let token = nextFlowToken
        nextFlowToken &+= 1
        flowCompletions[token] = (count, completion)
        inflightBytes += count
        flow!.enqueue(message, token: token)
        drainFlow()
    }

    /// 把闸门放行的记录交给网络栈。对端每次报来收到多少、或有新消息排进来时调用。
    private func drainFlow() {
        while !isClosed, let record = flow?.next() {
            let framed: Data
            do {
                framed = try RemoteFrameBuffer.frame(try sendCipher!.seal(record.message.encoded()))
            } catch {
                fail(error)
                return
            }
            flow?.recordSent(bytes: framed.count, now: DispatchTime.now().uptimeNanoseconds)
            lastSent = .now()
            lastSentWall = .now
            let token = record.token
            transport.send(framed) { [weak self] error in
                guard let self else { return }
                if let token { self.finishFlowMessage(token, error) }
                if let error { self.fail(error) }
            }
        }
    }

    private func finishFlowMessage(_ token: Int, _ error: Error?) {
        guard let entry = flowCompletions.removeValue(forKey: token) else { return }
        let wasBlocked = inflightBytes > RemoteConstants.maxInflightBytes
        inflightBytes -= entry.count
        entry.completion?(error)
        if error == nil, wasBlocked, inflightBytes <= RemoteConstants.maxInflightBytes { onWritable?() }
    }

    /// 收方：回一个 `linkAck`。不排队、不计数（双方都不计它，免得为确认而确认）。
    private func sendLinkAck() {
        guard !isClosed, let total = flow?.takeAck() else { return }
        guard let sealed = try? sendCipher?.seal(RemoteMessage(.linkAck, payload: RemoteLinkAck.encode(total)).encoded()),
              let framed = try? RemoteFrameBuffer.frame(sealed) else { return }
        transport.send(framed) { [weak self] error in
            if let error { self?.fail(error) }
        }
    }

    /// 收方：一条记录到了，按需回 `linkAck`。
    private func noteReceived(frameBytes: Int) {
        guard let decision = flow?.recordReceived(bytes: frameBytes + 4, now: DispatchTime.now().uptimeNanoseconds) else {
            return
        }
        switch decision {
        case .none:
            break
        case .now:
            sendLinkAck()
        case .at(let due):
            guard !ackScheduled else { return }
            ackScheduled = true
            queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: due)) { [weak self] in
                guard let self else { return }
                self.ackScheduled = false
                self.sendLinkAck()
            }
        }
    }

    /// 公网直连或局域网伴随 UDP 验证通过时，视频与声音走的数据报通道。其余路径为 nil，视频还是普通消息。
    var videoChannel: (any RemoteVideoDatagramChannel)? {
        let companion = companionLock.withLock { () -> RemoteP2PTransport? in
            if companionVideo != nil { companionInUse = true }
            return companionVideo
        }
        if let companion { return companion }
        return transport as? any RemoteVideoDatagramChannel
    }

    /// 链路现状（公网直连或局域网伴随 UDP 才有）。诊断和测试用。
    var datagramLinkState: RemoteLinkState? {
        if let companion = companionLock.withLock({ companionVideo }) {
            return companion.linkState
        }
        return (transport as? RemoteP2PTransport)?.linkState
    }

    /// 若局域网伴随 UDP 正在跑双向连通性探测，最多等 `limit`；已就绪、未开启或超时都立即返回（超时则静默回退 TCP）。
    func waitForCompanionVideo(limit: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard !isClosed, companionLock.withLock({ companionVideo }) == nil, companionProbe != nil else {
                    continuation.resume()
                    return
                }
                let id = UUID()
                companionWaiters[id] = continuation
                let millis = max(1, Int(limit.components.seconds * 1000)
                                 + Int(limit.components.attoseconds / 1_000_000_000_000_000))
                queue.asyncAfter(deadline: .now() + .milliseconds(millis)) { [weak self] in
                    self?.companionWaiters.removeValue(forKey: id)?.resume()
                }
            }
        }
    }

    private func startLANCompanion(endpoints: (local: NWEndpoint, remote: NWEndpoint),
                                   sessionSend: SymmetricKey, sessionReceive: SymmetricKey) {
        guard let socket = RemoteLANDatagramSocket(localEndpoint: endpoints.local, remoteEndpoint: endpoints.remote) else {
            return
        }
        let checkKeys = RemoteDatagramKeys.lanCheck(sessionSend: sessionSend, sessionReceive: sessionReceive)
        let controlKeys = RemoteDatagramKeys.lanControl(sessionSend: sessionSend, sessionReceive: sessionReceive)
        let mediaKeys = RemoteDatagramKeys.media(sessionSend: sessionSend, sessionReceive: sessionReceive)
        let probe = RemoteLANCompanionProbe(
            socket: socket, checkKeys: checkKeys, controlKeys: controlKeys, mediaKeys: mediaKeys, queue: queue,
            onVerified: { [weak self] media in
                guard let self, !self.isClosed else {
                    media.cancel()
                    return
                }
                media.onAuthenticatedActivity { [weak self] trip in
                    guard let self else { return }
                    self.noteTransportActivity(pathTrip: trip)
                    // 媒体流量也算 UDP 还通着，心跳那一拍不必单独到。
                    self.queue.async { self.companionProbe?.noteHeard() }
                }
                self.companionLock.withLock { self.companionVideo = media }
                self.companionSilentTicks = 0
                self.companionProbe?.startHeartbeat { [weak self] in self?.checkCompanionSilence() }
                AppLogger.info("远控连接：局域网伴随 UDP 媒体通道已就绪（本机端口 \(socket.localPort)）",
                               category: RemoteLog.category)
                self.resumeCompanionWaiters()
            },
            onFailed: { [weak self] in
                guard let self else { return }
                self.companionProbe = nil
                self.resumeCompanionWaiters()
            }
        )
        companionProbe = probe
        sendOnQueue(RemoteMessage(.lanDatagramPort, payload: probe.portPayload), countsTowardBackpressure: false)
        if let port = pendingPeerUDPPort {
            pendingPeerUDPPort = nil
            probe.receivePeerPort(port)
        }
    }

    /// 心跳一拍：UDP 连着两拍判定断了（对端还在 TCP 上说话）就撤掉伴随通道。桌面流还没用过它时悄悄撤掉，
    /// 之后开的流走 TCP；已经在用时整条连接按超时断开，重连时重新探测（UDP 不通就留在 TCP）。
    private func checkCompanionSilence() {
        guard !isClosed, let probe = companionProbe else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if RemoteLANCompanionProbe.wentSilent(lastHeardNanos: probe.lastHeardNanos,
                                              lastArrivalNanos: lastArrival.uptimeNanoseconds, now: now) {
            companionSilentTicks += 1
        } else {
            companionSilentTicks = 0
        }
        guard companionSilentTicks >= 2 else { return }
        let inUse = dropCompanion()
        AppLogger.notice("远控连接：局域网伴随 UDP 听不到对端了（TCP 仍通）" + (inUse ? "，桌面画面在用它，断开重连" : "，撤掉，之后走 TCP"),
                         category: RemoteLog.category)
        if inUse { fail(RemoteProtocolError.timeout) }
    }

    /// 撤掉伴随 UDP（探测器、媒体通道），返回它是否已经交给桌面流用过。
    @discardableResult
    private func dropCompanion() -> Bool {
        companionProbe?.cancel()
        companionProbe = nil
        companionSilentTicks = 0
        let (media, inUse) = companionLock.withLock { () -> (RemoteP2PTransport?, Bool) in
            defer {
                companionVideo = nil
                companionInUse = false
            }
            return (companionVideo, companionInUse)
        }
        media?.cancel()
        return inUse
    }

    private func resumeCompanionWaiters() {
        let waiters = Array(companionWaiters.values)
        companionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    var canSendMore: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return inflightBytes <= RemoteConstants.maxInflightBytes
    }

    private func receiveNext() {
        transport.receive(maximumLength: 512 * 1024) { [weak self] data, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data {
                self.lastReceived = .now()
                self.lastArrival = self.lastReceived
                if !self.seesDatagrams { self.lastReplyReceived = self.lastReceived }
                self.frames.append(data)
            }
            self.processFrames()
            if let error {
                self.fail(error)
            } else if isComplete {
                self.fail(RemoteProtocolError.closed)
            } else if !self.isClosed {
                self.receiveNext()
            }
        }
    }

    /// 从缓冲里取帧：握手阶段交给等待握手的一方，之后解密成消息交给 `onMessage`。
    private func processFrames() {
        while !isClosed {
            let frame: Data
            do {
                // 握手还没完成、也没人在等明文帧：先留在缓冲里，等密钥装好再处理。
                if receiveCipher == nil && helloWaiter == nil { return }
                guard let next = try frames.nextFrame() else { return }
                frame = next
            } catch {
                fail(error)
                return
            }
            if let waiter = helloWaiter {
                helloWaiter = nil
                do {
                    waiter.resume(returning: try openHandshakeFrame(frame))
                } catch {
                    waiter.resume(throwing: error)
                }
                continue
            }
            do {
                var message = try RemoteMessage(decoding: try receiveCipher!.open(frame))
                if flow != nil {
                    if message.kind == .linkAck {
                        lastReplyReceived = .now()
                        flow?.receiveAck(try RemoteLinkAck.decode(message.payload), now: DispatchTime.now().uptimeNanoseconds)
                        drainFlow()
                        for handler in flowDrainHandlers.values { handler() }
                        continue
                    }
                    noteReceived(frameBytes: frame.count)
                    if message.kind == .linkFragment {
                        guard let whole = try flow?.reassemble(message.payload) else { continue }
                        message = whole
                    }
                }
                if message.kind == .lanDatagramPort {
                    if let port = RemoteLANCompanionProbe.decodePort(message.payload) {
                        if let probe = companionProbe {
                            probe.receivePeerPort(port)
                        } else {
                            pendingPeerUDPPort = port
                        }
                    }
                    continue
                }
                if autoPong, message.kind == .ping {
                    sendOnQueue(RemoteMessage(.pong))
                    continue
                }
                if message.kind == .pong { lastReplyReceived = .now() }
                if message.kind == .pong, let pingSentAt {
                    let now = DispatchTime.now().uptimeNanoseconds
                    latestRoundTrip = TimeInterval(now &- pingSentAt.uptimeNanoseconds) / 1_000_000_000
                    recentRoundTrips.append(latestRoundTrip ?? 0)
                    if recentRoundTrips.count > 5 { recentRoundTrips.removeFirst() }
                    self.pingSentAt = nil
                }
                onMessage?(message)
            } catch {
                fail(error)
                return
            }
        }
    }

    // MARK: - 存活判定

    /// 被控端配对校验通过后开启：在连接队列上零延迟直回 `.pong`。
    func enableAutoPong() {
        queue.async { self.autoPong = true }
    }

    /// 手机这一端：链路安静时发 ping，太久没收到任何字节就判死。握手和配对都结束后才开始（等 Mac 上的人点
    /// 「允许」期间 Mac 不回 ping）。
    func startHeartbeat(_ heartbeat: RemoteHeartbeat) {
        queue.async { [self] in self.heartbeatConfig = heartbeat }
        startLivenessTimer(every: heartbeat.pingInterval / 3) { link, quiet, silent, wasSuspended in
            if wasSuspended {
                // App 刚从挂起回来：这段时间收不到东西不算链路死了。重新计时，并马上问一声。
                link.lastReceived = .now()
                link.lastReplyReceived = link.lastReceived
                link.companionSilentTicks = 0
                link.companionProbe?.noteResumed()
                link.sendOnQueue(RemoteMessage(.ping))
                return
            }
            if link.steadyTraffic {
                link.steadyTick(heartbeat, quiet: quiet)
                return
            }
            if quiet > heartbeat.replyLimit {
                AppLogger.notice("远控连接：\(String(format: "%.1f", quiet)) 秒没收到任何数据，判断已断开",
                                 category: RemoteLog.category)
                link.fail(RemoteProtocolError.timeout)
            } else if quiet > heartbeat.pingInterval || silent > heartbeat.pingInterval
                        || link.secondsSinceLastPing > heartbeat.roundTripRefresh {
                link.sendOnQueue(RemoteMessage(.ping))
            }
        }
    }

    /// 开着远程桌面时由桌面会话打开（App 在前台、流在走），关掉流或进后台时关上。打开期间：安静
    /// `activeQuietPing` 就 ping，ping 发出后 `activeReplyLimit`（往返长时按 3 倍往返放宽）内一个字节都没收到就判死。
    /// 判据是「一个字节都没收到」而不是「pong 晚到」：拥塞的中继上 pong 排在视频后面，但字节一直在到。
    /// 只在开着屏幕时这么做：平时（只开着终端）按 5 秒 ping、20 秒判死，不多唤醒蜂窝射频。
    func expectSteadyTraffic(_ on: Bool, token: UUID = RemoteLink.defaultSteadyTrafficToken) {
        queue.async { [self] in
            guard !self.isClosed else { return }
            let wasOn = self.steadyTraffic
            if on {
                self.steadyTrafficTokens.insert(token)
            } else {
                self.steadyTrafficTokens.remove(token)
            }
            let isOn = self.steadyTraffic
            guard wasOn != isOn else { return }
            // 平时 5 秒才 ping 一次：刚切进来时上一次回音可能已经过了好几秒，从现在起算（快判据照常生效）。
            if isOn { self.lastReplyReceived = .now() }
            guard let heartbeat = self.heartbeatConfig, let timer = self.livenessTimer else { return }
            let interval = isOn ? heartbeat.activeTick : heartbeat.pingInterval / 3
            timer.schedule(deadline: .now() + interval, repeating: interval,
                           leeway: .milliseconds(max(1, Int(interval * 100))))
        }
    }

    private func steadyTick(_ heartbeat: RemoteHeartbeat, quiet: TimeInterval) {
        // 兜底：`replyLimit` 内 Mac 没有回应过我们（pong / linkAck）。拥塞时 KCP 这么久总能把 pong 送到；单向断时
        // 数据报和 Mac 的控制消息一直在到，下面那条快判据看不出来，靠它。
        let controlQuiet = TimeInterval(DispatchTime.now().uptimeNanoseconds &- lastReplyReceived.uptimeNanoseconds)
            / 1_000_000_000
        if controlQuiet > heartbeat.replyLimit {
            AppLogger.notice("远控连接：开着屏幕时 \(String(format: "%.1f", controlQuiet)) 秒没收到 Mac 的回应，判断已断开",
                             category: RemoteLog.category)
            fail(RemoteProtocolError.timeout)
            return
        }
        let wait = max(heartbeat.activeReplyLimit, 3 * pathRoundTrip)
        if let pingSentAt {
            // 有一个 ping 在等回音：对端什么都没发来（`quiet` 也算数据报）超过 `wait`，且这个 ping 至少给了
            // 回音的时间，就判死。不再看「ping 之后有没有收到过东西」：断开那一刻路上还有几百毫秒的数据报，
            // 它们会让那个 ping 看起来「之后收到过」，非要再等 1 s 安静重新问一遍，发现就晚了好几秒。
            let unanswered = TimeInterval(DispatchTime.now().uptimeNanoseconds &- pingSentAt.uptimeNanoseconds)
                / 1_000_000_000
            let answerTime = max(heartbeat.activeReplyLimit * 0.6, 2 * pathRoundTrip)
            if (quiet > wait && unanswered > answerTime) || quiet > heartbeat.replyLimit {
                let detail = String(format: "%.1f 秒没收到任何数据，判断已断开（ping 往返 %.0f ms，等回音上限 %.1f s）",
                                    quiet, pathRoundTrip * 1000, wait)
                AppLogger.notice("远控连接：开着屏幕时 \(detail)", category: RemoteLog.category)
                fail(RemoteProtocolError.timeout)
            }
            // 已经有一个在等回音就不再发：重发会把等回音的计时清零；KCP 可靠送达，回音迟早会来。
            return
        }
        // 数据报一直在到时 `quiet` 不会涨：一阵没有回应也要问一声，否则单向断要等刷新周期才发 ping。
        if quiet > heartbeat.activeQuietPing || controlQuiet > heartbeat.activeQuietPing
            || secondsSinceLastPing > heartbeat.activeRoundTripRefresh {
            sendOnQueue(RemoteMessage(.ping))
        }
    }

    private var secondsSinceLastPing: TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds &- lastPingSent.uptimeNanoseconds) / 1_000_000_000
    }

    /// Mac 这一端：只判死，不主动发。
    func startSilenceWatch(limit: TimeInterval) {
        startLivenessTimer(every: limit / 3) { link, quiet, _, _ in
            guard quiet > limit else { return }
            AppLogger.notice("远控连接：对端 \(String(format: "%.1f", quiet)) 秒没发来任何东西，判断已断开",
                             category: RemoteLog.category)
            link.fail(RemoteProtocolError.timeout)
        }
    }

    /// 脚下传输走的网卡名（不知道时 nil，见 `RemoteTransport.interfaceName`）。
    var interfaceName: String? { transport.interfaceName }
    var isWired: Bool? { transport.isWired }

    /// 刚回到前台。本机安静（没发出过任何东西）超过 `droppedAfter`：对端早已按无声断开了这条连接，直接判死，
    /// 马上重连。走公网直连（UDP）时对端断开不会通知过来，不这么做就要白等一次探测超时，画面卡着。
    /// 没超过就照常探测（`probe`）。
    func checkAfterResume(probeReplyLimit: TimeInterval, droppedAfter: TimeInterval) {
        queue.async { [self] in
            guard !self.isClosed else { return }
            let silent = ContinuousClock.now - self.lastSentWall
            guard silent > .seconds(droppedAfter) else {
                self.companionSilentTicks = 0
                self.companionProbe?.noteResumed()
                self.probe(replyLimit: probeReplyLimit)
                return
            }
            AppLogger.notice("远控连接：本机已经 \(RemoteConnectTrace.millis(silent) / 1000) 秒没发出任何东西，"
                             + "对端早已断开，直接重连", category: RemoteLog.category)
            self.fail(RemoteProtocolError.timeout)
        }
    }

    /// 网络刚变化或刚回到前台：发一个 ping，`replyLimit` 秒内收到任何字节都算活着，否则判死。
    func probe(replyLimit: TimeInterval) {
        queue.async { [self] in
            guard !self.isClosed else { return }
            let asked = DispatchTime.now()
            self.sendOnQueue(RemoteMessage(.ping))
            self.queue.asyncAfter(deadline: asked + replyLimit) { [weak self] in
                guard let self, !self.isClosed, self.lastArrival < asked else { return }
                AppLogger.notice("远控连接：探测 \(String(format: "%.1f", replyLimit)) 秒没回音，判断已断开",
                                 category: RemoteLog.category)
                self.fail(RemoteProtocolError.timeout)
            }
        }
    }

    private func startLivenessTimer(
        every interval: TimeInterval,
        _ tick: @escaping @Sendable (_ link: RemoteLink, _ quiet: TimeInterval, _ silent: TimeInterval,
                                     _ wasSuspended: Bool) -> Void
    ) {
        queue.async { [self] in
            guard !self.isClosed, self.livenessTimer == nil else { return }
            self.lastReceived = .now()
            self.lastSent = .now()
            self.lastSentWall = .now
            var lastTick = DispatchTime.now()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            // 给定时器 10% 的余量：不带余量时系统只能按精确时刻单独唤醒 CPU，带了才能和别的定时器（网络栈、
            // 其他连接的心跳）并成一次唤醒。手机这端约 1.7 秒一拍，余量约 0.17 秒，相对 5 秒发 ping、20 秒判死的
            // 门限可以忽略；「挂起过」的判定是隔了 3 拍以上，也远大于这点余量。
            timer.schedule(deadline: .now() + interval, repeating: interval,
                           leeway: .milliseconds(max(1, Int(interval * 100))))
            timer.setEventHandler { [weak self] in
                guard let self, !self.isClosed else { return }
                let now = DispatchTime.now()
                let seconds: (DispatchTime) -> TimeInterval = {
                    TimeInterval(now.uptimeNanoseconds &- $0.uptimeNanoseconds) / 1_000_000_000
                }
                // 定时器隔了好几拍才来：进程被挂起过，不是对端没声音。
                let wasSuspended = seconds(lastTick) > interval * 3
                lastTick = now
                tick(self, seconds(self.lastReceived), seconds(self.lastSent), wasSuspended)
            }
            self.livenessTimer = timer
            timer.resume()
        }
    }

    // MARK: - 关闭

    /// 主动关闭。`error` 为 nil 表示正常断开。还没发出去的数据会被丢弃。
    func close(_ error: Error? = nil) {
        queue.async { self.fail(error) }
    }

    /// 发完最后一条消息再关（告诉对端为什么断开）。`cancel()` 会丢掉网络栈里没发完的数据，
    /// 所以等这一帧真正交出去之后再关。
    func send(_ message: RemoteMessage, thenClose error: Error?) {
        queue.async {
            if self.flow != nil, !self.isClosed, self.sendCipher != nil {
                // 排在已经排着的消息后面（同一通道保序），交出去再关；对端一直不收也最多等 2 s。
                self.sendOnQueue(message) { _ in self.fail(error) }
                self.queue.asyncAfter(deadline: .now() + 2) { self.fail(error) }
                return
            }
            guard !self.isClosed, self.sendCipher != nil,
                  let sealed = try? self.sendCipher!.seal(message.encoded()),
                  let framed = try? RemoteFrameBuffer.frame(sealed) else {
                self.fail(error)
                return
            }
            self.transport.send(framed) { _ in
                self.fail(error)
            }
        }
    }

    private func fail(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        closeError = error
        livenessTimer?.cancel()
        livenessTimer = nil
        readyWaiter?.resume(throwing: error ?? RemoteProtocolError.closed)
        readyWaiter = nil
        helloWaiter?.resume(throwing: error ?? RemoteProtocolError.closed)
        helloWaiter = nil
        dropCompanion()
        resumeCompanionWaiters()
        transport.cancel()
        let pending = flowCompletions.values.compactMap(\.completion)
        flowCompletions.removeAll()
        flow = nil
        for completion in pending { completion(error ?? RemoteProtocolError.closed) }
        let handler = onClose
        onMessage = nil
        onClose = nil
        onWritable = nil
        flowDrainHandlers.removeAll()
        handler?(error)
    }
}
