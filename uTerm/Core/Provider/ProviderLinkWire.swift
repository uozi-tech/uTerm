import Foundation

/// 链路（协议第 13 节）的常量与帧格式。
nonisolated enum ProviderLinkProtocol {
    static let magic = Data("UTLK".utf8)
    static let version: UInt8 = 1
    /// 发出开头与第一条握手消息之后，这么久没有应答当作这条路不通（协议 13.2）。
    static let handshakeTimeout: Duration = .seconds(5)
    /// 一条 Noise 消息（含 16 字节 tag）至多这么大：前面两个字节的长度放得下的最大值。
    static let maxNoiseMessage = 65535
    /// 一段 `DATA` 的负载至多这么大；发的时候切成 `segmentBytes`（协议 13.4 的建议值）。
    static let maxDataPayload = 65000
    static let segmentBytes = 16 * 1024
    /// `window` 的下限与累计余量的上限。
    static let minWindow = 65536
    static let maxCredit = Int(Int32.max)
    static let maxPingPayload = 32
    /// 10 秒没发过帧就发 `PING`，25 秒没收到帧就当链路断了（协议 13.4）。
    static let idlePing: TimeInterval = 10
    static let silenceLimit: TimeInterval = 25

    /// 13.2 的开头。`ticket` 已经按 `ProviderLinks.isValidTicket` 核过。
    static func preamble(ticket: String) -> Data {
        let bytes = Data(ticket.utf8)
        var data = magic
        data.append(version)
        data.append(UInt8(bytes.count))
        data.append(bytes)
        return data
    }

    /// 两个字节的长度（大端）加 Noise 消息。
    static func lengthPrefixed(_ message: Data) -> Data {
        var data = Data(capacity: 2 + message.count)
        data.append(UInt8(message.count >> 8))
        data.append(UInt8(message.count & 0xFF))
        data.append(message)
        return data
    }
}

nonisolated enum ProviderLinkFrameType: UInt8, Sendable {
    case open = 1, accept, data, window, close, ping, pong, renew
}

/// 一条 Noise 传输消息的明文：`u8 type  u8 flags  u32 channel（大端）  负载`。
nonisolated struct ProviderLinkFrame: Equatable, Sendable {
    static let headerBytes = 6
    /// `DATA` 的 `flags`：bit0 二进制，bit1 后面还有。
    static let binaryFlag: UInt8 = 1
    static let moreFlag: UInt8 = 2

    var type: UInt8
    var flags: UInt8 = 0
    var channel: UInt32
    var payload: Data = Data()

    init(_ type: ProviderLinkFrameType, flags: UInt8 = 0, channel: UInt32, payload: Data = Data()) {
        self.type = type.rawValue
        self.flags = flags
        self.channel = channel
        self.payload = payload
    }

    init?(decoding data: Data) {
        guard data.count >= Self.headerBytes else { return nil }
        let start = data.startIndex
        type = data[start]
        flags = data[start + 1]
        channel = data[(start + 2)..<(start + 6)].reduce(0) { $0 << 8 | UInt32($1) }
        payload = Data(data[(start + 6)...])
    }

    var encoded: Data {
        var writer = RemoteByteWriter(capacity: Self.headerBytes + payload.count)
        writer.u8(type)
        writer.u8(flags)
        writer.u32(channel)
        writer.bytes(payload)
        return writer.data
    }

    static func close(channel: UInt32, code: Int, reason: String = "") -> ProviderLinkFrame {
        var writer = RemoteByteWriter(capacity: 2)
        writer.u16(UInt16(clamping: code))
        // 说明只是给人看的，截短免得一条 CLOSE 撑大。
        writer.bytes(Data(reason.utf8.prefix(120)))
        return ProviderLinkFrame(.close, channel: channel, payload: writer.data)
    }

    /// `CLOSE` 的关闭码；负载不到两个字节时为 nil。
    var closeCode: Int? {
        guard payload.count >= 2 else { return nil }
        return Int(payload[payload.startIndex]) << 8 | Int(payload[payload.startIndex + 1])
    }
}

nonisolated enum ProviderLinkError: Error, Equatable, Sendable {
    /// 开头与第一条握手消息发出去之后，端点不作声地断开：凭据不被接受（协议 13.2，和 4401 一样处理）。
    case rejected
    /// 等不到应答，或连不上：这条路不通。
    case timeout
    /// 对方发来的东西不合协议。
    case malformed
    case closed
    /// 地址不能连（本机回环、组播、未指定地址），或解析不出能连的地址。
    case forbiddenAddress
}

/// 一条 `RemoteTransport` 的 async 外壳：等连上、读、写、关。读只能有一处在读（链路的读循环）。
///
/// 不是所有传输在 `cancel()` 之后都会回调挂着的读（打洞的那个就不回），所以等着的读与连接由这里自己放掉，
/// 迟到的回调丢弃。
nonisolated final class ProviderLinkPipe: @unchecked Sendable {
    private let transport: any RemoteTransport
    private let queue = DispatchQueue(label: "com.uozi.uTerm.provider.link", qos: .userInitiated)
    private let lock = NSLock()
    private var startWaiter: CheckedContinuation<Void, Error>?
    private var readWaiter: CheckedContinuation<Data, Error>?
    private var isReady = false
    private var failure: Error?
    /// 只有读循环碰它。
    private var buffer = Data()

    init(transport: any RemoteTransport) {
        self.transport = transport
    }

    /// 等传输连上。已经连好的传输（中继、打洞）会立刻报 `ready`。
    func start() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let failed = lock.withLock { () -> Error? in
                    if let failure { return failure }
                    startWaiter = continuation
                    return nil
                }
                if let failed { return continuation.resume(throwing: failed) }
                transport.start(queue: queue) { [weak self] event in self?.handle(event) }
            }
        } onCancel: {
            fail(CancellationError())
        }
    }

    private func handle(_ event: RemoteTransportEvent) {
        switch event {
        case .ready:
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                isReady = true
                defer { startWaiter = nil }
                return startWaiter
            }
            waiter?.resume()
        case .waiting(let error):
            // 还没连上就走不通（拒绝连接、不可达）：不等它自己重试。
            if !lock.withLock({ isReady }) { fail(error) }
        case .failed(let error):
            fail(error)
        case .cancelled:
            fail(ProviderLinkError.closed)
        }
    }

    var isFailed: Bool { lock.withLock { failure != nil } }

    /// 关掉，放开等着的人。多次调用无妨。
    func cancel() {
        fail(ProviderLinkError.closed)
    }

    private func fail(_ error: Error) {
        let (start, read, first) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, CheckedContinuation<Data, Error>?, Bool) in
            let first = failure == nil
            if first { failure = error }
            defer {
                startWaiter = nil
                readWaiter = nil
            }
            return (startWaiter, readWaiter, first)
        }
        if first { transport.cancel() }
        start?.resume(throwing: error)
        read?.resume(throwing: error)
    }

    /// 交给传输层，完成回调在传输层把它接走之后（见 `RemoteTransport.send`）。
    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        if let failure = lock.withLock({ failure }) { return completion(failure) }
        transport.send(data, completion: completion)
    }

    /// 读一段，长度不定。对方发完或连接断了抛错。
    func read() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let failed = lock.withLock { () -> Error? in
                    if let failure { return failure }
                    readWaiter = continuation
                    return nil
                }
                if let failed { return continuation.resume(throwing: failed) }
                transport.receive(maximumLength: 65536) { [weak self] data, isComplete, error in
                    guard let self else { return }
                    let waiter = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                        defer { readWaiter = nil }
                        return readWaiter
                    }
                    guard let waiter else { return }
                    if let data, !data.isEmpty {
                        waiter.resume(returning: data)
                    } else if error != nil || isComplete {
                        let reason = error ?? ProviderLinkError.closed
                        waiter.resume(throwing: reason)
                        fail(reason)
                    } else {
                        waiter.resume(returning: Data())
                    }
                }
            }
        } onCancel: {
            fail(CancellationError())
        }
    }

    /// 读一条两个字节长度前缀的 Noise 消息。缓冲至多一条最大的消息，对方再快也撑不大。
    func readMessage() async throws -> Data {
        while buffer.count < 2 { buffer.append(try await read()) }
        let start = buffer.startIndex
        let length = Int(buffer[start]) << 8 | Int(buffer[start + 1])
        while buffer.count < 2 + length { buffer.append(try await read()) }
        let message = Data(buffer[(start + 2)..<(start + 2 + length)])
        buffer = Data(buffer[(start + 2 + length)...])
        return message
    }
}

/// 握完手、还没开始用的一条链路。13.6 里几条路同时握手，选中的那条才 `ProviderLink.start`；
/// 没选中的直接关掉：端点在收到第一条传输消息之前什么都不做（协议 13.3），所以它们不会被当成正在用的链路。
nonisolated struct ProviderLinkCandidate: Sendable {
    let pipe: ProviderLinkPipe
    let send: ProviderNoiseCipher
    let receive: ProviderNoiseCipher
    let endpoint: ProviderLinkEndpoint

    func discard() { pipe.cancel() }
}

nonisolated enum ProviderLinkHandshake {
    /// 连上传输、发开头与第一条握手消息、等第二条（协议 13.2、13.3）。
    ///
    /// 发出之后对方不作声地断开抛 `.rejected`；`timeout` 内没有应答抛 `.timeout`；应答解不开抛 `.malformed`。
    static func initiate(_ transport: any RemoteTransport, endpoint: ProviderLinkEndpoint, ticket: String, secret: Data,
                         connectTimeout: Duration = ProviderLinkProtocol.handshakeTimeout,
                         timeout: Duration = ProviderLinkProtocol.handshakeTimeout) async throws -> ProviderLinkCandidate {
        let pipe = ProviderLinkPipe(transport: transport)
        do {
            try await RemoteDeadline.run(connectTimeout, timeoutError: ProviderLinkError.timeout) {
                try await pipe.start()
            }
        } catch {
            pipe.cancel()
            throw error is CancellationError ? error : ProviderLinkError.timeout
        }
        let prologue = ProviderLinkProtocol.preamble(ticket: ticket)
        var noise = ProviderNoiseHandshake(role: .initiator, prologue: prologue, psk: secret)
        let first = try noise.writeFirst()
        pipe.send(prologue + ProviderLinkProtocol.lengthPrefixed(first)) { _ in }
        let reply: Data
        do {
            reply = try await RemoteDeadline.run(timeout, timeoutError: ProviderLinkError.timeout) {
                try await pipe.readMessage()
            }
        } catch {
            pipe.cancel()
            if error is CancellationError { throw error }
            throw (error as? ProviderLinkError) == .timeout ? ProviderLinkError.timeout : ProviderLinkError.rejected
        }
        // 两条握手消息的负载都是空的，长度是定的。
        guard reply.count == ProviderNoiseHandshake.emptyMessageBytes, (try? noise.readSecond(reply))?.isEmpty == true else {
            pipe.cancel()
            throw ProviderLinkError.malformed
        }
        let (send, receive) = noise.split()
        return ProviderLinkCandidate(pipe: pipe, send: send, receive: receive, endpoint: endpoint)
    }
}
