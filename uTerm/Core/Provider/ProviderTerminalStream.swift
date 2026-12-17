import Foundation

/// 终端输出流上的记账（协议 10.2、10.3）：这条连接上到的字节各是第几个，哪些是补发的（照常显示，但按历史交，
/// 不回答里面的查询、不发通知），断了以后该从哪里要。
///
/// 输出是一条从 0 起编号的字节流；一条连接上的第一个字节是 `hello.offset`，`[offset, end)` 是补发的。消息的边界
/// 没有意义，补发区间的末尾可能切在一条消息中间，这时拆成两段。
nonisolated struct ProviderTerminalStream: Equatable, Sendable {
    /// 下一个要的字节的编号：重连时作为 `start.from` 发出去。还没接上过为 nil（接回别人留下的终端时不带 `from`，
    /// 服务端从最早还留着的那个字节开始给）。
    private(set) var from: UInt64?
    /// 这条连接上下一个到的字节的编号。
    private var incoming: UInt64 = 0
    /// 编号小于它的字节是补发的。
    private var historyEnd: UInt64 = 0

    /// 一段输出拆成补发的和实时的两部分，先交前者。
    struct Split: Equatable, Sendable {
        var history = Data()
        var live = Data()
    }

    /// 这条连接接在哪里。
    enum Resume: Equatable, Sendable {
        /// 正好接着自己收到的那里（或者是第一次接上）。
        case continuous
        /// `offset` 大于 `from`：中间缺了一段，服务端已经不留着了。
        case gap
        /// `offset` 小于 `from`：服务端按它的 `end` 给（`from` 超过了 `end`），从前面一点重新给。
        case rewound
    }

    /// 收到 `hello`。不是 `.continuous` 时要先把屏幕复位再从 `offset` 起显示（10.3），否则后面的字节接在对不上的状态上乱画。
    mutating func begin(offset: UInt64, end: UInt64) -> Resume {
        let resume: Resume
        switch from {
        case let wanted? where offset > wanted: resume = .gap
        case let wanted? where offset < wanted: resume = .rewound
        default: resume = .continuous
        }
        incoming = offset
        historyEnd = max(offset, end)
        from = offset
        return resume
    }

    mutating func take(_ data: Data) -> Split {
        let start = incoming
        incoming += UInt64(data.count)
        from = incoming
        let historyCount = Int(min(UInt64(data.count), historyEnd > start ? historyEnd - start : 0))
        return Split(history: Data(data.prefix(historyCount)), live: Data(data.dropFirst(historyCount)))
    }
}
