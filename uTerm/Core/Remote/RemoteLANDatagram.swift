import CryptoKit
import Darwin
import Foundation
@preconcurrency import Network

/// 局域网伴随 UDP 数据报套接字：跟在同一条局域网 TCP 控制连接（`RemoteNWTransport`）旁边，专门走桌面视频与声音，
/// 避开内核 TCP 在 Wi-Fi / AWDL 偶发重传时的队头阻塞，并让局域网也用上长期参考帧（LTR）、选择性重传与异或纠错。
///
/// - 绑定在 TCP 连接自己的本机网卡 IP（含 IPv6 链路本地 `fe80::%en0` / `%awdl0` 的 `sin6_scope_id`）的临时端口上。
/// - 发出包标记 L4S / ECN `ECT(1)`（`0x01`），接收端经 `recvmsg` 读取 `IP_RECVTOS` / `IPV6_RECVTCLASS` 统计
///   路由器或 Wi-Fi AP 打上的 `ECN-CE`（`0x03`）拥塞经历包数，回填进 `RemoteLinkReport`。
/// - 先跑双向带认证、业务包大小（1200 B）的 `.pathCheck` 探测：校园网 / 企业 VLAN 禁掉 UDP 时 120 ms 内静默超时，
///   画面照旧走原来的 TCP `RemoteLink`，零报错、零回退断流。
nonisolated final class RemoteLANDatagramSocket: RemoteDatagramPath, @unchecked Sendable {
    /// IP 头 ECN 位：`0x01` = `ECT(1)`（RFC 9331 L4S），`0x03` = `CE`（Congestion Experienced）；
    /// 高 6 位 DSCP `CS4`（`0x80` = `32 << 2`）映射 802.11e Wi-Fi WMM `AC_VI` 交互视频低延迟空口队列。
    static let ect1Mark: Int32 = 0x01
    static let dscpCS4Mark: Int32 = 0x80
    static let ecnMask: UInt8 = 0x03
    static let ecnCEMark: UInt8 = 0x03

    enum Address: Sendable, Equatable {
        case ipv4(UInt32)
        case ipv6(in6_addr, scopeID: UInt32)

        static func == (lhs: Address, rhs: Address) -> Bool {
            switch (lhs, rhs) {
            case let (.ipv4(a), .ipv4(b)):
                return a == b
            case let (.ipv6(a, scopeA), .ipv6(b, scopeB)):
                return scopeA == scopeB && withUnsafeBytes(of: a) { aBytes in
                    withUnsafeBytes(of: b) { bBytes in aBytes.elementsEqual(bBytes) }
                }
            default:
                return false
            }
        }
    }

    let localPort: UInt16
    private let fd: Int32
    private let isIPv6: Bool
    private let remoteAddress: Address
    private let ioQueue = DispatchQueue(label: "com.uozi.uTerm.remote.lan-udp", qos: .userInteractive)
    private var readSource: DispatchSourceRead?
    /// 收包缓冲：只在 `ioQueue` 上用，每次可读事件复用，不再每次分配。
    private var receiveBuffer = [UInt8](repeating: 0, count: 2048)
    private var controlBuffer = [UInt8](repeating: 0, count: 64)

    private let lock = NSLock()
    private var peerSockaddrV4: sockaddr_in?
    private var peerSockaddrV6: sockaddr_in6?
    private var onDatagram: (@Sendable (Data) -> Void)?
    private var checkInterceptor: (@Sendable (Data) -> Void)?
    private var pendingDatagrams: [Data] = []
    private var ecnCECount: UInt64 = 0
    private var closed = false

    var receivedECNCE: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return ecnCECount
    }

    convenience init?(localEndpoint: NWEndpoint, remoteEndpoint: NWEndpoint) {
        guard let localAddr = Self.extractAddress(from: localEndpoint),
              let remoteAddr = Self.extractAddress(from: remoteEndpoint) else { return nil }
        self.init(localAddress: localAddr, remoteAddress: remoteAddr)
    }

    init?(localAddress: Address, remoteAddress: Address) {
        let ipv6: Bool
        switch (localAddress, remoteAddress) {
        case (.ipv4, .ipv4): ipv6 = false
        case (.ipv6, .ipv6): ipv6 = true
        default: return nil
        }
        let domain = ipv6 ? AF_INET6 : AF_INET
        let sock = socket(domain, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return nil }

        // 非阻塞 + 关 SIGPIPE
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // 放大收发缓冲（4K/5K 帧突发分片在内核不因 42 KB 默认 UDP 缓冲溢出而自丢）
        var bufferBytes: Int32 = 1024 * 1024
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufferBytes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufferBytes, socklen_t(MemoryLayout<Int32>.size))

        // 标记 XNU 响应式音视频流服务等级（Wi-Fi WMM AC_VI 低延迟空口调度）+ DSCP CS4 | ECN ECT(1)，接收读 TOS / Traffic Class
        var serviceType: Int32 = NET_SERVICE_TYPE_RV
        _ = setsockopt(sock, SOL_SOCKET, SO_NET_SERVICE_TYPE, &serviceType, socklen_t(MemoryLayout<Int32>.size))
        var tos = Self.dscpCS4Mark | Self.ect1Mark
        var enableRecvTOS: Int32 = 1
        if ipv6 {
            var v6Only: Int32 = 1
            _ = setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(sock, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(sock, IPPROTO_IPV6, IPV6_RECVTCLASS, &enableRecvTOS, socklen_t(MemoryLayout<Int32>.size))
        } else {
            _ = setsockopt(sock, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(sock, IPPROTO_IP, IP_RECVTOS, &enableRecvTOS, socklen_t(MemoryLayout<Int32>.size))
        }

        let boundPort: UInt16?
        switch localAddress {
        case .ipv4(let rawAddr):
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = 0
            sin.sin_addr.s_addr = rawAddr
            let ok = withUnsafePointer(to: &sin) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if ok {
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &sin) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
                }
                boundPort = UInt16(bigEndian: sin.sin_port)
            } else {
                boundPort = nil
            }
        case .ipv6(let rawAddr, let scopeID):
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = 0
            sin6.sin6_addr = rawAddr
            sin6.sin6_scope_id = scopeID
            let ok = withUnsafePointer(to: &sin6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
            if ok {
                var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                _ = withUnsafeMutablePointer(to: &sin6) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
                }
                boundPort = UInt16(bigEndian: sin6.sin6_port)
            } else {
                boundPort = nil
            }
        }

        guard let port = boundPort, port > 0 else {
            Darwin.close(sock)
            return nil
        }

        self.fd = sock
        self.isIPv6 = ipv6
        self.localPort = port
        self.remoteAddress = remoteAddress

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        source.setEventHandler { [weak self] in self?.drainReadable() }
        source.setCancelHandler { Darwin.close(sock) }
        self.readSource = source
        source.resume()
    }

    deinit {
        close()
    }

    func setCheckInterceptor(_ handler: (@Sendable (Data) -> Void)?) {
        lock.lock()
        checkInterceptor = handler
        lock.unlock()
    }

    func setPeerPort(_ port: UInt16) {
        guard port > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        switch remoteAddress {
        case .ipv4(let rawAddr):
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            sin.sin_addr.s_addr = rawAddr
            peerSockaddrV4 = sin
        case .ipv6(let rawAddr, let scopeID):
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            sin6.sin6_addr = rawAddr
            sin6.sin6_scope_id = scopeID
            peerSockaddrV6 = sin6
        }
    }

    // MARK: - RemoteDatagramPath

    func start(onDatagram: @escaping @Sendable (Data) -> Void, onFailure: @escaping @Sendable (Error?) -> Void) {
        let queued: [Data] = lock.withLock {
            self.onDatagram = onDatagram
            let items = pendingDatagrams
            pendingDatagrams.removeAll()
            return items
        }
        for item in queued { onDatagram(item) }
    }

    func send(_ datagram: Data) {
        guard !datagram.isEmpty else { return }
        lock.lock()
        let isClosed = closed
        let v4 = peerSockaddrV4
        let v6 = peerSockaddrV6
        lock.unlock()
        guard !isClosed else { return }
        datagram.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if var target = v4 {
                withUnsafePointer(to: &target) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(fd, base, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            } else if var target = v6 {
                withUnsafePointer(to: &target) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(fd, base, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
            }
        }
    }

    func close() {
        let source: DispatchSourceRead? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            onDatagram = nil
            checkInterceptor = nil
            pendingDatagrams.removeAll()
            let current = readSource
            readSource = nil
            return current
        }
        source?.cancel()
    }

    // MARK: - 收包与 ECN 解析

    private func drainReadable() {
        while true {
            var controlLength: socklen_t = 0
            let count: Int = receiveBuffer.withUnsafeMutableBytes { dataPtr in
                controlBuffer.withUnsafeMutableBytes { ctrlPtr in
                    var iov = iovec(iov_base: dataPtr.baseAddress, iov_len: dataPtr.count)
                    return withUnsafeMutablePointer(to: &iov) { iovPtr in
                        var hdr = msghdr()
                        hdr.msg_iov = iovPtr
                        hdr.msg_iovlen = 1
                        hdr.msg_control = ctrlPtr.baseAddress
                        hdr.msg_controllen = socklen_t(ctrlPtr.count)
                        let result = recvmsg(fd, &hdr, 0)
                        if result > 0 { controlLength = hdr.msg_controllen }
                        return result
                    }
                }
            }
            guard count > 0 else { break }
            let sawCE = Self.containsECNCE(control: controlBuffer, length: Int(controlLength))
            let datagram = Data(receiveBuffer.prefix(count))
            let isPathCheck = datagram.first == RemoteDatagramKind.pathCheck.rawValue
            let callback: (@Sendable (Data) -> Void)? = lock.withLock {
                guard !closed else { return nil }
                if sawCE { ecnCECount &+= 1 }
                if isPathCheck { return checkInterceptor }
                if let onDatagram { return onDatagram }
                if pendingDatagrams.count < 256 { pendingDatagrams.append(datagram) }
                return nil
            }
            callback?(datagram)
        }
    }

    /// 解析 XNU `recvmsg` 控制头中的 `IP_RECVTOS`（IPv4，1 字节）或 `IPV6_TCLASS`（IPv6，4 字节小端），
    /// 判断低 2 位是否为 `ECN-CE`（`0b11`）。
    static func containsECNCE(control: [UInt8], length: Int) -> Bool {
        let headerSize = MemoryLayout<cmsghdr>.size
        guard length >= headerSize, length <= control.count else { return false }
        return control.withUnsafeBytes { raw in
            var offset = 0
            while offset + headerSize <= length {
                let hdr = raw.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
                let cmsgLen = Int(hdr.cmsg_len)
                guard cmsgLen >= headerSize, offset + cmsgLen <= length else { break }
                let dataOffset = offset + headerSize
                if hdr.cmsg_level == IPPROTO_IP && (hdr.cmsg_type == IP_RECVTOS || hdr.cmsg_type == IP_TOS),
                   dataOffset < offset + cmsgLen {
                    let tos = raw[dataOffset]
                    if (tos & ecnMask) == ecnCEMark { return true }
                } else if hdr.cmsg_level == IPPROTO_IPV6 && hdr.cmsg_type == IPV6_TCLASS,
                          dataOffset + 4 <= offset + cmsgLen {
                    let tclass = raw.loadUnaligned(fromByteOffset: dataOffset, as: UInt32.self)
                    if (UInt8(truncatingIfNeeded: tclass) & ecnMask) == ecnCEMark { return true }
                }
                // XNU __DARWIN_ALIGN32: 4 字节对齐前进
                let aligned = (cmsgLen + 3) & ~3
                guard aligned > 0 else { break }
                offset += aligned
            }
            return false
        }
    }

    static func extractAddress(from endpoint: NWEndpoint) -> Address? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let v4):
            let bytes = v4.rawValue
            guard bytes.count == 4 else { return nil }
            let raw = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return .ipv4(raw)
        case .ipv6(let v6):
            let bytes = v6.rawValue
            guard bytes.count == 16 else { return nil }
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { dst in dst.copyBytes(from: bytes) }
            let scopeID = UInt32(v6.interface?.index ?? 0)
            return .ipv6(addr, scopeID: scopeID)
        default:
            return nil
        }
    }
}

/// 局域网伴随 UDP 媒体通道的探测与升级状态机（跑在 `RemoteLink.queue` 上）。
nonisolated final class RemoteLANCompanionProbe: @unchecked Sendable {
    static let checkResendInterval: DispatchTimeInterval = .milliseconds(25)
    static let probeTimeout: DispatchTimeInterval = .milliseconds(250)
    /// 通了之后两边每秒互发一个探测当心跳：桌面静止时视频与报告都停，光靠媒体流量分不清「没东西发」和「UDP 断了」。
    static let heartbeatInterval: DispatchTimeInterval = .seconds(1)
    static let heartbeatIntervalNanos: UInt64 = 1_000_000_000
    /// 这么久没听到对端的 UDP（`wentSilent`）。
    static let silenceNanos: UInt64 = 4_000_000_000
    /// 对端在 TCP 上至少比最后一次 UDP 晚这么久还在说话，才算「人还在、UDP 断了」。
    static let peerAliveMarginNanos: UInt64 = 2_000_000_000

    /// 心跳定时器隔了超过 3 拍才来（同 `RemoteLink.startLivenessTimer`）：进程刚被系统挂起过，不是 UDP 断了。
    static func wasSuspended(sinceLastBeatNanos elapsed: UInt64) -> Bool {
        elapsed > heartbeatIntervalNanos * 3
    }

    /// 纯规则：UDP 已经 `silenceNanos` 没声音，而 TCP 上在那之后又过了 `peerAliveMarginNanos` 还收到过对端的东西。
    /// 对端挂起（手机进后台）时两条一起静下来，这里不成立，交给链路原有的存活判定。
    static func wentSilent(lastHeardNanos: UInt64, lastArrivalNanos: UInt64, now: UInt64) -> Bool {
        now &- lastHeardNanos >= silenceNanos && lastArrivalNanos > lastHeardNanos &+ peerAliveMarginNanos
    }

    let socket: RemoteLANDatagramSocket
    private let controlKeys: RemoteDatagramKeys
    private let mediaKeys: RemoteDatagramKeys
    private var checkCipher: RemoteDatagramCipher
    private let queue: DispatchQueue
    private let onVerified: (RemoteP2PTransport) -> Void
    private let onFailed: () -> Void

    private var peerPortKnown = false
    private var verified = false
    private var echoed = false
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var deadlineTimer: DispatchSourceTimer?
    /// 最后一次收到对端探测（含心跳）的时刻（`uptimeNanoseconds`）。
    private(set) var lastHeardNanos: UInt64 = 0
    private var onHeartbeat: (() -> Void)?

    init(socket: RemoteLANDatagramSocket, checkKeys: RemoteDatagramKeys, controlKeys: RemoteDatagramKeys,
         mediaKeys: RemoteDatagramKeys, queue: DispatchQueue,
         onVerified: @escaping (RemoteP2PTransport) -> Void,
         onFailed: @escaping () -> Void) {
        self.socket = socket
        self.controlKeys = controlKeys
        self.mediaKeys = mediaKeys
        self.checkCipher = RemoteDatagramCipher(control: checkKeys)
        self.queue = queue
        self.onVerified = onVerified
        self.onFailed = onFailed

        socket.setCheckInterceptor { [weak self] datagram in
            guard let self else { return }
            self.queue.async { [weak self] in self?.receiveCheck(datagram) }
        }
        armDeadline()
    }

    var portPayload: Data {
        Data([UInt8(socket.localPort >> 8), UInt8(socket.localPort & 0xFF)])
    }

    static func decodePort(_ payload: Data) -> UInt16? {
        guard payload.count >= 2 else { return nil }
        let base = payload.startIndex
        let port = UInt16(payload[base]) << 8 | UInt16(payload[base + 1])
        return port > 0 ? port : nil
    }

    func receivePeerPort(_ port: UInt16) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped, !peerPortKnown else { return }
        peerPortKnown = true
        socket.setPeerPort(port)
        sendCheck()
        // 对端的 UDP 探测比 TCP 上报的端口号先到时，这里已经验证通过、`timer` 是心跳：再换成重发定时器，心跳就停了，
        // 画面一静止对端就当 UDP 断了、整条连接重连。
        guard !verified else { return }
        let resend = DispatchSource.makeTimerSource(queue: queue)
        resend.schedule(deadline: .now() + Self.checkResendInterval, repeating: Self.checkResendInterval,
                        leeway: .milliseconds(3))
        resend.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.verified else { return }
            self.sendCheck()
        }
        resend.resume()
        timer = resend
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped else { return }
        stopped = true
        stopTimers()
        onHeartbeat = nil
        socket.close()
    }

    /// 收到了对端经这条 UDP 发来的、验过的东西（探测或媒体）。
    func noteHeard() {
        dispatchPrecondition(condition: .onQueue(queue))
        lastHeardNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// 本机刚从后台挂起回到前台：重新起算 UDP 最后听到的时刻，并立刻补发一包探测，
    /// 避免 TCP 先收到回音刷新 `lastArrival` 时把挂起前的 `lastHeardNanos` 误判成 UDP 静默断开。
    func noteResumed() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped else { return }
        lastHeardNanos = DispatchTime.now().uptimeNanoseconds
        if peerPortKnown { sendCheck() }
    }

    /// 通了之后开始心跳：每秒发一个探测，并回调 `onTick` 让链路判断 UDP 还活着没有。
    func startHeartbeat(onTick: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped, verified else { return }
        onHeartbeat = onTick
        var lastBeatNanos = DispatchTime.now().uptimeNanoseconds
        let beat = DispatchSource.makeTimerSource(queue: queue)
        beat.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval,
                      leeway: .milliseconds(100))
        beat.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let suspended = Self.wasSuspended(sinceLastBeatNanos: now &- lastBeatNanos)
            lastBeatNanos = now
            if suspended {
                self.lastHeardNanos = now
                self.sendCheck()
                return
            }
            self.sendCheck()
            self.onHeartbeat?()
        }
        beat.resume()
        timer = beat
    }

    private func stopTimers() {
        timer?.cancel()
        timer = nil
        deadlineTimer?.cancel()
        deadlineTimer = nil
    }

    private func armDeadline() {
        let timeout = DispatchSource.makeTimerSource(queue: queue)
        timeout.schedule(deadline: .now() + Self.probeTimeout, leeway: .milliseconds(10))
        timeout.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.verified else { return }
            self.cancel()
            self.onFailed()
        }
        timeout.resume()
        deadlineTimer = timeout
    }

    private func sendCheck() {
        let padding = Data(count: RemoteP2PTransport.datagramBytes - RemoteDatagramCipher.overhead)
        if let datagram = checkCipher.seal(.pathCheck, padding) {
            socket.send(datagram)
        }
    }

    private func receiveCheck(_ datagram: Data) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped, checkCipher.open(datagram)?.kind == .pathCheck else { return }
        noteHeard()
        if !echoed, peerPortKnown {
            echoed = true
            sendCheck()
        }
        guard !verified else { return }
        verified = true
        stopTimers()
        let media = RemoteP2PTransport(path: socket, keys: controlKeys, estimatorConfig: .lan)
        media.installMediaKeys(mediaKeys)
        onVerified(media)
    }
}
