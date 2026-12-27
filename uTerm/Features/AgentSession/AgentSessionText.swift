import Foundation

/// 会话里 App 自己说的话。
@MainActor
enum AgentSessionText {
    static var stopped: String { String(localized: "已停止") }
    static var failed: String { String(localized: "这一轮没有完成", comment: "Code 会话：Agent 出错了但没给原因") }
    /// 没有登录：在那台机器上怎么登录。
    static func signedOut(_ tool: AgentHistoryTool, keychainOutOfReach: Bool) -> String {
        let command = switch tool {
        case .claude: "claude auth login"
        case .codex: "codex login"
        case .antigravity: "agy login"
        }
        return keychainOutOfReach
            ? String(localized: "经 SSH 读不到 \(tool.displayName) 的登录状态：可能没有登录，也可能存在这台 Mac 锁着的钥匙串里。用 SSH 终端连上它，运行 \(command)，然后再发一次。",
                     comment: "Code 会话；参数是工具名、登录命令")
            : String(localized: "\(tool.displayName) 没有登录。在运行它的电脑上打开终端，运行 \(command)，然后再发一次。",
                     comment: "Code 会话；参数是工具名、登录命令")
    }
    static var interrupted: String { String(localized: "执行程序中断，这一轮没有完成", comment: "Code 会话：执行程序中途退出") }
    static var busyElsewhere: String { String(localized: "这个会话正在 Code 里运行。先结束它，再从别处继续。") }
    static var busyInTerminal: String { String(localized: "这个会话正在终端里运行。先在终端里退出它，再继续。") }
    static func open(at place: AgentSessionUse.Place) -> String {
        String(localized: "这个会话正在别处运行（\(place.text)）。先在那里退出，再继续。", comment: "Code：同一个会话正被别的编码工具进程用着；参数是在哪里，比如「Terminal、终端 ttys003、进程 1234」")
    }
    static func mayBeOpen(_ tool: AgentHistoryTool, at place: AgentSessionUse.Place) -> String {
        String(localized: "\(tool.displayName) 正在同一个目录里运行（\(place.text)），看不出它用的是不是这个会话。如果是，两边同时写，记录可能会乱。", comment: "Code：接着聊之前的提醒")
    }
    static var cancelTask: String { String(localized: "取消任务", comment: "Code：停下派出的任务") }
    static var removeTask: String { String(localized: "从列表移除", comment: "Code：任务已经结束，不再显示它") }

    /// 跑不了会话、又没有更具体的原因。
    static var cannotRun: String { String(localized: "这里不能接着聊，只能看记录。", comment: "Code：这台主机跑不了会话") }
    /// 跑不了会话时给的另一条路：只打开终端，不替用户打命令。
    static var openTerminal: String { String(localized: "打开终端", comment: "Code：这台主机跑不了会话时的按钮，打开一个普通终端") }
    static var useTerminal: String { String(localized: "也可以打开终端，自己运行编码工具。", comment: "Code：这台主机跑不了会话时，原因下面的一句") }

    /// 设备上：那台 Mac 为什么跑不了会话。
    static func fallback(_ availability: AgentdRemoteLink.Availability) -> String? {
        switch availability {
        case .unknown, .available: nil
        case .outdated: String(localized: "这台 Mac 上的 uTerm 版本较旧，还不能在这里聊天。把它更新到最新版后再试。",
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
        case .keepsExiting?:
            return String(localized: "执行程序接连意外退出，没有再自动启动。可以重新连接，或发一句话再试。", comment: "Code 会话断开的原因")
        case .outdated?:
            return String(localized: "正在运行的执行程序是旧版本，bot 还不能用。退出 uTerm 约 10 分钟后它会自己结束，再打开就好。",
                          comment: "Bot 的状态：后台驻留的执行程序比 App 旧")
        case .lacksAttachments?:
            return String(localized: "正在运行的执行程序是旧版本，还不能发图片和文件。退出 uTerm 约 10 分钟后它会自己结束，再打开就好。",
                          comment: "Code 会话：后台驻留的执行程序比 App 旧，不会收附件")
        case .commandTakesNoFiles?:
            return String(localized: "这个命令不能带附件。去掉附件再发。", comment: "Code 会话：给 Codex 的 /review、/compact 带了图片或文件")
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
        if let id = approval.subagentID, let run = owner.background.first(where: { $0.id == id }) {
            return String(localized: "子代理「\(run.name)」请求权限", comment: "Code 会话：子代理等用户批准一次操作")
        }
        return isPlan ? String(localized: "\(owner.tool.displayName) 写好了计划", comment: "Code 会话：等用户批准计划；参数是 Claude Code / Codex")
            : String(localized: "\(owner.tool.displayName) 请求权限", comment: "Code 会话：等用户批准一次操作；参数是 Claude Code / Codex")
    }

    static func toolName(of approval: AgentdApproval) -> String {
        approval.toolName.isEmpty || approval.toolName == AgentdApproval.outsideDirectoryTool ? ""
            : AgentToolPresentation.label(AgentToolPresentation.kind(of: approval.toolName))
    }

    /// 「运行命令 git push」：等审批的是什么，写在子代理那一行里。
    static func request(_ approval: AgentdApproval, detail: String) -> String {
        [toolName(of: approval), ClaudeSessionScan.singleLine(detail, limit: 80)].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func reason(of approval: AgentdApproval) -> String? {
        approval.toolName == AgentdApproval.outsideDirectoryTool
            ? String(localized: "这个任务要在主会话的目录之外工作。", comment: "Code 会话：派出的任务开始前请用户确认目录") : approval.reason
    }

    static var allowForSession: String { String(localized: "本会话都允许", comment: "审批卡的按钮：这个会话里同样的操作都不再问") }

    /// 「本会话都允许」会放行什么；只能放行这一次的、长得写不全的为 nil：看不全就不给选。
    static func sessionScope(of approval: AgentdApproval, owner: AgentdSession) -> String? {
        sessionScope(of: approval, tool: owner.tool, directory: owner.directory)
    }

    static func sessionScope(of approval: AgentdApproval, tool: AgentHistoryTool, directory: String) -> String? {
        guard !approval.session.isEmpty else { return nil }
        let allowed = approval.session.map { rule -> String in
            guard tool == .claude else { return rule }
            // Claude Code 的规则：`Bash(npm run *)`、`WebSearch`。
            let parts = rule.split(separator: "(", maxSplits: 1)
            let label = AgentToolPresentation.label(AgentToolPresentation.kind(of: String(parts[0])))
            guard parts.count == 2, parts[1].hasSuffix(")") else { return label }
            var content = String(parts[1].dropLast()).replacingOccurrences(of: #"\("#, with: "(").replacingOccurrences(of: #"\)"#, with: ")")
                .replacingOccurrences(of: #"\\"#, with: #"\"#)
            // 改文件的规则管整个目录，写成用户认得的路径：`./**` 是会话的目录，`//srv/**` 是 /srv。
            if parts[0] == "Edit", content.hasSuffix("/**") {
                content.removeLast(3)
                content = content == "." ? directory : content.hasPrefix("//") ? String(content.dropFirst()) : content
            }
            return label + " " + content
        }
        let limit = 400
        let list = ClaudeSessionScan.singleLine(allowed.joined(separator: String(localized: "、", comment: "并列项之间的分隔符")), limit: limit)
        guard list.count <= limit else { return nil }
        return String(localized: "选「本会话都允许」后，这些不再问：\(list)", comment: "审批卡：按钮会放行什么；参数是操作的列表，如「运行命令 npm run *」")
    }

    /// 退回计划时能写意见；只有 Claude Code 收得到。
    static func takesFeedback(_ approval: AgentdApproval, tool: AgentHistoryTool) -> Bool { approval.kind == .plan && tool == .claude }
    static var feedbackPlaceholder: String { String(localized: "要改哪里？", comment: "计划的审批卡：退回之前写意见的输入框") }
    static var sendBack: String { String(localized: "退回修改", comment: "计划的审批卡：把写的意见交给 Agent，让它改计划") }
    static var retrying: String { String(localized: "正在重试", comment: "Code 会话：编码工具出错了，自己再试；后面是「2/10 · 原因」") }

    static func questionTitle(_ owner: AgentdSession, in session: AgentdSession) -> String {
        if owner !== session, let task = owner.task {
            return String(localized: "任务「\(task.title)」有问题要问", comment: "Code 会话：派出的任务等用户回答")
        }
        return String(localized: "\(owner.tool.displayName) 有问题要问", comment: "Code 会话：等用户回答；参数是 Claude Code / Codex")
    }

    static var startFailed: String { String(localized: "执行程序没有启动", comment: "SSH 主机的 Code：后面另起一行是主机上报的原因") }

    static var queued: String { String(localized: "排队中") }
    static var interruptHelp: String { String(localized: "停下正在做的这一轮，马上发排着的第一条", comment: "Code 会话：排着的消息上「打断」按钮的说明") }

    /// 能发、但编码工具看不了的附件。
    static func mediaNote(_ files: [AgentdDraftFile], tool: AgentHistoryTool) -> String? {
        let names = files.filter(\.isMedia).map(\.name).joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
        guard !names.isEmpty else { return nil }
        return String(localized: "\(tool.displayName) 看不了音频和视频，只会收到文件的位置：\(names)", comment: "Code 会话输入框：附件里有音频或视频；参数是工具名、文件名")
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

    static var planMode: String { String(localized: "计划模式", comment: "Code 会话：只查看、写计划，用户同意了才动手") }
    static var planModeHint: String { String(localized: "先看代码、写计划，你同意后才动手", comment: "Code 会话：计划模式的说明") }
    static var startPlan: String { String(localized: "照计划做", comment: "Code 会话：计划写好了，开始做的按钮，也是发给 Agent 的话") }
    static var readingModel: String { String(localized: "正在读取模型…", comment: "模型按钮：正在问编码工具实际用哪个模型") }
    static var noModel: String { String(localized: "未取得模型", comment: "模型按钮：问不到编码工具用哪个模型，点一下可以自己选") }

    /// 取消手动选择的那一项，写明会用哪个。`keeps`：从记录接着聊的，编码工具沿用那个会话自己的模型。
    static func following(_ shown: AgentModelShown, keeps: Bool = false) -> String {
        keeps ? String(localized: "沿用这个会话的模型（\(shown.text)）", comment: "模型菜单第一项：不选模型，编码工具接着用这个会话原来的；参数是「Opus · 高」")
            : String(localized: "跟随 CLI 设置（\(shown.text)）", comment: "模型菜单第一项：不选模型，用编码工具自己设置里的；参数是「Opus · 高」")
    }

    static func followingEffort(_ effort: String?) -> String {
        guard let effort else { return String(localized: "跟随 CLI 设置", comment: "推理强度菜单第一项：不选，用编码工具自己设置里的") }
        return String(localized: "跟随 CLI 设置（\(self.effort(effort))）", comment: "推理强度菜单第一项：不选，用编码工具自己设置里的；参数是「高」")
    }

    /// 实际用的和要的不一样。
    static func modelReplaced(asked: String, by shown: AgentModelShown, tool: AgentHistoryTool) -> String {
        String(localized: "应该用 \(asked)，但 \(tool.displayName) 报告实际用的是 \(shown.text)。可能是它自己换了，比如用量到了上限或模型不可用。",
               comment: "模型按钮的悬停说明；参数是要的模型、工具名、实际用的模型")
    }

    /// 模型按钮的悬停说明、读屏的值。
    static func help(_ shown: AgentModelShown, tool: AgentHistoryTool) -> String {
        if let asked = shown.asked { return modelReplaced(asked: asked, by: shown, tool: tool) }
        if shown.state == .unavailable { return String(localized: "没问到 \(tool.displayName) 会用哪个模型，点一下自己选", comment: "模型按钮的悬停说明；参数是工具名") }
        return shown.text
    }

    /// 推理强度。编码工具的叫法里常见的几个有译名，别的照它写。
    static func effort(_ id: String) -> String {
        switch id {
        case "none": String(localized: "不思考", comment: "推理强度 none")
        case "minimal": String(localized: "极低", comment: "推理强度 minimal")
        case "low": String(localized: "低", comment: "推理强度 low")
        case "medium": String(localized: "中", comment: "推理强度 medium")
        case "high": String(localized: "高", comment: "推理强度 high")
        case "xhigh": String(localized: "超高", comment: "推理强度 xhigh，比 high 高一档")
        case "max": String(localized: "最高", comment: "推理强度 max")
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    static func name(_ mode: AgentdApprovalMode) -> String {
        switch mode {
        case .ask: String(localized: "每次询问", comment: "审批方式：每个操作都先问")
        case .auto: String(localized: "自动接受编辑", comment: "审批方式：改文件不问，其他操作先问")
        case .ai: "Auto" // 名称，各语言一样。
        case .readOnly: String(localized: "只读")
        case .fullAccess: String(localized: "完全访问", comment: "审批方式：什么都不问")
        }
    }

    /// 选了「完全访问」之类，编码工具没照做。
    static func approvalRefused(_ mode: AgentdApprovalMode, runs actual: AgentdApprovalMode, tool: AgentHistoryTool) -> String {
        String(localized: "「\(name(mode))」被 \(tool.displayName) 的设置或所在的组织关闭了，实际按「\(name(actual))」运行。",
               comment: "审批方式按钮的说明；参数是选的方式、工具名、实际的方式")
    }

    /// 菜单里的一项。Auto 说明一句：不是什么都不问。
    static func menuTitle(_ mode: AgentdApprovalMode) -> String {
        mode == .ai ? String(localized: "Auto · 由 AI 判断哪些可以直接执行", comment: "审批方式菜单：Auto 是名称，不翻译") : name(mode)
    }
}
