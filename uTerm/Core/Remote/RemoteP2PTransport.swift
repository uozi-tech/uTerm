import Foundation

/// 公网直连时桌面视频走的通道。只有 `RemoteP2PTransport` 实现：TCP 路径上视频还是普通消息。
nonisolated protocol RemoteVideoDatagramChannel: AnyObject, Sendable {
    /// Mac：开始发。回调都在 `callbackQueue` 上。`onExpired` = 这些编码序号过了时限还没人回话，按丢失处理。
    func startVideoSending(channel: UInt32, callbackQueue: DispatchQueue,
                           onLinkState: @escaping @Sendable (RemoteLinkState) -> Void,
                           onExpired: @escaping @Sendable ([UInt32]) -> Void)
    /// `kind` 决定接收端最多等这一帧多久，见 `RemoteLossPolicy.frameDeadlineMillis`。
    func sendVideo(_ payload: Data, sequence: UInt32, kind: RemoteLossPolicy.FrameKind)
    func acknowledgeVideo(sequence: UInt32)
    /// 手机说这些帧放弃了，把对应的编码序号回给 `completion`（在回调队列上）。
    func videoLost(_ videoSequences: [UInt32], completion: @escaping @Sendable ([UInt32]) -> Void)
    func setVideoFEC(groupSize: Int)
    /// 发送节奏队列里是否仍积压着超出硬编提前量（约 6 ms）的未发视频字节：为 true 时推流器在编码前原地刷新最新采集帧，不往队列里塞陈旧 P 帧。
    var isVideoSendBacklogged: Bool { get }
    /// 发送节奏队列排空到硬编提前水位以下时在 `callbackQueue` 上回调，唤醒推流器即时编码最新一帧。
    func setVideoDrainHandler(_ handler: (@Sendable () -> Void)?)
    func stopVideoSending()
    /// 手机：开始收。回调在同一条内部队列上，接收方自己切队列；保证按帧顺序。第二个参数是桌面流的通道号。
    func startVideoReceiving(onFrame: @escaping @Sendable (Data, UInt32) -> Void,
                             onLost: @escaping @Sendable ([UInt32], UInt32) -> Void)
    func stopVideoReceiving()
    /// Mac：发一包声音（`RemoteDesktopAudioFrame` 编码后的字节）。不重传。
    func sendAudio(_ payload: Data, channel: UInt32)
    /// 手机：开始收声音。回调在内部队列上；第二个参数是桌面通道号。
    func startAudioReceiving(onFrame: @escaping @Sendable (Data, UInt32) -> Void)
    func stopAudioReceiving()
    /// 手机：经 UDP 控制快道即时回传最近几帧解码确认，避开伴随 TCP 队头阻塞。
    func sendDesktopAcks(_ acks: [RemoteDesktopAck], channel: UInt32)
    /// 手机：经 UDP 控制快道即时发送最新指针位置（带单调输入序号与按键屏障序号，兼顾因果顺序与防乱序回跳）。
    func sendDesktopPointerMove(sequence: UInt32, barrierSequence: UInt32, x: Float, y: Float, channel: UInt32)
    /// 手机：经 UDP 控制快道发送最近 1–3 条离散输入（按键 / 文本 / 点击 / 滚轮），带因果屏障与滚动冗余，绕过 KCP 重传队头阻塞。
    func sendDesktopDiscreteInputs(_ inputs: [RemoteDesktopControlDatagram.FastDiscreteInput], channel: UInt32)
    /// Mac：在 `startVideoSending` 传入的 `callbackQueue` 上接收 UDP 快道发来的确认、指针移动与离散输入。
    func setDesktopControlHandlers(onAck: (@Sendable (RemoteDesktopAck) -> Void)?,
                                   onPointerMove: (@Sendable (UInt32, UInt32, Float, Float) -> Void)?,
                                   onDiscreteInputs: (@Sendable ([RemoteDesktopControlDatagram.FastDiscreteInput]) -> Void)?)
}

nonisolated extension RemoteVideoDatagramChannel {
    var isVideoSendBacklogged: Bool { false }
    func setVideoDrainHandler(_ handler: (@Sendable () -> Void)?) {}
    func sendDesktopAcks(_ acks: [RemoteDesktopAck], channel: UInt32) {}
    func sendDesktopPointerMove(sequence: UInt32, barrierSequence: UInt32, x: Float, y: Float, channel: UInt32) {}
    func sendDesktopDiscreteInputs(_ inputs: [RemoteDesktopControlDatagram.FastDiscreteInput], channel: UInt32) {}
    func setDesktopControlHandlers(onAck: (@Sendable (RemoteDesktopAck) -> Void)?,
                                   onPointerMove: (@Sendable (UInt32, UInt32, Float, Float) -> Void)?,
                                   onDiscreteInputs: (@Sendable ([RemoteDesktopControlDatagram.FastDiscreteInput]) -> Void)?) {}
    func setDesktopControlHandlers(onAck: (@Sendable (RemoteDesktopAck) -> Void)?,
                                   onPointerMove: (@Sendable (UInt32, UInt32, Float, Float) -> Void)?) {
        setDesktopControlHandlers(onAck: onAck, onPointerMove: onPointerMove, onDiscreteInputs: nil)
    }
}

/// 把一条数据报路径变成 `RemoteLink` 要的可靠字节流，并在旁边开一条不可靠的视频通道。
///
/// ```
/// 控制消息、终端字节 → KCP ─┐
/// 视频分片（可丢）──────────┼→ 发送节奏 → 逐包加密 → UDP
/// 接收报告 ────────────────┘
/// ```
///
/// 状态全在内部的 `queue` 上。外面的回调切到 `start` 传入的队列。没有东西要发也没有东西在等的时候，
/// 定时器停着：手机上常驻 10 ms 一拍的定时器很费电。
nonisolated final class RemoteP2PTransport: RemoteTransport, RemoteVideoDatagramChannel, @unchecked Sendable {
    /// 这个大小在几乎所有路径上都不会被 IP 分片。
    static let datagramBytes = 1200
    /// 接收端反馈报告间隔：25 ms 一拍（约 1.4 KB/s），让往返测量、送达速率与 ECN-CE 拥塞退避延迟减半。
    static let reportInterval: UInt64 = 25_000_000
    static let linkStateInterval: UInt64 = 200_000_000

    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.p2p", qos: .userInteractive)
    private let path: any RemoteDatagramPath
    private var cipher: RemoteDatagramCipher
    private var kcp: RemoteKCP?
    private var pacer: RemoteDatagramPacer
    private var estimator: RemoteLinkEstimator
    private var activityHandler: (@Sendable (TimeInterval?) -> Void)?
    private var lastActivityNotice: UInt64 = 0
    private static let activityNoticeInterval: UInt64 = 100_000_000
    private let timer: DispatchSourceTimer
    private var armedFor: UInt64 = .max

    private var callbackQueue: DispatchQueue?
    private var onEvent: (@Sendable (RemoteTransportEvent) -> Void)?
    private var isStopped = false
    private var failure: Error?
    private var peerFinished = false

    private var completions: [(last: UInt32, completion: @Sendable (Error?) -> Void)] = []
    private var readBuffer = Data()
    private var reader: (limit: Int, completion: @Sendable (Data?, Bool, Error?) -> Void)?

    // 接收报告（只在 queue 上）。
    private var receivedHighest: UInt64 = 0
    private var receivedPackets: UInt64 = 0
    private var receivedBytes: UInt64 = 0
    private var latestSequence: UInt64 = 0
    private var latestArrival: UInt64 = 0
    private var reportDue: UInt64?

    // 视频发送。
    private var videoChannel: UInt32?
    private var videoBuffer = RemoteVideoSendBuffer()
    private var fecGroupSize = 0
    private var videoCallbackQueue: DispatchQueue?
    private var onLinkState: (@Sendable (RemoteLinkState) -> Void)?
    private var onExpired: (@Sendable ([UInt32]) -> Void)?
    private var onDesktopAck: (@Sendable (RemoteDesktopAck) -> Void)?
    private var onDesktopPointerMove: (@Sendable (UInt32, UInt32, Float, Float) -> Void)?
    private var onDesktopDiscreteInputs: (@Sendable ([RemoteDesktopControlDatagram.FastDiscreteInput]) -> Void)?
    private var lastLinkState: UInt64 = 0
    private var nextProbe: UInt64?
    private let backlogLock = NSLock()
    private var pendingVideoEnqueueBytes = 0
    private var snapshotQueuedMediaBytes = 0
    private var snapshotEncodeLeadBytes = 196_608
    private var videoBacklogged = false
    private var onVideoDrain: (@Sendable () -> Void)?

    // 视频接收。
    private var reassembler = RemoteVideoReassembler()
    private var onVideoFrame: (@Sendable (Data, UInt32) -> Void)?
    private var onVideoLost: (@Sendable ([UInt32], UInt32) -> Void)?
    // 声音接收。
    private var onAudioFrame: (@Sendable (Data, UInt32) -> Void)?

    init(path: any RemoteDatagramPath, keys: RemoteDatagramKeys,
         estimatorConfig: RemoteLinkEstimator.Config = RemoteLinkEstimator.Config()) {
        self.path = path
        let now = DispatchTime.now().uptimeNanoseconds
        cipher = RemoteDatagramCipher(control: keys)
        estimator = RemoteLinkEstimator(config: estimatorConfig, now: now)
        pacer = RemoteDatagramPacer(rate: estimator.pacingRate, now: now)
        snapshotEncodeLeadBytes = Self.encodeLeadBytes(for: estimator.pacingRate)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.wake() }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
        queue.async { [self] in
            kcp = RemoteKCP(mtu: Self.datagramBytes - RemoteDatagramCipher.overhead) { [weak self] segment in
                self?.pacer.enqueue(.reliable, segment, priority: .control)
            }
            kcp?.update(nowMillis: Self.millis(now))
        }
        path.start(onDatagram: { [weak self] datagram in
            guard let self else { return }
            queue.async { [weak self] in self?.receive(datagram) }
        }, onFailure: { [weak self] error in
            guard let self else { return }
            queue.async { [weak self] in self?.fail(error ?? RemoteProtocolError.closed) }
        })
    }

    deinit {
        timer.setEventHandler {}
        timer.cancel()
        path.close()
    }

    /// 这条链路现在的样子（诊断和测试用）。
    var linkState: RemoteLinkState {
        queue.sync { estimator.state }
    }

    var videoCounters: RemoteVideoReassembler.Counters {
        queue.sync { reassembler.counters }
    }

    // MARK: - RemoteTransport

    func start(queue callbackQueue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        self.queue.async { [self] in
            self.callbackQueue = callbackQueue
            self.onEvent = onEvent
            if let failure {
                callbackQueue.async { onEvent(.failed(failure)) }
            } else {
                // 走到这里路径已经打通了。
                callbackQueue.async { onEvent(.ready) }
            }
        }
    }

    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            guard !isStopped, let kcp else {
                callbackQueue?.async { completion(RemoteProtocolError.closed) }
                return
            }
            if let failure {
                callbackQueue?.async { completion(failure) }
                return
            }
            guard !data.isEmpty else {
                callbackQueue?.async { completion(nil) }
                return
            }
            let segment = kcp.maximumSegment
            var offset = data.startIndex
            var last: UInt32 = 0
            while offset < data.endIndex {
                let end = min(data.endIndex, offset + segment)
                last = kcp.send(Data(data[offset..<end]))
                offset = end
            }
            completions.append((last, completion))
            // 先更新时钟：KCP 用它打时间戳算往返，空闲一阵之后不更新就全是错的。
            kcp.update(nowMillis: Self.millis(DispatchTime.now().uptimeNanoseconds))
            kcp.flush()
            pump()
            rearm()
        }
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        queue.async { [self] in
            reader = (maximumLength, completion)
            serveRead()
        }
    }

    func onAuthenticatedActivity(_ handler: @escaping @Sendable (TimeInterval?) -> Void) {
        queue.async { self.activityHandler = handler }
    }

    func cancel() {
        queue.async { [self] in
            activityHandler = nil
            guard !isStopped else { return }
            isStopped = true
            // 尽力告诉对端，省得它等超时。丢了也没事，对端有心跳。
            for _ in 0..<3 {
                if let datagram = cipher.seal(.close, Data()) { path.send(datagram) }
            }
            onEvent = nil
            reader = nil
            completions = []
            timer.schedule(deadline: .distantFuture)
            path.close()
        }
    }

    /// 视频密钥：`RemoteLink` 握手完成后装上。
    func installMediaKeys(_ keys: RemoteDatagramKeys) {
        queue.async { self.cipher.installMedia(keys) }
    }

    // MARK: - RemoteVideoDatagramChannel

    var isVideoSendBacklogged: Bool {
        backlogLock.withLock { videoBacklogged }
    }

    func setVideoDrainHandler(_ handler: (@Sendable () -> Void)?) {
        backlogLock.withLock { onVideoDrain = handler }
    }

    private static func encodeLeadBytes(for pacingRate: Double) -> Int {
        max(datagramBytes * 2, Int(pacingRate * 0.006))
    }

    func startVideoSending(channel: UInt32, callbackQueue: DispatchQueue,
                           onLinkState: @escaping @Sendable (RemoteLinkState) -> Void,
                           onExpired: @escaping @Sendable ([UInt32]) -> Void) {
        queue.async { [self] in
            pacer.clearVideo()
            frameEnds.removeAll(keepingCapacity: true)
            retransmitDepartures.removeAll(keepingCapacity: true)
            videoChannel = channel
            videoBuffer = RemoteVideoSendBuffer()
            videoCallbackQueue = callbackQueue
            self.onLinkState = onLinkState
            self.onExpired = onExpired
            nextProbe = nil
            syncVideoBacklog(active: true)
            let state = estimator.state
            callbackQueue.async { onLinkState(state) }
        }
    }

    func sendVideo(_ payload: Data, sequence: UInt32, kind: RemoteLossPolicy.FrameKind) {
        backlogLock.withLock {
            pendingVideoEnqueueBytes += payload.count
            if pendingVideoEnqueueBytes + snapshotQueuedMediaBytes > snapshotEncodeLeadBytes {
                videoBacklogged = true
            }
        }
        queue.async { [self] in
            backlogLock.withLock {
                pendingVideoEnqueueBytes = max(0, pendingVideoEnqueueBytes - payload.count)
            }
            guard !isStopped, let videoChannel else {
                syncVideoBacklog(active: false)
                return
            }
            let now = DispatchTime.now().uptimeNanoseconds
            let state = estimator.state
            let deadline = RemoteLossPolicy.frameDeadlineMillis(frameBytes: payload.count, roundTripNanos: state.roundTripNanos,
                                                                pacingRate: state.pacingRate, kind: kind)
            // 黑洞/丢包后的关键帧或 LTR 刷新帧是解码器解冻的唯一闸门：在有丢包的链路上单独把恢复帧 FEC 增强至 ≤ 3 片配 1 校验包，
            // 0 RTT 吸收单包随机丢包而不增加普通 P 帧与无损 Wi-Fi 的任何冗余开销。
            let effectiveFEC: Int
            if kind == .keyframe || kind == .refresh, fecGroupSize > 0 || state.lossRate >= 0.01 {
                effectiveFEC = fecGroupSize > 0 ? min(fecGroupSize, 3) : 3
            } else {
                effectiveFEC = fecGroupSize
            }
            var evicted: [UInt32] = []
            let packets = videoBuffer.add(payload: payload, sequence: sequence, channel: videoChannel,
                                          fecGroupSize: effectiveFEC, deadlineMillis: deadline,
                                          roundTripMillis: Int((state.roundTripNanos ?? 0) / 1_000_000), now: now,
                                          evicted: &evicted)
            if !evicted.isEmpty, let onExpired, let videoCallbackQueue {
                let lost = evicted
                videoCallbackQueue.async { onExpired(lost) }
            }
            for packet in packets { pacer.enqueue(.media, packet, priority: .media) }
            frameEnds.append((pacer.mediaEnqueued, videoBuffer.newestVideoSequence))
            nextProbe = nextProbe ?? now &+ probeWait(state)
            pump()
            rearm()
        }
    }

    func acknowledgeVideo(sequence: UInt32) {
        queue.async { self.videoBuffer.acknowledge(sequence: sequence) }
    }

    func videoLost(_ videoSequences: [UInt32], completion: @escaping @Sendable ([UInt32]) -> Void) {
        queue.async { [self] in
            let sequences = videoBuffer.markLost(videoSequences: videoSequences)
            videoCallbackQueue?.async { completion(sequences) }
        }
    }

    func setVideoFEC(groupSize: Int) {
        queue.async { self.fecGroupSize = groupSize }
    }

    func stopVideoSending() {
        backlogLock.withLock {
            pendingVideoEnqueueBytes = 0
            videoBacklogged = false
            onVideoDrain = nil
        }
        queue.async { [self] in
            pacer.clearVideo()
            frameEnds.removeAll(keepingCapacity: true)
            retransmitDepartures.removeAll(keepingCapacity: true)
            videoChannel = nil
            videoBuffer = RemoteVideoSendBuffer()
            onLinkState = nil
            onExpired = nil
            onDesktopAck = nil
            onDesktopPointerMove = nil
            onDesktopDiscreteInputs = nil
            nextProbe = nil
            syncVideoBacklog(active: false)
        }
    }

    func sendDesktopAcks(_ acks: [RemoteDesktopAck], channel: UInt32) {
        guard !acks.isEmpty else { return }
        let payload = RemoteDesktopControlDatagram.acks(channel: channel, acks).encoded()
        queue.async { [self] in
            guard !isStopped else { return }
            pacer.enqueue(.desktopControl, payload, priority: .control)
            pump()
            rearm()
        }
    }

    func sendDesktopPointerMove(sequence: UInt32, barrierSequence: UInt32, x: Float, y: Float, channel: UInt32) {
        let payload = RemoteDesktopControlDatagram.pointerMove(
            channel: channel, sequence: sequence, barrierSequence: barrierSequence, x: x, y: y).encoded()
        queue.async { [self] in
            guard !isStopped else { return }
            pacer.enqueue(.desktopControl, payload, priority: .control)
            pump()
            rearm()
        }
    }

    func sendDesktopDiscreteInputs(_ inputs: [RemoteDesktopControlDatagram.FastDiscreteInput], channel: UInt32) {
        guard !inputs.isEmpty else { return }
        let payload = RemoteDesktopControlDatagram.discreteInputs(channel: channel, inputs).encoded()
        queue.async { [self] in
            guard !isStopped else { return }
            pacer.enqueue(.desktopControl, payload, priority: .control)
            pump()
            rearm()
        }
    }

    func setDesktopControlHandlers(onAck: (@Sendable (RemoteDesktopAck) -> Void)?,
                                   onPointerMove: (@Sendable (UInt32, UInt32, Float, Float) -> Void)?,
                                   onDiscreteInputs: (@Sendable ([RemoteDesktopControlDatagram.FastDiscreteInput]) -> Void)?) {
        queue.async { [self] in
            onDesktopAck = onAck
            onDesktopPointerMove = onPointerMove
            onDesktopDiscreteInputs = onDiscreteInputs
        }
    }

    func sendAudio(_ payload: Data, channel: UInt32) {
        queue.async { [self] in
            guard !isStopped else { return }
            var writer = RemoteByteWriter(capacity: 4 + payload.count)
            writer.u32(channel)
            writer.bytes(payload)
            pacer.enqueue(.audio, writer.data, priority: .audio)
            pump()
            rearm()
        }
    }

    func startAudioReceiving(onFrame: @escaping @Sendable (Data, UInt32) -> Void) {
        queue.async { self.onAudioFrame = onFrame }
    }

    func stopAudioReceiving() {
        queue.async { self.onAudioFrame = nil }
    }

    func startVideoReceiving(onFrame: @escaping @Sendable (Data, UInt32) -> Void,
                             onLost: @escaping @Sendable ([UInt32], UInt32) -> Void) {
        queue.async { [self] in
            onVideoFrame = onFrame
            onVideoLost = onLost
        }
    }

    func stopVideoReceiving() {
        queue.async { [self] in
            onVideoFrame = nil
            onVideoLost = nil
        }
    }

    // MARK: - 收

    private func receive(_ datagram: Data) {
        guard !isStopped, let opened = cipher.open(datagram) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        // 验过的才算对端还在；一秒最多报十次，存活判定的精度远粗于它。
        if let activityHandler, now &- lastActivityNotice >= Self.activityNoticeInterval {
            lastActivityNotice = now
            activityHandler(estimator.minimumRoundTripNanos.map { TimeInterval($0) / 1_000_000_000 })
        }
        receivedHighest = max(receivedHighest, opened.sequence)
        receivedPackets += 1
        receivedBytes += UInt64(datagram.count)
        latestSequence = opened.sequence
        latestArrival = now
        if opened.kind != .report, reportDue == nil { reportDue = now &+ Self.reportInterval }
        switch opened.kind {
        case .reliable:
            guard let kcp else { return }
            kcp.update(nowMillis: Self.millis(now))
            kcp.input(opened.payload)
            kcp.flush()
            drainKCP()
        case .report:
            guard let report = try? RemoteLinkReport(decoding: opened.payload) else { return }
            handle(report, now: now)
        case .close:
            peerFinished = true
            serveRead()
        case .media:
            guard onVideoFrame != nil else { return }
            handleVideoOutput(reassembler.receive(opened.payload, now: now))
        case .mediaNack:
            guard let nack = try? RemoteVideoNack(decoding: opened.payload), nack.channel == videoChannel else { return }
            // 重传排在新帧前面（这一帧不到，解码器就卡着）、声音后面（见 `RemoteDatagramPacer.Priority.retransmit`）。
            let resent = videoBuffer.packets(for: nack, now: now, firstTicket: pacer.retransmitEnqueued &+ 1,
                                             resendGapNanos: estimator.state.roundTripNanos ?? 0,
                                             departure: retransmitDeparture)
            for packet in resent { pacer.enqueue(.media, packet, priority: .retransmit) }
        case .audio:
            guard let onAudioFrame, opened.payload.count > 4 else { return }
            let channel = opened.payload.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
            onAudioFrame(Data(opened.payload.dropFirst(4)), channel)
        case .desktopControl:
            guard let control = try? RemoteDesktopControlDatagram(decoding: opened.payload) else { return }
            switch control {
            case let .acks(channel, acks):
                guard channel == videoChannel, let onDesktopAck, let videoCallbackQueue else { break }
                videoCallbackQueue.async {
                    for ack in acks { onDesktopAck(ack) }
                }
            case let .pointerMove(channel, sequence, barrierSequence, x, y):
                guard channel == videoChannel, let onDesktopPointerMove, let videoCallbackQueue else { break }
                videoCallbackQueue.async {
                    onDesktopPointerMove(sequence, barrierSequence, x, y)
                }
            case let .discreteInputs(channel, inputs):
                guard channel == videoChannel, let onDesktopDiscreteInputs, let videoCallbackQueue else { break }
                videoCallbackQueue.async {
                    onDesktopDiscreteInputs(inputs)
                }
            }
        case .pathCheck:
            break
        }
        pump()
        rearm()
    }

    private func drainKCP() {
        guard let kcp else { return }
        while let message = kcp.receive() { readBuffer.append(message) }
        serveRead()
        let acknowledged = kcp.acknowledgedThrough
        var finished: [@Sendable (Error?) -> Void] = []
        while let first = completions.first, Int32(bitPattern: first.last &- acknowledged) < 0 {
            finished.append(first.completion)
            completions.removeFirst()
        }
        if !finished.isEmpty {
            let completed = finished
            callbackQueue?.async { for completion in completed { completion(nil) } }
        }
        if kcp.isDead { fail(RemoteProtocolError.timeout) }
    }

    private func serveRead() {
        guard let (limit, completion) = reader, let callbackQueue else { return }
        if !readBuffer.isEmpty {
            reader = nil
            let chunk = Data(readBuffer.prefix(limit))
            readBuffer.removeFirst(chunk.count)
            callbackQueue.async { completion(chunk, false, nil) }
        } else if let failure {
            reader = nil
            callbackQueue.async { completion(nil, false, failure) }
        } else if peerFinished {
            reader = nil
            callbackQueue.async { completion(nil, true, nil) }
        }
    }

    private func handle(_ report: RemoteLinkReport, now: UInt64) {
        let previousRate = pacer.rate
        let rateChanged = estimator.record(report, now: now)
        if rateChanged {
            pacer.rate = estimator.pacingRate
            pacer.burstSeconds = estimator.burstSeconds
        }
        let state = estimator.state
        if let trip = state.roundTripNanos, let kcp {
            let window = state.pacingRate * Double(trip) / 1e9 * 2 / Double(kcp.maximumSegment)
            kcp.setWindow(segments: min(2048, max(32, Int(window))))
        }
        // 遇到排队/ECN 退避（节奏下调）或带宽跳变 ≥10% 时立即通知推流器收紧硬编码率，不再盲跑最多 200 ms 的旧高码率造成队列暴涨。
        let urgentRateShift = rateChanged && (state.pacingRate < previousRate
            || abs(state.pacingRate - previousRate) >= previousRate * 0.10)
        if let onLinkState, let videoCallbackQueue,
           urgentRateShift || now &- lastLinkState >= Self.linkStateInterval {
            lastLinkState = now
            videoCallbackQueue.async { onLinkState(state) }
        }
    }

    private func handleVideoOutput(_ output: RemoteVideoReassembler.Output) {
        for nack in output.nacks { pacer.enqueue(.mediaNack, nack.encoded(), priority: .control) }
        let channel = reassembler.currentChannel
        if !output.lost.isEmpty { onVideoLost?(output.lost, channel) }
        for frame in output.frames { onVideoFrame?(frame, channel) }
    }

    // MARK: - 发与定时

    /// 每帧最后一片在视频队列里的序号（`RemoteDatagramPacer.mediaEnqueued`），发出去后告诉发送缓冲开始探测计时。
    private var frameEnds: [(end: UInt64, videoSequence: UInt32)] = []
    /// 重传队列的发出记录：每次 `pump` 发出去的号截至 `upTo`、时刻 `at`。只留 5 秒，更早的当作早就发了。
    private var retransmitDepartures: [(upTo: UInt64, at: UInt64)] = []

    /// 重传队列里第 `ticket` 个离开的时刻；还排着为 nil。
    private func retransmitDeparture(_ ticket: UInt64) -> UInt64? {
        guard ticket <= pacer.retransmitSent else { return nil }
        return retransmitDepartures.first(where: { $0.upTo >= ticket })?.at ?? 0
    }

    private func pump() {
        let now = DispatchTime.now().uptimeNanoseconds
        while let (kind, payload) = pacer.next(now: now) {
            guard let datagram = cipher.seal(kind, payload) else { continue }
            estimator.recordSent(sequence: cipher.lastSequence, now: now, bytes: datagram.count)
            path.send(datagram)
        }
        if !pacer.isEmpty { estimator.noteBacklog() }
        if pacer.retransmitSent > (retransmitDepartures.last?.upTo ?? 0) {
            retransmitDepartures.append((pacer.retransmitSent, now))
            if let stale = retransmitDepartures.firstIndex(where: { now &- $0.at < 5_000_000_000 }), stale > 0 {
                retransmitDepartures.removeFirst(stale)
            }
        }
        while let first = frameEnds.first, first.end <= pacer.mediaSent {
            frameEnds.removeFirst()
            videoBuffer.markSent(videoSequence: first.videoSequence, now: now)
        }
        syncVideoBacklog(active: videoChannel != nil)
    }

    private func syncVideoBacklog(active: Bool) {
        let queued = pacer.queuedMediaBytes
        let lead = Self.encodeLeadBytes(for: pacer.rate)
        let drainHandler: (@Sendable () -> Void)? = backlogLock.withLock {
            snapshotQueuedMediaBytes = queued
            snapshotEncodeLeadBytes = lead
            let wasBacklogged = videoBacklogged
            let nowBacklogged = active && (queued + pendingVideoEnqueueBytes > lead)
            videoBacklogged = nowBacklogged
            return (wasBacklogged && !nowBacklogged) ? onVideoDrain : nil
        }
        if let drainHandler, let videoCallbackQueue {
            videoCallbackQueue.async(execute: drainHandler)
        }
    }

    private func probeWait(_ state: RemoteLinkState) -> UInt64 {
        let trip = state.roundTripNanos ?? 100_000_000
        return max(30_000_000, trip + trip / 4)
    }

    private func wake() {
        armedFor = .max
        guard !isStopped else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if let kcp, kcp.waitingSegments > 0 {
            kcp.update(nowMillis: Self.millis(now))
            drainKCP()
        }
        if let due = reportDue, now >= due {
            reportDue = nil
            let held = now &- latestArrival
            let report = RemoteLinkReport(highestSequence: receivedHighest, packets: receivedPackets, bytes: receivedBytes,
                                          echoSequence: latestSequence,
                                          echoHeldMicros: UInt32(clamping: held / 1000),
                                          ecnCEPackets: path.receivedECNCE)
            pacer.enqueue(.report, report.encoded(), priority: .control)
        }
        if onVideoFrame != nil, reassembler.hasWork {
            handleVideoOutput(reassembler.tick(now: now))
        }
        if videoChannel != nil, let due = nextProbe, now >= due {
            let state = estimator.state
            for packet in videoBuffer.probes(now: now, roundTripNanos: state.roundTripNanos ?? 100_000_000) {
                pacer.enqueue(.media, packet, priority: .retransmit)
            }
            let grace = (state.roundTripNanos ?? 100_000_000) * 2 + 200_000_000
            let expired = videoBuffer.expire(now: now, graceNanos: grace)
            if !expired.isEmpty, let onExpired, let videoCallbackQueue {
                videoCallbackQueue.async { onExpired(expired) }
            }
            nextProbe = videoBuffer.isEmpty ? nil : now &+ probeWait(state)
        }
        pump()
        rearm()
    }

    /// 把定时器设到最早要干活的时刻。什么都不用干就停着。
    private func rearm() {
        guard !isStopped else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        var target = UInt64.max
        if let wait = pacer.waitNanos(now: now) { target = min(target, now &+ max(wait, 500_000)) }
        if let kcp, kcp.waitingSegments > 0 {
            let current = Self.millis(now)
            let next = kcp.nextUpdate(nowMillis: current)
            target = min(target, now &+ UInt64(next &- current) * 1_000_000)
        }
        if let reportDue { target = min(target, reportDue) }
        if onVideoFrame != nil, reassembler.hasWork { target = min(target, now &+ 5_000_000) }
        if let nextProbe { target = min(target, nextProbe) }
        guard target != .max else {
            if armedFor != .max {
                armedFor = .max
                timer.schedule(deadline: .distantFuture)
            }
            return
        }
        guard target < armedFor else { return }
        armedFor = target
        timer.schedule(deadline: .now() + .nanoseconds(Int(target > now ? target - now : 0)), leeway: .microseconds(500))
    }

    private func fail(_ error: Error) {
        guard failure == nil, !isStopped else { return }
        failure = error
        let finished = completions
        completions = []
        callbackQueue?.async {
            for item in finished { item.completion(error) }
        }
        if let onEvent, let callbackQueue { callbackQueue.async { onEvent(.failed(error)) } }
        serveRead()
    }

    private static func millis(_ nanos: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: nanos / 1_000_000)
    }
}

/// 打洞打通的路径。
nonisolated final class RemoteICEDatagramPath: RemoteDatagramPath, @unchecked Sendable {
    private let agent: RemoteICEAgent
    private let handlers: Handlers

    final class Handlers: @unchecked Sendable {
        private let lock = NSLock()
        private var onDatagram: (@Sendable (Data) -> Void)?
        private var onFailure: (@Sendable (Error?) -> Void)?
        private var pending: [Data] = []
        private var failed = false

        func set(onDatagram: @escaping @Sendable (Data) -> Void, onFailure: @escaping @Sendable (Error?) -> Void) {
            lock.lock()
            self.onDatagram = onDatagram
            self.onFailure = onFailure
            let queued = pending
            pending = []
            let alreadyFailed = failed
            lock.unlock()
            for datagram in queued { onDatagram(datagram) }
            if alreadyFailed { onFailure(RemoteProtocolError.timeout) }
        }

        func deliver(_ datagram: Data) {
            lock.lock()
            guard let handler = onDatagram else {
                // 打通到接上业务之间，对端的第一批包不能丢。
                if pending.count < 256 { pending.append(datagram) }
                lock.unlock()
                return
            }
            lock.unlock()
            handler(datagram)
        }

        func fail() {
            lock.lock()
            failed = true
            let handler = onFailure
            lock.unlock()
            handler?(RemoteProtocolError.timeout)
        }
    }

    /// agent 必须用同一个 `handlers` 创建。
    init(agent: RemoteICEAgent, handlers: Handlers) {
        self.agent = agent
        self.handlers = handlers
    }

    func start(onDatagram: @escaping @Sendable (Data) -> Void, onFailure: @escaping @Sendable (Error?) -> Void) {
        handlers.set(onDatagram: onDatagram, onFailure: onFailure)
    }

    func send(_ datagram: Data) {
        agent.send(datagram)
    }

    func close() {
        agent.close()
    }
}
