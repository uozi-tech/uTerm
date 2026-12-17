import Foundation
import XCTest
@testable import uTerm

/// 终端、文件、命令通道测试用的假连接：收发的消息记在**同一条**日志里，文本与二进制的先后看得出来。
final class ProviderChannelFakeSocket: ProviderSocket, @unchecked Sendable {
    private let inbox = ProviderTestMailbox<Result<ProviderSocketMessage, ProviderSocketError>>()
    /// 客户端发出的消息，按发出的顺序。
    let sent = ProviderTestMailbox<ProviderSocketMessage>()
    private let lock = NSLock()
    private var closed = false
    private var pingFails = false
    private let closedSignal = ProviderTestMailbox<Void>()

    var isClosed: Bool { lock.withLock { closed } }

    func feed(_ message: ProviderSocketMessage) { inbox.put(.success(message)) }
    func feed(json object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        feed(.text(String(decoding: data, as: UTF8.self)))
    }
    func feed(_ data: Data) { feed(.binary(data)) }
    /// 服务端以这个关闭码结束连接。
    func finish(code: Int?) { inbox.put(.failure(.closed(code: code))) }
    /// 之后的 `ping` 一律失败（连接其实已经死了）。
    func failPings() { lock.withLock { pingFails = true } }

    func send(_ text: String) async throws {
        if isClosed { throw ProviderSocketError.closed(code: nil) }
        sent.put(.text(text))
    }

    func send(_ data: Data) async throws {
        if isClosed { throw ProviderSocketError.closed(code: nil) }
        sent.put(.binary(data))
    }

    func receive() async throws -> ProviderSocketMessage {
        try await inbox.take().get()
    }

    func ping() async throws {
        if lock.withLock({ pingFails }) { throw ProviderSocketError.closed(code: nil) }
    }

    func close() {
        let already = lock.withLock { () -> Bool in
            defer { closed = true }
            return closed
        }
        guard !already else { return }
        inbox.put(.failure(.closed(code: nil)))
        closedSignal.put(())
    }

    /// 等到本端把它关掉。
    func waitClosed() async { await closedSignal.take() }

    /// 下一条发出的消息。
    func next() async -> ProviderSocketMessage { await sent.take() }

    /// 下一条发出的文本消息（跳过二进制），解成字段。
    func nextText() async -> ProviderTestMessage {
        while true {
            if case .text(let text) = await sent.take() { return ProviderTestMessage(text) }
        }
    }

    /// 等到一条 `t` 为这个值的文本消息。
    func expect(_ type: String) async -> ProviderTestMessage {
        while true {
            let message = await nextText()
            if message.type == type { return message }
        }
    }
}

/// 按测试给的顺序交出连接的假 opener。`open` 会等到测试 `provide` 了下一步才返回，所以「什么时候重连」由测试控制、看得见。
final class ProviderChannelFakeOpener: ProviderChannelOpener, @unchecked Sendable {
    enum Step {
        case socket(any ProviderSocket)
        /// 握手被拒，HTTP 状态码。
        case refuse(Int?)
        case fail(ProviderError)
    }

    private let steps = ProviderTestMailbox<Step>()
    private let lock = NSLock()
    private var kinds: [ProviderChannelKind] = []
    private var renewals = 0
    /// 每次 `open` 被调时放一个通道种类进来，测试靠它等「又开了一次」。
    let opened = ProviderTestMailbox<ProviderChannelKind>()
    var renewError: ProviderError?

    init(_ steps: [Step] = []) {
        steps.forEach(self.steps.put)
    }

    func provide(_ step: Step) { steps.put(step) }

    var openCount: Int { lock.withLock { kinds.count } }
    var renewCount: Int { lock.withLock { renewals } }

    func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket {
        lock.withLock { kinds.append(kind) }
        opened.put(kind)
        switch await steps.take() {
        case .socket(let socket): return socket
        case .refuse(let status): throw ProviderSocketError.handshake(status: status)
        case .fail(let error): throw error
        }
    }

    func renewCredential() async throws {
        lock.withLock { renewals += 1 }
        if let renewError { throw renewError }
    }

    func currentRoute() async -> ProviderRoute? { .gateway }
}

extension ProviderSocketMessage {
    /// 二进制消息的内容；文本消息为 nil。
    var binary: Data? {
        if case .binary(let data) = self { return data }
        return nil
    }

    var textFields: ProviderTestMessage? {
        if case .text(let text) = self { return ProviderTestMessage(text) }
        return nil
    }
}

/// 输出流里的一项，去掉闭包好比较。
enum ProviderOutputItem: Equatable {
    case bytes(Data)
    case history(Data)
    case other

    init(_ item: TerminalOutputItem) {
        switch item {
        case .bytes(let data): self = .bytes(data)
        case .history(let data): self = .history(data)
        default: self = .other
        }
    }
}

/// 从后端的输出流里一项一项地取。
final class ProviderOutputReader: @unchecked Sendable {
    private let items = ProviderTestMailbox<ProviderOutputItem?>()

    init(_ stream: AsyncStream<TerminalOutputItem>) {
        let items = items
        Task {
            for await item in stream { items.put(ProviderOutputItem(item)) }
            items.put(nil)
        }
    }

    func next() async -> ProviderOutputItem? { await items.take() }
}
