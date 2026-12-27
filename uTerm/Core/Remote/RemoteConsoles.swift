import Foundation

// Mac 上的 bot（见 `docs/bots.md`；线格式里沿用旧名「控制台」，新旧版本的 Mac 与设备都认）经远控链路到设备上：66 号消息推控制台列表，
// 67 / 68 号是设备的请求与 Mac 的回复（看聊天、发消息、按卡片、答权限、起停）。
//
// 聊天怎么同步：Mac 上每个控制台的聊天有一个只增不减的版本号（`ConsoleChatHub.revision`），每条记录记着自己最后一次
// 变化时的版本。列表里带着版本号，设备看到它变了就请求「这个版本之后变了的记录」（`history` + `since`），回复里只有
// 变了的那几条；聊天被清空过（`reset`）就整份重来。不另开推送通道，也不在远控进程里攒状态。
//
// 远控进程也编这个文件（转发 App 交来的列表、转交请求），所以只用 Foundation；聊天记录直接用控制台自己的类型
//（`ConsoleChatItem`，同样只用 Foundation）。线格式只加不改：新字段一律可选，动作存原始值，Mac 不认的动作回错误。

/// 66 号消息里的一项：Mac 上的一个控制台。
nonisolated struct RemoteConsoleInfo: Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var directory: String
    /// `stopped` / `starting` / `running` / `ended` / `failed`（`RemoteConsoleState`）。
    var state: String
    /// 启动失败的原因（给人看的）。
    var failure: String?
    /// Claude 连着聊天（桥接在 poll）。
    var connected: Bool
    /// 聊天的版本号：变了设备就去取变了的记录。
    var revision: Int64
    /// 等着用户的：计划卡片里待批准的项、没答的权限确认。
    var waiting: Int
    /// 最后一次有记录的时刻。
    var lastActivity: Date?
    /// 最近一件要用户注意的事（Claude 的提醒、新的计划卡片、权限确认）。`seq` 变了 = 来了新的一件，设备据此发本地通知。
    var attention: Attention?
    /// 正在跑的桥接不是 Mac 上当前 uTerm 包里的那一份（升级过 uTerm，但控制台还没重启）。旧 Mac 不发，为 nil。
    var bridgeOutdated: Bool? = nil
    /// 控制台用过的 Claude Code 会话（`ConsoleChatHub.sessionIDs`，`/clear` 一次多一个）：设备的 Code 标签页据此把它们从
    /// 历史列表里藏掉，不和最顶上的控制台重复（同 Mac 的 `AgentHistoryModel.hiddenSessionIDs`）。这之前的 Mac 不发，为 nil。
    var sessionIDs: [String]?
    /// 跑的是谁（Claude / Codex），聊天里的称呼。旧版 Mac 不发，都是 Claude。
    var agent: String?
    /// 正在做一轮。旧版 Mac 不发。
    var working: Bool?
    /// 下次自动运行的时间；没有定好的、旧版 Mac 为 nil。
    var nextRunAt: Date? = nil
    /// 没人说话时会不会自己开始；旧版 Mac 为 nil。
    var runsAlone: Bool? = nil
    /// 在等几个后台任务。
    var background: Int? = nil
    /// 一轮结束了还在后台的，在输入框上面列出来。没有的、旧版 Mac 为 nil。
    var runs: [Run]? = nil
    /// 哪种编码工具（`AgentHistoryTool` 的原始值）、用什么模型和审批方式，设备上能换（`configure`）。旧版 Mac 不发，设备上就没有菜单。
    var tool: String? = nil
    var options: Options? = nil
    /// 从旧控制台迁来、审批方式和原来不一样时，原来的那种。
    var originalApproval: String? = nil
    /// 上一轮实际用的模型和强度，编码工具自己报的。旧版 Mac 不发，设备上按目录去问。
    var inUse: AgentdModelInUse? = nil

    /// 一件后台的事（`AgentRun` 里设备用得到的几项）。
    nonisolated struct Run: Codable, Equatable, Sendable {
        var id: String
        var name: String
        /// 当前步骤，等审批的是等什么。
        var step: String
        var isWaiting: Bool
        var startedAt: Date?
        /// 等的是哪张权限卡（那条记录里请求的编号）。
        var approval: String?
        /// 已经不在跑了：`failed`、`stopped`。还在跑为 nil；旧版 Mac 不发这样的。
        var ended: String? = nil
        var endedAt: Date? = nil
    }

    nonisolated struct Options: Codable, Equatable, Sendable {
        /// `AgentdApprovalMode` 的原始值。
        var approvalMode: String?
        /// nil = 编码工具自己的缺省。
        var model: String?
        var effort: String?
    }
    /// 旧版 Mac 才有：控制台那个 shell 在远控里的会话 id：设备拿它像接管普通终端一样接入（`RemoteRegistrySessions.consoleTerminal`），
    /// 在控制台里看终端（第一次启动要在终端里确认加载开发中的 channel）。它不在会话列表里，接管全部终端时不会被带走。
    /// 没在跑、shell 没连上时为 nil；这之前的 Mac 不发，设备上就没有「终端」开关。
    var terminal: UUID? = nil

    nonisolated struct Attention: Codable, Equatable, Sendable {
        /// 那一条记录的版本号（单调增）。
        var seq: Int64
        /// `notify` / `plan` / `permission`。
        var kind: String
        /// 一句话（通知正文）：提醒的开头、计划卡片的标题、要确认的工具与说明。
        var text: String
        /// 那条记录的 id。
        var item: String
    }
}

extension RemoteConsoleInfo {
    /// 控制台刚启动（或重新启动）、Claude 还没连上聊天时那个 shell：Claude Code 每次加载开发中的 channel 都要在终端里确认，
    /// 不确认聊天就一直等不到它。设备据此自动打开终端（同 Mac 上的控制台），连上之后回到聊天。Claude 退出了、没报 shell 时为 nil。
    var terminalAwaitingClaude: UUID? {
        guard let terminal, !connected else { return nil }
        switch RemoteConsoleState(rawValue: state) {
        case .starting, .running: return terminal
        default: return nil
        }
    }
}

extension Sequence where Element == RemoteConsoleInfo {
    /// 这些控制台用过的全部 Claude Code 会话：Code 标签页的历史列表里不出（`AgentHistoryModel.hiddenSessionIDs`）。
    var sessionIDs: Set<String> { Set(flatMap { $0.sessionIDs ?? [] }) }
}

extension RemoteConsoleInfo.Attention {
    /// 通知副标题：这是哪一类事（Mac 的系统通知与 iOS 的本地通知同一套说法）。
    func kindLabel(agent: String?) -> String {
        let agent = agent ?? "Claude"
        return switch kind {
        case "plan": String(localized: "计划待批准", comment: "控制台通知：新的计划卡片")
        case "permission": String(localized: "要你确认", comment: "控制台通知：工具权限确认")
        default: String(localized: "\(agent) 提醒", comment: "控制台聊天：主动提醒的标签")
        }
    }
}

nonisolated enum RemoteConsoleState: String, Sendable {
    case stopped, starting, running, ended, failed
}

/// 66 号消息的负载：Mac 上全部的控制台，每次整份替换。
nonisolated struct RemoteConsolesUpdate: Codable, Equatable, Sendable {
    var consoles: [RemoteConsoleInfo]
    /// Code 里不进终端的会话有什么要用户注意的：设备据此发通知。旧版 Mac 不发。
    var chats: [RemoteChatAttention]? = nil
}

/// 一个会话的一件要用户注意的事：等批准、提问、做完了。
nonisolated struct RemoteChatAttention: Codable, Equatable, Sendable {
    nonisolated enum Kind: String, Sendable {
        case permission, plan, question, finished, failed
    }

    /// 会话在 `agentd` 里的编号。
    var session: String
    /// 那张审批、那一轮的编号：同一件只通知一次。
    var item: String
    var kind: String
    /// 会话的标题。
    var name: String
    /// 谁在问（Claude Code / Codex）。
    var agent: String
    /// 一句话：命令、问题、回复的开头。
    var text: String

    init(session: String, item: String, kind: Kind, name: String, agent: String, text: String) {
        self.session = session
        self.item = item
        self.kind = kind.rawValue
        self.name = name
        self.agent = agent
        self.text = String((text.split(whereSeparator: \.isNewline).first ?? "").prefix(200))
    }

    /// 通知的副标题。
    var kindLabel: String {
        switch Kind(rawValue: kind) {
        case .plan: String(localized: "计划待批准", comment: "控制台通知：新的计划卡片")
        case .question: String(localized: "\(agent) 有问题要问", comment: "Code 会话：等用户回答；参数是 Claude Code / Codex")
        case .finished: String(localized: "\(agent) 做完了", comment: "Code 会话的通知：一轮做完；参数是 Claude Code / Codex")
        case .failed: String(localized: "\(agent) 没有做完", comment: "Code 会话的通知：一轮出错停下；参数是 Claude Code / Codex")
        case .permission, nil: String(localized: "要你确认", comment: "控制台通知：工具权限确认")
        }
    }
}

/// 67 号消息（设备 → Mac，通道 0）：对一个控制台做一件事。只发给 `features` 带 `consoles` 的 Mac。
nonisolated struct RemoteConsoleRequest: Codable, Equatable, Sendable {
    nonisolated enum Action: String, Codable, Sendable {
        /// 取聊天：`since` 之后变了的记录（nil = 最近的一页）。
        case history
        /// 发一条消息（`text`，可带 `files`）。
        case send
        /// 按计划卡片上的按钮（`item` 卡片那条记录的 id、`key` 哪一项、`planAction` approve / skip / edit / choose、
        /// `draft` 改的措辞、`option` 选的选项）。
        case planAction
        /// 答工具权限确认（`item` 那条记录的 id、`allow`；`option` 为 `forSession` = 本会话都允许，拒绝时 `text` 是写的意见）。
        /// 旧版 Mac 不看后两样，也不会发 `ConsolePermissionRequest.sessionScope`、`takesFeedback`。
        case permission
        case start
        case stop
        case restart
        /// 取一个附件的内容（`attachment` 附件 id），回复的 `data` 是内容。
        case attachment
        /// 改自己发过的一条消息（`item` 那条记录的 id、`text` 新的内容）。旧版 Mac 不认，回「更新 Mac」。
        case edit
        /// 撤回自己发过的一条消息（`item` 那条记录的 id）。
        case recall
        /// 要选的计划项不按选项、自己写怎么处理（`item` 卡片那条记录的 id、`key` 哪一项、`text` 写的答复）。
        /// 单独一个动作而不是 `planAction` 的一种：旧版 Mac 不认，回「更新 Mac」。
        case answer
        /// 把排着的一条（`item`）插进 Claude 正在做的这一轮。旧版 Mac 不认，回「更新 Mac」。
        case steer
        /// 停下 Claude 正在做的这一轮，排着的一条（`item`）马上交给它。旧版 Mac 不认，回「更新 Mac」。
        case interrupt
        /// 换审批方式（`options` 里有它时只换它），或者模型与推理强度。旧版 Mac 不认，也不会发 `RemoteConsoleInfo.options`。
        case configure
    }

    var requestID: UUID
    /// `Action.rawValue`。
    var action: String
    var console: UUID
    var since: Int64?
    var text: String?
    var files: [File]?
    var item: String?
    var key: String?
    var planAction: String?
    var draft: String?
    /// `choose`：选的是哪个选项。
    var option: String?
    var allow: Bool?
    var attachment: String?
    var options: RemoteConsoleInfo.Options?

    /// 设备发出去的附件。
    nonisolated struct File: Codable, Equatable, Sendable {
        var name: String
        var data: Data
    }

    init(requestID: UUID = UUID(), action: Action, console: UUID, since: Int64? = nil, text: String? = nil,
         files: [File]? = nil, item: String? = nil, key: String? = nil, planAction: String? = nil,
         draft: String? = nil, option: String? = nil, allow: Bool? = nil, attachment: String? = nil,
         options: RemoteConsoleInfo.Options? = nil) {
        self.requestID = requestID
        self.action = action.rawValue
        self.console = console
        self.since = since
        self.text = text
        self.files = files
        self.item = item
        self.key = key
        self.planAction = planAction
        self.draft = draft
        self.option = option
        self.allow = allow
        self.attachment = attachment
        self.options = options
    }

    static let forSession = "session"

    var knownAction: Action? { Action(rawValue: action) }
}

/// 68 号消息（Mac → 设备）：`consoleRequest` 的回复。
nonisolated struct RemoteConsoleReply: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 没做成的原因（给人看的），做成了为 nil。
    var error: String?
    /// `history`：现在的版本号，与变了的记录（按时间先后）。
    var revision: Int64?
    var items: [ConsoleChatItem]?
    /// `history`：设备手上的要整份换掉（聊天被清空过，或 `since` 太旧）。
    var reset: Bool?
    /// `history`：更早的记录这次没给（一次只给最近的一页）。
    var hasEarlier: Bool?
    /// `attachment`：附件内容。
    var data: Data?

    static func failure(_ request: RemoteConsoleRequest, _ message: String) -> RemoteConsoleReply {
        RemoteConsoleReply(requestID: request.requestID, error: message)
    }

    static func done(_ request: RemoteConsoleRequest) -> RemoteConsoleReply {
        RemoteConsoleReply(requestID: request.requestID)
    }
}

nonisolated enum RemoteConsoleLimits {
    /// `history` 一次最多给多少条（最近的）。
    static let historyPage = 300
    /// 一次回复里聊天记录的 JSON 最多多大：超了就从最早的往外丢（`hasEarlier`）。链路一帧 4 MiB，留余量。
    static let historyBytes = 1_500_000
    /// 设备发、取的附件每个最多多大（再大的在 Mac 上看）。
    static let attachmentBytes = 3_000_000
}

/// 设备对控制台的请求在 Mac 上的落点（同 `RemoteCodeTabActor`）：App 里接控制台（`RemoteConsoleActor.live`），
/// 远控进程里转给 App 办（XPC），测试里换成假的。
nonisolated struct RemoteConsoleActor: Sendable {
    let perform: @MainActor @Sendable (RemoteConsoleRequest) async -> RemoteConsoleReply

    init(perform: @escaping @MainActor @Sendable (RemoteConsoleRequest) async -> RemoteConsoleReply) {
        self.perform = perform
    }

    static let unavailable = RemoteConsoleActor { request in
        .failure(request, String(localized: "这台 Mac 上的 uTerm 不能远程使用控制台"))
    }
}
