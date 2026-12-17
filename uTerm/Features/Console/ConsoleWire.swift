import Foundation

// 控制台聊天的线格式：桥接进程（`scripts/uterm-console-bridge`，Claude Code 经 stdio 拉起的 channel MCP 服务）
// 与 uTerm 之间经 `console.sock` 收发。连接与成帧借用命令行接口的那一套（`ControlServer`：一条 JSON 请求 +
// 一条 JSON 响应，`SCM_RIGHTS` 交 fd），动作是 `ControlAction` 的 `console-*` 一组，载荷放在
// `ControlRequest.console` / `ControlResponse.console` 里。设计见 `docs/console-runtime.md`。
//
// 线格式只加不改：桥接脚本随 App 包一起升级，但 Claude Code 里正在跑的那一份是旧的，要等控制台重启才换。
// 新字段一律可选，新的事件 / 投递种类旧桥接不认时照样能解开（`kind` 是字符串，不是枚举）。

/// `console-*` 请求的载荷。
nonisolated public struct ConsoleWireRequest: Codable, Sendable, Equatable {
    /// 控制台 id（`ConsoleProfile.id`，UUID 字符串）。桥接从环境变量 `UTERM_CONSOLE_ID` 拿到。
    public var console: String
    /// `console-hello`：桥接自报家门。
    public var hello: ConsoleBridgeHello?
    /// `console-poll`：已经收到的最后一个事件序号（第一次为 0）。服务端据此丢掉已送达的事件。
    public var cursor: Int64?
    /// `console-poll`：最多等多少秒（缺省 `ConsoleWire.defaultPollSeconds`）。
    public var waitSeconds: Double?
    /// `console-post`：桥接投给聊天窗口的一条东西。附件的内容随请求经 `SCM_RIGHTS` 交 fd，顺序与
    /// `post.files` 一致。
    public var post: ConsolePost?
    /// `console-fetch`：要取的附件 id。随请求交一个可写的 fd，服务端把内容写进去。
    public var attachment: String?

    public init(console: String, hello: ConsoleBridgeHello? = nil, cursor: Int64? = nil, waitSeconds: Double? = nil,
                post: ConsolePost? = nil, attachment: String? = nil) {
        self.console = console
        self.hello = hello
        self.cursor = cursor
        self.waitSeconds = waitSeconds
        self.post = post
        self.attachment = attachment
    }
}

/// `console-*` 响应的载荷。
nonisolated public struct ConsoleWireResponse: Codable, Sendable, Equatable {
    /// `console-hello`：控制台的显示名。
    public var name: String?
    /// `console-poll`：新事件（序号递增）。等到时限都没有就是空数组。
    public var events: [ConsoleEvent]?
    /// `console-poll`：下一次带回来的序号。
    public var cursor: Int64?
    /// `console-fetch`：写进 fd 的那个附件。
    public var attachment: ConsoleAttachmentInfo?

    public init(name: String? = nil, events: [ConsoleEvent]? = nil, cursor: Int64? = nil,
                attachment: ConsoleAttachmentInfo? = nil) {
        self.name = name
        self.events = events
        self.cursor = cursor
        self.attachment = attachment
    }
}

nonisolated public struct ConsoleBridgeHello: Codable, Sendable, Equatable {
    /// 桥接脚本的版本（`BRIDGE_VERSION`）。
    public var version: String
    public var pid: Int32?
    /// 这一份桥接和聊天对面走的线路：`uterm`（本机聊天窗口）或 `im`（公司 IM，预留）。
    public var transport: String?
    /// 桥接所在那个 Claude Code 会话的 ID（桥接从 `~/.claude/sessions/<父进程 pid>.json` 读）。Code 标签页的历史列表
    /// 据此把控制台自己的会话藏起来，不和控制台重复。会话里 `/clear` 换了 ID 时桥接会再发一次 hello。
    public var session: String?
    /// 桥接进程启动时读进内存的脚本内容摘要（SHA-256 前 16 位十六进制）。App 拿它和包里自带的那份比，
    /// 不一致（或旧桥接没报）说明 App 升级过、跑着的还是旧脚本。
    public var digest: String?
    /// 桥接服务的那个 Claude Code 的进程号（桥接的父进程，桥接 7 起）。App 按它读 `~/.claude/sessions/<pid>.json`，
    /// 在往终端里按回车之前自己核一次 Claude 的状态（`ConsoleChatHub.steerHold`）。
    public var claudePid: Int32?

    public init(version: String, pid: Int32? = nil, transport: String? = nil, session: String? = nil,
                digest: String? = nil, claudePid: Int32? = nil) {
        self.version = version
        self.pid = pid
        self.transport = transport
        self.session = session
        self.digest = digest
        self.claudePid = claudePid
    }
}

/// 一个附件的公开信息。`id` 只在这个控制台里有意义；内容经 `console-fetch` 取。
nonisolated public struct ConsoleAttachmentInfo: Codable, Sendable, Equatable, Hashable {
    public var id: String
    /// 用户给的文件名。展示和落盘前都要过 `ConsoleWire.safeName`。
    public var name: String
    public var mime: String
    public var size: Int64
    /// `image` / `file`（以后可能有 `audio` / `video`）。
    public var kind: String

    public init(id: String, name: String, mime: String, size: Int64, kind: String) {
        self.id = id
        self.name = name
        self.mime = mime
        self.size = size
        self.kind = kind
    }

    public var isImage: Bool { kind == ConsoleWire.AttachmentKind.image }
}

/// 聊天窗口 → Claude 的一个事件。
nonisolated public struct ConsoleEvent: Codable, Sendable, Equatable {
    public var seq: Int64
    /// `ConsoleWire.EventKind`：`message` / `plan_action` / `permission_verdict` / `message_revision`。
    public var kind: String
    /// 事件对应的聊天条目 id（回复时 `replyTo` 填它）。
    public var messageID: String?
    public var text: String?
    public var attachments: [ConsoleAttachmentInfo]?
    /// `plan_action`：哪份计划、哪一项、什么动作（`approve` / `skip` / `edit` / `choose`），按钮的一次性 id。
    public var planID: String?
    public var itemKey: String?
    public var action: String?
    /// `choose`：按的是哪个选项（`ConsolePlanOption.id`）。
    public var option: String?
    public var actionID: String?
    /// `permission_verdict`：Claude Code 给的请求号，`allow` / `deny`。
    public var requestID: String?
    public var behavior: String?
    /// ISO 8601。
    public var sentAt: String?

    public init(seq: Int64, kind: String, messageID: String? = nil, text: String? = nil,
                attachments: [ConsoleAttachmentInfo]? = nil, planID: String? = nil, itemKey: String? = nil,
                action: String? = nil, option: String? = nil, actionID: String? = nil, requestID: String? = nil,
                behavior: String? = nil, sentAt: String? = nil) {
        self.seq = seq
        self.kind = kind
        self.messageID = messageID
        self.text = text
        self.attachments = attachments
        self.planID = planID
        self.itemKey = itemKey
        self.action = action
        self.option = option
        self.actionID = actionID
        self.requestID = requestID
        self.behavior = behavior
        self.sentAt = sentAt
    }
}

/// Claude → 聊天窗口的一条投递。
nonisolated public struct ConsolePost: Codable, Sendable, Equatable {
    /// `ConsoleWire.PostKind`：`reply` / `notify` / `plan_card` / `card_update` / `permission_request` /
    /// `permission_resolved` / `status` / `receipt` / `compact`。
    public var kind: String
    public var text: String?
    /// `reply`：回的是哪条消息（`ConsoleEvent.messageID`）。
    public var replyTo: String?
    /// 随请求交来的 fd 依次对应的文件名与类型。
    public var files: [ConsoleOutgoingFile]?
    public var plan: ConsolePlanCard?
    public var update: ConsoleCardUpdate?
    public var permission: ConsolePermissionRequest?
    /// `status`：`ready` / `busy` / `idle` 等，只用来在界面上显示。
    public var status: String?
    /// `receipt`：用户的哪几条消息到了哪一步（桥接 2 起）。
    public var receipt: ConsoleReceipt?
    /// `steer` 回 `blocked` 时为什么（`ConsoleWire.SteerBlock`，桥接 7 起）。
    public var reason: String?

    public init(kind: String, text: String? = nil, replyTo: String? = nil, files: [ConsoleOutgoingFile]? = nil,
                plan: ConsolePlanCard? = nil, update: ConsoleCardUpdate? = nil,
                permission: ConsolePermissionRequest? = nil, status: String? = nil, receipt: ConsoleReceipt? = nil,
                reason: String? = nil) {
        self.kind = kind
        self.text = text
        self.replyTo = replyTo
        self.files = files
        self.plan = plan
        self.update = update
        self.permission = permission
        self.status = status
        self.receipt = receipt
        self.reason = reason
    }
}

/// 已读回执：Claude 正忙、消息在桥接那里排着（`queued`），或者已经交给 Claude（`read`）。
nonisolated public struct ConsoleReceipt: Codable, Sendable, Equatable {
    public var messageIDs: [String]
    /// `ConsoleWire.Receipt`。
    public var state: String

    public init(messageIDs: [String], state: String) {
        self.messageIDs = messageIDs
        self.state = state
    }
}

nonisolated public struct ConsoleOutgoingFile: Codable, Sendable, Equatable {
    public var name: String
    public var mime: String?

    public init(name: String, mime: String? = nil) {
        self.name = name
        self.mime = mime
    }
}

/// 一份待批准的计划。每一项一行，带「批准 / 跳过 / 其他」；要在几样里选一样的项带选项按钮（`options`）。
nonisolated public struct ConsolePlanCard: Codable, Sendable, Equatable {
    public var planID: String
    public var title: String
    public var items: [ConsolePlanItem]

    public init(planID: String, title: String, items: [ConsolePlanItem]) {
        self.planID = planID
        self.title = title
        self.items = items
    }
}

nonisolated public struct ConsolePlanItem: Codable, Sendable, Equatable, Identifiable {
    /// 这一项的稳定键（工作流自己记状态用的那个），如 `pr#123`、`issue#120`。
    public var key: String
    public var summary: String
    /// 证据、风险等补充说明（Markdown）。
    public var detail: String?
    /// 要发出去的英文草稿（Markdown）。
    public var draft: String?
    /// 要在几样里选一样（2…`ConsoleWire.maxPlanOptions` 个）：每个选项一个按钮，代替「批准」。没有就是普通的一项
    /// （批准 = 做，跳过 = 不做）。
    public var options: [ConsolePlanOption]?
    /// 验证有争议：卡片上不给「批准」（有选项时选项按钮不能按）。
    public var contested: Bool?

    public var id: String { key }

    public init(key: String, summary: String, detail: String? = nil, draft: String? = nil,
                options: [ConsolePlanOption]? = nil, contested: Bool? = nil) {
        self.key = key
        self.summary = summary
        self.detail = detail
        self.draft = draft
        self.options = options
        self.contested = contested
    }

    /// 要选一样的项。
    public var isChoice: Bool { options?.isEmpty == false }

    public func option(_ id: String?) -> ConsolePlanOption? {
        guard let id else { return nil }
        return options?.first { $0.id == id }
    }

    /// 收下桥接发来的卡片时整理选项：标题去掉首尾空白，id 不合规、重复、标题空的丢掉。剩下的不足两个、
    /// 或者本来就超过上限时，这一项按有争议处理（不能选，也不会当成普通的一项被直接批准）。
    public func normalizingOptions() -> ConsolePlanItem {
        guard let options else { return self }
        var seen: Set<String> = []
        let kept = options.compactMap { option -> ConsolePlanOption? in
            var option = option
            option.label = String(option.label.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(ConsoleWire.maxPlanOptionLabel))
            guard ConsoleWire.isPlanItemKey(option.id), !option.label.isEmpty, seen.insert(option.id).inserted else {
                return nil
            }
            return option
        }
        var item = self
        item.options = Array(kept.prefix(ConsoleWire.maxPlanOptions))
        if kept.count != options.count || !(2...ConsoleWire.maxPlanOptions).contains(kept.count) {
            item.contested = true
        }
        return item
    }
}

/// 一项里的一个选项：按钮上是 `label`，下面一行 `detail`（这样做会怎样），`recommended` 的那个画成主按钮。
nonisolated public struct ConsolePlanOption: Codable, Sendable, Equatable, Identifiable {
    /// 稳定 id（规则同计划项的键），按下时随事件交给 Claude。
    public var id: String
    public var label: String
    public var detail: String?
    public var recommended: Bool?

    public init(id: String, label: String, detail: String? = nil, recommended: Bool? = nil) {
        self.id = id
        self.label = label
        self.detail = detail
        self.recommended = recommended
    }
}

nonisolated public struct ConsoleCardUpdate: Codable, Sendable, Equatable {
    public var planID: String
    public var itemKey: String
    /// `ConsoleWire.ItemStatus`。
    public var status: String
    public var note: String?
    /// 改过措辞后的新草稿。
    public var draft: String?
    /// 选了哪个选项（维护者打字回答时由 Claude 补上；卡片上没有的不认）。
    public var option: String?
    /// 改这一项的「有争议」：`false` = Claude 核实完了、解除（「批准」/ 选项按钮回来），`true` = 标上。nil 不动。
    /// 有争议的项卡片上只有「其他 / 跳过」，不解除的话这一项只能被跳过（2026-12-04 用户报）。
    public var contested: Bool?

    public init(planID: String, itemKey: String, status: String, note: String? = nil, draft: String? = nil,
                option: String? = nil, contested: Bool? = nil) {
        self.planID = planID
        self.itemKey = itemKey
        self.status = status
        self.note = note
        self.draft = draft
        self.option = option
        self.contested = contested
    }
}

/// Claude Code 的工具权限确认（channel 的 permission relay）。
nonisolated public struct ConsolePermissionRequest: Codable, Sendable, Equatable {
    /// 五个小写字母（不含 l），由 Claude Code 生成。
    public var requestID: String
    public var toolName: String
    public var description: String
    public var inputPreview: String?

    public init(requestID: String, toolName: String, description: String, inputPreview: String? = nil) {
        self.requestID = requestID
        self.toolName = toolName
        self.description = description
        self.inputPreview = inputPreview
    }
}

nonisolated public enum ConsoleWire {
    /// 桥接最多等这么久就回一次（空事件也回），之后马上再问。比服务端的静默预算短得多。
    public static let defaultPollSeconds: Double = 25
    public static let maxPollSeconds: Double = 50
    /// 单个附件上限（两个方向一样）。
    public static let maxAttachmentBytes: Int64 = 50 * 1024 * 1024
    /// 一次投递最多带几个文件。
    public static let maxFilesPerPost = 10
    /// 一条消息最长多少字符（再长截断；Claude Code 自己对 channel 内容也有上限）。
    public static let maxTextLength = 60_000
    /// 一项最多几个选项（桥接的 `MAX_PLAN_OPTIONS`）；选项按钮上的标题最长多少字符（`MAX_OPTION_LABEL`）。
    public static let maxPlanOptions = 4
    public static let maxPlanOptionLabel = 40
    /// 自己写的答复（卡片上的「其他」）最长多少字符。
    public static let maxPlanAnswerLength = 4000

    /// 自己写的答复：去掉首尾空白，空的不收，太长的截断。
    public static func planAnswer(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(maxPlanAnswerLength))
    }

    /// 自己写的答复交给 Claude 的那条消息。走普通消息（`EventKind.message`）而不是 `plan_action`：桥接遇到不认识的
    /// 按钮动作直接丢掉，而升级 App 之后控制台里跑着的还是旧桥接；普通消息哪一版桥接都照送，说明跟着消息一起走，
    /// 不靠桥接的 `instructions`（旧的里面没有这一条）。答复放在代码块里，里面的 ``` 换掉（同桥接对改措辞的处理）。
    public static func planAnswerText(key: String, planID: String, answer: String, choice: Bool = true) -> String {
        // 没有选项的项（卡片上是「其他 / 跳过 / 批准」）：写的是想法，不是批准。多半是要改草稿，改完发新卡片待批。
        let explanation = choice
            ? """
            For this item the maintainer did not press one of the options on the card; they wrote their own answer \
            (below). It is their decision for the item: carry it out as written, then report the outcome on the card \
            with update_plan_item, like after an option press. Do not set the item back to pending (that fails). If \
            it is a question, answer in chat, then send the item again on a new card (a new plan_id, the same key \
            \(key)) so they can still choose; do the same if it cannot be carried out as written or leads to a new \
            decision. uTerm marks this one superseded.
            """
            : """
            For this item the maintainer did not press Approve; they wrote what they want instead (below). It is NOT \
            an approval of the item as it stands: do not carry out the item or send its current draft. If they ask for \
            changes to what will be sent or done, revise it, then send the revised item on a new card with \
            send_plan_card (a new plan_id, the same key \(key)) so they can approve it there; uTerm marks this one \
            superseded. Do not set this item back to pending (that fails). If they decide on a different action, carry that out and \
            report the outcome with update_plan_item. If it is a question, answer in chat; if it still needs their \
            decision afterwards, put that on a new card the same way.
            """
        return """
        [plan-answer] \(key) plan=\(planID)
        \(explanation)

        ```
        \(answer.replacingOccurrences(of: "```", with: "'''"))
        ```
        """
    }

    public enum EventKind {
        public static let message = "message"
        public static let planAction = "plan_action"
        public static let permissionVerdict = "permission_verdict"
        /// 用户改了或撤回了自己发过的一条消息（桥接 5 起）：`messageID` 那条，`action` 是 `MessageRevision`，
        /// 改的时候 `text` 是新的。桥接还攒着那条就当场改掉 / 丢掉，已经交给 Claude 了就另外告诉它。
        public static let messageRevision = "message_revision"
        /// 用户要把排着的一条（`messageID`）插进 Claude 正在做的这一轮（桥接 6 起）。桥接看 Claude 的状态：在做主线的那一轮
        /// 就把它从攒着的里拿掉、回 `steer`（App 敲进终端）；停在等回答的提示上回 `blocked`（照旧排着）；已经空了就照常交。
        public static let messageSteer = "message_steer"
        /// App 对桥接交来要敲的那条做了什么（桥接 7 起）：`messageID`，`action` 是 `SteerResult`。
        public static let messageSteerResult = "message_steer_result"
    }

    /// `message_steer_result` 的 `action`。
    public enum SteerResult {
        /// 什么都没敲（敲之前核到 Claude 停在确认上、状态变了）：桥接放回攒着的原处，这一轮做完照常交。
        public static let kept = "kept"
        /// 敲进去、按了回车。
        public static let sent = "sent"
        /// 粘贴进去了，回车没按（按之前核到状态变了）：文字留在终端的输入框里等用户处理，桥接在会话记录里看它发没发出。
        public static let pasted = "pasted"
    }

    /// 桥接回的 `steer`（`ConsolePost.status`）。
    public enum Steer {
        /// 拿出来了，App 敲进终端。
        public static let steer = "steer"
        /// 这时插不进去，照旧排着；为什么在 `ConsolePost.reason`（`SteerBlock`，桥接 7 起）。
        public static let blocked = "blocked"
    }

    /// 桥接回 `blocked` 的原因（`ConsolePost.reason`，桥接 7 起；更早的不带）。
    public enum SteerBlock {
        /// 终端里停在等回答的提示上（权限确认、问题）：敲字会落进那个提示。
        public static let prompt = "prompt"
        /// 带附件，敲不进终端。
        public static let attachments = "attachments"
        /// 刚把上一条交给 Claude，它还没接手、马上开始新的一轮。
        public static let pickup = "pickup"
        /// 读不到 Claude 的状态。
        public static let unknown = "unknown"
    }

    /// 从这一版起桥接认 `message_steer`，并且在 hello 里报 `claudePid`、认 `message_steer_result`。App 要在按回车前自己读
    /// Claude 的会话状态，所以「插进这一轮」要 7（6 只在没发版的构建里出现过）。
    public static let firstBridgeWithSteering = 7

    public static func bridgeHandlesSteering(_ version: String?) -> Bool {
        guard let version, let number = Int(version.trimmingCharacters(in: .whitespaces)) else { return false }
        return number >= firstBridgeWithSteering
    }

    /// 引导时敲进终端的文字：一行头标出是聊天里哪一条（桥接的说明要 Claude 照样在聊天里回），后面是原文。
    /// 原文是按粘贴送的，去掉 ESC（会提前结束粘贴、或被当成按键）和别的控制字符，回车统一成换行。
    public static func steerText(messageID: String, text: String) -> String {
        let id = String(messageID.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") })
        let body = String(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
            .map(Character.init))
        return "[uterm-chat message_id=\(id)] " + body
    }

    /// `message_revision` 的 `action`。
    public enum MessageRevision {
        public static let edit = "edit"
        public static let recall = "recall"
    }

    /// 从这一版起桥接认 `message_revision`（旧桥接不认，跳过，被取走的消息就改不了）。
    public static let firstBridgeWithRevisions = 5

    public static func bridgeHandlesRevisions(_ version: String?) -> Bool {
        guard let version, let number = Int(version.trimmingCharacters(in: .whitespaces)) else { return false }
        return number >= firstBridgeWithRevisions
    }

    public enum PostKind {
        public static let reply = "reply"
        public static let notify = "notify"
        public static let planCard = "plan_card"
        public static let cardUpdate = "card_update"
        public static let permissionRequest = "permission_request"
        /// 终端那边先答了、或者请求作废：卡片收起。
        public static let permissionResolved = "permission_resolved"
        public static let status = "status"
        /// 已读回执（`ConsolePost.receipt`）。
        public static let receipt = "receipt"
        /// Claude 要压缩上下文（桥接的 `compact` 工具，桥接 3 起）：`text` 是 `/compact` 后面那一行（摘要要留下什么）。
        /// Claude 自己敲不了斜杠命令，桥接等它这一轮结束、停在提示符上才交来，App 往控制台的终端里敲。
        public static let compact = "compact"
        /// 回 `message_steer`（桥接 6 起）：`replyTo` 是那条消息，`status` 是 `Steer`。
        public static let steer = "steer"
    }

    public enum Receipt {
        /// Claude 正忙，桥接攒着这条，等这一轮做完再交给它。
        public static let queued = "queued"
        /// 交给 Claude 了。
        public static let read = "read"
    }

    public enum PlanAction: String, CaseIterable, Sendable {
        case approve
        case skip
        case edit
        /// 带选项的项按下某个选项（`ConsoleEvent.option`）：等于带着这个选项批准。
        case choose
    }

    public enum ItemStatus {
        public static let pending = "pending"
        public static let approved = "approved"
        /// 批准过、正在做（交给了子代理、在等 CI）：和「已批准，待执行」分开，免得看不出动没动手。
        public static let inProgress = "in_progress"
        public static let skipped = "skipped"
        public static let executed = "executed"
        public static let failed = "failed"
        /// 同一份计划再发一次时，老卡片上没处理的项。
        public static let expired = "expired"
        /// 这一项挪到了另一张卡片上（新卡片用了同一个键）：老卡片上的不再算数。
        public static let superseded = "superseded"

        /// Claude 能报的状态（`card_update`）。
        public static let all: Set<String> = [pending, approved, inProgress, skipped, executed, failed, expired, superseded]

        /// 还没有结果的：新卡片用了同一个键时，老卡片上这些状态的项改成 `superseded`。
        public static func isOpen(_ status: String) -> Bool {
            status == pending || status == approved || status == inProgress
        }
    }

    public enum AttachmentKind {
        public static let image = "image"
        public static let file = "file"
    }

    /// Claude Code 的 permission request id：五个 a–z（不含 l）。
    public static func isPermissionRequestID(_ value: String) -> Bool {
        value.unicodeScalars.count == 5
            && value.unicodeScalars.allSatisfy { (97...122).contains($0.value) && $0.value != 108 }
    }

    /// `/compact` 后面那一行最长多少字（同桥接的 `MAX_COMPACT_KEEP`）。
    public static let maxCompactInstructions = 1000

    /// 要敲进终端的 `/compact` 说明：折成一行、去掉控制字符（ESC 之类敲进去就是按键）。空的、太长的不收。
    /// 桥接已经这样处理过，这里再过一遍：敲进终端的东西不能只信对面。
    public static func compactInstructions(_ value: String?) -> String? {
        let printable = (value ?? "").unicodeScalars.map { scalar -> String in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: String(scalar)
            }
        }.joined()
        let line = printable.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty, line.count <= maxCompactInstructions else { return nil }
        return line
    }

    /// 计划项的键：只收看得懂的字符，按钮的载荷和 Claude 收到的文字都由它拼，不能带空白或控制字符。
    public static func isPlanItemKey(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 200 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "#:-_./@"))
        return value.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }

    /// 文件名里会被当成标记的字符换掉（同官方 channel 插件的 `safeName`），去掉路径部分，空的给个缺省名。
    public static func safeName(_ name: String, fallback: String = "file") -> String {
        let base = (name as NSString).lastPathComponent
        var out = String(base.unicodeScalars.map { scalar -> Character in
            if scalar.value < 0x20 || scalar.value == 0x7F || "<>[]\\;/:\"".unicodeScalars.contains(scalar) {
                return "_"
            }
            return Character(scalar)
        })
        out = out.trimmingCharacters(in: .whitespaces)
        if out.isEmpty || out == "." || out == ".." { out = fallback }
        // 按 UTF-8 字节截（APFS 文件名上限 255 字节，前面还要加 `<id>-`）：一个汉字三个字节，按字符数截会超。
        if out.utf8.count > 180 {
            let ext = String((out as NSString).pathExtension.prefix(16))
            var stem = (out as NSString).deletingPathExtension
            while stem.utf8.count > (ext.isEmpty ? 180 : 179 - ext.utf8.count) { stem.removeLast() }
            out = ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        return out
    }

    /// 按扩展名猜类型；猜不出是 `application/octet-stream`。
    public static func mimeType(forName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "pdf": "application/pdf"
        case "txt", "log": "text/plain"
        case "md", "markdown": "text/markdown"
        case "json": "application/json"
        case "html", "htm": "text/html"
        case "csv": "text/csv"
        case "diff", "patch": "text/x-diff"
        case "zip": "application/zip"
        case "mp3": "audio/mpeg"
        case "m4a": "audio/mp4"
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        default: "application/octet-stream"
        }
    }

    /// 图片才在聊天里直接画、才由桥接自动下载给 Claude 看。SVG 不算（能带脚本）。
    public static func attachmentKind(forMime mime: String) -> String {
        let lowered = mime.lowercased()
        let images = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/heic"]
        return images.contains(lowered) ? AttachmentKind.image : AttachmentKind.file
    }
}
