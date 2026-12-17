import CryptoKit
import Foundation
@preconcurrency import Network
import XCTest
@testable import uTerm

// 链路（协议第 13 节）的测试夹具：端点那一侧的握手与复用是这里自己照协议写的一份，不复用客户端的 `ProviderLink`，
// 两边对着同一份规格各写各的，才核得出线格式。只借用 `ProviderNoise*`（它另有公开测试向量核过）。
// 别的用例（终端、文件、命令通道的集成测试）也可以拿它当端点。

/// 一次性的闸门：`wait` 的人等到 `open` 为止。
final class ProviderTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    /// 不理会取消：模拟那些取消不了、过后照样交出连接的建连步骤。
    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// 进程内的一对字节流，两头各是一个 `RemoteTransport`。
final class ProviderMemoryTransport: RemoteTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var peer: ProviderMemoryTransport?
    private var queue: DispatchQueue?
    private var buffer = Data()
    private var reader: (Int, @Sendable (Data?, Bool, Error?) -> Void)?
    private var peerClosed = false
    private var closed = false
    private var holding = false
    private var held: [() -> Void] = []
    /// 这一头被关掉了（`cancel`）。
    let cancelled = ProviderTestMailbox<Void>()

    static func pair() -> (client: ProviderMemoryTransport, server: ProviderMemoryTransport) {
        let a = ProviderMemoryTransport(), b = ProviderMemoryTransport()
        a.peer = b
        b.peer = a
        return (a, b)
    }

    var isCancelled: Bool { lock.withLock { closed } }

    /// true = 字节照送，但发送完成的回调扣着不给：本端看来对端一直没把数据接走（对端不读）。
    func holdSends(_ value: Bool) {
        let released = lock.withLock { () -> [() -> Void] in
            holding = value
            guard !value else { return [] }
            defer { held = [] }
            return held
        }
        released.forEach { $0() }
    }

    func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        lock.withLock { self.queue = queue }
        queue.async { onEvent(.ready) }
    }

    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        let (peer, queue, closed) = lock.withLock { (self.peer, self.queue ?? .global(), self.closed) }
        guard !closed else { return queue.async { completion(ProviderLinkError.closed) } }
        peer?.deliver(data)
        let finish = { queue.async { completion(nil) } }
        let hold = lock.withLock { () -> Bool in
            if holding { held.append(finish) }
            return holding
        }
        if !hold { finish() }
    }

    private func deliver(_ data: Data) {
        let ready = lock.withLock { () -> ((@Sendable (Data?, Bool, Error?) -> Void), Data, DispatchQueue)? in
            guard !closed else { return nil }
            buffer.append(data)
            return takeLocked()
        }
        if let (completion, chunk, queue) = ready { queue.async { completion(chunk, false, nil) } }
    }

    private func takeLocked() -> ((@Sendable (Data?, Bool, Error?) -> Void), Data, DispatchQueue)? {
        guard let (limit, completion) = reader, !buffer.isEmpty else { return nil }
        reader = nil
        let chunk = Data(buffer.prefix(limit))
        buffer = Data(buffer.dropFirst(chunk.count))
        return (completion, chunk, queue ?? .global())
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        enum Next { case data(Data), finished, wait }
        let (next, queue) = lock.withLock { () -> (Next, DispatchQueue) in
            let queue = self.queue ?? .global()
            if !buffer.isEmpty {
                let chunk = Data(buffer.prefix(maximumLength))
                buffer = Data(buffer.dropFirst(chunk.count))
                return (.data(chunk), queue)
            }
            if peerClosed || closed { return (.finished, queue) }
            reader = (maximumLength, completion)
            return (.wait, queue)
        }
        switch next {
        case .data(let chunk): queue.async { completion(chunk, false, nil) }
        case .finished: queue.async { completion(nil, true, nil) }
        case .wait: break
        }
    }

    func cancel() {
        let (first, peer) = lock.withLock { () -> (Bool, ProviderMemoryTransport?) in
            defer { closed = true }
            return (!closed, self.peer)
        }
        guard first else { return }
        cancelled.put(())
        peer?.remoteClosed()
        finishReader()
    }

    private func remoteClosed() {
        lock.withLock { peerClosed = true }
        finishReader()
    }

    private func finishReader() {
        let waiting = lock.withLock { () -> ((@Sendable (Data?, Bool, Error?) -> Void), DispatchQueue)? in
            guard let (_, completion) = reader, buffer.isEmpty else { return nil }
            reader = nil
            return (completion, queue ?? .global())
        }
        if let (completion, queue) = waiting { queue.async { completion(nil, true, nil) } }
    }
}

/// 一个照协议 13.2–13.4 写的端点：认 `tickets` 里的会话，握手、收发帧、按开头说的窗口流控。
final class ProviderTestEndpoint: @unchecked Sendable {
    /// ticket → secret。
    var tickets: [String: Data]
    /// 这些通道直接拒绝，关闭码是值（4403、4429……）。
    var refusals: [ProviderChannelKind: Int] = [:]
    /// 给客户端的窗口（ACCEPT 里的 `window`）。
    var acceptWindow = 1 << 20
    /// false = 收到数据不还额度，等测试调 `Channel.release()`：用来当一个读得慢的上层。
    var returnsCredit = true
    /// false = 不回 PING：用来造一条安静的链路。
    var answersPings = true

    /// 握完手的连接（还没收到第一条传输消息）。
    let handshaken = ProviderTestMailbox<Void>()
    /// 收到并解开了第一条传输消息、开始干活的连接（协议 13.3：在这之前端点什么都不做）。
    let activated = ProviderTestMailbox<Void>()
    let opened = ProviderTestMailbox<Channel>()
    /// 客户端在链路上发来的 `RENEW` 里的 ticket。
    let renewed = ProviderTestMailbox<String>()
    /// 收到客户端的 PING。
    let pinged = ProviderTestMailbox<Void>()
    /// 客户端在通道 0 上发来 CLOSE（结束整条链路），值是关闭码。
    let linkClosedByClient = ProviderTestMailbox<Int?>()
    private let lock = NSLock()
    private var connections: [Connection] = []
    private var listener: NWListener?
    private var log: [(channel: UInt32, more: Bool)] = []
    private var broken: [String] = []
    let queue = DispatchQueue(label: "provider.test.endpoint")

    init(tickets: [String: Data]) {
        self.tickets = tickets
    }

    static func secret(_ seed: UInt8 = 7) -> Data { Data(repeating: seed, count: 32) }

    /// 按收到的先后，每段 `DATA` 是哪个通道的、是不是还有后续。
    var dataLog: [(channel: UInt32, more: Bool)] { lock.withLock { log } }
    /// 客户端违反协议的地方（超出额度、段太大）。正常时为空。
    var violations: [String] { lock.withLock { broken } }
    var activeCount: Int { lock.withLock { connections.filter(\.isActive).count } }

    fileprivate func record(_ channel: UInt32, more: Bool) { lock.withLock { log.append((channel, more)) } }
    fileprivate func violation(_ text: String) { lock.withLock { broken.append(text) } }

    func serve(_ transport: any RemoteTransport) {
        let connection = Connection(endpoint: self, transport: transport)
        lock.withLock { connections.append(connection) }
        connection.start()
    }

    /// 在 127.0.0.1 的随机端口上收 TCP 连接。
    func listen() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(RemoteNWTransport(connection: connection))
        }
        lock.withLock { self.listener = listener }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = NSLock()
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, Error>?
                switch state {
                case .ready: result = .success(listener.port?.rawValue ?? 0)
                case .failed(let error): result = .failure(error)
                default: result = nil
                }
                guard let result, once.withLock({ () -> Bool in defer { resumed = true }; return !resumed }) else { return }
                continuation.resume(with: result)
            }
            listener.start(queue: queue)
        }
    }

    /// 掐断所有连接，不打招呼。
    func dropAll() {
        let all = lock.withLock { connections }
        all.forEach { $0.transport.cancel() }
    }

    /// 在通道 0 上连发 PING。
    func sendPings(_ count: Int) {
        let all = lock.withLock { connections }
        for connection in all {
            for index in 0..<count { connection.write(type: 6, channel: 0, payload: ProviderTestEndpoint.u32(index)) }
        }
    }

    /// 在通道 0 上发 CLOSE（结束整条链路）。
    func closeLinks(code: Int) {
        let all = lock.withLock { connections }
        all.forEach { $0.write(type: 5, channel: 0, payload: Self.closePayload(code)) }
    }

    func stop() {
        lock.withLock { listener }?.cancel()
        dropAll()
        let all = lock.withLock { () -> [Connection] in
            defer { connections = [] }
            return connections
        }
        // 端点、连接、通道互相引用：在端点的队列上拆，免得和还在路上的回调抢。
        queue.async { all.forEach { $0.forget() } }
    }

    static func closePayload(_ code: Int) -> Data {
        Data([UInt8(code >> 8), UInt8(code & 0xFF)])
    }

    /// 端点那一侧的一个通道。
    final class Channel: @unchecked Sendable {
        let id: UInt32
        let kind: ProviderChannelKind
        /// 客户端发来的完整消息。
        let received = ProviderTestMailbox<ProviderSocketMessage>()
        /// 客户端关掉了这个通道，值是关闭码。
        let closedByClient = ProviderTestMailbox<Int?>()
        /// 发着发着额度用完了，在等客户端的 WINDOW。
        let stalled = ProviderTestMailbox<Void>()
        // 强引用：传输的回调可能在用例结束、端点放掉之后才来。环由 `stop()` 拆开。
        fileprivate let connection: Connection
        private var sent = 0
        private let lock = NSLock()
        private var credit: Int
        private var creditWaiters: [CheckedContinuation<Void, Never>] = []
        fileprivate var available: Int
        fileprivate var owed = 0
        fileprivate var partial: Data?
        fileprivate var partialBinary = false
        fileprivate var sentClose = false

        fileprivate init(id: UInt32, kind: ProviderChannelKind, credit: Int, window: Int, connection: Connection) {
            self.id = id
            self.kind = kind
            self.credit = credit
            available = window
            self.connection = connection
        }

        /// 发一条消息，额度不够就等客户端的 WINDOW。
        func send(_ message: ProviderSocketMessage, segment: Int = 16 * 1024) async {
            let (body, binary): (Data, Bool) = switch message {
            case .text(let text): (Data(text.utf8), false)
            case .binary(let data): (data, true)
            }
            var offset = 0
            repeat {
                let count = await take(min(segment, body.count - offset))
                let more = offset + count < body.count
                connection.write(type: 3, flags: (binary ? 1 : 0) | (more ? 2 : 0), channel: id,
                                 payload: body.subdata(in: offset..<(offset + count)))
                offset += count
            } while offset < body.count
        }

        private func take(_ wanted: Int) async -> Int {
            guard wanted > 0 else { return 0 }
            while true {
                let granted = lock.withLock { () -> Int in
                    let granted = min(wanted, credit)
                    credit -= granted
                    return granted
                }
                if granted > 0 {
                    lock.withLock { sent += granted }
                    return granted
                }
                stalled.put(())
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> Bool in
                        if credit > 0 { return true }
                        creditWaiters.append(continuation)
                        return false
                    }
                    if ready { continuation.resume() }
                }
            }
        }

        /// 已经发出去的 `DATA` 字节。
        var sentBytes: Int { lock.withLock { sent } }

        fileprivate func grant(_ amount: Int) {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                credit += amount
                defer { creditWaiters = [] }
                return creditWaiters
            }
            waiting.forEach { $0.resume() }
        }

        /// 不管额度直接发一段：用来造一个不守流控的对端。
        func sendIgnoringCredit(_ payload: Data, more: Bool = false) {
            connection.write(type: 3, flags: 1 | (more ? 2 : 0), channel: id, payload: payload)
        }

        /// 把欠着客户端的额度还上（`returnsCredit` 为 false 时用）。
        func release() {
            connection.endpoint.queue.async { [self] in
                guard owed > 0 else { return }
                let amount = owed
                owed = 0
                available += amount
                connection.write(type: 4, channel: id, payload: ProviderTestEndpoint.u32(amount))
            }
        }

        func close(code: Int) {
            connection.endpoint.queue.async { [self] in
                sentClose = true
                connection.write(type: 5, channel: id, payload: ProviderTestEndpoint.closePayload(code))
            }
        }
    }

    static func u32(_ value: Int) -> Data {
        Data([UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    /// 一条连接。收的处理全在 `endpoint.queue` 上；写可以在任何线程，加锁保证计数器与发送同序。
    fileprivate final class Connection: @unchecked Sendable {
        let endpoint: ProviderTestEndpoint
        let transport: any RemoteTransport
        private var buffer = Data()
        private var sender: ProviderNoiseCipher?
        private var opener: ProviderNoiseCipher?
        private var channels: [UInt32: Channel] = [:]
        private let writeLock = NSLock()
        private var active = false
        private var dead = false

        init(endpoint: ProviderTestEndpoint, transport: any RemoteTransport) {
            self.endpoint = endpoint
            self.transport = transport
        }

        var isActive: Bool { endpoint.queue.sync { active && !dead } }

        func start() {
            transport.start(queue: endpoint.queue) { [weak self] event in
                if case .failed = event { self?.dead = true }
                if case .cancelled = event { self?.dead = true }
            }
            // 13.2：5 秒内没有完整的开头与第一条握手消息就不作声地断开。
            endpoint.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, sender == nil else { return }
                shut()
            }
            read()
        }

        private func read() {
            transport.receive(maximumLength: 65536) { [weak self] data, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    buffer.append(data)
                    process()
                }
                if isComplete || error != nil { return shut() }
                if !dead { read() }
            }
        }

        func forget() {
            channels = [:]
        }

        private func shut() {
            dead = true
            transport.cancel()
        }

        private func process() {
            while !dead {
                if sender == nil {
                    guard handshake() else { return }
                    continue
                }
                guard buffer.count >= 2 else { return }
                let length = Int(buffer[buffer.startIndex]) << 8 | Int(buffer[buffer.startIndex + 1])
                guard buffer.count >= 2 + length else { return }
                let message = buffer.subdata(in: (buffer.startIndex + 2)..<(buffer.startIndex + 2 + length))
                buffer = Data(buffer.dropFirst(2 + length))
                guard var opener, let plain = try? opener.open(message), plain.count >= 6 else { return shut() }
                self.opener = opener
                if !active {
                    active = true
                    endpoint.activated.put(())
                }
                let bytes = [UInt8](plain)
                let channel = bytes[2...5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                handle(type: bytes[0], flags: bytes[1], channel: channel, payload: Data(bytes[6...]))
            }
        }

        /// 返回 true 表示握完了；false 表示字节还不够（或者已经断开）。
        private func handshake() -> Bool {
            let bytes = [UInt8](buffer)
            guard bytes.count >= 6 else { return false }
            guard Data(bytes[0..<4]) == Data("UTLK".utf8), bytes[4] == 1, bytes[5] > 0 else { shut(); return false }
            let ticketEnd = 6 + Int(bytes[5])
            guard bytes.count >= ticketEnd + 2 else { return false }
            let length = Int(bytes[ticketEnd]) << 8 | Int(bytes[ticketEnd + 1])
            guard length == 48 else { shut(); return false }
            guard bytes.count >= ticketEnd + 2 + length else { return false }
            let ticket = String(decoding: bytes[6..<ticketEnd], as: UTF8.self)
            guard let secret = endpoint.tickets[ticket] else { shut(); return false }
            var noise = ProviderNoiseHandshake(role: .responder, prologue: Data(bytes[0..<ticketEnd]), psk: secret)
            guard (try? noise.readFirst(Data(bytes[(ticketEnd + 2)..<(ticketEnd + 2 + length)]))) != nil,
                  let second = try? noise.writeSecond() else { shut(); return false }
            buffer = Data(bytes[(ticketEnd + 2 + length)...])
            let (send, receive) = noise.split()
            writeLock.withLock {
                sender = send
                transport.send(Data([UInt8(second.count >> 8), UInt8(second.count & 0xFF)]) + second) { _ in }
            }
            opener = receive
            endpoint.handshaken.put(())
            return true
        }

        private func handle(type: UInt8, flags: UInt8, channel id: UInt32, payload: Data) {
            switch type {
            case 1:
                let fields = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
                guard let name = fields?["channel"] as? String, let window = fields?["window"] as? Int else { return shut() }
                guard let kind = ProviderChannelKind(rawValue: name) else {
                    return write(type: 5, channel: id, payload: ProviderTestEndpoint.closePayload(4404))
                }
                if let code = endpoint.refusals[kind] {
                    return write(type: 5, channel: id, payload: ProviderTestEndpoint.closePayload(code))
                }
                let channel = Channel(id: id, kind: kind, credit: window, window: endpoint.acceptWindow, connection: self)
                channels[id] = channel
                write(type: 2, channel: id, payload: Data(#"{"window":\#(endpoint.acceptWindow)}"#.utf8))
                endpoint.opened.put(channel)
            case 3:
                guard let channel = channels[id], !channel.sentClose else { return }
                if payload.count > 65000 { endpoint.violation("段太大：\(payload.count)") }
                if payload.count > channel.available { endpoint.violation("超出额度：\(payload.count) > \(channel.available)") }
                channel.available -= payload.count
                endpoint.record(id, more: flags & 2 != 0)
                if channel.partial == nil {
                    channel.partial = Data()
                    channel.partialBinary = flags & 1 != 0
                }
                channel.partial?.append(payload)
                if flags & 2 == 0, let body = channel.partial {
                    channel.partial = nil
                    channel.received.put(channel.partialBinary ? .binary(body) : .text(String(decoding: body, as: UTF8.self)))
                }
                if endpoint.returnsCredit {
                    channel.available += payload.count
                    write(type: 4, channel: id, payload: ProviderTestEndpoint.u32(payload.count))
                } else {
                    channel.owed += payload.count
                }
            case 4:
                guard let channel = channels[id], payload.count == 4 else { return }
                channel.grant(Int(payload.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
            case 5:
                let code = payload.count >= 2 ? Int(payload[payload.startIndex]) << 8 | Int(payload[payload.startIndex + 1]) : nil
                if id == 0 { return endpoint.linkClosedByClient.put(code) }
                guard let channel = channels[id] else { return }
                channel.closedByClient.put(code)
                if !channel.sentClose {
                    channel.sentClose = true
                    write(type: 5, channel: id, payload: ProviderTestEndpoint.closePayload(code ?? 1000))
                }
                channels[id] = nil
            case 8:
                if id == 0 { endpoint.renewed.put(String(decoding: payload, as: UTF8.self)) }
            case 6:
                endpoint.pinged.put(())
                if endpoint.answersPings, id == 0 { write(type: 7, channel: 0, payload: payload) }
            default:
                break
            }
        }

        func write(type: UInt8, flags: UInt8 = 0, channel: UInt32, payload: Data) {
            var plain = Data([type, flags])
            plain.append(ProviderTestEndpoint.u32(Int(channel)))
            plain.append(payload)
            writeLock.withLock {
                guard var sender, let sealed = try? sender.seal(plain) else { return }
                self.sender = sender
                transport.send(Data([UInt8(sealed.count >> 8), UInt8(sealed.count & 0xFF)]) + sealed) { _ in }
            }
        }
    }
}

/// 按端点给定的行为接通（或不接通）的假拨号：接通的那头接到测试给的端点上。
final class ProviderFakeDialer: ProviderLinkDialer, @unchecked Sendable {
    enum Behavior {
        case connect(ProviderTestEndpoint)
        /// 等闸门开了才接通，期间不理会取消。
        case gated(ProviderTestEndpoint, ProviderTestGate)
        case fail
        /// 一直不通，直到被取消。
        case hang
    }

    private let lock = NSLock()
    private var behaviors: [String: Behavior]
    private var made: [String: [ProviderMemoryTransport]] = [:]
    let dialed = ProviderTestMailbox<String>()
    /// 每接通一条，交出客户端那一头。
    let connected = ProviderTestMailbox<ProviderMemoryTransport>()

    init(_ behaviors: [String: Behavior]) {
        self.behaviors = behaviors
    }

    /// 测试里认端点用的名字：`tcp:lan` / `tcp:wan` / `ice` / `relay-ws` / `relay-uterm`。
    static func name(_ endpoint: ProviderLinkEndpoint) -> String {
        switch endpoint {
        case .tcp(_, _, let lan): lan ? "tcp:lan" : "tcp:wan"
        case .ice: "ice"
        case .relayWebSocket: "relay-ws"
        case .relayUTerm: "relay-uterm"
        }
    }

    /// 给某个端点接通过的客户端那一头。
    func transports(_ name: String) -> [ProviderMemoryTransport] { lock.withLock { made[name] ?? [] } }

    func dial(_ endpoint: ProviderLinkEndpoint, secret: Data, exchangeICE: ProviderICEExchange) async throws -> any RemoteTransport {
        let name = Self.name(endpoint)
        dialed.put(name)
        let behavior = lock.withLock { behaviors[name] } ?? .fail
        switch behavior {
        case .connect(let target):
            return connect(name, to: target)
        case .gated(let target, let gate):
            await gate.wait()
            return connect(name, to: target)
        case .fail:
            throw ProviderLinkError.timeout
        case .hang:
            try await Task.sleep(for: .seconds(3600))
            throw ProviderLinkError.timeout
        }
    }

    private func connect(_ name: String, to target: ProviderTestEndpoint) -> any RemoteTransport {
        let (client, server) = ProviderMemoryTransport.pair()
        lock.withLock { made[name, default: []].append(client) }
        target.serve(server)
        connected.put(client)
        return client
    }
}

enum ProviderLinkFixture {
    static let lan = ProviderLinkEndpoint.tcp(host: "192.0.2.10", port: 47320, lan: true)
    static let wan = ProviderLinkEndpoint.tcp(host: "198.51.100.10", port: 47320, lan: false)
    static let relay = ProviderLinkEndpoint.relayWebSocket(url: URL(string: "wss://relay.example.com/l")!, subprotocols: ["r"])

    static func links(ticket: String = "ticket-a", secret: Data = ProviderTestEndpoint.secret(),
                      _ endpoints: [ProviderLinkEndpoint]) -> ProviderLinks {
        ProviderLinks(ticket: ticket, secret: secret, endpoints: endpoints)
    }

    static let noICE = ProviderICEExchange { _, _ in throw ProviderLinkError.timeout }

    /// 进程内的一条链路（不经网络），交出客户端那一头好控制它的发送。
    static func memoryLink(to endpoint: ProviderTestEndpoint) async throws -> (ProviderLink, ProviderMemoryTransport) {
        let (client, server) = ProviderMemoryTransport.pair()
        endpoint.serve(server)
        let candidate = try await ProviderLinkHandshake.initiate(client, endpoint: lan, ticket: "ticket-a",
                                                                 secret: ProviderTestEndpoint.secret())
        let link = ProviderLink(candidate)
        await link.start()
        return (link, client)
    }

    /// 经真的回环 TCP（`ProviderNetworkLinkDialer` 的 `tcp` 走法）握手，还没开始用。
    static func candidate(port: UInt16, ticket: String = "ticket-a", secret: Data = ProviderTestEndpoint.secret(),
                          timeout: Duration = ProviderLinkProtocol.handshakeTimeout) async throws -> ProviderLinkCandidate {
        let endpoint = ProviderLinkEndpoint.tcp(host: "127.0.0.1", port: port, lan: true)
        let transport = try await ProviderNetworkLinkDialer(connector: ProviderFakeConnector([]))
            .dial(endpoint, secret: secret, exchangeICE: noICE)
        return try await ProviderLinkHandshake.initiate(transport, endpoint: endpoint, ticket: ticket, secret: secret, timeout: timeout)
    }

    /// 握完手、开始用的一条链路，另一头是在回环上收连接的 `endpoint`。
    static func link(port: UInt16, clock: @escaping @Sendable () -> Date = { Date() },
                     sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) })
        async throws -> ProviderLink {
        let link = ProviderLink(try await candidate(port: port), clock: clock, sleep: sleep)
        await link.start()
        return link
    }
}
