import XCTest
@testable import uTerm

/// `agentd` 的线格式与快照换成记录条目。消息的样子取自真的 Claude Code 与 Codex 跑出来的。
@MainActor
final class AgentdWireTests: XCTestCase {
    private func line(_ json: String) -> Data { Data(json.utf8) }

    func testRejectsOtherVersionsAndGaps() throws {
        var decoder = AgentdWire.Decoder()
        XCTAssertEqual(try decoder.decode(line(#"{"protocolVersion":1,"seq":1,"type":"ready"}"#)), .ready)
        XCTAssertEqual(try decoder.decode(line(#"{"protocolVersion":1,"seq":2,"type":"something.new","data":{"a":1}}"#)),
                       .unknown("something.new"), "新版本加的消息跳过，不断开")
        XCTAssertThrowsError(try decoder.decode(line(#"{"protocolVersion":1,"seq":4,"type":"ready"}"#))) {
            XCTAssertEqual($0 as? AgentdWire.Failure, .lostMessages(expected: 3, got: 4))
        }
        var other = AgentdWire.Decoder()
        XCTAssertThrowsError(try other.decode(line(#"{"protocolVersion":2,"seq":1,"type":"ready"}"#))) {
            XCTAssertEqual($0 as? AgentdWire.Failure, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try other.decode(line("not json"))) { XCTAssertEqual($0 as? AgentdWire.Failure, .malformed) }
    }

    func testSplitsLinesAcrossChunks() throws {
        var splitter = AgentdLineSplitter()
        XCTAssertEqual(try splitter.append(Data("ab".utf8)), [])
        XCTAssertEqual(try splitter.append(Data("c\n\nde\nf".utf8)).map { String(decoding: $0, as: UTF8.self) }, ["abc", "de"])
        XCTAssertEqual(try splitter.append(Data("\n".utf8)).map { String(decoding: $0, as: UTF8.self) }, ["f"])
    }

    func testRequestShape() throws {
        let data = try AgentdWire.request(id: "7", method: "turn.send", params: ["sessionId": "s", "prompt": "多行\n文字"])
        XCTAssertFalse(data.contains(0x0A), "一条请求一行")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["protocolVersion"] as? Int, 1)
        XCTAssertEqual((object["params"] as? [String: Any])?["prompt"] as? String, "多行\n文字")
    }

    // MARK: 审批

    private func approval(_ request: [String: Any]) throws -> AgentdApproval {
        try XCTUnwrap(AgentdApproval(json: ["approvalId": "a1", "request": request]))
    }

    func testApprovals() throws {
        let claude = try approval(["kind": "approval", "method": "tool/requestApproval",
                                   "params": ["details": "/tmp/hello.txt", "provider": "claude", "tool": "Write"]])
        XCTAssertEqual(claude, AgentdApproval(id: "a1", kind: .tool, toolName: "Write", detail: "/tmp/hello.txt"))
        XCTAssertEqual(claude.response(allow: true) as? [String: String], ["decision": "accept"])
        XCTAssertEqual(claude.response(allow: false) as? [String: String], ["decision": "decline"])

        let file = try approval(["kind": "approval", "method": "item/fileChange/requestApproval",
                                 "params": ["itemId": "exec-1", "grantRoot": NSNull(), "reason": NSNull()]])
        XCTAssertEqual(file, AgentdApproval(id: "a1", kind: .tool, toolName: "Edit", detail: "", toolItemID: "exec-1"))

        let command = try approval(["kind": "approval", "method": "item/commandExecution/requestApproval",
                                    "params": ["itemId": "exec-2", "command": "rm -rf build", "reason": "清理"]])
        XCTAssertEqual(command.toolName, "Bash")
        XCTAssertEqual(command.detail, "rm -rf build")
        XCTAssertEqual(command.reason, "清理")

        let plan = try approval(["kind": "plan_confirmation", "method": "ExitPlanMode", "params": ["plan": "1. 改"]])
        XCTAssertEqual(plan.kind, .plan)
        XCTAssertEqual(plan.detail, "1. 改")

        let question = try approval(["kind": "question", "method": "item/tool/requestUserInput",
                                     "params": ["questions": [["question": "用哪个？"], ["question": "要测试吗？"]]]])
        XCTAssertEqual(question.detail, "用哪个？\n要测试吗？")
        XCTAssertEqual(Array(question.response(allow: true).keys), ["answers"], "这里不能替用户选答案")
    }

    /// 给权限的请求：允许时原样给回它要的、只管这一轮；拒绝时什么都不给。
    func testPermissionGrantIsScopedToTheTurn() throws {
        let request = try approval(["kind": "approval", "method": "item/permissions/requestApproval",
                                    "params": ["permissions": ["network": ["enabled": true]]]])
        let allowed = request.response(allow: true)
        XCTAssertEqual(allowed["scope"] as? String, "turn")
        XCTAssertEqual((allowed["permissions"] as? [String: [String: Bool]])?["network"], ["enabled": true])
        XCTAssertEqual((request.response(allow: false)["permissions"] as? [String: Any])?.count, 0)
    }

    // MARK: 快照

    private func transcript(_ parts: [[String: Any]]) -> AgentdTranscript { AgentdTranscript(json: ["parts": parts]) }

    private func call(_ transcript: AgentdTranscript, file: StaticString = #filePath, line: UInt = #line) throws -> AgentToolCall {
        guard case .toolCall(let call)? = transcript.items.first?.kind else {
            XCTFail("不是工具调用：\(transcript.items)", file: file, line: line)
            throw XCTSkip()
        }
        return call
    }

    func testKeepsExecutionOrder() {
        let result = transcript([
            FakeAgentd.text("先写文件", id: "a"),
            ["id": "b", "type": "reasoning", "toolCall": ["output": "想一想"]],
            FakeAgentd.tool(["id": "x", "name": "Write", "status": "completed", "input": ["file_path": "/tmp/a.txt"],
                             "output": "File created"], id: "c"),
            FakeAgentd.text("写好了", id: "d"),
        ])
        XCTAssertEqual(result.items.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(result.items[1].kind, .thinking(AgentClippedText(text: "想一想", totalCount: 3)))
        XCTAssertEqual(result.toolTargets, ["x": "/tmp/a.txt"])
    }

    func testCodexFileChangeShowsPathAndDiff() throws {
        let call = try call(transcript([FakeAgentd.tool([
            "id": "exec-1", "category": "edit", "name": "File changes", "status": "completed", "command": "/tmp/hello.txt",
            "output": "hi\n", "fileChanges": [["path": "/tmp/hello.txt", "kind": "add", "diff": "+hi"]],
        ])]))
        XCTAssertEqual(AgentToolPresentation(call).kind, .edit)
        XCTAssertEqual(AgentToolPresentation(call).target, "hello.txt")
        XCTAssertEqual(call.result?.content.text, "+hi")
    }

    func testRunningAndFailedCommands() throws {
        let running = try call(transcript([FakeAgentd.tool(["id": "1", "name": "Bash", "status": "running", "command": "sleep 5"])]))
        XCTAssertNil(running.result, "还在跑：没有结果")
        let failed = try call(transcript([FakeAgentd.tool(["id": "1", "name": "Bash", "status": "completed", "command": "false",
                                                           "input": ["description": "故意失败"], "exitCode": 3])]))
        XCTAssertEqual(failed.result?.isError, true, "退出码不是 0")
        XCTAssertEqual(failed.caption, "故意失败")
        XCTAssertTrue(try XCTUnwrap(failed.errorLabel).contains("3"))
        let denied = try call(transcript([FakeAgentd.tool(["id": "1", "name": "Bash", "status": "denied", "command": "x"])]))
        XCTAssertTrue(denied.isSkipped)
    }

    func testHidesSubagentCallsAndHarmlessNotices() {
        let notice: [String: Any] = ["id": "w", "name": "Codex notice", "visibility": "system", "output": "实验功能已开启"]
        XCTAssertEqual(transcript([
            FakeAgentd.tool(notice.merging(["status": "completed"]) { $1 }),
            FakeAgentd.tool(["id": "1", "name": "Read", "status": "completed", "parentId": "task"]),
        ]).items, [])
        guard case .status(let line)? = transcript([FakeAgentd.tool(notice.merging(["status": "failed"]) { $1 })]).items.first?.kind else {
            return XCTFail("出错的提示要说")
        }
        XCTAssertTrue(line.isError)
    }
}
