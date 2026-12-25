import Foundation

/// 和 `agentd`（独立的 Agent 执行程序）说话的线格式：标准输入输出，每行一个 JSON。协议说明见 `docs/agent-session.md`。
///
/// 只认自己用得到的消息；不认识的 `type` 跳过（对面新版本加的），版本号与序号不对就断开：少了一行，后面的状态就不可信。
nonisolated enum AgentdWire {
    static let protocolVersion = 1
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
        /// 它拒绝了一个请求。
        case rejected(code: String, message: String)
    }

    nonisolated enum Event: Equatable, Sendable {
        case ready
        case response(requestID: String, sessionID: String)
        case rejected(requestID: String, code: String, message: String)
        /// 编码工具自己的会话 ID（用来续接）。
        case opened(nativeSessionID: String)
        /// 这一轮此刻的完整样子，替换前一份。
        case updated(turnID: String, AgentdTranscript)
        case approvalRequested(AgentdApproval)
        case approvalExpired(id: String)
        case finished(turnID: String, AgentdTurnResult)
        case unknown(String)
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

        mutating func decode(_ line: Data) throws -> Event {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let version = object["protocolVersion"] as? Int else { throw Failure.malformed }
            guard version == protocolVersion else { throw Failure.unsupportedVersion(version) }
            guard let sequence = (object["seq"] as? NSNumber)?.uint64Value,
                  let type = object["type"] as? String else { throw Failure.malformed }
            guard sequence == lastSequence + 1 else {
                throw Failure.lostMessages(expected: lastSequence + 1, got: sequence)
            }
            lastSequence = sequence

            let data = object["data"] as? [String: Any] ?? [:]
            let requestID = object["requestId"] as? String ?? ""
            let turnID = object["turnId"] as? String ?? ""
            switch type {
            case "ready":
                return .ready
            case "response":
                return .response(requestID: requestID, sessionID: object["sessionId"] as? String ?? "")
            case "error":
                return .rejected(requestID: requestID, code: data["code"] as? String ?? "",
                                 message: data["message"] as? String ?? "")
            case "session.opened":
                guard let native = data["nativeSessionId"] as? String, !native.isEmpty else { throw Failure.malformed }
                return .opened(nativeSessionID: native)
            case "turn.updated":
                return .updated(turnID: turnID, AgentdTranscript(json: data))
            case "approval.requested":
                guard let approval = AgentdApproval(json: data) else { throw Failure.malformed }
                return .approvalRequested(approval)
            case "approval.expired":
                guard let id = data["approvalId"] as? String else { throw Failure.malformed }
                return .approvalExpired(id: id)
            case "turn.finished":
                guard let result = AgentdTurnResult(json: data) else { throw Failure.malformed }
                return .finished(turnID: turnID, result)
            default:
                return .unknown(type)
            }
        }
    }
}

/// 一轮的结果。
nonisolated struct AgentdTurnResult: Equatable, Sendable {
    nonisolated enum Status: String, Sendable {
        case completed, failed, cancelled
    }

    var status: Status
    var transcript: AgentdTranscript
    var errorMessage: String?

    init(status: Status, transcript: AgentdTranscript = AgentdTranscript(), errorMessage: String? = nil) {
        self.status = status
        self.transcript = transcript
        self.errorMessage = errorMessage
    }

    init?(json: [String: Any]) {
        guard let status = (json["status"] as? String).flatMap(Status.init(rawValue:)) else { return nil }
        self.init(status: status, transcript: AgentdTranscript(json: json["transcript"] as? [String: Any] ?? [:]),
                  errorMessage: (json["error"] as? [String: Any])?["message"] as? String)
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
        /// Agent 问了问题。这里还不能作答，只能跳过。
        case question
    }

    let id: String
    let kind: Kind
    let toolName: String
    let reason: String?
    /// 命令、路径、计划或问题的全文。空 = 对面没给，用 `toolItemID` 到这一轮的内容里找。
    let detail: String
    /// 对应这一轮里的哪次工具调用（Codex 改文件的请求只给这个）。
    let toolItemID: String?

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
            let questions = (params["questions"] as? [[String: Any]] ?? []).compactMap { $0["question"] as? String }
            self.init(id: id, kind: .question, toolName: "", reason: reason, detail: questions.joined(separator: "\n"))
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
        }
    }

    /// 答复里 `response` 那一段。没点允许的一律是拒绝，不留空。
    func response(allow: Bool) -> [String: Any] {
        switch kind {
        case .tool, .plan:
            return ["decision": allow ? "accept" : "decline"]
        case .permissions(let requested):
            let granted = allow ? (try? JSONSerialization.jsonObject(with: requested)) : nil
            return ["permissions": granted ?? [String: Any](), "scope": "turn"]
        case .question:
            return ["answers": [String: Any]()]
        }
    }
}
