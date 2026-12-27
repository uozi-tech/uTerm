import Foundation
import XCTest
@testable import uTerm

/// 假的 `agentd`：socket 另一头，用例照着协议一条条说。不起进程、不花额度。
@MainActor
final class FakeAgentd {
    private(set) var requests: [[String: Any]] = []
    private var socket: AgentdSocket?
    private var sequence = 0
    /// 收到会话、发话、取消、审批的请求就答应；要拒绝的用例关掉它自己答。
    var answersRequests = true
    var build = 0
    /// 被请去让位时怎么变；nil = 说还有活在跑。
    var onRetire: ((FakeAgentd) -> Void)?
    var capabilities = [AgentdWire.hostToolsCapability, "antigravity"]
    private(set) var isDisconnected = false
    private(set) var connections = 0

    var methods: [String] { requests.compactMap { $0["method"] as? String } }

    func params(_ method: String) -> [String: Any]? {
        requests.last { $0["method"] as? String == method }?["params"] as? [String: Any]
    }

    /// 给 `AgentdHost` 的那一头。
    func connect(ready: Bool = true) throws -> AgentdSocket {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        let mine = AgentdSocket(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true))
        socket = mine
        sequence = 0
        isDisconnected = false
        connections += 1
        Task { [weak self] in
            var splitter = AgentdLineSplitter()
            while let chunk = await mine.read() {
                for line in (try? splitter.append(chunk)) ?? [] { self?.received(line) }
            }
            self?.isDisconnected = true
        }
        if ready { send("ready", data: ["build": build, "capabilities": capabilities]) }
        return AgentdSocket(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
    }

    /// 它手上已有的会话（`session.list` / `session.get` 答的）。
    var states: [[String: Any]] = []
    var models: [[String: Any]] = []
    /// `approval.defaults` 怎么答；nil = 说不出来。
    var approvalDefault: String?
    /// `model.defaults` 怎么答；nil = 问不到。
    var modelDefault: (([String: Any]) -> [String: Any]?)?
    private var opened = 0
    /// 收到的附件：编号 → 内容、名字。
    private(set) var files: [String: Data] = [:]
    private(set) var names: [String: String] = [:]

    private func received(_ line: Data) {
        guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        requests.append(request)
        guard answersRequests else { return }
        let id = request["id"] as? String, params = request["params"] as? [String: Any] ?? [:]
        let session = params["sessionId"] as? String
        switch request["method"] as? String {
        case "session.list":
            send("response", requestID: id, data: ["sessions": states])
        case "session.get":
            send("response", session: session ?? "", requestID: id, data: states.first { $0["sessionId"] as? String == session })
        case "daemon.retire":
            guard let onRetire else {
                return send("error", requestID: id, data: ["code": "invalid_request", "message": "A turn is still running"])
            }
            send("response", requestID: id)
            onRetire(self)
        case "models.list":
            send("response", requestID: id, data: ["models": models])
        case "approval.defaults":
            send("response", requestID: id, data: ["approvalMode": approvalDefault ?? "", "source": approvalDefault == nil ? "unknown" : "builtin"])
        case "model.defaults":
            if let answer = modelDefault?(params) { send("response", requestID: id, data: answer) } else {
                send("error", requestID: id, data: ["code": "model_unavailable", "message": "no answer"])
            }
        case "session.new", "session.resume":
            opened += 1
            send("response", session: "s\(opened)", requestID: id)
        case "attachment.add":
            let file = params["attachmentId"] as? String ?? "f\(files.count + 1)"
            files[file, default: Data()].append(Data(base64Encoded: params["data"] as? String ?? "") ?? Data())
            if let name = params["name"] as? String { names[file] = name }
            send("response", requestID: id, data: ["attachmentId": file, "name": names[file] ?? "", "path": "/data/\(file)/\(names[file] ?? "")"])
        default:
            send("response", session: session ?? "s1", requestID: id)
        }
    }

    func send(_ type: String, session: String = "s1", turn: String = "t1", requestID: String? = nil, data: [String: Any]? = nil,
              skipping: Int = 0, version: Int = 1) {
        sequence += 1 + skipping
        var message: [String: Any] = ["protocolVersion": version, "seq": sequence, "type": type, "sessionId": session, "turnId": turn]
        if let requestID { message["requestId"] = requestID }
        if let data { message["data"] = data }
        sendRaw(try! JSONSerialization.data(withJSONObject: message))
    }

    func sendRaw(_ line: Data) { socket?.send(line) }
    func disconnect() { socket?.close() }

    static func task(_ id: String, session: String, status: String, parent: String = "s1", _ more: [String: Any] = [:]) -> [String: Any] {
        ["taskId": id, "title": "任务 \(id)", "status": status, "provider": "codex", "model": "gpt-6.3-astra", "directory": "/srv/shop",
         "sessionId": session, "parentSessionId": parent, "parentProvider": "claude", "reported": false].merging(more) { $1 }
    }

    static func state(_ id: String, provider: String = "claude", _ more: [String: Any] = [:]) -> [String: Any] {
        ["sessionId": id, "provider": provider, "directory": "/srv/shop", "approvalMode": "ask"].merging(more) { $1 }
    }

    static func text(_ text: String, id: String = "p1") -> [String: Any] { ["id": id, "type": "text", "text": text] }

    static func tool(_ call: [String: Any], id: String = "p2") -> [String: Any] { ["id": id, "type": "tool", "toolCall": call] }
}

/// 等一个条件成立；到点不成立就失败。
@MainActor
func waitFor(_ what: String, within seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line,
             _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else { return XCTFail("没等到：\(what)", file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
