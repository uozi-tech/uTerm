import Foundation

/// 先进先出的队列，出队是 O(1)：链路上的收件箱与待发控制帧可能攒到几千条，`Array.removeFirst` 每次都要整体挪。
nonisolated struct ProviderFIFO<Element> {
    private var items: [Element] = []
    private var head = 0

    var count: Int { items.count - head }
    var isEmpty: Bool { head == items.count }

    mutating func append(_ element: Element) {
        items.append(element)
    }

    mutating func popFirst() -> Element? {
        guard head < items.count else { return nil }
        let element = items[head]
        head += 1
        // 出掉的占了一半以上才收拢，均摊下来仍是 O(1)。
        if head >= 32, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return element
    }

    mutating func removeAll() {
        items = []
        head = 0
    }
}

/// 一条正在发的消息。
nonisolated struct ProviderLinkOutgoing {
    var token: Int
    var data: Data
    var binary: Bool
    var offset = 0
    var continuation: CheckedContinuation<Void, Error>?
}

/// 链路上一个通道的状态。只在 `ProviderLink` 这个 actor 里用，不出去。
nonisolated final class ProviderLinkChannelState {
    let id: UInt32
    let kind: ProviderChannelKind
    var opening: CheckedContinuation<Void, Error>?
    var accepted = false
    var ended: ProviderSocketError?
    var sentClose = false
    /// 还能发给对端多少字节。
    var credit = 0
    var outgoing: [ProviderLinkOutgoing] = []
    /// 对端还能发来多少字节。
    var available = ProviderLink.receiveWindow
    /// 拼着的消息里收到、还没还的额度。
    var owedPartial = 0
    /// 该还、还没发 `WINDOW` 的额度。
    var pendingReturn = 0
    var partial: Data?
    var partialBinary = false
    var inbox = ProviderFIFO<(message: ProviderSocketMessage, credit: Int, bytes: Int)>()
    /// 已经还了、还没写成 `WINDOW` 发出去的额度。
    var windowToSend = 0
    var inboxBytes = 0
    var receiver: (token: Int, continuation: CheckedContinuation<ProviderSocketMessage, Error>)?

    init(id: UInt32, kind: ProviderChannelKind) {
        self.id = id
        self.kind = kind
    }
}

extension ProviderChannelKind {
    /// 键盘与终端排在画面、文件、命令前面（13.4）。
    nonisolated var isUrgent: Bool { self == .input || self == .terminal }
}

/// 链路上的一个通道。看上去就是一条 WebSocket。
nonisolated final class ProviderLinkChannel: ProviderSocket {
    private let link: ProviderLink
    private let id: UInt32

    init(link: ProviderLink, id: UInt32) {
        self.link = link
        self.id = id
    }

    func send(_ text: String) async throws {
        try await link.send(Data(text.utf8), binary: false, on: id)
    }

    func send(_ data: Data) async throws {
        try await link.send(data, binary: true, on: id)
    }

    func receive() async throws -> ProviderSocketMessage {
        try await link.receive(on: id)
    }

    func ping() async throws {
        try await link.ping(on: id)
    }

    func close() {
        let link = self.link, id = self.id
        Task { await link.closeChannel(id) }
    }
}
