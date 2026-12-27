import XCTest
@testable import uTerm

/// 后台命令、工作流的标签：从会话记录里找命令和输出文件，读末尾一段，遮住像密钥的。
@MainActor
final class AgentRunOutputTests: XCTestCase {
    private let provider = MockSFTP(tree: [:])
    private let output = "/tmp/claude/tasks/b1.output", path = "/home/me/session.jsonl"

    private func line(_ object: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }

    /// 一份记录：派出 `b1`，后面跟着 `padding` 行别的；输出文件没给就按约定的位置。
    private func record(padding: Int = 3, output: String? = nil) async throws {
        let file = output ?? self.output, result = ["backgroundTaskId": "b1", "backgroundOutputPath": file]
        var lines = [
            try line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "TOKEN=abcdef123456 ./sentinel.sh\nsleep 1"]]]]]),
            try line(["type": "user", "toolUseResult": result, "message": ["content": [["type": "tool_result", "tool_use_id": "toolu_1", "content": "Command running in background with ID: b1. Output is being written to: \(file). You will"]]]]),
        ]
        for index in 0..<padding { lines.append(try line(["type": "user", "message": ["content": "第 \(index) 句，提到 b1"], "pad": String(repeating: "x", count: 900)])) }
        try await provider.write(path, data: Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    func testFindsTheCommandAndItsOutputAcrossChunks() async throws {
        try await record(padding: 3000)
        let found = try await AgentRunLaunch.find(runID: "b1", in: path, provider: provider)
        XCTAssertEqual(found?.command, "TOKEN=abcdef123456 ./sentinel.sh\nsleep 1")
        XCTAssertEqual(found?.outputPath, output)
        let missing = try await AgentRunLaunch.find(runID: "b2", in: path, provider: provider)
        XCTAssertNil(missing)
    }

    /// 记录里写着别的文件时不去读。
    func testOnlyReadsTheTasksOwnOutput() async throws {
        try await record(output: "/etc/passwd")
        let found = try await AgentRunLaunch.find(runID: "b1", in: path, provider: provider)
        XCTAssertNotNil(found?.command)
        XCTAssertNil(found?.outputPath)
        XCTAssertFalse(AgentRunLaunch.isOutput("/a/../tasks/b1.output", of: "b1"))
    }

    func testFollowsTheOutput() async throws {
        try await record()
        try await provider.write(output, data: Data())
        let model = AgentRunOutputModel()
        let task = Task { [path, provider] in await model.follow(runID: "b1", isActive: true, tool: .claude, path: path, provider: provider, interval: .milliseconds(20)) }
        defer { task.cancel() }
        await waitFor("空的") { model.output == .empty }
        XCTAssertEqual(model.command?.text, "TOKEN=\(AgentSecretMask.mask) ./sentinel.sh\nsleep 1")
        try await provider.write(output, data: Data("一\n\u{1B}[32m二\u{1B}[0m\n10%\r90%\n".utf8))
        await waitFor("有了") { model.output == .text("一\n二\n90%", isClipped: false) }
        await provider.setStatError(CocoaError(.fileNoSuchFile))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(model.output, .text("一\n二\n90%", isClipped: false), "文件清理掉了：读到过的留着")
    }

    func testSaysWhyThereIsNothing() async throws {
        try await record()
        let model = AgentRunOutputModel()
        await model.follow(runID: "b1", isActive: false, tool: .claude, path: path, provider: provider)
        guard case .unavailable(let gone) = model.output else { return XCTFail() }
        await model.follow(runID: "b9", isActive: false, tool: .claude, path: path, provider: provider)
        guard case .unavailable(let unknown) = model.output else { return XCTFail() }
        await model.follow(runID: "b9", isActive: false, tool: .codex, path: nil, provider: nil)
        guard case .unavailable(let codex) = model.output else { return XCTFail() }
        XCTAssertEqual(Set([gone, unknown, codex]).count, 3)
        XCTAssertTrue(codex.contains(AgentHistoryTool.codex.displayName))
    }

    /// 用真实的记录核对格式，缺省跳过：`TEST_RUNNER_UTERM_RUN_RECORD=<记录>:<编号>,…`。只打印找没找到，不打印内容。
    func testRealRecords() async throws {
        guard let list = ProcessInfo.processInfo.environment["UTERM_RUN_RECORD"], !list.isEmpty else { throw XCTSkip("没给记录") }
        for pair in list.split(separator: ",") {
            let parts = pair.split(separator: ":").map(String.init), model = AgentRunOutputModel(), start = ContinuousClock.now
            await model.follow(runID: parts[1], isActive: false, tool: .claude, path: parts[0], provider: RemoteMacFileProvider.localShellAgent())
            let output = switch model.output { case .loading: "没读" case .empty: "还没有输出" case .text(let text, let isClipped): "\(text.count) 字 截断 \(isClipped)" case .unavailable: "拿不到" }
            print("[run-record] \(parts[1]) 命令 \(model.command?.text.count ?? -1) 字，输出：\(output)，\(ContinuousClock.now - start)")
        }
    }

    /// 工作流派出时不说输出在哪，做完的通知里才有。
    func testAWorkflowsOutputComesFromItsNotice() async throws {
        let lines = [
            try line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "toolu_2", "name": "Workflow", "input": ["script": "export const meta = {}"]]]]]),
            try line(["type": "user", "toolUseResult": ["taskId": "b1", "taskType": "local_workflow"], "message": ["content": [["type": "tool_result", "tool_use_id": "toolu_2", "content": "Workflow launched"]]]]),
        ]
        try await provider.write(path, data: Data(lines.joined(separator: "\n").utf8))
        let model = AgentRunOutputModel(), task = Task { [path, provider] in await model.follow(runID: "b1", isActive: true, tool: .claude, path: path, provider: provider, interval: .milliseconds(10)) }
        await waitFor("还没做完") { model.output == .empty }
        task.cancel()
        await task.value
        let notice = "<task-notification>\n<task-id>b1</task-id>\n<output-file>\(output)</output-file>\n</task-notification>"
        try await provider.write(path, data: Data((lines + [try line(["type": "user", "message": ["content": notice]])]).joined(separator: "\n").replacingOccurrences(of: "\\/", with: "/").utf8))
        try await provider.write(output, data: Data(#"{"result":"好了"}"#.utf8))
        await model.follow(runID: "b1", isActive: false, tool: .claude, path: path, provider: provider)
        XCTAssertEqual(model.output, .text("好了", isClipped: false))
        XCTAssertEqual(model.command?.text, "export const meta = {}")
    }

    func testAWorkflowShowsItsResult() {
        XCTAssertEqual(AgentRunOutputText.workflow(Data(#"{"summary":"s","logs":["开始"],"result":["ok",1],"workflowProgress":[{"type":"x"}]}"#.utf8)), "开始\n[\n  \"ok\",\n  1\n]")
        XCTAssertNil(AgentRunOutputText.workflow(Data("not json".utf8)))
    }

    func testLongOutputKeepsTheEnd() {
        let long = (1...500).map(String.init).joined(separator: "\n")
        let shown = AgentRunOutputText.tail(Data(long.utf8), isWhole: true)
        XCTAssertTrue(shown.isClipped)
        XCTAssertEqual(shown.text.split(separator: "\n").count, AgentRunOutputText.lines)
        XCTAssertTrue(shown.text.hasSuffix("\n500"))
        XCTAssertEqual(AgentRunOutputText.tail(Data("半截\n整行".utf8), isWhole: false).text, "整行")
    }

    func testSecretsAreMasked() {
        let mask = AgentSecretMask.mask
        for (text, shown) in [
            ("curl -H 'Authorization: Bearer abcdefgh12345678'", "curl -H 'Authorization: Bearer \(mask)'"),
            ("export API_KEY=\"a b c\"", "export API_KEY=\(mask)"),
            (#"{"token": "abc123"}"#, #"{"token": "# + mask + "}"),
            ("mysql --password hunter2 -u root", "mysql --password \(mask) -u root"),
            ("git clone https://me:pw1234@host/x", "git clone https://me:\(mask)@host/x"),
            ("ghp_abcdefghijklmnop1234", "ghp_" + mask),
            ("-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n后面", mask + "\n后面"),
        ] { XCTAssertEqual(AgentSecretMask.mask(text), shown) }
        for text in ["echo $TOKEN", "TOKEN=$OTHER run", "gh run watch 123 --exit-status", "token 用量 12000", "sleep 50; echo ok > cmd.txt", "tokenizer.py --max 5"] {
            XCTAssertEqual(AgentSecretMask.mask(text), text)
        }
    }
}
