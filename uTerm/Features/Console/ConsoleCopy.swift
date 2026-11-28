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

    /// 计划卡片上一项的状态（`ConsoleWire.ItemStatus`）。
    static func itemStatus(_ status: String, contested: Bool) -> (title: String, tone: Tone) {
        switch status {
        case ConsoleWire.ItemStatus.approved: (String(localized: "已批准，待执行", comment: "计划项状态"), .accent)
        case ConsoleWire.ItemStatus.skipped: (String(localized: "已跳过", comment: "计划项状态"), .secondary)
        case ConsoleWire.ItemStatus.executed: (String(localized: "已执行", comment: "计划项状态"), .success)
        case ConsoleWire.ItemStatus.failed: (String(localized: "执行失败", comment: "计划项状态"), .danger)
        case ConsoleWire.ItemStatus.expired: (String(localized: "已过期", comment: "计划项状态"), .muted)
        default:
            contested ? (String(localized: "有争议", comment: "计划项状态：验证有争议，不能直接批准"), .warning)
                : (String(localized: "待批准", comment: "计划项状态"), .neutral)
        }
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
