import Foundation

/// 和 `agentd`（独立的 Agent 执行程序）说话的线格式：本机 socket，每行一个 JSON。一条连接上有许多会话。协议说明见 `docs/agent-session.md`。
///
/// 只认自己用得到的消息；不认识的 `type` 跳过（对面新版本加的），版本号与序号不对就断开：少了一行，后面的状态就不可信。
nonisolated enum AgentdWire {
    static let protocolVersion = 1
    /// bot 要的那几样（`tag`、`instructions`、`hostTools`、`onlyHostMcpServers`、`turn.steer`）。旧的一份不认识它们，也不报错。
    static let hostToolsCapability = "hostTools"
    /// 没有轮次在跑时能请它退出，给更新的一份让位（`daemon.retire`）。
    static let retireCapability = "retire"
    /// 正忙时说的话由它排着（`turn.send` 的 `queue`、`queue.remove`），排着的能插进这一轮（`turn.steer` 的 `messageId`）。
    static let queueCapability = "queue"
    /// 收附件（`attachment.add`）。
    static let attachmentsCapability = "attachments"
    /// Antigravity 也能用 App 的工具、派任务、接任务。
    static let turnOptionsCapability = "turnOptions"
    static let antigravityToolsCapability = "antigravityTools"
    /// Claude 会话能自己接着做（`AgentdAuto`）。
    static let autoRunCapability = "autoRun"
    /// 说得出编码工具在终端里默认用哪种审批方式。
    static let approvalDefaultsCapability = "approvalDefaults"
    /// 说得出实际用哪个模型、什么强度（`model.defaults`、`turn.model`、`inUse`、`followSettings`）。
    static let modelInUseCapability = "modelInUse"
    /// 一行最多多大。快照带着整轮的工具输出。
    static let maxLineBytes = 64 * 1024 * 1024

    nonisolated enum Failure: Error, Equatable, Sendable {
        /// 不是合法的消息。
        case malformed
        /// 对面说的是另一个版本的协议。
        case unsupportedVersion(Int)
        /// 序号不连续：丢了消息。
        case lostMessages(expected: UInt64, got: UInt64)
        case lineTooLong
        /// 连接断了（进程退出）。
        case disconnected
        /// 等不到它就绪。
        case notReady
        /// 它接连自己没了，不再自动接。
        case keepsExiting
        /// 连上的是更早的一份（App 更新之后旧的还驻留着），缺少要用的能力。
        case outdated
        /// 同上，缺的是收附件。
        case lacksAttachments
        /// `/review`、`/compact` 是命令，不能带附件（`AgentdCommand`）。
        case commandTakesNoFiles
        /// 它拒绝了一个请求。
        case rejected(code: String, message: String)
    }

    /// 一条消息：说的是哪个会话、哪一轮，和发生了什么。
    nonisolated struct Message: Equatable, Sendable {
        var sessionID = ""
        var turnID = ""
        var event: Event
    }

    nonisolated enum Event: Equatable, Sendable {
        /// `capabilities`：协议第一版之后加的能力里它有哪些（`hostToolsCapability`）。
        case ready(build: Int, capabilities: Set<String>)
        case response(requestID: String, Reply)
        case rejected(requestID: String, code: String, message: String)
        /// 编码工具自己的会话 ID（用来续接）。
        case opened(nativeSessionID: String)
        case autoChanged(AgentdAuto)
        /// 子代理、后台命令变了的那几个；`isComplete` = 这就是全部。
        case backgroundChanged([AgentRun], isComplete: Bool)
        /// 开始了一轮：别的连接发的，或者没人说话自己开始的（`origin`）。
        case started(prompt: String, origin: AgentdAuto.Origin? = nil, files: [AgentdAttachment] = [], at: Date? = nil)
        /// 排着的消息，总是完整的一份。
        case queueChanged([AgentdUserMessage])
        /// 一句话加进了正在做的这一轮。
        case steered(AgentdUserMessage)
        /// 这一轮此刻的完整样子，替换前一份。
        case updated(AgentdTranscript)
        /// 编码工具出错了，自己会再试；下一次 `updated` 或这一轮结束就算过去了。
        case retrying(AgentdRetry)
        /// 编码工具报了这一轮实际用的模型，或者中途换了。
        case modelChanged(AgentdModelInUse)
        case approvalRequested(AgentdApproval)
        /// 审批没了：失效，或者别的连接答了。
        case approvalGone(id: String, endsPlan: Bool)
        /// 会话调了一个由 App 实现的工具（`AgentdHostTools`），等着答复。
        case hostCallRequested(AgentdHostCall)
        case hostCallGone(id: String)
        case finished(AgentdTurnResult)
        case sessionAdded(AgentdSessionState)
        case sessionClosed
        case taskUpdated(AgentdTask)
        case unknown(String)
    }

    /// 请求的答复里用得到的那几样。
    nonisolated struct Reply: Equatable, Sendable {
        var sessionID = ""
        /// `session.list` / `session.get`。
        var sessions: [AgentdSessionState] = []
        /// `models.list`。
        var models: [AgentdModel] = []
        /// `session.list`：在那边跑过的普通会话（编码工具的会话 ID）。旧的一份不报。
        var startedSessions: [String] = []
        /// `attachment.add`。
        var attachment: AgentdAttachment?
        /// `approval.defaults`。
        var approvalMode: AgentdApprovalMode?
        /// `model.defaults`。
        var model: AgentdModelInUse?
    }

    /// 一条请求（不带换行）。
    static func request(id: String, method: String, params: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "protocolVersion": protocolVersion, "id": id, "method": method, "params": params,
        ])
    }

    /// 逐行解，核对版本与序号。一条连接一个。
    nonisolated struct Decoder: Sendable {
        private var lastSequence: UInt64 = 0

        mutating func decode(_ line: Data) throws -> Message {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let version = object["protocolVersion"] as? Int else { throw Failure.malformed }
            guard version == protocolVersion else { throw Failure.unsupportedVersion(version) }
            guard let sequence = (object["seq"] as? NSNumber)?.uint64Value,
                  let type = object["type"] as? String else { throw Failure.malformed }
            guard sequence == lastSequence + 1 else {
                throw Failure.lostMessages(expected: lastSequence + 1, got: sequence)
            }
            lastSequence = sequence
            let sessionID = object["sessionId"] as? String ?? ""
            let data = object["data"] as? [String: Any] ?? [:]
            guard let event = Self.event(type, requestID: object["requestId"] as? String ?? "", sessionID: sessionID,
                                         data: data) else { throw Failure.malformed }
            return Message(sessionID: sessionID, turnID: object["turnId"] as? String ?? "", event: event)
        }

        /// 认得的类型但内容不对为 nil。
        private static func event(_ type: String, requestID: String, sessionID: String, data: [String: Any]) -> Event? {
            switch type {
            case "ready":
                return .ready(build: data["build"] as? Int ?? 0, capabilities: Set(data["capabilities"] as? [String] ?? []))
            case "response":
                var reply = Reply(sessionID: sessionID)
                let states = data["sessions"] as? [[String: Any]] ?? (data["sessionId"] == nil ? [] : [data])
                reply.sessions = states.compactMap(AgentdSessionState.init(json:))
                reply.models = (data["models"] as? [[String: Any]] ?? []).compactMap(AgentdModel.init(json:))
                reply.startedSessions = data["startedSessions"] as? [String] ?? []
                reply.attachment = AgentdAttachment(json: data)
                reply.approvalMode = (data["approvalMode"] as? String).flatMap(AgentdApprovalMode.init(rawValue:))
                reply.model = AgentdModelInUse(json: data)
                return .response(requestID: requestID, reply)
            case "error":
                return .rejected(requestID: requestID, code: data["code"] as? String ?? "",
                                 message: data["message"] as? String ?? "")
            case "session.opened":
                guard let native = data["nativeSessionId"] as? String, !native.isEmpty else { return nil }
                return .opened(nativeSessionID: native)
            case "session.auto":
                return AgentdAuto(json: data).map(Event.autoChanged)
            case "background.updated":
                return .backgroundChanged((data["tasks"] as? [[String: Any]] ?? []).compactMap(AgentRun.init(background:)),
                                          isComplete: data["reset"] as? Bool ?? false)
            case "session.added":
                return AgentdSessionState(json: data).map(Event.sessionAdded)
            case "session.closed":
                return .sessionClosed
            case "task.updated":
                return AgentdTask(json: data).map(Event.taskUpdated)
            case "turn.started":
                return .started(prompt: data["prompt"] as? String ?? "", origin: (data["origin"] as? String).flatMap(AgentdAuto.Origin.init(rawValue:)),
                                files: AgentdAttachment.list(data["attachments"]), at: (data["startedAt"] as? String).flatMap(AgentdAuto.date))
            case "queue.updated":
                return .queueChanged(AgentdUserMessage.list(data["queue"]))
            case "turn.steered":
                return AgentdUserMessage(json: data).map(Event.steered)
            case "turn.updated":
                return .updated(AgentdTranscript(json: data))
            case "turn.retrying":
                return .retrying(AgentdRetry(json: data))
            case "turn.model":
                return AgentdModelInUse(json: data).map(Event.modelChanged)
            case "approval.requested":
                return AgentdApproval(json: data).map(Event.approvalRequested)
            case "approval.expired", "approval.resolved":
                return (data["approvalId"] as? String).map { .approvalGone(id: $0, endsPlan: data["planMode"] as? Bool == false) }
            case "hostTool.requested":
                return AgentdHostCall(json: data).map(Event.hostCallRequested)
            case "hostTool.expired":
                return (data["callId"] as? String).map(Event.hostCallGone)
            case "turn.finished":
                return AgentdTurnResult(json: data).map(Event.finished)
            default:
                return .unknown(type)
            }
        }
    }
}

/// `agentd` 里的一个会话此刻的样子（重连后靠它接上）。
nonisolated struct AgentdSessionState: Equatable, Sendable {
    nonisolated struct Turn: Equatable, Sendable {
        var id: String
        /// nil = 还在跑。
        var result: AgentdTurnResult?
        var origin: AgentdAuto.Origin?
        var approvals: [AgentdApproval]
        var hostCalls: [AgentdHostCall]
        /// 只有 `session.get` 给。
        var prompt: String?
        var transcript: AgentdTranscript?
        var files: [AgentdAttachment] = []
        var steered: [AgentdUserMessage] = []
        var startedAt: Date?
        var finishedAt: Date?
        var retry: AgentdRetry?
    }

    var id: String
    var tool: AgentHistoryTool
    var directory: String
    var options: AgentdTurnOptions
    var nativeSessionID: String?
    var task: AgentdTask?
    var turn: Turn?
    /// 用户上次说话以来、`turn` 之前的几轮（任务的结果送回来自己开的）：App 不在的时候错过的。只有 `session.get` 给。
    var earlierTurns: [Turn] = []
    /// 开会话时起的名字，原样带回（bot 的会话，见 `AgentdBotSession`）。
    var tag: String?
    var queue: [AgentdUserMessage] = []
    var auto: AgentdAuto?
    /// 子代理、后台命令。
    var background: [AgentRun] = []
    var modelInUse: AgentdModelInUse?
    var followsSettings: Bool

    init?(json: [String: Any]) {
        guard let id = json["sessionId"] as? String, let directory = json["directory"] as? String,
              let tool = (json["provider"] as? String).flatMap(AgentHistoryTool.init(rawValue:)) else { return nil }
        self.id = id
        self.tool = tool
        self.directory = directory
        func text(_ key: String) -> String? { (json[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        options = AgentdTurnOptions(model: text("model"), effort: text("reasoningEffort"),
                                    approvalMode: text("approvalMode").flatMap(AgentdApprovalMode.init(rawValue:)) ?? .ask,
                                    isPlanning: json["planMode"] as? Bool ?? false)
        nativeSessionID = json["nativeSessionId"] as? String
        task = (json["task"] as? [String: Any]).flatMap(AgentdTask.init(json:))
        tag = json["tag"] as? String
        queue = AgentdUserMessage.list(json["queue"])
        auto = AgentdAuto(json: json["auto"] as? [String: Any])
        background = (json["background"] as? [[String: Any]] ?? []).compactMap(AgentRun.init(background:))
        modelInUse = (json["inUse"] as? [String: Any]).flatMap(AgentdModelInUse.init(json:))
        followsSettings = json["followSettings"] as? Bool ?? false
        turn = (json["turn"] as? [String: Any]).flatMap(Turn.init(json:))
        earlierTurns = (json["earlierTurns"] as? [[String: Any]] ?? []).compactMap(Turn.init(json:))
    }
}

nonisolated extension AgentdSessionState.Turn {
    init?(json: [String: Any]) {
        guard let id = json["turnId"] as? String else { return nil }
        self.init(id: id, result: AgentdTurnResult(json: json), origin: (json["origin"] as? String).flatMap(AgentdAuto.Origin.init(rawValue:)),
                  approvals: (json["approvals"] as? [[String: Any]] ?? []).compactMap(AgentdApproval.init(json:)),
                  hostCalls: (json["hostCalls"] as? [[String: Any]] ?? []).compactMap(AgentdHostCall.init(json:)),
                  prompt: json["prompt"] as? String,
                  transcript: (json["transcript"] as? [String: Any]).map(AgentdTranscript.init(json:)),
                  files: AgentdAttachment.list(json["attachments"]), steered: AgentdUserMessage.list(json["steered"]),
                  startedAt: (json["startedAt"] as? String).flatMap(AgentdAuto.date), finishedAt: (json["finishedAt"] as? String).flatMap(AgentdAuto.date),
                  retry: (json["retry"] as? [String: Any]).map(AgentdRetry.init(json:)))
    }
}

/// 编码工具出错后自己再试。
nonisolated struct AgentdRetry: Equatable, Sendable {
    /// 「第几次/共几次」；它没说共几次为空。
    var progress: String
    /// 编码工具给的原因，原样。
    var reason: String

    init(json: [String: Any]) {
        let attempt = json["attempt"] as? Int ?? 0, limit = json["maxAttempts"] as? Int ?? 0
        progress = attempt > 0 && limit > 0 ? "\(attempt)/\(limit)" : ""
        reason = ClaudeSessionScan.singleLine((json["reason"] as? String ?? "").replacingOccurrences(of: "_", with: " "),
                                              limit: AgentTranscriptLimits.summaryCharacters)
    }

    var text: String { [progress, reason].filter { !$0.isEmpty }.joined(separator: " · ") }
}

/// 由 `agentd` 认出来、不当成一句话的（Codex；Claude Code 自己认）。
nonisolated enum AgentdCommand {
    static let all = ["/review", "/compact"]

    /// 刚打了 `/` 时能补成哪几个。
    static func suggestions(for text: String, tool: AgentHistoryTool) -> [String] {
        guard tool == .codex, text.hasPrefix("/") else { return [] }
        return all.filter { $0.hasPrefix(text) && $0 != text }
    }

    static func isCommand(_ prompt: String, tool: AgentHistoryTool) -> Bool {
        guard tool == .codex else { return false }
        return prompt == "/compact" || prompt.split(maxSplits: 1, whereSeparator: \.isWhitespace).first == "/review"
    }
}

/// 会话调了一个由 App 实现的工具。
nonisolated struct AgentdHostCall: Equatable, Sendable, Identifiable {
    var id: String
    var tool: String
    /// 参数（JSON 对象）。
    var arguments: Data

    init?(json: [String: Any]) {
        guard let id = json["callId"] as? String, let tool = json["tool"] as? String,
              let arguments = try? JSONSerialization.data(withJSONObject: json["arguments"] as? [String: Any] ?? [:]) else { return nil }
        self.id = id
        self.tool = tool
        self.arguments = arguments
    }
}

/// bot 的会话比普通会话多带的：认回来用的名字、规矩、由 App 实现的工具。
nonisolated struct AgentdBotSession: Equatable, Sendable {
    var botID: UUID
    var instructions: String
    /// `hostTools` 那一段（JSON 对象）。
    var tools: Data
    /// 到了定好的时间自己开始（`AgentdAuto`）。
    var runsAlone = false

    private static let tagPrefix = "uterm-bot:"

    static func botID(ofTag tag: String?) -> UUID? {
        guard let tag, tag.hasPrefix(tagPrefix) else { return nil }
        return UUID(uuidString: String(tag.dropFirst(tagPrefix.count)))
    }

    /// 开会话的请求里多出来的几个参数。Claude 不加载用户自己的 MCP 服务器：长期驻留的会话每一轮都背着它们的全部定义。
    func parameters(for tool: AgentHistoryTool, capabilities: Set<String>) -> [String: Any] {
        var parameters: [String: Any] = ["tag": Self.tagPrefix + botID.uuidString.lowercased(), "instructions": instructions,
                                         "hostTools": (try? JSONSerialization.jsonObject(with: tools)) ?? [:]]
        if tool == .claude { parameters["onlyHostMcpServers"] = true }
        if runsAlone, tool == .claude, capabilities.contains(AgentdWire.autoRunCapability) { parameters["autoRun"] = true }
        return parameters
    }
}

extension AgentHistoryTool {
    /// 会话能不能派任务、能不能当 bot：要能给它加上工具。`capabilities` 是连着的那一份 `agentd` 的。
    nonisolated func takesTools(_ capabilities: Set<String>) -> Bool {
        self != .antigravity || capabilities.contains(AgentdWire.antigravityToolsCapability)
    }

    /// 能选的审批方式。Antigravity 没有只读：限制不住它的工具。
    nonisolated var approvalModes: [AgentdApprovalMode] {
        self == .antigravity ? AgentdApprovalMode.allCases.filter { $0 != .readOnly } : AgentdApprovalMode.allCases
    }
}

/// 主会话派给别的会话做的一件事。
nonisolated struct AgentdTask: Equatable, Sendable, Identifiable {
    nonisolated enum Status: String, Sendable {
        case queued, running, completed, failed, cancelled, interrupted
        var isFinished: Bool { self != .queued && self != .running }
    }

    var id: String
    var title: String
    var status: Status
    var tool: AgentHistoryTool
    var model: String?
    /// 派活时说的目录；在独立 worktree 里做的，`worktree` 是实际的位置。
    var directory: String
    var worktree: String?
    var branch: String?
    var sessionID: String
    var nativeSessionID: String?
    var parentSessionID: String
    /// 主会话自己的会话 ID：`agentd` 重启之后靠它认出是谁派的。
    var parentNativeSessionID: String?
    var parentTool: AgentHistoryTool?
    var errorMessage: String?
    /// 结果已经送回主会话。
    var isReported: Bool
    var createdAt: Date?
    var finishedAt: Date?
    var prompt = ""
    /// 做完了交回来的话。
    var result = ""

    init?(json: [String: Any]) {
        guard let id = json["taskId"] as? String, let sessionID = json["sessionId"] as? String,
              let status = (json["status"] as? String).flatMap(Status.init(rawValue:)),
              let tool = (json["provider"] as? String).flatMap(AgentHistoryTool.init(rawValue:)) else { return nil }
        self.id = id
        self.sessionID = sessionID
        self.status = status
        self.tool = tool
        title = json["title"] as? String ?? ""
        model = json["model"] as? String
        directory = json["directory"] as? String ?? ""
        worktree = json["worktree"] as? String
        branch = json["branch"] as? String
        nativeSessionID = json["nativeSessionId"] as? String
        parentSessionID = json["parentSessionId"] as? String ?? ""
        parentNativeSessionID = json["parentNativeSessionId"] as? String
        parentTool = (json["parentProvider"] as? String).flatMap(AgentHistoryTool.init(rawValue:))
        errorMessage = json["error"] as? String
        isReported = json["reported"] as? Bool ?? false
        createdAt = (json["createdAt"] as? String).flatMap(AgentdAuto.date)
        finishedAt = (json["finishedAt"] as? String).flatMap(AgentdAuto.date)
        prompt = json["prompt"] as? String ?? ""
        result = json["result"] as? String ?? ""
    }
}

nonisolated struct AgentdModel: Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    /// 能选的推理强度，由低到高。空 = 这个模型不能选。
    var efforts: [String] = []
    /// 别名（`opus`）此刻指的是哪个。
    var resolvedID: String?

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        efforts = (json["reasoningLevels"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        resolvedID = (json["resolvedModel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        name = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
    }
}

extension [AgentdModel] {
    /// 列表里的哪一个：先按编号，再按别名指的那个。
    nonisolated func model(_ id: String?) -> AgentdModel? {
        guard let id else { return nil }
        return first { $0.id == id } ?? first { $0.resolvedID == id }
    }

    /// 用这个模型时能选的推理强度；不知道是哪个就不能选。
    nonisolated func efforts(of model: String?) -> [String] { self.model(model)?.efforts ?? [] }
}

/// 一轮怎么跑，在输入框下面选；改了从下一句起生效。
nonisolated struct AgentdTurnOptions: Equatable, Sendable {
    /// nil = 没选，由编码工具定（`AgentModelShown` 写出实际是哪个）。
    var model: String?
    var effort: String?
    var approvalMode = AgentdApprovalMode.ask
    /// 计划模式：只查看、写计划，用户同意了才动手。
    var isPlanning = false

    /// 换模型：新的那个没有的强度不再留着。`following`：取消选择之后实际用的那个。
    mutating func choose(_ model: String?, from models: [AgentdModel], following: String? = nil) {
        self.model = model
        if let effort, !models.efforts(of: model ?? following).contains(effort) { self.effort = nil }
    }

    /// `turn.send` 的参数。旧的一份不认强度和计划模式（`turnOptionsCapability`）。
    func parameters(for capabilities: Set<String>) throws -> [String: Any] {
        var parameters: [String: Any] = ["model": model ?? "", "approvalMode": approvalMode.rawValue]
        if capabilities.contains(AgentdWire.turnOptionsCapability) {
            parameters["reasoningEffort"] = effort ?? ""
            parameters["planMode"] = isPlanning
        } else if isPlanning {
            // 不能当成普通的一轮跑：用户以为它不会动手。
            throw AgentdWire.Failure.rejected(code: "outdated", message: String(
                localized: "正在运行的执行程序是旧版本，还没有计划模式。退出 uTerm 约 10 分钟后它会自己结束，再打开就好。",
                comment: "Code 会话：后台驻留的执行程序比 App 旧"))
        }
        return parameters
    }
}

/// 哪些操作要先问用户。原始值是协议里的。
nonisolated enum AgentdApprovalMode: String, CaseIterable, Sendable {
    case ask
    case auto
    case ai
    case readOnly = "readonly"
    case fullAccess = "full-access"
}

/// 一轮的结果。
nonisolated struct AgentdTurnResult: Equatable, Sendable {
    nonisolated enum Status: String, Sendable {
        case completed, failed, cancelled
    }

    var status: Status
    var transcript: AgentdTranscript
    var errorMessage: String?
    /// 编码工具没有登录。
    var isSignedOut = false
    /// 没有登录，又是经 SSH 在 Mac 上：登录状态可能在钥匙串里，那边读不到。
    var isKeychainOutOfReach = false
    var startedAt: Date?
    var finishedAt: Date?

    init(status: Status, transcript: AgentdTranscript = AgentdTranscript(), errorMessage: String? = nil) {
        self.status = status
        self.transcript = transcript
        self.errorMessage = errorMessage
    }

    init?(json: [String: Any]) {
        guard let status = (json["status"] as? String).flatMap(Status.init(rawValue:)) else { return nil }
        self.init(status: status, transcript: AgentdTranscript(json: json["transcript"] as? [String: Any] ?? [:]),
                  errorMessage: (json["error"] as? [String: Any])?["message"] as? String)
        startedAt = (json["startedAt"] as? String).flatMap(AgentdAuto.date)
        finishedAt = (json["finishedAt"] as? String).flatMap(AgentdAuto.date)
        let error = json["error"] as? [String: Any]
        isSignedOut = error?["code"] as? String == "run.provider_not_signed_in"
        isKeychainOutOfReach = isSignedOut && error?["sshKeychain"] as? Bool == true
    }
}

/// 要用户点头的一件事。
nonisolated struct AgentdApproval: Equatable, Sendable, Identifiable {
    nonisolated enum Kind: Equatable, Sendable {
        /// 跑命令、改文件之类：允许或拒绝。
        case tool
        /// 临时多给一些权限（Codex）。允许时把它要的原样给回去，只管这一轮。`requested` 是那份 JSON。
        case permissions(requested: Data)
        /// 计划写好了，要不要照做。
        case plan
        /// Agent 问了几个问题，每个选答案（或者自己写）。
        case question([Question])
    }

    nonisolated struct Question: Equatable, Sendable, Identifiable {
        nonisolated struct Option: Equatable, Sendable {
            var label: String
            var detail: String?
        }

        var id: String
        var header: String?
        var text: String
        var options: [Option]
        var allowsMultiple: Bool

        init?(json: [String: Any]) {
            guard let text = json["question"] as? String else { return nil }
            self.text = text
            id = (json["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? text
            header = (json["header"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // 「其他」界面上另有一栏自己写，对面列出来的那个占位的不当选项。
            options = (json["options"] as? [[String: Any]] ?? []).filter { $0["isOther"] as? Bool != true }.compactMap { option in
                (option["label"] as? String).map { Option(label: $0, detail: option["description"] as? String) }
            }
            allowsMultiple = json["multiSelect"] as? Bool ?? false
        }
    }

    nonisolated enum Answer: Equatable, Sendable {
        case allow
        /// 这个会话里同样的都不再问（`session`）。只在 `agentd` 的内存里，会话结束就没了，不写进用户的设置。
        case allowForSession
        /// `feedback`：退回计划时写的意见。
        case deny(feedback: String? = nil)
    }

    let id: String
    let kind: Kind
    let toolName: String
    let reason: String?
    /// 命令、路径、计划或问题的全文。空 = 对面没给，用 `toolItemID` 到这一轮的内容里找。
    let detail: String
    /// 对应这一轮里的哪次工具调用（Codex 改文件的请求只给这个）。
    let toolItemID: String?
    /// 是哪个子代理要的（`AgentRun.id`）。
    var subagentID: String?
    /// 「本会话都允许」会放行什么：Claude Code 的规则（`Bash(npm run *)`），或者 Codex 的命令、文件。空 = 只能放行这一次。
    var session: [String] = []

    init(id: String, kind: Kind, toolName: String, reason: String? = nil, detail: String, toolItemID: String? = nil) {
        self.id = id
        self.kind = kind
        self.toolName = toolName
        self.reason = reason
        self.detail = detail
        self.toolItemID = toolItemID
    }

    init?(json: [String: Any]) {
        guard let id = json["approvalId"] as? String, let request = json["request"] as? [String: Any] else { return nil }
        let method = request["method"] as? String ?? ""
        let params = request["params"] as? [String: Any] ?? [:]
        let reason = (params["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let item = params["itemId"] as? String
        switch request["kind"] as? String {
        case "question":
            let questions = (params["questions"] as? [[String: Any]] ?? []).compactMap(Question.init(json:))
            self.init(id: id, kind: .question(questions), toolName: "", reason: reason,
                      detail: questions.map(\.text).joined(separator: "\n"))
        case "plan_confirmation":
            self.init(id: id, kind: .plan, toolName: "", reason: reason, detail: params["plan"] as? String ?? "")
        default:
            if method == "item/permissions/requestApproval" {
                let requested = params["permissions"] ?? [String: Any]()
                let data = (try? JSONSerialization.data(withJSONObject: requested, options: [.sortedKeys, .prettyPrinted])) ?? Data("{}".utf8)
                self.init(id: id, kind: .permissions(requested: data), toolName: "", reason: reason,
                          detail: String(decoding: data, as: UTF8.self))
                return
            }
            let command = params["command"]
            let detail = params["details"] as? String ?? command as? String
                ?? (command as? [String])?.joined(separator: " ") ?? params["grantRoot"] as? String ?? ""
            let name = params["tool"] as? String
                ?? (method.contains("commandExecution") ? "Bash" : method.contains("fileChange") ? "Edit" : method)
            self.init(id: id, kind: .tool, toolName: name, reason: reason, detail: detail, toolItemID: item)
            subagentID = params["subagentId"] as? String
            session = request["session"] as? [String] ?? []
        }
    }

    /// 答复里 `response` 那一段。没点允许的一律是拒绝，不留空。
    func response(_ answer: Answer) -> [String: Any] {
        let allow = answer == .allow || answer == .allowForSession
        switch kind {
        case .tool, .plan:
            if answer == .allowForSession, !session.isEmpty { return ["decision": "acceptForSession"] }
            if case .deny(let feedback?) = answer, kind == .plan { return ["decision": "decline", "feedback": feedback] }
            return ["decision": allow ? "accept" : "decline"]
        case .permissions(let requested):
            let granted = allow ? (try? JSONSerialization.jsonObject(with: requested)) : nil
            return ["permissions": granted ?? [String: Any](), "scope": "turn"]
        case .question:
            return Self.response(answers: [:])
        }
    }

    /// 任务要在主会话的目录之外工作，`agentd` 开始前先问的那一次，工具名是这个。
    static let outsideDirectoryTool = "dispatch_task"

    /// 选的（按选项的先后）加上自己写的；没答的问题不在里面。
    static func answers(to questions: [Question], selected: [String: Set<String>], written: [String: String]) -> [String: [String]] {
        var answers: [String: [String]] = [:]
        for question in questions {
            var values = question.options.map(\.label).filter { selected[question.id]?.contains($0) == true }
            let own = (written[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !own.isEmpty { values.append(own) }
            if !values.isEmpty { answers[question.id] = values }
        }
        return answers
    }

    /// 答提问：问题 ID → 选的（或者写的）答案。空的 = 跳过。
    static func response(answers: [String: [String]]) -> [String: Any] {
        ["answers": answers.mapValues { ["answers": $0] }]
    }
}
