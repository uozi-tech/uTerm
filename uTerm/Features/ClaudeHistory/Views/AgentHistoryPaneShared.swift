import SwiftUI
import UDesignKit

/// 横条、加载控件上按钮的图标（两端的图标出处不同，`AgentHistoryActionButton` 各自对应）。
enum AgentHistoryActionIcon {
    case up, down, toLatest, retry
}

extension AgentHistoryContinuation.Link {
    /// 要翻过去的那一份。
    var file: AgentHistorySessionFile {
        switch self {
        case .previous(let file), .next(let file): return file
        }
    }

    var isPrevious: Bool {
        if case .previous = self { return true }
        return false
    }
}

extension AgentUsageLevel {
    /// 强调色、黄、红。
    var color: Color {
        switch self {
        case .normal: return UD.accentInk
        case .warning: return UD.warning
        case .critical: return UD.danger
        }
    }
}

/// 隔多久重读一次额度与上下文：缺着上下文（读失败、会话刚开还没有回应）时 5 秒，否则 10 秒（跑着的会话每轮都在变；
/// 每次读的是状态栏那个小文件和会话记录末尾一页，`~/.claude.json` 隔一分钟才重读，见 `ClaudeHistorySource`）。原来只在列表底部那一行露着时
/// 每 60 秒读一次，Duo 侧边那一列不读、读失败也不补，实机「获取不到、卡住，换个会话才出来」。
nonisolated enum AgentUsageRefresh {
    static let retryDelay: Duration = .seconds(5)
    static let refreshDelay: Duration = .seconds(10)

    static func delay(contextMissing: Bool) -> Duration {
        contextMissing ? retryDelay : refreshDelay
    }
}
