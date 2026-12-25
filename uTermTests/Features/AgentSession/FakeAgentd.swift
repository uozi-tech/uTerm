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
    private(set) var isDisconnected = false
    private(set) var connections = 0

    var methods: [String] { requests.compactMap { $0["method"] as? String } }

    func params(_ method: String) -> [String: Any]? {
        requests.last { $0["method"] as? String == method }?["params"] as? [String: Any]
    }

    /// 给 `AgentdSession` 的那一头。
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
        if ready { send("ready") }
        return AgentdSocket(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
    }

    private func received(_ line: Data) {
        guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        requests.append(request)
        if answersRequests { send("response", requestID: request["id"] as? String) }
    }

    func send(_ type: String, requestID: String? = nil, data: [String: Any]? = nil, skipping: Int = 0, version: Int = 1) {
        sequence += 1 + skipping
        var message: [String: Any] = ["protocolVersion": version, "seq": sequence, "type": type, "sessionId": "s1", "turnId": "t1"]
        if let requestID { message["requestId"] = requestID }
        if let data { message["data"] = data }
        sendRaw(try! JSONSerialization.data(withJSONObject: message))
    }

    func sendRaw(_ line: Data) { socket?.send(line) }
    func disconnect() { socket?.close() }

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
