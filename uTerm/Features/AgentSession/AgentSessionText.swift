import Foundation

/// 会话里 App 自己说的话。
@MainActor
enum AgentSessionText {
    static var stopped: String { String(localized: "已停止") }
    static var failed: String { String(localized: "这一轮没有完成", comment: "Code 会话：Agent 出错了但没给原因") }
    static var interrupted: String { String(localized: "执行程序中断，这一轮没有完成", comment: "Code 会话：执行程序中途退出") }
    static var busyElsewhere: String { String(localized: "这个会话正在 Code 里运行。先结束它，再从别处继续。") }
    static var busyInTerminal: String { String(localized: "这个会话正在终端里运行。先在终端里退出它，再继续。") }
    static var cancelTask: String { String(localized: "取消任务", comment: "Code：停下派出的任务") }
    static var removeTask: String { String(localized: "从列表移除", comment: "Code：任务已经结束，不再显示它") }

    static func message(for error: any Error) -> String {
        switch error as? AgentdWire.Failure {
        case .disconnected?, .notReady?:
            return String(localized: "执行程序意外退出或没有响应。", comment: "Code 会话断开的原因")
        case .unsupportedVersion?, .malformed?, .lostMessages?, .lineTooLong?:
            return String(localized: "和执行程序的通信出错，已断开。", comment: "Code 会话断开的原因：协议版本不符或丢了消息")
        case .outdated?:
            return String(localized: "正在运行的执行程序是旧版本，bot 还不能用。退出 uTerm 约 10 分钟后它会自己结束，再打开就好。",
                          comment: "Bot 的状态：后台驻留的执行程序比 App 旧")
        case .rejected(_, let message)?:
            return message
        case nil:
            return error.localizedDescription
        }
    }

    static func status(_ status: AgentdTask.Status) -> String {
        switch status {
        case .queued: String(localized: "排队中")
        case .running: String(localized: "运行中")
        case .completed: String(localized: "已完成")
        case .failed: String(localized: "失败")
        case .cancelled: String(localized: "已取消")
        case .interrupted: String(localized: "已中断", comment: "Code 任务的状态：执行程序中途退出")
        }
    }

    static func name(_ mode: AgentdApprovalMode) -> String {
        switch mode {
        case .ask: String(localized: "每次询问", comment: "审批方式：每个操作都先问")
        case .auto: String(localized: "自动接受编辑", comment: "审批方式：改文件不问，其他操作先问")
        case .ai: String(localized: "AI 审核", comment: "审批方式：由模型判断要不要问")
        case .readOnly: String(localized: "只读")
        case .fullAccess: String(localized: "完全访问", comment: "审批方式：什么都不问")
        }
    }
}
