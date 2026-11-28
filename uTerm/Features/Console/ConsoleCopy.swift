import Foundation

/// 控制台在界面上的说法（两端共用：Mac 的 Code 标签页、设备上看配对的 Mac 的控制台）。颜色各端按 `Tone` 取。
nonisolated enum ConsoleCopy {
    enum Tone: Sendable {
        /// `neutral` 是正文次一级（还要你处理的），`secondary` 再淡一档，`muted` 最淡。
        case accent, success, warning, danger, neutral, secondary, muted
    }

    /// 控制台的状态。`connected`：Claude 在跑时聊天连没连上（桥接在 poll）。
    static func state(_ state: RemoteConsoleState, connected: Bool) -> String {
        switch state {
        case .stopped: String(localized: "未运行", comment: "控制台状态")
        case .starting: String(localized: "正在启动…", comment: "控制台状态")
        case .running: connected ? String(localized: "运行中", comment: "控制台状态")
            : String(localized: "运行中，聊天未连上", comment: "控制台状态：Claude 在跑但桥接没连上")
        case .ended: String(localized: "Claude 已退出", comment: "控制台状态")
        case .failed: String(localized: "启动失败", comment: "控制台状态")
        }
    }

    static func stateTone(_ state: RemoteConsoleState, connected: Bool) -> Tone {
        switch state {
        case .running: connected ? .success : .warning
        case .starting: .warning
        case .failed: .danger
        case .stopped, .ended: .muted
        }
    }

    /// 计划卡片上一项的状态（`ConsoleWire.ItemStatus`）。`choice`：要在几样里选一样的项。
    static func itemStatus(_ status: String, contested: Bool, choice: Bool = false) -> (title: String, tone: Tone) {
        switch status {
        case ConsoleWire.ItemStatus.approved where choice:
            (String(localized: "已选定，待执行", comment: "计划项状态：选了一个选项、Claude 还没做"), .accent)
        case ConsoleWire.ItemStatus.approved: (String(localized: "已批准，待执行", comment: "计划项状态"), .accent)
        case ConsoleWire.ItemStatus.skipped: (String(localized: "已跳过", comment: "计划项状态"), .secondary)
        case ConsoleWire.ItemStatus.executed: (String(localized: "已执行", comment: "计划项状态"), .success)
        case ConsoleWire.ItemStatus.failed: (String(localized: "执行失败", comment: "计划项状态"), .danger)
        case ConsoleWire.ItemStatus.expired: (String(localized: "已过期", comment: "计划项状态"), .muted)
        default:
            contested ? (String(localized: "有争议", comment: "计划项状态：验证有争议，不能直接批准"), .warning)
                : choice ? (String(localized: "待选择", comment: "计划项状态：等你在几个选项里选一个"), .neutral)
                : (String(localized: "待批准", comment: "计划项状态"), .neutral)
        }
    }

    /// 用户消息下面时间旁的那一点状态。nil = 不显示（Claude 的消息；旧桥接只知道取没取走、取走了就不显示）。
    /// `showsText` 为 false 时只画图标、文字作提示。
    static func delivery(delivered: Bool?, receipt: String?) -> (symbol: String, text: String, showsText: Bool, tone: Tone)? {
        switch receipt {
        case ConsoleWire.Receipt.read:
            ("checkmark", String(localized: "已读", comment: "控制台聊天：消息已经交给 Claude"), true, .secondary)
        case ConsoleWire.Receipt.queued:
            ("hourglass", String(localized: "Claude 正忙，忙完就看", comment: "控制台聊天：消息排着，等 Claude 这一轮做完"),
             true, .warning)
        default:
            delivered == false
                ? ("clock", String(localized: "还没交给 Claude", comment: "控制台聊天：消息排队中"), false, .muted)
                : nil
        }
    }

    /// 选项上「Claude 建议这个」的标记。
    static var recommended: String { String(localized: "建议", comment: "计划卡片：Claude 建议的那个选项上的标记") }

    /// 选过之后那一行。
    static func chosen(_ label: String) -> String {
        String(localized: "选了「\(label)」", comment: "计划卡片：选过的选项")
    }

    /// 带选项的项有争议时，选项下面那一行。
    static var contestedChoice: String {
        String(localized: "验证有争议，先在聊天里说清楚再选。", comment: "计划卡片：有争议的项，选项按钮不能按")
    }

    /// 权限确认答过之后那一行（`ConsoleChatItem.verdict`）。
    static func permissionVerdict(_ verdict: String, tool: String) -> String {
        switch verdict {
        case "allow": String(localized: "已允许 \(tool)", comment: "控制台：权限确认的结果")
        case "deny": String(localized: "已拒绝 \(tool)", comment: "控制台：权限确认的结果")
        default: String(localized: "\(tool) 的权限确认已在终端里处理", comment: "控制台：权限确认的结果")
        }
    }

    /// 计划卡片处理了几项（不再是「待批准」的）。
    static func handledCount(_ plan: ConsolePlanCard, states: [String: ConsoleItemState]?) -> Int {
        plan.items.filter { (states?[$0.key]?.status ?? ConsoleWire.ItemStatus.pending) != ConsoleWire.ItemStatus.pending }
            .count
    }
}
