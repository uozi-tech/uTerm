import Foundation

/// 往上翻着（聊天不跟着底部）时来了几条新的：聊天底部的「新消息 ↓」按这个显示（两端共用）。
///
/// 不跟着底部是有意的：往上翻着看旧的，新消息不把人拽走。但只是往上翻了一点（看卡片），停的地方离底部超过容差，
/// 之后来的消息就看不到了（2026-11-29 用户报「新消息来了不滚到底」）。所以记下最后看到的那一条，之后来的数出来给个按钮。
nonisolated enum ConsoleUnseenMessages {
    /// `seen` 之后来的条数，不算状态行（「Claude 已连上聊天」之类）。没有记下看到哪条时是 0；
    /// 记下的那条已经不在了（记录满了从前面裁掉）时，按全部算。
    static func count(in items: [ConsoleChatItem], after seen: String?) -> Int {
        guard let seen else { return 0 }
        let start = items.lastIndex { $0.id == seen }.map { $0 + 1 } ?? 0
        return items[start...].count { $0.kind != .status }
    }
}
