import XCTest
@testable import uTerm

/// `agentd` 的线格式与快照换成记录条目。消息的样子取自真的 Claude Code 与 Codex 跑出来的。
@MainActor
final class AgentdWireTests: XCTestCase {
    /// 没有登录：说清楚在哪台机器上怎么登录；经 SSH 在 Mac 上的多说一句钥匙串。
    func testMissingLoginSaysHowToSignIn() {
        func result(_ error: [String: Any]) -> AgentdTurnResult? { AgentdTurnResult(json: ["status": "failed", "error": error]) }
        let local = result(["code": "run.provider_not_signed_in", "message": "Not logged in"])
        XCTAssertEqual(local?.isSignedOut, true)
        XCTAssertEqual(local?.isKeychainOutOfReach, false)
        let remote = result(["code": "run.provider_not_signed_in", "message": "Not logged in", "sshKeychain": true])
        XCTAssertEqual(remote?.isKeychainOutOfReach, true)
        XCTAssertEqual(result(["code": "internal.error", "message": "x", "sshKeychain": true])?.isSignedOut, false)
        for (tool, command) in [(AgentHistoryTool.claude, "claude auth login"), (.codex, "codex login"), (.antigravity, "agy login")] {
            XCTAssertTrue(AgentSessionText.signedOut(tool, keychainOutOfReach: true).contains(command))
            XCTAssertTrue(AgentSessionText.signedOut(tool, keychainOutOfReach: false).contains(command))
        }
    }

    /// Antigravity 把「其他」也列成一个选项：界面上本来就能自己写。
    func testQuestionLeavesOutThePlaceholderOption() {
        let question = AgentdApproval.Question(json: ["question": "哪种颜色？", "options": [
            ["label": "red"], ["label": "blue"], ["label": "Other", "isOther": true]]])
        XCTAssertEqual(question?.options.map(\.label), ["red", "blue"])
    }

    private func line(_ json: String) -> Data { Data(json.utf8) }

    func testRejectsOtherVersionsAndGaps() throws {
        var decoder = AgentdWire.Decoder()
        XCTAssertEqual(try decoder.decode(line(#"{"protocolVersion":1,"seq":1,"type":"ready"}"#)).event, .ready(build: 0, capabilities: []))
        XCTAssertEqual(try decoder.decode(line(#"{"protocolVersion":1,"seq":2,"type":"something.new","data":{"a":1}}"#)).event,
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
        XCTAssertEqual(claude.response(.allow) as? [String: String], ["decision": "accept"])
        XCTAssertEqual(claude.response(.deny()) as? [String: String], ["decision": "decline"])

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
        XCTAssertEqual(plan.response(.deny(feedback: "先写测试")) as? [String: String], ["decision": "decline", "feedback": "先写测试"])
        XCTAssertTrue(AgentSessionText.takesFeedback(plan, tool: .claude))
        XCTAssertFalse(AgentSessionText.takesFeedback(claude, tool: .claude), "只有计划能写意见退回")
    }

    /// 「本会话都允许」：对面说了会放行什么才有，并写给用户看。
    func testAllowForSession() throws {
        let once = try approval(["kind": "approval", "params": ["tool": "Bash", "details": "rm x"]])
        XCTAssertNil(AgentSessionText.sessionScope(of: once, tool: .claude, directory: "/tmp"))
        XCTAssertEqual(once.response(.allowForSession) as? [String: String], ["decision": "accept"], "没说会放行什么：只放行这一次")

        let request = try approval(["kind": "approval", "params": ["tool": "Bash", "details": "npm run a"], "session": [#"Bash(npm run \(a\) *)"#, "WebSearch"]])
        XCTAssertEqual(request.response(.allowForSession) as? [String: String], ["decision": "acceptForSession"])
        XCTAssertEqual(request.response(.allow) as? [String: String], ["decision": "accept"])
        let scope = try XCTUnwrap(AgentSessionText.sessionScope(of: request, tool: .claude, directory: "/tmp"))
        XCTAssertTrue(scope.contains(AgentToolPresentation.label(.shell) + " npm run (a) *"), scope)
        XCTAssertTrue(scope.contains(AgentToolPresentation.label(.webSearch)), scope)

        let codex = try approval(["kind": "approval", "method": "item/commandExecution/requestApproval",
                                  "params": ["command": "make(1)"], "session": ["make(1)"]])
        XCTAssertEqual(AgentSessionText.sessionScope(of: codex, tool: .codex, directory: "/tmp")?.contains("make(1)"), true, "Codex 给的是命令原文")

        func described(_ rules: [String]) throws -> String? {
            AgentSessionText.sessionScope(of: try approval(["kind": "approval", "params": ["tool": "Edit", "details": "x"], "session": rules]), tool: .claude, directory: "/work/shop")
        }
        XCTAssertEqual(try described(["Edit(./**)"])?.hasSuffix(AgentToolPresentation.label(.edit) + " /work/shop"), true)
        XCTAssertEqual(try described(["Edit(//srv/data/**)"])?.hasSuffix(AgentToolPresentation.label(.edit) + " /srv/data"), true)
        XCTAssertNil(try described(["Bash(" + String(repeating: "x", count: 500) + ")"]), "写不全：不给选")
    }

    func testRetryProgress() {
        XCTAssertEqual(AgentdRetry(json: ["attempt": 2, "maxAttempts": 10, "delayMs": 500, "reason": "rate_limit"]).text, "2/10 · rate limit")
        XCTAssertEqual(AgentdRetry(json: ["attempt": 1, "reason": "Reconnecting... 1/3"]).text, "Reconnecting... 1/3", "没说共几次：不写第几次")
    }

    func testCodexCommands() {
        XCTAssertEqual(AgentdCommand.suggestions(for: "/", tool: .codex), ["/review", "/compact"])
        XCTAssertEqual(AgentdCommand.suggestions(for: "/re", tool: .codex), ["/review"])
        XCTAssertEqual(AgentdCommand.suggestions(for: "/review", tool: .codex), [])
        XCTAssertEqual(AgentdCommand.suggestions(for: "/", tool: .claude), [])
        XCTAssertTrue(AgentdCommand.isCommand("/review 只看并发", tool: .codex))
        XCTAssertTrue(AgentdCommand.isCommand("/compact", tool: .codex))
        XCTAssertFalse(AgentdCommand.isCommand("/compact 一下", tool: .codex))
        XCTAssertFalse(AgentdCommand.isCommand("/reviewer", tool: .codex))
    }

    func testQuestionsAreAnsweredByID() throws {
        let request = try approval(["kind": "question", "method": "item/tool/requestUserInput", "params": ["questions": [
            ["id": "db", "question": "用哪个？", "header": "数据库", "options": [["label": "SQLite", "description": "本机"], ["label": "Postgres"]]],
            ["question": "测哪些？", "multiSelect": true, "options": [["label": "单测"], ["label": "界面"], ["label": "端到端"]]],
        ]]])
        guard case .question(let questions) = request.kind else { return XCTFail("是提问") }
        XCTAssertEqual(questions.map(\.id), ["db", "测哪些？"], "没给编号的用问题本身")
        XCTAssertEqual(questions[0].options, [.init(label: "SQLite", detail: "本机"), .init(label: "Postgres", detail: nil)])
        XCTAssertEqual(request.detail, "用哪个？\n测哪些？")

        let answers = AgentdApproval.answers(to: questions, selected: ["测哪些？": ["端到端", "单测"]], written: ["db": " DuckDB ", "测哪些？": " "])
        XCTAssertEqual(answers, ["db": ["DuckDB"], "测哪些？": ["单测", "端到端"]], "照选项的先后")
        let response = AgentdApproval.response(answers: answers)["answers"] as? [String: [String: [String]]]
        XCTAssertEqual(response?["db"], ["answers": ["DuckDB"]])
        XCTAssertEqual((request.response(.allow)["answers"] as? [String: Any])?.count, 0, "不能替用户选答案")
        XCTAssertEqual(AgentdApproval.answers(to: questions, selected: [:], written: [:]), [:])
    }

    // MARK: 会话与任务

    func testSessionStates() throws {
        var decoder = AgentdWire.Decoder()
        let message = try decoder.decode(line(#"""
        {"protocolVersion":1,"seq":1,"type":"response","requestId":"2","data":{"sessions":[
          {"sessionId":"s1","provider":"claude","directory":"/a","approvalMode":"auto","nativeSessionId":"n1","dispatch":true,
           "turn":{"turnId":"t1","status":"running","approvals":[{"approvalId":"a1","request":{"kind":"approval","params":{"tool":"Bash"}}}]}},
          {"sessionId":"s2","provider":"codex","directory":"/w","approvalMode":"readonly",
           "task":{"taskId":"x","title":"查","status":"interrupted","provider":"codex","directory":"/a","worktree":"/w","sessionId":"s2",
                   "parentSessionId":"old","parentNativeSessionId":"N1","parentProvider":"claude","reported":false}},
          {"sessionId":"s3","provider":"somebody-else","directory":"/a"}]}}
        """#.replacingOccurrences(of: "\n", with: "")))
        guard case .response("2", let reply) = message.event else { return XCTFail("是答复") }
        XCTAssertEqual(reply.sessions.map(\.id), ["s1", "s2"], "不认识的工具跳过")
        XCTAssertNil(try XCTUnwrap(reply.sessions[0].turn).result, "还在跑")
        XCTAssertEqual(reply.sessions[0].turn?.approvals.map(\.id), ["a1"])
        XCTAssertEqual(reply.sessions[0].options.approvalMode, .auto)
        let task = try XCTUnwrap(reply.sessions[1].task)
        XCTAssertEqual(task.status, .interrupted)
        XCTAssertTrue(task.wasDispatched(by: "n1", tool: .claude), "不分大小写")
        XCTAssertFalse(task.wasDispatched(by: "n1", tool: .codex))
    }

    // MARK: 任务的结果

    func testReportsAreNotShownAsTheUsersWords() {
        let report = "[agentd task report: sent by the host]\n\nTask x: completed\nOutput:\n好了"
        let items = AgentTranscriptAssembler.attachResults([
            .init(id: "1", kind: .userText("开始")), .init(id: "2", kind: .userText(report)),
            .init(id: "3", kind: .userText(report + "\n\n[Message from the user]\n接着做")),
        ])
        XCTAssertEqual(items.map(\.id), ["1", "2.report", "3.report", "3"])
        XCTAssertEqual(items.last?.kind, .userText("接着做"), "用户说的那句留着")
        XCTAssertFalse(items.contains { $0.plainText.contains("Task x") })
        XCTAssertEqual(AgentTranscriptAssembler.attachResults(items).map(\.id), items.map(\.id), "再来一遍不变")
    }

    func testFindsTheDispatchedTask() {
        func call(_ name: String, _ result: String?) -> AgentToolCall {
            AgentToolCall(toolUseID: "1", name: name, summary: "", result: result.map {
                AgentToolResult(toolUseID: "1", content: AgentClippedText($0, limit: 4000), isError: false, imageCount: 0)
            })
        }
        XCTAssertEqual(AgentdReport.dispatchedTask(by: call("mcp__agentd_tasks__dispatch_task", #"{"taskId":"68a6ace9271a","title":"x"}"#)), "68a6ace9271a")
        XCTAssertEqual(AgentdReport.dispatchedTask(by: call("dispatch_task", #"[{"text":"{\"taskId\":\"68a6ace9271a\"}"}]"#)), "68a6ace9271a")
        XCTAssertNil(AgentdReport.dispatchedTask(by: call("mcp__agentd_tasks__dispatch_task", nil)))
        XCTAssertNil(AgentdReport.dispatchedTask(by: call("mcp__agentd_tasks__read_task", #"{"taskId":"68a6ace9271a"}"#)))
    }

    /// 给权限的请求：允许时原样给回它要的、只管这一轮；拒绝时什么都不给。
    func testPermissionGrantIsScopedToTheTurn() throws {
        let request = try approval(["kind": "approval", "method": "item/permissions/requestApproval",
                                    "params": ["permissions": ["network": ["enabled": true]]]])
        let allowed = request.response(.allow)
        XCTAssertEqual(allowed["scope"] as? String, "turn")
        XCTAssertEqual((allowed["permissions"] as? [String: [String: Bool]])?["network"], ["enabled": true])
        XCTAssertEqual((request.response(.deny())["permissions"] as? [String: Any])?.count, 0)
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

    /// MCP 工具带上是哪个服务的；名称里有 search 的不当成在代码里搜。
    func testMCPToolsShowTheirServer() throws {
        func shown(_ fields: [String: Any]) throws -> AgentToolPresentation {
            AgentToolPresentation(try call(transcript([FakeAgentd.tool(["id": "1", "status": "completed"].merging(fields) { $1 })])))
        }
        func source(_ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
            ["source": ["key": "mcp:" + name, "name": name, "kind": "mcp"]].merging(more) { $1 }
        }
        let claude = try shown(["name": "mcp__linear__search_issues", "category": "search", "presentation": source("linear", ["subtitle": "search_issues"])])
        XCTAssertEqual(claude.label, "linear · Search issues")
        let codex = try shown(["name": "search", "category": "mcp", "presentation": source("linear")])
        XCTAssertEqual(codex.label, "linear · Search")
        let dotted = try shown(["name": "mcp.docs/read_page", "category": "read", "presentation": source("docs", ["subtitle": "read_page"])])
        XCTAssertEqual(dotted.label, "docs · Read page")
        let titled = try shown(["name": "mcp__linear__x1", "presentation": source("linear", ["title": "Create issue"])])
        XCTAssertEqual(titled.label, "linear · Create issue")
        XCTAssertEqual(try shown(["name": "Grep", "category": "search"]).kind, .search)
    }

    /// 上下文：不知道窗口多大的不算。
    func testContextUsage() {
        let known = AgentdTranscript(json: ["parts": [], "tokenUsage": ["totalTokens": 900, "contextWindow": ["model": "m", "usedTokens": 50, "maxTokens": 200]]])
        XCTAssertEqual(known.context, AgentTurnUsage(model: "m", contextTokens: 50, outputTokens: 0, contextWindow: 200))
        XCTAssertNil(AgentdTranscript(json: ["parts": [], "tokenUsage": ["totalTokens": 900]]).context)

        let recorded = AgentTurnUsage(model: "claude-m", contextTokens: 80, outputTokens: 5)
        let usage = AgentTurnUsage(model: "m", contextTokens: 50, outputTokens: 0, contextWindow: 200)
        XCTAssertEqual(AgentLiveContext(usage: usage, isCurrent: true).merged(with: recorded), usage)
        let borrowed = AgentLiveContext(usage: usage, isCurrent: false).merged(with: recorded)
        XCTAssertEqual(borrowed.contextTokens, 80, "记录里的更新")
        XCTAssertEqual(borrowed.contextWindow, 200)
        XCTAssertNil(AgentLiveContext(usage: usage, isCurrent: false).merged(with: .init(contextTokens: 300, outputTokens: 0)).contextWindow, "装不下：换过模型了")
        XCTAssertEqual(AgentLiveContext(usage: usage, isCurrent: false).merged(with: nil), usage)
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

    /// 待办清单：内核归好的几步，不在参数里。
    func testPlanProgressShowsItsSteps() throws {
        let plan = try call(transcript([FakeAgentd.tool(["id": "1", "name": "Plan progress", "itemType": "plan", "status": "completed",
            "plan": ["kind": "progress", "steps": [["title": "看代码", "status": "completed"], ["title": "改接口", "status": "in_progress"], ["title": "跑测试", "status": "pending"]]]])]))
        let shown = AgentToolPresentation(plan)
        XCTAssertEqual(shown.kind, .plan)
        XCTAssertEqual(shown.target, "1/3 · 改接口")
        XCTAssertEqual(shown.checklist?.map(\.mark), [.done, .active, .pending])
    }

    /// 内部的钩子不显示，出错的要说；压缩上下文是一条分隔线；用时读得出来。
    func testInternalNoticesCompactionAndTiming() throws {
        let hook: [String: Any] = ["id": "h", "name": "Lifecycle hook", "visibility": "internal", "output": "ran"]
        XCTAssertEqual(transcript([FakeAgentd.tool(hook.merging(["status": "completed"]) { $1 })]).items, [])
        XCTAssertEqual(transcript([FakeAgentd.tool(hook.merging(["status": "failed"]) { $1 })]).items.count, 1)
        let items = transcript([
            FakeAgentd.tool(["id": "c", "name": "Context compaction", "itemType": "notice", "status": "completed"], id: "c"),
            FakeAgentd.tool(["id": "b", "name": "Bash", "status": "completed", "command": "make", "output": "ok",
                             "startedAt": "2026-12-27T03:00:00.5Z", "completedAt": "2026-12-27T03:00:03Z"], id: "b"),
        ]).items
        guard case .compactSummary? = items.first?.kind else { return XCTFail("分隔线") }
        XCTAssertEqual(items[1].duration, 2.5)
        XCTAssertEqual(AgentProcessText.clock(2.5), "2s")
        XCTAssertEqual(AgentProcessText.clock(102), "1:42")
    }

    /// Codex 的子代理：调用做完只是派出去了，怎样在 `agentsStates` 里；内部的步骤没有。
    func testCodexSubagentStates() throws {
        let spawned = try call(transcript([FakeAgentd.tool(["id": "1", "name": "Collaboration task", "category": "agent", "itemType": "subagent", "status": "completed",
            "output": #"{"th1":{"status":"running","message":"看日志"}}"#, "subagent": ["action": "spawnAgent", "prompt": "查 500", "threadId": "th1", "description": "查 500"]])]))
        XCTAssertEqual(spawned.run?.status, .running)
        XCTAssertEqual(spawned.run?.step, "看日志")
        XCTAssertEqual(spawned.run?.steps, [])
        let wait = try call(transcript([FakeAgentd.tool(["id": "2", "name": "Collaboration task", "category": "agent", "itemType": "subagent", "status": "completed",
            "subagent": ["action": "wait", "threadId": "th1"]])]))
        XCTAssertNil(wait.run, "等它做完不是又派了一个")
    }

    /// 子代理自己的调用收在它下面；更早那一轮的子代理报进度不另出一行。
    func testSubagentStepsSitUnderIt() throws {
        let result = transcript([
            FakeAgentd.tool(["id": "a", "name": "Agent", "category": "agent", "itemType": "subagent", "status": "running", "input": ["description": "查日志", "prompt": "看看"]], id: "a"),
            FakeAgentd.tool(["id": "x", "name": "Bash", "status": "failed", "command": "false", "parentId": "a"], id: "x"),
            FakeAgentd.tool(["id": "old", "name": "Agent", "category": "agent", "itemType": "subagent", "status": "running", "subagent": ["taskId": "t", "background": true, "summary": "还在跑"]], id: "old"),
        ])
        XCTAssertEqual(result.items.map(\.id), ["a"])
        guard case .toolCall(let call)? = result.items.first?.kind, let run = call.run else { return XCTFail("子代理") }
        XCTAssertEqual(run.name, "查日志")
        XCTAssertEqual(run.steps.map(\.id), ["x"])
        XCTAssertEqual(run.failedSteps, 1)
    }

    func testMessagesSayToWhomAndWhat() throws {
        let sent = try call(transcript([FakeAgentd.tool(["id": "1", "name": "SendMessage", "status": "completed",
            "input": ["to": "reviewer", "summary": "先看接口", "message": "先看接口，再看数据库"]])]))
        XCTAssertEqual(AgentToolPresentation(sent).verb, "发给")
        XCTAssertEqual(AgentToolPresentation(sent).target, "reviewer: 先看接口")
        for name in ["SendMessage", "CronList", "ListAgents", "TaskStop", "Skill", "ToolSearch", "Monitor", "Workflow", "ScheduleWakeup", "EnterWorktree", "TaskCreate", "SendUserFile"] {
            if case .other(let raw) = AgentToolPresentation.kind(of: name) { XCTFail("\(name) 露出英文：\(raw)") }
        }
    }
}
