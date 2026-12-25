import XCTest
@testable import uTerm

/// 经远控链路转 `agentd` 的消息：设备还原出来的和原来一样，来不及发的快照只留最新的，流量不随回复长度平方增长。
final class AgentdRelayCodecTests: XCTestCase {
    private func update(_ text: String, session: String = "s1", turn: String = "t1", more: [[String: Any]] = []) -> [String: Any] {
        ["protocolVersion": 1, "seq": 99, "type": "turn.updated", "sessionId": session, "turnId": turn,
         "data": ["parts": more + [["id": "a", "type": "text", "text": text]]]]
    }

    private func drain(_ outbox: inout AgentdRelayOutbox, into expander: inout AgentdRelayExpander, limit: Int = 1_000_000) throws -> [[String: Any]] {
        var messages: [[String: Any]] = []
        while let chunk = outbox.take(limit: limit) {
            for line in try expander.append(chunk) {
                messages.append(try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any]))
            }
        }
        return messages
    }

    private func text(_ message: [String: Any]) -> String? {
        ((message["data"] as? [String: Any])?["parts"] as? [[String: Any]])?.last?["text"] as? String
    }

    func testSnapshotsComeBackWhole() throws {
        var outbox = AgentdRelayOutbox(), expander = AgentdRelayExpander()
        var received: [[String: Any]] = []
        // 多字节的字、转义、变短、换一轮、两个会话交错。
        let texts = ["", "你", "你好 🙂", "你好 🙃", "你好 🙃\n\"引号\" \\ / </a>", "短", "短 e\u{301}", "完全不同的一段"]
        for (index, value) in texts.enumerated() {
            outbox.push(update(value, turn: index < 5 ? "t1" : "t2"))
            outbox.push(update(value + "!", session: "s2", more: [["id": "x", "type": "text", "text": String(repeating: "旧", count: index)]]))
            received += try drain(&outbox, into: &expander, limit: 7)
        }
        XCTAssertEqual(received.filter { $0["sessionId"] as? String == "s1" }.map(text), texts)
        XCTAssertEqual(received.filter { $0["sessionId"] as? String == "s2" }.map(text), texts.map { $0 + "!" })
        XCTAssertEqual(received.compactMap { $0["seq"] as? Int }, Array(1...received.count), "序号按发出去的重新编")
        // 还原出来的就是 `agentd` 的消息，设备照常解。
        var decoder = AgentdWire.Decoder()
        for message in received { _ = try decoder.decode(JSONSerialization.data(withJSONObject: message)) }
    }

    func testOnlyTheLatestSnapshotWaitsAndNothingElseIsDropped() throws {
        var outbox = AgentdRelayOutbox(), expander = AgentdRelayExpander()
        outbox.push(update("1"))
        XCTAssertFalse(outbox.isUrgent)
        outbox.push(["type": "approval.requested", "sessionId": "s1", "data": ["approvalId": "p"]])
        XCTAssertTrue(outbox.isUrgent)
        for index in 2...50 { outbox.push(update("\(index)")) }
        outbox.push(update("新一轮", turn: "t2"))
        let messages = try drain(&outbox, into: &expander)
        XCTAssertEqual(messages.map { $0["type"] as? String }, ["turn.updated", "approval.requested", "turn.updated"])
        XCTAssertEqual(messages.compactMap(text), ["50", "新一轮"])
    }

    func testAGrowingReplySendsOnlyWhatWasAdded() throws {
        var outbox = AgentdRelayOutbox(), expander = AgentdRelayExpander()
        let done: [[String: Any]] = (0..<40).map { ["id": "p\($0)", "type": "text", "text": String(repeating: "以前的内容", count: 200)] }
        var sent = 0, full = 0, reply = "", last: [String: Any] = [:]
        for index in 0..<300 {
            reply += "第 \(index) 个字，"
            let message = update(reply, more: done)
            full += try JSONSerialization.data(withJSONObject: message).count
            outbox.push(message)
            while let chunk = outbox.take() {
                sent += chunk.count
                for line in try expander.append(chunk) { last = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any]) }
            }
        }
        XCTAssertEqual(text(last), reply)
        print("[agent-relay] 300 份快照：原样 \(full / 1024) KB，补丁 \(sent / 1024) KB")
        XCTAssertLessThan(sent, full / 50)
    }

    func testABrokenStreamIsAnError() throws {
        var expander = AgentdRelayExpander()
        XCTAssertThrowsError(try expander.append(Data("Xwhat\n".utf8)))
        XCTAssertThrowsError(try expander.append(Data(#"P{"h":{},"s":"s1","p":5,"x":0,"m":""}"#.utf8 + [0x0A])), "没有上一份可接")
    }
}
