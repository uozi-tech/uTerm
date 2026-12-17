import Foundation

/// 一条握完手的链路上的复用（协议 13.4）：通道、流控、按优先级轮着发、保活。对上层交出的每个通道都是一条
/// `ProviderSocket`，和网关上的 WebSocket 一个样子。
///
/// 内存有界：每个通道收到而上层还没取走的，至多一个接收窗口加一条正在拼的消息（`maxMessageBytes`，4 MiB）；
/// 交给传输层还没被接走的，至多 `maxInFlightBytes`。所以发得再快的对端也撑不大这里，慢的上层会让对端停下。
actor ProviderLink {
    nonisolated let route: ProviderRoute

    /// 每个通道给对端的接收窗口。
    static let receiveWindow = 1 << 20
    /// 交给传输层、还没被接走的字节至多这么多。多了键盘输入就排在几百 KB 的文件后面。
    static let maxInFlightBytes = 128 * 1024
    /// `OPEN` 之后这么久没有 `ACCEPT` 也没有 `CLOSE`，当作打不开。
    static let openTimeout: TimeInterval = 10

    private let pipe: ProviderLinkPipe
    private var sealer: ProviderNoiseCipher
    private var opener: ProviderNoiseCipher
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var onClose: (@Sendable (Int?) -> Void)?

    private var channels: [UInt32: ProviderLinkChannelState] = [:]
    /// 发送的轮转次序：发过一段的通道挪到最后。
    private var order: [UInt32] = []
    private var nextChannel: UInt32 = 1
    private var nextToken = 0
    /// 待发的控制帧（OPEN、CLOSE、PING、RENEW）。都是本端自己的动作或对通道的一次性答复，条数有上限。
    private var control = ProviderFIFO<ProviderLinkFrame>()
    /// 待发的 PONG 只留最新的一个：对端一直发 PING 又不读时，PONG 不会越攒越多。
    private var pendingPong: Data?
    /// 有 `WINDOW` 要发的通道，按先后；额度合在通道的 `windowToSend` 里，一个通道至多排一次。
    private var windowDue = ProviderFIFO<UInt32>()
    private var inFlight = 0
    private var writerWaiter: CheckedContinuation<Void, Never>?
    /// 写与保活。读的那个不在这里：结束时不能取消它（取消会立刻掐断传输，告别的 CLOSE 就发不出去），
    /// 传输一关它自己就退出了。
    private var tasks: [Task<Void, Never>] = []
    private var isStarted = false
    private(set) var isClosed = false
    /// 对端在通道 0 上给的关闭码（链路是它结束的话）。
    private(set) var peerCloseCode: Int?
    private var lastSent: Date
    private var lastHeard: Date

    init(_ candidate: ProviderLinkCandidate, clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        pipe = candidate.pipe
        sealer = candidate.send
        opener = candidate.receive
        route = candidate.endpoint.route
        self.clock = clock
        self.sleep = sleep
        lastSent = clock()
        lastHeard = clock()
    }

    deinit {
        pipe.cancel()
    }

    /// 链路结束时调一次，参数是对端在通道 0 上给的关闭码（4401 会话不再有效、4409 换了归属、1001 停机、
    /// 4400 违反协议），没有就是 nil。已经结束了就立刻调。
    func setOnClose(_ handler: @escaping @Sendable (Int?) -> Void) {
        if isClosed { return handler(peerCloseCode) }
        onClose = handler
    }

    /// 开始用：立刻发一个 `PING`（端点收到第一条传输消息才开始干活，协议 13.3），起读、写、保活。
    func start() {
        guard !isStarted, !isClosed else { return }
        isStarted = true
        enqueue(ProviderLinkFrame(.ping, channel: 0, payload: Self.pingPayload()))
        let pipe = self.pipe
        Task { [weak self] in
            do {
                while true {
                    let message = try await pipe.readMessage()
                    guard let self else { return }
                    await self.received(message)
                }
            } catch {
                await self?.finish(code: nil, sending: nil)
            }
        }
        tasks.append(Task { [weak self] in await self?.writeLoop() })
        let sleep = self.sleep
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(1) } catch { return }
                guard let self, await self.tick() else { return }
            }
        })
    }

    /// 会话续到了：把新的 `ticket` 告诉端点（13.4 的 `RENEW`）。
    func renew(ticket: String) {
        guard !isClosed, ProviderLinks.isValidTicket(ticket) else { return }
        enqueue(ProviderLinkFrame(.renew, channel: 0, payload: Data(ticket.utf8)))
    }

    /// 关掉整条链路。告诉对端一声（尽力而为），上面的通道都按「没有关闭码就断了」结束。
    func close(code: Int = 1000) {
        finish(code: nil, sending: code)
    }

    // MARK: - 通道

    /// 开一个通道，等到 `ACCEPT`。端点拒绝（`ACCEPT` 之前的 `CLOSE`）抛 `.handshake(status: 关闭码 − 4000)`。
    func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket {
        guard !isClosed else { throw ProviderSocketError.closed(code: nil) }
        let id = nextChannel
        nextChannel &+= 1
        let channel = ProviderLinkChannelState(id: id, kind: kind)
        channels[id] = channel
        order.append(id)
        let body = (try? JSONSerialization.data(withJSONObject: ["channel": kind.rawValue, "window": Self.receiveWindow],
                                                options: [.sortedKeys])) ?? Data()
        enqueue(ProviderLinkFrame(.open, channel: id, payload: body))
        // 用真的时钟：注入的 `sleep` 是给保活用的，测试里常常让它不等就返回。
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(Self.openTimeout))) != nil else { return }
            await self?.abandonOpen(id, ProviderSocketError.handshake(status: nil))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                channel.opening = continuation
            }
        } onCancel: {
            Task { await self.abandonOpen(id, CancellationError()) }
        }
        return ProviderLinkChannel(link: self, id: id)
    }

    private func abandonOpen(_ id: UInt32, _ error: Error) {
        guard let channel = channels[id], let opening = channel.opening else { return }
        channel.opening = nil
        // `OPEN` 已经发出去了：告诉端点不要了，它那一侧的通道才不会一直开着。
        if !isClosed { enqueue(.close(channel: id, code: 1000)) }
        forget(id)
        opening.resume(throwing: error)
    }

    func send(_ data: Data, binary: Bool, on id: UInt32) async throws {
        guard let channel = channels[id] else { throw ProviderSocketError.closed(code: nil) }
        if let ended = channel.ended { throw ended }
        nextToken += 1
        let token = nextToken
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                channel.outgoing.append(ProviderLinkOutgoing(token: token, data: data, binary: binary, continuation: continuation))
                wakeWriter()
            }
        } onCancel: {
            Task { await self.cancelSend(token, on: id) }
        }
    }

    /// 发送的任务被取消：还没开始发的整条拿掉；已经发出一段的只能发完（消息不能断在中间），但不让调用方再等。
    private func cancelSend(_ token: Int, on id: UInt32) {
        guard let channel = channels[id], let index = channel.outgoing.firstIndex(where: { $0.token == token }) else { return }
        let continuation = channel.outgoing[index].continuation
        if channel.outgoing[index].offset == 0 {
            channel.outgoing.remove(at: index)
        } else {
            channel.outgoing[index].continuation = nil
        }
        continuation?.resume(throwing: CancellationError())
    }

    func receive(on id: UInt32) async throws -> ProviderSocketMessage {
        guard let channel = channels[id] else { throw ProviderSocketError.closed(code: nil) }
        if !channel.inbox.isEmpty { return take(channel) }
        if let ended = channel.ended { throw ended }
        guard channel.receiver == nil else { throw ProviderSocketError.closed(code: nil) }
        nextToken += 1
        let token = nextToken
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProviderSocketMessage, Error>) in
                channel.receiver = (token, continuation)
            }
        } onCancel: {
            Task { await self.cancelReceive(token, on: id) }
        }
    }

    private func cancelReceive(_ token: Int, on id: UInt32) {
        guard let channel = channels[id], let receiver = channel.receiver, receiver.token == token else { return }
        channel.receiver = nil
        receiver.continuation.resume(throwing: CancellationError())
    }

    /// 链路上不需要 WebSocket 层的 ping（协议 13.4 的保活管着）：通道还开着就算通。
    func ping(on id: UInt32) throws {
        guard let channel = channels[id] else { throw ProviderSocketError.closed(code: nil) }
        if let ended = channel.ended { throw ended }
    }

    /// 上层关掉通道：告诉端点，丢掉没取走的。
    func closeChannel(_ id: UInt32) {
        guard let channel = channels[id] else { return }
        if channel.ended == nil, !channel.sentClose, !isClosed {
            channel.sentClose = true
            enqueue(.close(channel: id, code: 1000))
        }
        end(channel, ProviderSocketError.closed(code: nil))
        forget(id)
    }

    private func forget(_ id: UInt32) {
        channels[id] = nil
        order.removeAll { $0 == id }
    }

    /// 通道结束：发着的抛错；收件箱里还有的照样交出去，交完再抛。
    private func end(_ channel: ProviderLinkChannelState, _ error: ProviderSocketError) {
        guard channel.ended == nil else { return }
        channel.ended = error
        let outgoing = channel.outgoing
        channel.outgoing = []
        for item in outgoing { item.continuation?.resume(throwing: error) }
        if channel.inbox.isEmpty, let receiver = channel.receiver {
            channel.receiver = nil
            receiver.continuation.resume(throwing: error)
        }
        order.removeAll { $0 == channel.id }
    }

    // MARK: - 收

    private func received(_ message: Data) {
        guard !isClosed else { return }
        guard let plain = try? opener.open(message), let frame = ProviderLinkFrame(decoding: plain) else {
            // 解不开：不是端点发的，或者流被改过。整条链路不能再信。
            return finish(code: nil, sending: 4400)
        }
        lastHeard = clock()
        switch ProviderLinkFrameType(rawValue: frame.type) {
        case .accept: accepted(frame)
        case .data: data(frame)
        case .window: window(frame)
        case .close: closed(frame)
        case .ping:
            if frame.channel == 0, frame.payload.count <= ProviderLinkProtocol.maxPingPayload {
                pendingPong = frame.payload
                wakeWriter()
            }
        case .open:
            // 只有客户端开通道（13.4），对端发来就是违反协议。
            finish(code: nil, sending: 4400)
        case .pong, .renew, nil:
            // `RENEW` 只由客户端发，对端发来也没有什么可做的。
            break
        }
    }

    private func accepted(_ frame: ProviderLinkFrame) {
        guard let channel = channels[frame.channel], let opening = channel.opening else { return }
        let fields = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any]
        guard let window = fields?["window"] as? Int,
              (ProviderLinkProtocol.minWindow...ProviderLinkProtocol.maxCredit).contains(window) else {
            return finish(code: nil, sending: 4400)
        }
        channel.opening = nil
        channel.accepted = true
        channel.credit = window
        opening.resume()
        wakeWriter()
    }

    private func data(_ frame: ProviderLinkFrame) {
        guard let channel = channels[frame.channel], channel.accepted, channel.ended == nil else { return }
        let count = frame.payload.count
        // 超出余量发送是协议错误（13.4）：对端不守流控，这条链路上的内存就没了边。
        guard count <= ProviderLinkProtocol.maxDataPayload, count <= channel.available else {
            return finish(code: nil, sending: 4400)
        }
        channel.available -= count
        if channel.partial == nil {
            channel.partial = Data()
            channel.partialBinary = frame.flags & ProviderLinkFrame.binaryFlag != 0
        }
        guard (channel.partial?.count ?? 0) + count <= Self.maxMessageBytes else {
            // 一条消息合起来超过 4 MiB 是协议错误（13.4）。
            return finish(code: nil, sending: 4400)
        }
        channel.partial?.append(frame.payload)
        if frame.flags & ProviderLinkFrame.moreFlag != 0 {
            // 还没收完的消息的各段收到就还，否则比窗口大的消息永远收不完；但收件箱已经堆满一个窗口时先欠着，
            // 免得对端用「大消息 + 1 字节结尾」绕过窗口把收件箱撑大。上层取走之后再还。
            channel.owedPartial += count
            releaseCredit(channel)
            return
        }
        let body = channel.partial ?? Data()
        channel.partial = nil
        let message: ProviderSocketMessage = channel.partialBinary ? .binary(body) : .text(String(decoding: body, as: UTF8.self))
        let credit = channel.owedPartial + count
        channel.owedPartial = 0
        if let receiver = channel.receiver {
            channel.receiver = nil
            channel.pendingReturn += credit
            releaseCredit(channel)
            receiver.continuation.resume(returning: message)
        } else {
            // 空消息不占额度：条数也要有上限，否则对端能不停地塞（13.4）。
            guard channel.inbox.count < Self.maxQueuedMessages else { return finish(code: nil, sending: 4400) }
            channel.inbox.append((message, credit, body.count))
            channel.inboxBytes += body.count
        }
    }

    /// 一个通道里收齐了、上层还没取走的消息至多这么多条。
    static let maxQueuedMessages = 4096

    private func take(_ channel: ProviderLinkChannelState) -> ProviderSocketMessage {
        guard let (message, credit, bytes) = channel.inbox.popFirst() else { return .binary(Data()) }
        channel.inboxBytes -= bytes
        channel.pendingReturn += credit
        releaseCredit(channel)
        return message
    }

    /// 收件箱没满时把欠着的还上；攒够一点再发 `WINDOW`，免得每段都发一个。
    private func releaseCredit(_ channel: ProviderLinkChannelState) {
        guard channel.ended == nil else { return }
        if channel.inboxBytes < Self.receiveWindow {
            channel.pendingReturn += channel.owedPartial
            channel.owedPartial = 0
        }
        guard channel.pendingReturn >= Self.windowUpdateThreshold else { return }
        let amount = channel.pendingReturn
        channel.pendingReturn = 0
        channel.available += amount
        // 还没发出去的那一份合进来：写不出去的时候（对端不读）`WINDOW` 不会一帧帧攒着。
        if channel.windowToSend == 0 { windowDue.append(channel.id) }
        channel.windowToSend += amount
        wakeWriter()
    }

    /// 一条消息合起来至多这么大（13.4）：画面帧连头的上限正好是它。
    static let maxMessageBytes = ProviderProtocol.maxFrameBytes

    /// 攒到这么多才还。远小于窗口，所以上层取空了的通道对端总还有大半个窗口能发，不会卡住。
    static let windowUpdateThreshold = 16 * 1024

    private func window(_ frame: ProviderLinkFrame) {
        guard let channel = channels[frame.channel], channel.accepted, channel.ended == nil else { return }
        guard frame.payload.count == 4 else { return finish(code: nil, sending: 4400) }
        let amount = Int(frame.payload.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard channel.credit + amount <= ProviderLinkProtocol.maxCredit else { return finish(code: nil, sending: 4400) }
        channel.credit += amount
        wakeWriter()
    }

    private func closed(_ frame: ProviderLinkFrame) {
        let code = frame.closeCode
        if frame.channel == 0 { return finish(code: code, sending: nil) }
        guard let channel = channels[frame.channel], channel.ended == nil else { return }
        if !channel.sentClose {
            channel.sentClose = true
            enqueue(.close(channel: channel.id, code: code ?? 1000))
        }
        if let opening = channel.opening {
            channel.opening = nil
            forget(channel.id)
            // 被拒绝：关闭码是 4000 加上握手会答的 HTTP 状态码（13.4）。
            let status = code.flatMap { (4000..<5000).contains($0) ? $0 - 4000 : nil }
            opening.resume(throwing: ProviderSocketError.handshake(status: status))
            return
        }
        end(channel, ProviderSocketError.closed(code: code))
    }

    // MARK: - 发

    private func enqueue(_ frame: ProviderLinkFrame) {
        // 控制帧都是本端的动作或对通道的一次性答复，正常时只有几条；攒到这么多说明对端早就不读了。
        guard control.count < Self.maxQueuedControl else { return finish(code: nil, sending: 4400) }
        control.append(frame)
        wakeWriter()
    }

    static let maxQueuedControl = 1024

    /// 测试用：排着待发的控制帧（含 PONG、WINDOW）有几条。
    var queuedControlFrames: Int { control.count + (pendingPong == nil ? 0 : 1) + windowDue.count }

    private func wakeWriter() {
        let waiter = writerWaiter
        writerWaiter = nil
        waiter?.resume()
    }

    private func writeLoop() async {
        while !isClosed {
            guard inFlight < Self.maxInFlightBytes, let frame = nextFrame() else {
                await withCheckedContinuation { writerWaiter = $0 }
                continue
            }
            write(frame)
        }
    }

    private func write(_ frame: ProviderLinkFrame) {
        guard let sealed = try? sealer.seal(frame.encoded) else {
            // 计数器用到了上限（2^63 条，实际碰不到）：这条链路不能再用，下次重建。
            return finish(code: nil, sending: nil)
        }
        let bytes = ProviderLinkProtocol.lengthPrefixed(sealed)
        lastSent = clock()
        inFlight += bytes.count
        pipe.send(bytes) { [weak self] error in
            Task { await self?.sent(bytes.count, error: error) }
        }
    }

    private func sent(_ count: Int, error: Error?) {
        inFlight -= count
        if error != nil { return finish(code: nil, sending: nil) }
        wakeWriter()
    }

    /// 下一帧：控制帧最先；然后 `input`、`terminal` 里轮着取一段，都没有再轮 `screen`、`files`、`exec`。
    private func nextFrame() -> ProviderLinkFrame? {
        if let frame = control.popFirst() { return frame }
        if let payload = pendingPong {
            pendingPong = nil
            return ProviderLinkFrame(.pong, channel: 0, payload: payload)
        }
        while let id = windowDue.popFirst() {
            guard let channel = channels[id], channel.windowToSend > 0 else { continue }
            var writer = RemoteByteWriter(capacity: 4)
            writer.u32(UInt32(channel.windowToSend))
            channel.windowToSend = 0
            return ProviderLinkFrame(.window, channel: id, payload: writer.data)
        }
        for urgent in [true, false] {
            for id in order {
                guard let channel = channels[id], channel.accepted, channel.ended == nil,
                      channel.kind.isUrgent == urgent, let frame = segment(from: channel) else { continue }
                order.removeAll { $0 == id }
                order.append(id)
                return frame
            }
        }
        return nil
    }

    private func segment(from channel: ProviderLinkChannelState) -> ProviderLinkFrame? {
        guard var head = channel.outgoing.first else { return nil }
        let remaining = head.data.count - head.offset
        // 空消息不占额度；有字节要发而额度用完了就等 `WINDOW`。
        guard remaining == 0 || channel.credit > 0 else { return nil }
        let count = min(ProviderLinkProtocol.segmentBytes, remaining, channel.credit)
        let start = head.data.startIndex + head.offset
        let payload = head.data[start..<(start + count)]
        head.offset += count
        channel.credit -= count
        let more = head.offset < head.data.count
        var flags: UInt8 = head.binary ? ProviderLinkFrame.binaryFlag : 0
        if more {
            flags |= ProviderLinkFrame.moreFlag
            channel.outgoing[0] = head
        } else {
            channel.outgoing.removeFirst()
            head.continuation?.resume()
        }
        return ProviderLinkFrame(.data, flags: flags, channel: channel.id, payload: Data(payload))
    }

    // MARK: - 保活与结束

    /// 每秒一次。返回 false 表示链路已经结束。
    private func tick() -> Bool {
        guard !isClosed else { return false }
        let now = clock()
        if now.timeIntervalSince(lastHeard) >= ProviderLinkProtocol.silenceLimit {
            finish(code: nil, sending: nil)
            return false
        }
        if now.timeIntervalSince(lastSent) >= ProviderLinkProtocol.idlePing {
            // 先记下，免得写循环还没轮到时下一拍又排一个。
            lastSent = now
            enqueue(ProviderLinkFrame(.ping, channel: 0, payload: Self.pingPayload()))
        }
        return true
    }

    /// 链路结束。`code` 是对端给的；`sending` 不为 nil 时先尽力告诉对端（对端违反协议时是 4400）。
    private func finish(code: Int?, sending: Int?) {
        guard !isClosed else { return }
        isClosed = true
        peerCloseCode = code
        if let sending, let sealed = try? sealer.seal(ProviderLinkFrame.close(channel: 0, code: sending).encoded) {
            let pipe = self.pipe
            pipe.send(ProviderLinkProtocol.lengthPrefixed(sealed)) { _ in pipe.cancel() }
            // 传输层迟迟不接走也不等：一秒后照关。
            Task {
                try? await Task.sleep(for: .seconds(1))
                pipe.cancel()
            }
        } else {
            pipe.cancel()
        }
        for channel in channels.values {
            if let opening = channel.opening {
                channel.opening = nil
                opening.resume(throwing: ProviderSocketError.closed(code: nil))
            }
            // 链路断了，上面的通道都按「没有关闭码就断了」处理（13.4）。
            end(channel, ProviderSocketError.closed(code: nil))
        }
        control.removeAll()
        windowDue.removeAll()
        pendingPong = nil
        wakeWriter()
        tasks.forEach { $0.cancel() }
        tasks = []
        let handler = onClose
        onClose = nil
        handler?(code)
    }

    private static func pingPayload() -> Data {
        Data((0..<8).map { _ in UInt8.random(in: 0...255) })
    }
}

