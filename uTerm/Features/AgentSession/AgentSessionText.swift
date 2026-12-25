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

    /// 设备上：会话为什么还是开在终端里。
    static func fallback(_ availability: AgentdRemoteLink.Availability) -> String? {
        switch availability {
        case .unknown, .available: nil
        case .outdated: String(localized: "这台 Mac 上的 uTerm 版本较旧，会话会在终端里打开。更新后可以直接在这里聊天、审批。",
                               comment: "手机或另一台 Mac 上的 Code 新会话页")
        case .unavailable(let reason): reason
        }
    }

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

    /// 审批卡的标题。在主会话里显示任务的审批时，说清楚是哪个任务要的。
    static func title(of approval: AgentdApproval, owner: AgentdSession, in session: AgentdSession) -> String {
        let isPlan = approval.kind == .plan
        if owner !== session, let task = owner.task {
            return isPlan ? String(localized: "任务「\(task.title)」写好了计划", comment: "Code 会话：派出的任务等用户批准计划")
                : String(localized: "任务「\(task.title)」请求权限", comment: "Code 会话：派出的任务等用户批准一次操作")
        }
        return isPlan ? String(localized: "\(owner.tool.displayName) 写好了计划", comment: "Code 会话：等用户批准计划；参数是 Claude Code / Codex")
            : String(localized: "\(owner.tool.displayName) 请求权限", comment: "Code 会话：等用户批准一次操作；参数是 Claude Code / Codex")
    }

    static func toolName(of approval: AgentdApproval) -> String {
        approval.toolName.isEmpty || approval.toolName == AgentdApproval.outsideDirectoryTool ? ""
            : AgentToolPresentation.label(AgentToolPresentation.kind(of: approval.toolName))
    }

    static func reason(of approval: AgentdApproval) -> String? {
        approval.toolName == AgentdApproval.outsideDirectoryTool
            ? String(localized: "这个任务要在主会话的目录之外工作。", comment: "Code 会话：派出的任务开始前请用户确认目录") : approval.reason
    }

    static func questionTitle(_ owner: AgentdSession, in session: AgentdSession) -> String {
        if owner !== session, let task = owner.task {
            return String(localized: "任务「\(task.title)」有问题要问", comment: "Code 会话：派出的任务等用户回答")
        }
        return String(localized: "\(owner.tool.displayName) 有问题要问", comment: "Code 会话：等用户回答；参数是 Claude Code / Codex")
    }

    static var startFailed: String { String(localized: "执行程序没有启动", comment: "SSH 主机的 Code：后面另起一行是主机上报的原因") }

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
