import Foundation
@testable import uTermMobile

/// 假的「配对的 Mac 上的 `agentd`」：直接答设备的 101 号请求，不经网络。流的格式用 App 自己的编码（`AgentdRelayOutbox`），
/// 所以设备这头从还原、解协议到会话都是真的。
@MainActor
final class FakeRemoteAgentd {
    private(set) var requests: [(method: String, params: [String: Any])] = []
    var states: [[String: Any]] = []
    /// 拒绝续接时的原因。
    var refusal: String?
    var unavailable: String?
    private var outbox = AgentdRelayOutbox()
    private var opened = 0
    private var isOpen = false

    func link(isSupported: Bool = true) -> AgentdRemoteLink {
        AgentdRemoteLink(isSupported: { isSupported }, perform: { [weak self] in
            guard let self else { throw RemoteProtocolError.closed }
            return try await self.perform($0)
        })
    }

    func params(_ method: String) -> [String: Any]? { requests.last { $0.method == method }?.params }

    func send(_ type: String, session: String = "s1", turn: String = "t1", request: String? = nil, _ data: [String: Any] = [:]) {
        var message: [String: Any] = ["protocolVersion": 1, "type": type, "sessionId": session, "turnId": turn, "data": data]
        if let request { message["requestId"] = request }
        outbox.push(message)
    }

    private func perform(_ request: RemoteAgentRequest) async throws -> RemoteAgentReply {
        var reply = RemoteAgentReply(requestID: request.requestID)
        switch request.knownAction {
        case .open:
            if let unavailable { return .failure(request, unavailable, isUnavailable: true) }
            outbox = AgentdRelayOutbox()
            isOpen = true
            send("ready")
            reply.listedSessions = []
        case .send:
            for line in request.lines ?? [] { answer(line) }
        case .poll:
            for _ in 0..<100 where outbox.isEmpty && isOpen { try await Task.sleep(for: .milliseconds(5)) }
            guard isOpen else { return .closed(request) }
            reply.stream = outbox.take().flatMap { try? ($0 as NSData).compressed(using: .zlib) as Data }
        case .close, .file, nil:
            isOpen = false
        }
        return reply
    }

    private func answer(_ line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? String,
              let method = object["method"] as? String else { return }
        let params = object["params"] as? [String: Any] ?? [:], session = params["sessionId"] as? String ?? ""
        requests.append((method, params))
        switch method {
        case "session.list": send("response", session: "", request: id, ["sessions": states])
        case "session.get": send("response", session: session, request: id, states.first { $0["sessionId"] as? String == session } ?? [:])
        case "models.list":
            send("response", session: "", request: id, ["models": [["id": "sonnet", "name": "Sonnet"], ["id": "haiku", "name": "Haiku"]]])
        case "session.resume" where refusal != nil:
            send("error", session: "", request: id, ["code": "refused", "message": refusal ?? ""])
        case "session.new", "session.resume":
            opened += 1
            send("response", session: "n\(opened)", request: id)
        default: send("response", session: session, request: id)
        }
    }

    static func text(_ text: String, _ id: String) -> [String: Any] { ["id": id, "type": "text", "text": text] }

    static func command(_ command: String, _ id: String, output: String) -> [String: Any] {
        ["id": id, "type": "tool", "toolCall": ["id": id, "name": "Bash", "command": command, "status": "completed", "output": output]]
    }

    /// 一个跑着的主会话：说了几句、派了一个任务、等着批准一次命令。
    static func busy(directory: String) -> [[String: Any]] {
        [["sessionId": "s1", "provider": "claude", "directory": directory, "approvalMode": "ask",
          "turn": ["turnId": "t1", "prompt": "登录接口偶尔超时，查一下原因，再让 Codex 复核一遍。",
                   "transcript": ["parts": [
                       text("先看登录的处理函数和连接池。", "p1"), command("rg -n 'func Login' internal", "p2", output: "internal/auth/handler.go:42"),
                       text("原因找到了：连接池上限只有 **5**，高峰时排队超过 2 秒。我让 Codex 复核，同时跑一遍测试。", "p3")]],
                   "approvals": [["approvalId": "ap1", "request": ["kind": "tool", "params": [
                       "tool": "Bash", "command": "go test ./internal/auth/... -run TestLogin", "reason": "跑登录相关的测试"]]]]]],
         ["sessionId": "s2", "provider": "codex", "directory": directory, "approvalMode": "ask",
          "task": ["taskId": "k1", "title": "复核连接池的结论", "status": "running", "provider": "codex", "model": "gpt-6.3-astra",
                   "directory": directory, "sessionId": "s2", "parentSessionId": "s1", "parentProvider": "claude", "reported": false],
          "turn": ["turnId": "t2", "prompt": "复核", "transcript": ["parts": [[String: Any]]()]]]]
    }

    static let question: [String: Any] = ["approvalId": "q1", "request": ["kind": "question", "params": ["questions": [
        ["id": "c", "question": "连接池上限调到多少？", "options": [
            ["label": "20", "description": "够现在的高峰用"], ["label": "50", "description": "留足余量，数据库要多开连接"]]]]]]]
}
