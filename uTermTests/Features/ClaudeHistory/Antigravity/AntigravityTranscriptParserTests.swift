import XCTest
@testable import uTerm

/// 一行 Antigravity 记录 → 条目。内容全是编的。
@MainActor
final class AntigravityTranscriptParserTests: XCTestCase {
    private typealias F = AntigravityFixture

    private func kinds(_ line: String, encodedArgs: Bool = false) -> [AgentTranscriptItem.Kind] {
        AntigravityTranscriptParser.items(fromJSON: Data(line.utf8), idPrefix: "7", encodedArgs: encodedArgs).map(\.kind)
    }

    func testUserInputKeepsOnlyTheRequest() {
        let items = AntigravityTranscriptParser.items(fromJSON: Data(F.userInput(3, "帮我看看 **这个** 文件").utf8), idPrefix: "120")
        XCTAssertEqual(items.map(\.kind), [.userText("帮我看看 **这个** 文件")])
        XCTAssertEqual(items.first?.id, "120.0")
        XCTAssertEqual(items.first?.timestamp, ClaudeTimestamp.parse(F.time(3)))
        XCTAssertEqual(items.first?.role, .user)
    }

    func testSettingsChangeBecomesOneShortNotice() {
        let change = "The user changed setting `Model Selection` from Model A to Model B. No need to comment on this change if the user doesn't ask about it."
        XCTAssertEqual(kinds(F.userInput(0, "继续", settingsChange: change)), [
            .userText("继续"),
            .notice("The user changed setting `Model Selection` from Model A to Model B."),
        ])
        // 只换了设置、没说话的那一步只剩通知。
        let line = F.userInput(0, "", settingsChange: change)
        XCTAssertEqual(kinds(line).count, 1)
    }

    func testUserInputWithoutRequestTagFallsBackToTheRest() {
        let line = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-20T10:00:00Z","content":"<ADDITIONAL_METADATA>\nx\n</ADDITIONAL_METADATA>\n老格式的一句话"}"#
        XCTAssertEqual(kinds(line), [.userText("老格式的一句话")])
    }

    func testPlannerStepOrdersThinkingAnswerAndCalls() {
        let line = F.planner(5, thinking: "想一想", content: "这是回答",
                             calls: [F.command("make test"), F.readFile("/home/user/projects/demo/b.swift")])
        let items = AntigravityTranscriptParser.items(fromJSON: Data(line.utf8), idPrefix: "9")
        // 最后一条是这一步的用量（不画），放在最后，前面几条的 ID 不变。
        XCTAssertEqual(items.map(\.id), ["9.0", "9.1", "9.2", "9.3", "9.4"])
        guard items.count == 5 else { return XCTFail() }
        XCTAssertEqual(items[4].kind, .usage(AgentTurnUsage(model: "test-model", contextTokens: 10, outputTokens: 5)))
        XCTAssertEqual(items[0].kind, .thinking(AgentClippedText("想一想", limit: 100)))
        XCTAssertEqual(items[1].kind, .assistantText("这是回答"))
        // 第 5 步的第 0、1 个调用，结果在第 6、7 步。
        XCTAssertEqual(items[2].kind, .toolCall(AgentToolCall(toolUseID: "step-6", name: "run_command", summary: "make test", result: nil,
                                                              caption: "run a thing")))
        XCTAssertEqual(items[3].kind, .toolCall(AgentToolCall(toolUseID: "step-7", name: "read_file",
                                                              summary: "/home/user/projects/demo/b.swift", result: nil)))
    }

    func testResultsAttachToTheirCallsByStep() {
        let lines = F.conversation("看一下")
        var items: [AgentTranscriptItem] = []
        var offset = 0
        for line in lines {
            items += AntigravityTranscriptParser.items(fromJSON: Data(line.utf8), idPrefix: String(offset))
            offset += line.utf8.count + 1
        }
        let assembled = AgentTranscriptAssembler.attachResults(items)
        let calls = assembled.compactMap { item -> AgentToolCall? in
            if case .toolCall(let call) = item.kind { return call }
            return nil
        }
        XCTAssertEqual(calls.map(\.name), ["read_file", "run_command"])
        // 结果开头的起止时间、退出码为 0 的那句与「Command output:」不显示。
        XCTAssertEqual(calls.map { $0.result?.content.text }, ["Showing lines 1-2 of 2\n1: alpha\n2: beta", "file.txt"])
        XCTAssertFalse(assembled.contains { if case .toolResult = $0.kind { return true } else { return false } })
        XCTAssertEqual(assembled.last(where: \.isDisplayed)?.kind, .assistantText("做完了"))
    }

    func testFailedAndInvalidResultsAreErrors() {
        guard case .toolResult(let failed) = kinds(F.generic(4, "Encountered error in step execution: file does not exist",
                                                             status: "ERROR")).first else { return XCTFail() }
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(failed.toolUseID, "step-4")
        XCTAssertEqual(failed.content.text, "Encountered error in step execution: file does not exist")

        guard case .toolResult(let invalid) = kinds(F.generic(4, "", status: "INVALID", error: "bad arguments")).first
        else { return XCTFail() }
        XCTAssertTrue(invalid.isError)
        XCTAssertEqual(invalid.content.text, "bad arguments")

        guard case .toolResult(let running) = kinds(F.generic(4, "Tool is running as a background task", status: "RUNNING",
                                                              media: 2)).first else { return XCTFail() }
        XCTAssertFalse(running.isError)
        XCTAssertEqual(running.imageCount, 2)
    }

    func testSystemInjectedStepsBecomeNotices() {
        XCTAssertEqual(kinds(F.systemMessage(8, "后台任务结束了\n退出码 0")), [.notice("后台任务结束了 退出码 0")])
        XCTAssertEqual(kinds(F.errorMessage(9, "API error (attempt 1): request failed")),
                       [.notice("API error (attempt 1): request failed")])
        guard case .compactSummary(let summary) = kinds(F.checkpoint(10, "# Resuming from a compaction\n前面做了这些")).first
        else { return XCTFail() }
        XCTAssertEqual(summary.text, "# Resuming from a compaction\n前面做了这些")
    }

    func testBadAndUnknownLinesAreSkipped() {
        XCTAssertEqual(kinds("{not json"), [])
        XCTAssertEqual(kinds(""), [])
        XCTAssertEqual(kinds(#"{"step_index":1,"source":"MODEL","type":"SOMETHING_NEW","status":"DONE","created_at":"2026-11-20T10:00:00Z"}"#), [])
        XCTAssertEqual(kinds(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-20T10:00:00Z","model":"m"}"#), [])
        // 坏行夹在中间不影响别的行（按行解析）。
        XCTAssertEqual(kinds(#"["array"]"#), [])
    }

    func testOversizedLineOnlyNeedsItsHead() {
        let line = ClaudeReverseLineScanner.Line(offset: 300, length: 9_000_000,
                                                 bytes: Data(F.generic(3, "x").utf8.prefix(200)), isTruncated: true)
        XCTAssertEqual(AntigravityTranscriptParser.items(from: line).map(\.kind), [.oversized(bytes: 9_000_000)])
        // 不显示的类型就算很大也不占位。
        let hidden = ClaudeReverseLineScanner.Line(offset: 0, length: 9_000_000,
                                                   bytes: Data(#"{"step_index":1,"source":"MODEL","type":"OTHER""#.utf8),
                                                   isTruncated: true)
        XCTAssertEqual(AntigravityTranscriptParser.items(from: hidden), [])
    }

    /// `transcript.jsonl`（删节版）里参数的值又编过一次 JSON。
    func testEncodedArgsFromTheShortTranscript() {
        let line = F.planner(2, calls: [("run_command", #"{"CommandLine":"\"git status\"","WaitMsBeforeAsync":"500"}"#)])
        guard case .toolCall(let call) = kinds(line, encodedArgs: true).first else { return XCTFail() }
        XCTAssertEqual(call.summary, "git status")
        guard case .toolCall(let raw) = kinds(line).first else { return XCTFail() }
        XCTAssertEqual(raw.summary, "\"git status\"")
    }

    func testToolSummaryFallbacks() {
        XCTAssertEqual(AntigravityToolSummary.summary(name: "search_web", args: ["query": "swift actors"]), "swift actors")
        XCTAssertEqual(AntigravityToolSummary.summary(name: "view_file", args: ["AbsolutePath": "/a/b"]), "/a/b")
        XCTAssertEqual(AntigravityToolSummary.summary(name: "ask_question",
                                                      args: ["questions": [["question": "选哪个？\n第二行", "options": ["a"]]]]),
                       "选哪个？ 第二行")
        XCTAssertEqual(AntigravityToolSummary.summary(name: "update_steps", args: ["Count": 3]), #"{"Count":3}"#)
        XCTAssertEqual(AntigravityToolSummary.summary(name: "noop", args: [:]), "")
    }

    /// 命令结果里写给模型的话去掉，只给输出（2026-12-11 用户报「工具调用的原始输出都出来」）。
    func testCommandResultBoilerplateIsStripped() {
        let strip = AntigravityTranscriptParser.stripResultHeader
        XCTAssertEqual(strip("Created At: x\nCompleted At: y\nCommand exited with code 0.\n\nCommand output:\na\r\nb"), "a\nb")
        XCTAssertEqual(strip("Command exited with code 2.\n\nCommand output:\nboom"), "Command exited with code 2.\n\nboom",
                       "非零退出码留着")
        XCTAssertEqual(strip("Command exited with code 0.\n\nCommand output:\n"), "")
        XCTAssertEqual(strip("The tool's output was truncated due to being too long. You can find the full output in a file at "
                             + "file:///x/output.txt.\n\nHere is a preview with the middle of the output truncated:\n"
                             + "Command exited with code 0.\n\nCommand output:\nhead\n...\ntail"), "head\n...\ntail")
    }

    /// 系统消息里贴着的整段后台输出、写给模型的叮嘱：只留给人看的一句，或者不显示。
    func testSystemMessagesBecomeOneFriendlyLine() {
        let notice = AntigravityTranscriptParser.friendlyNotice
        XCTAssertEqual(notice("Task id \"a/task-1\" finished with result:\nCommand exited with code 0.\n\nCommand output:\nok"),
                       AgentHistoryText.backgroundTaskFinished)
        XCTAssertEqual(notice("Task id \"a/task-1\" finished with result:\nCommand exited with code 65.\n…"),
                       AgentHistoryText.backgroundTaskFailed(65))
        XCTAssertEqual(notice("Background command is still running after 120s: make test-fast\ncd ..\n"),
                       AgentHistoryText.backgroundCommandRunning(seconds: 120, command: "make test-fast cd .."))
        XCTAssertNil(notice("Reminder: work efficiently. In this turn, issue in parallel every independent search"))
        XCTAssertNil(notice("[BROWSER_HOST_FACTS subagent=x] Host-observed facts."))
        XCTAssertEqual(notice("[Notice] All your subagents have been stopped."), "All your subagents have been stopped.")
    }

    /// `update_steps`：折起来是做到第几步，展开是清单，不是 JSON；`toolSummary` 当这一步的说明。
    func testPlanAndCaption() {
        let line = F.planner(2, calls: [
            ("update_steps", #"{"steps":[{"status":"done","title":"改配置"},{"status":"in_progress","title":"部署"},{"status":"pending","title":"核验"}]}"#),
            ("run_command", #"{"CommandLine":"make a &&\nmake b","toolSummary":"编两个目标"}"#),
        ])
        let calls = kinds(line).compactMap { kind -> AgentToolCall? in
            if case .toolCall(let call) = kind { return call } else { return nil }
        }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].summary, "1/3 · 部署")
        XCTAssertEqual(calls[0].input, "✓ 改配置\n▸ 部署\n○ 核验")
        XCTAssertEqual(calls[1].caption, "编两个目标")
        XCTAssertEqual(calls[1].input, "make a &&\nmake b")
    }

    func testResultHeaderStripping() {
        XCTAssertEqual(AntigravityTranscriptParser.stripResultHeader("Created At: x\nCompleted At: y\nCreated At: x\nCompleted At: y\nOK"), "OK")
        XCTAssertEqual(AntigravityTranscriptParser.stripResultHeader("no header\nCreated At: x"), "no header\nCreated At: x")
    }
}
