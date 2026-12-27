import XCTest
@testable import uTerm

/// 会话从说第一句话到断线重连、派出任务：真的 socket、真的客户端，另一头是假的 `agentd`（`FakeAgentd`）。
@MainActor
final class AgentdSessionTests: XCTestCase {
    private let agentd = FakeAgentd()
    private let writers = AgentSessionWriters()

    /// 会话不留着它的 `AgentdHost`（App 里那份一直在），用例自己拿着。
    private var hosts: [AgentdHost] = []

    private func makeHost(retryDelays: [Duration] = []) -> AgentdHost {
        let host = AgentdHost(writers: writers, retryDelays: retryDelays, connect: { [agentd] in try agentd.connect() })
        hosts.append(host)
        return host
    }

    private func startTurn(_ session: AgentdSession, _ prompt: String = "写个文件") async {
        let sent = agentd.methods.filter { $0 == "turn.send" }.count
        XCTAssertTrue(session.send(prompt))
        await waitFor("发话的请求") { self.agentd.methods.filter { $0 == "turn.send" }.count == sent + 1 }
    }

    private func finish(_ status: String, session: String = "s1", turn: String = "t1", parts: [[String: Any]] = [], error: String? = nil) {
        var data: [String: Any] = ["status": status, "transcript": ["parts": parts]]
        if let error { data["error"] = ["code": "x", "message": error] }
        agentd.send("turn.finished", session: session, turn: turn, data: data)
    }

    private func texts(_ session: AgentdSession) -> [String] {
        let feed = AgentdSessionFeed(session: session)
        return feed.items.filter(\.isDisplayed).flatMap { item -> [String] in
            if case .toolCall(let call) = item.kind, let run = call.run { return ["[任务 \(run.id)]"] }
            guard case .slot(let id) = item.kind else { return [item.plainText] }
            switch AgentdSessionFeed.Slot(id: id) {
            case .approval(let owner, let id): return ["[审批 \(owner == session.id ? "" : "任务 ")\(id)]"]
            case .live:
                let work = feed.liveWork
                return work.runs.map { "[任务 \($0.id)]" } + work.steps.map { "[在跑 \($0.item.plainText)]" } + (work.thinkingSince == nil ? [] : ["[思考中]"])
            case .files(let id): return ["[附件 \(AgentdSessionFeed.files(id, in: session).map(\.name).joined(separator: ","))]"]
            case .queued: return ["[排队]"]
            case .plan: return ["[照计划做]"]
            case nil: return ["?"]
            }
        }
    }

    private var report: String { AgentdReport.notice(id: "").plainText }

    // MARK: 一轮

    /// 新版本加的事件：不影响会话，但记得住出现过哪几种（只留一条日志）。
    func testUnknownEventsAreRemembered() async {
        let host = makeHost()
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.send("quota.updated", data: ["left": 1])
        agentd.send("quota.updated", data: ["left": 0])
        finish("completed", parts: [FakeAgentd.text("好")])
        await waitFor("这一轮结束") { session.phase == .idle }
        XCTAssertEqual(host.unknownEvents, ["quota.updated"])
    }

    func testNewSessionStreamsAndFinishes() async {
        let host = makeHost()
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        XCTAssertEqual(agentd.connections, 0, "说话之前什么都不起")
        session.options.model = "haiku"
        session.options.approvalMode = .auto
        await startTurn(session)
        let params = agentd.params("session.new")
        XCTAssertEqual(params?["provider"] as? String, "claude")
        XCTAssertEqual(params?["approvalMode"] as? String, "auto")
        XCTAssertEqual(params?["model"] as? String, "haiku")
        XCTAssertEqual(params?["dispatch"] as? Bool, true, "能派任务")
        XCTAssertNil(params?["nativeSessionId"])
        XCTAssertEqual(texts(session), ["写个文件", "[思考中]"])
        XCTAssertFalse(session.send("再来"), "一轮没完不能再发")

        agentd.send("session.opened", data: ["nativeSessionId": "ABC", "resumed": false])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("好")]])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("好的")]])
        await waitFor("流式的字") { self.texts(session) == ["写个文件", "好的", "[思考中]"] }
        XCTAssertEqual(host.recordRevision, 1)
        XCTAssertEqual(writers.chat(holding: .init(tool: .claude, sessionID: "abc")), session.id, "知道 ID 之后就占住")

        finish("completed", parts: [FakeAgentd.text("好的，写完了")])
        await waitFor("这一轮结束") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", "好的，写完了"])

        // 换模型、换审批方式，从下一句起生效。
        session.options.model = nil
        session.options.approvalMode = .readOnly
        await startTurn(session, "谢谢")
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "")
        XCTAssertEqual(agentd.params("turn.send")?["approvalMode"] as? String, "readonly")
        XCTAssertEqual(agentd.methods.filter { $0 == "session.new" }.count, 1)
    }

    /// 强度和计划模式随每一句发；同意了计划就关掉。旧的一份不认：强度不发，计划模式不发出去（它会当成普通的一轮动手）。
    func testEffortAndPlanMode() async throws {
        agentd.capabilities.append(AgentdWire.turnOptionsCapability)
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        session.options.effort = "high"
        session.options.isPlanning = true
        await startTurn(session)
        XCTAssertEqual(agentd.params("turn.send")?["reasoningEffort"] as? String, "high")
        XCTAssertEqual(agentd.params("turn.send")?["planMode"] as? Bool, true)
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "plan_confirmation", "params": ["plan": "先改 A"]]])
        await waitFor("计划") { session.approvals.count == 1 }
        session.answer("a1", allow: false)
        XCTAssertTrue(session.options.isPlanning, "还要接着改")
        agentd.send("approval.requested", data: ["approvalId": "a2", "request": ["kind": "plan_confirmation", "params": ["plan": "先改 B"]]])
        await waitFor("改过的计划") { session.approvals.count == 1 }
        session.answer("a2", allow: true)
        XCTAssertFalse(session.options.isPlanning)
        // 别的设备上同意的。
        session.options.isPlanning = true
        agentd.send("approval.resolved", data: ["approvalId": "a3", "planMode": false])
        await waitFor("关掉") { !session.options.isPlanning }

        let models = [AgentdModel(json: ["id": "opus", "resolvedModel": "opus-5", "reasoningLevels": [["id": "low"], ["id": "max"]]])!,
                      AgentdModel(json: ["id": "haiku", "reasoningLevels": [["id": "low"]]])!]
        XCTAssertEqual(models.efforts(of: "opus-5"), ["low", "max"])
        var options = AgentdTurnOptions(model: "opus", effort: "max")
        options.choose("haiku", from: models)
        XCTAssertEqual(options, AgentdTurnOptions(model: "haiku"), "新的模型没有这一档")
        XCTAssertNil(try AgentdTurnOptions(effort: "low").parameters(for: [])["reasoningEffort"])
        XCTAssertThrowsError(try AgentdTurnOptions(isPlanning: true).parameters(for: []))
    }

    /// Codex 写完计划就停下：正文照常显示，下面有「照计划做」。
    func testCodexPlanWaitsForTheUser() async {
        agentd.capabilities.append(AgentdWire.turnOptionsCapability)
        let session = makeHost().makeSession(tool: .codex, directory: "/tmp")
        session.options.isPlanning = true
        await startTurn(session, "加个缓存")
        finish("completed", parts: [FakeAgentd.tool(["id": "p", "name": "Plan", "status": "completed", "output": "1. 先加测试"])])
        await waitFor("计划") { self.texts(session) == ["加个缓存", "1. 先加测试", "[照计划做]"] }
        session.startPlan()
        await waitFor("开始做") { self.agentd.methods.filter { $0 == "turn.send" }.count == 2 }
        XCTAssertEqual(agentd.params("turn.send")?["planMode"] as? Bool, false)
        XCTAssertEqual(texts(session).last, "[思考中]")
    }

    func testDefaultsToAskingEveryTime() async {
        let session = makeHost().makeSession(tool: .codex, directory: "/tmp")
        await startTurn(session)
        XCTAssertEqual(agentd.params("session.new")?["approvalMode"] as? String, "ask")
    }

    func testApprovalIsAnsweredOnce() async throws {
        let session = makeHost().makeSession(tool: .codex, directory: "/tmp")
        await startTurn(session)
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.tool(["id": "exec-1", "name": "File changes", "status": "running",
                                                                      "command": "/tmp/hello.txt"])]])
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": [
            "kind": "approval", "method": "item/fileChange/requestApproval", "params": ["itemId": "exec-1"]]])
        await waitFor("审批卡") { session.approvals.count == 1 }
        XCTAssertEqual(texts(session).last, "[审批 a1]", "等用户时不显示「思考中」")
        XCTAssertEqual(session.detail(of: session.approvals[0]), "/tmp/hello.txt", "请求里没写路径，从工具调用里找")

        session.answer("a1", allow: true)
        session.answer("a1", allow: false)
        await waitFor("答复") { self.agentd.methods.contains("approval.respond") }
        XCTAssertEqual(session.approvals, [])
        XCTAssertEqual(agentd.params("approval.respond")?["response"] as? [String: String], ["decision": "accept"])
        XCTAssertEqual(agentd.methods.filter { $0 == "approval.respond" }.count, 1, "连点只答一次")
    }

    /// 编码工具出错后自己再试：说明在重试，有了新内容或者做完就收掉。
    func testRetryIsShownUntilItMovesOn() async throws {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        let feed = AgentdSessionFeed(session: session)
        await startTurn(session)
        agentd.send("turn.retrying", data: ["attempt": 1, "maxAttempts": 10, "delayMs": 500, "reason": "overloaded"])
        await waitFor("在重试") { feed.liveWork.retry?.text == "1/10 · overloaded" }
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("好")]])
        await waitFor("好了") { feed.liveWork.retry == nil }
        agentd.send("turn.retrying", data: ["attempt": 2, "maxAttempts": 10])
        await waitFor("又在重试") { feed.liveWork.retry != nil }
        finish("failed", error: "x")
        await waitFor("结束") { session.phase == .idle }
        XCTAssertNil(session.turns.last?.retry)
    }

    /// 本会话都允许、退回计划时的意见，照样子交过去。
    func testAllowForSessionAndPlanFeedback() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": [
            "kind": "approval", "params": ["tool": "Bash", "details": "npm run a"], "session": ["Bash(npm run *)"]]])
        await waitFor("审批卡") { session.approvals.count == 1 }
        session.answer("a1", .allowForSession)
        await waitFor("答复") { self.agentd.params("approval.respond")?["approvalId"] as? String == "a1" }
        XCTAssertEqual(agentd.params("approval.respond")?["response"] as? [String: String], ["decision": "acceptForSession"])
        agentd.send("approval.requested", data: ["approvalId": "a2", "request": ["kind": "plan_confirmation", "params": ["plan": "先改 A"]]])
        await waitFor("计划") { session.approvals.count == 1 }
        session.answer("a2", .deny(feedback: "先写测试"))
        await waitFor("退回") { self.agentd.params("approval.respond")?["approvalId"] as? String == "a2" }
        XCTAssertEqual(agentd.params("approval.respond")?["response"] as? [String: String], ["decision": "decline", "feedback": "先写测试"])
    }

    /// 输出到一半停下：已经出来的字留着，审批收掉，能接着说。
    func testCancelKeepsPartialOutput() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("第一段")]])
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": [:]]])
        await waitFor("审批卡") { session.approvals.count == 1 }
        session.cancel()
        XCTAssertEqual(session.phase, .cancelling)
        await waitFor("取消的请求") { self.agentd.methods.contains("turn.cancel") }
        agentd.send("approval.expired", data: ["approvalId": "a1"])
        finish("cancelled")
        await waitFor("停下") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", "第一段", AgentSessionText.stopped])
        XCTAssertEqual(session.approvals, [])
        XCTAssertTrue(session.canSend)
    }

    func testFailedAndRejectedTurnsCanContinue() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        finish("failed", error: "额度用完了")
        await waitFor("出错") { session.phase == .idle }
        XCTAssertEqual(texts(session).last, "额度用完了")

        agentd.answersRequests = false
        XCTAssertTrue(session.send("再试"))
        await waitFor("第二次请求") { self.agentd.methods.filter { $0 == "turn.send" }.count == 2 }
        agentd.send("error", requestID: agentd.requests.last?["id"] as? String, data: ["code": "invalid_request", "message": "不行"])
        await waitFor("被拒绝") { session.phase == .idle }
        XCTAssertEqual(texts(session).last, "不行")
    }

    func testFailureToStartIsExplainedAndCanBeRetried() async {
        var fails = true
        let host = AgentdHost(writers: writers, retryDelays: [], connect: { [agentd] in
            if fails { throw LocalShellError.openFailed("没有") }
            return try agentd.connect()
        })
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        XCTAssertTrue(session.send("在吗"))
        await waitFor("没起来") { session.phase == .idle }
        XCTAssertEqual(session.turns.last?.note?.isError, true)
        fails = false
        await startTurn(session, "再来")
    }

    // MARK: 断线重连

    /// 连接断了，那一轮在 `agentd` 里接着跑：自己重连，快照、审批接回来，不重复显示。
    func testReconnectPicksUpTheRunningTurn() async {
        let host = makeHost(retryDelays: [.milliseconds(20)])
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.send("session.opened", data: ["nativeSessionId": "abc", "resumed": false])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("一半")]])
        await waitFor("一半的字") { self.texts(session).contains("一半") }
        agentd.states = [FakeAgentd.state("s1", ["nativeSessionId": "abc", "turn": [
            "turnId": "t1", "status": "running", "prompt": "写个文件", "transcript": ["parts": [FakeAgentd.text("一半，又写了些")]],
            "approvals": [["approvalId": "a9", "request": ["kind": "approval", "params": ["tool": "Bash"]]]],
        ]])]
        agentd.disconnect()
        await waitFor("断开") { session.isEnded }
        XCTAssertFalse(session.send("还在吗"))
        await waitFor("接回来") { session.phase == .running }
        XCTAssertEqual(texts(session), ["写个文件", "一半，又写了些", "[审批 a9]"])
        finish("completed", parts: [FakeAgentd.text("都写完了")])
        await waitFor("结束") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", "都写完了"])
        XCTAssertEqual(host.sessions.count, 1)
        XCTAssertEqual(agentd.connections, 2)
    }

    /// `agentd` 自己没了：说清楚这一轮没完成；再说话时按会话 ID 续接。
    func testRestartedDaemonResumesOnTheNextMessage() async {
        let host = makeHost(retryDelays: [.milliseconds(20)])
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.send("session.opened", data: ["nativeSessionId": "abc", "resumed": false])
        await waitFor("知道 ID") { session.nativeSessionID == "abc" }
        agentd.disconnect()
        await waitFor("断开") { session.isEnded }
        await waitFor("连上了新的") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", AgentSessionText.interrupted])
        await startTurn(session, "接着写")
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "abc")
    }

    func testReconnectButtonAfterGivingUp() async {
        let host = makeHost()
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session)
        agentd.disconnect()
        await waitFor("断开") { session.isEnded }
        guard case .ended(let reason?) = session.phase else { return XCTFail("要有原因") }
        XCTAssertFalse(reason.isEmpty)
        await host.reconnect()
        XCTAssertEqual(session.phase, .idle)
    }

    func testProtocolProblemsDisconnect() async {
        for problem in ["gap", "version", "garbage"] {
            let agentd = FakeAgentd()
            let host = AgentdHost(writers: writers, retryDelays: [], connect: { try agentd.connect() })
            let session = host.makeSession(tool: .codex, directory: "/tmp")
            session.send("在吗")
            await waitFor("发话") { agentd.methods.contains("turn.send") }
            switch problem {
            case "gap": agentd.send("turn.updated", data: [:], skipping: 1)
            case "version": agentd.send("turn.updated", data: [:], version: 2)
            default: agentd.sendRaw(Data("garbage".utf8))
            }
            await waitFor("断开（\(problem)）") { session.isEnded }
            await waitFor("对面也断了") { agentd.isDisconnected }
        }
    }

    /// 重开 App：`agentd` 里的会话、任务接回来，几处同时要连也只连一次。
    func testOpensWithTheSessionsTheDaemonKept() async {
        agentd.states = [
            FakeAgentd.state("s1", ["nativeSessionId": "abc", "model": "opus", "turn": [
                "turnId": "t1", "status": "completed", "prompt": "查一下", "transcript": ["parts": [FakeAgentd.text("查完了")]]]]),
            FakeAgentd.state("s2", provider: "codex", ["task": FakeAgentd.task("x1", session: "s2", status: "interrupted")]),
        ]
        let host = makeHost()
        async let first: Void = host.start()
        async let second: Void = host.start()
        _ = await (first, second)
        XCTAssertEqual(agentd.connections, 1)
        XCTAssertEqual(host.sessions.map(\.tool), [.claude, .codex])
        let main = host.sessions[0]
        XCTAssertEqual(main.options.model, "opus")
        XCTAssertEqual(texts(main), ["查一下", "查完了"])
        XCTAssertEqual(host.tasks(of: main).map(\.title), ["任务 x1"])
        XCTAssertNotNil(writers.chat(holding: .init(tool: .claude, sessionID: "abc")))
    }

    // MARK: 之前的记录

    private actor Pages: AgentTranscriptPaging {
        var pages: [[AgentTranscriptItem]]
        init(_ pages: [[AgentTranscriptItem]] = [["早"], ["旧问", "旧答"]].map { $0.map { .init(id: $0, kind: .assistantText($0)) } }) {
            self.pages = pages
        }
        func loadPrevious() async throws -> (items: [AgentTranscriptItem], reachedStart: Bool) {
            (pages.popLast() ?? [], pages.isEmpty)
        }
        func loadNewer() async throws -> AgentTranscriptGrowth { .unchanged }
    }

    func testResumeShowsEarlierRecordFirst() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp", resuming: "abc", paging: Pages())
        await startTurn(session, "接着")
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "abc")
        let feed = AgentdSessionFeed(session: session)
        XCTAssertEqual(texts(session), ["旧问", "旧答", "接着", "[思考中]"])
        XCTAssertFalse(feed.reachedStart)
        await feed.loadEarlier()
        XCTAssertEqual(texts(session), ["早", "旧问", "旧答", "接着", "[思考中]"])
        XCTAssertTrue(feed.reachedStart)
    }

    /// 接回来的那一轮，记录里已经写了一部分：从用户说那句话的地方截掉，不显示两遍；说过的同一句更早的话留着。
    func testAttachedTurnIsNotShownTwice() async {
        agentd.states = [FakeAgentd.state("s1", ["nativeSessionId": "abc", "turn": [
            "turnId": "t1", "status": "running", "prompt": "继续", "transcript": ["parts": [FakeAgentd.text("新的回答")]]]])]
        let host = makeHost()
        await host.start()
        let session = host.sessions[0]
        func item(_ id: String, _ kind: AgentTranscriptItem.Kind) -> AgentTranscriptItem { .init(id: id, kind: kind) }
        session.provideRecord {
            Pages([[item("1", .userText("继续")), item("2", .assistantText("旧的回答")), item("3", .userText("继续"))],
                   [item("4", .assistantText("新的"))]])
        }
        await session.readRecord()
        XCTAssertEqual(texts(session), ["继续", "旧的回答", "继续", "新的回答", "[思考中]"])
        XCTAssertTrue(session.reachedStart)
    }

    // MARK: 派出的任务

    func testTasksShowInTheirMainSession() async throws {
        let host = makeHost()
        let main = host.makeSession(tool: .claude, directory: "/srv/shop")
        await startTurn(main, "分头查")
        agentd.send("session.added", session: "s2", data: FakeAgentd.state("s2", provider: "codex", [
            "task": FakeAgentd.task("68a6", session: "s2", status: "queued")]))
        let dispatched = [FakeAgentd.text("派出去"), FakeAgentd.tool([
            "id": "c1", "name": "mcp__agentd_tasks__dispatch_task", "status": "completed", "output": #"{"taskId":"68a6"}"#], id: "p3")]
        agentd.send("turn.updated", data: ["parts": dispatched])
        await waitFor("任务卡在派活的地方") { self.texts(main) == ["分头查", "派出去", "[任务 68a6]"] }
        let task = try XCTUnwrap(host.tasks(of: main).first)
        XCTAssertEqual(task.tool, .codex)

        // 任务的审批出现在主会话里，答复发给任务。
        agentd.send("task.updated", session: "s2", data: FakeAgentd.task("68a6", session: "s2", status: "running", ["branch": "agent/x", "worktree": "/w"]))
        agentd.send("turn.started", session: "s2", turn: "t2", data: ["prompt": "查慢查询"])
        agentd.send("approval.requested", session: "s2", turn: "t2", data: ["approvalId": "b1", "request": ["kind": "approval", "params": ["tool": "Bash"]]])
        await waitFor("任务的审批") { self.texts(main).contains("[审批 任务 b1]") }
        XCTAssertEqual(main.approvals, [], "不是主会话自己的")
        XCTAssertEqual(task.directory, "/w")
        task.answer("b1", allow: true)
        await waitFor("答复") { self.agentd.params("approval.respond")?["sessionId"] as? String == "s2" }

        // 任务正忙时也能说话，排在后面。
        XCTAssertTrue(task.send("顺便看看索引"))
        XCTAssertEqual(texts(task), ["查慢查询", "顺便看看索引", "[排队]", "[思考中]"])
        await waitFor("发给任务") { self.agentd.params("turn.send")?["sessionId"] as? String == "s2" }
        XCTAssertNil(agentd.params("turn.send")?["approvalMode"], "任务的审批方式不能改")
        finish("completed", session: "s2", turn: "t2", parts: [FakeAgentd.text("慢在没有索引")])
        agentd.send("turn.started", session: "s2", turn: "t3", data: ["prompt": "顺便看看索引"])
        await waitFor("接着跑") { self.texts(task) == ["查慢查询", "慢在没有索引", "顺便看看索引", "[思考中]"] }

        // 结果送回主会话：不当成用户说的。
        finish("completed", parts: dispatched)
        agentd.send("turn.started", turn: "t4", data: ["prompt": "[agentd task report: …]", "origin": "tasks"])
        agentd.send("turn.updated", turn: "t4", data: ["parts": [FakeAgentd.text("加个索引就好")]])
        await waitFor("主会话接着答") { self.texts(main).contains("加个索引就好") && self.texts(main).contains(self.report) }
    }

    /// 子代理：一轮里和一轮结束后都看得到走到哪一步；等审批的写明在等什么；之后那一轮还在跑的也在。
    func testFollowsSubagents() async throws {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await startTurn(session, "分头看")
        func agent(_ id: String, _ status: String, _ more: [String: Any] = [:]) -> [String: Any] {
            ["id": id, "toolCallId": "c-" + id, "kind": "subagent", "status": status, "description": "查 " + id, "prompt": "看看 " + id,
             "startedAt": "2026-12-27T03:00:00Z"].merging(more) { $1 }
        }
        let calls = ["a", "b"].map { id in FakeAgentd.tool(["id": "c-" + id, "name": "Agent", "category": "agent", "itemType": "subagent", "status": "completed",
            "input": ["description": "查 " + id, "prompt": "看看 " + id], "subagent": ["taskId": id, "background": true]], id: "p-" + id) }
        let read = FakeAgentd.tool(["id": "r", "name": "Read", "status": "completed", "input": ["file_path": "/a.txt"], "output": "x"], id: "p-r")
        agentd.send("turn.updated", data: ["parts": [read] + calls])
        agentd.send("background.updated", data: ["tasks": [agent("a", "running", ["step": "跑测试", "steps": [["id": "s1", "name": "Bash", "target": "go test", "status": "failed", "error": "exit 1"]], "failedSteps": 1]), agent("b", "running")]])
        agentd.send("approval.requested", data: ["approvalId": "q", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "git push", "subagentId": "b"]]])
        let feed = AgentdSessionFeed(session: session)
        await waitFor("两个都在") { feed.liveWork.runs.count == 2 && feed.liveWork.runs.last?.status == .waiting }
        let runs = feed.liveWork.runs
        XCTAssertEqual(runs[0].step, "跑测试")
        XCTAssertEqual(runs[0].failedSteps, 1)
        XCTAssertTrue(try XCTUnwrap(runs[0].steps.first).hasFailed)
        XCTAssertEqual(AgentProcessText.state(runs[1]), "等审批：运行命令 git push")
        XCTAssertEqual(runs[1].approvalSlot, "chat-approval:\(session.id.uuidString):q")
        XCTAssertEqual(AgentProcessText.overview(runs), "2 个子代理：1 个运行中，1 个等你审批")
        XCTAssertEqual(texts(session).first { $0.contains("Read") }.map { _ in 1 }, 1, "做完的在上面")
        XCTAssertEqual(feed.backgroundRuns, [], "这一轮新开的在过程里，不出常驻条")
        // 给手机看的那一份：等的是哪张卡用请求的编号认。
        let sent = try JSONDecoder().decode([RemoteConsoleInfo.Run].self, from: JSONEncoder().encode(runs.map(RemoteConsoleInfo.Run.init)))
        XCTAssertEqual(sent.map(\.approval), [nil, "q"])
        XCTAssertEqual(sent.map(\.agentRun.status), [.running, .waiting])
        XCTAssertEqual(sent.map { AgentProcessText.state($0.agentRun) }, runs.map(AgentProcessText.state))
        XCTAssertEqual(ConsoleRemote.runs(of: session)?.count, 2, "bot 的聊天里没有过程：任务条、标题和右侧列表都数得到")

        session.answer("q", allow: true)
        finish("completed", parts: [read] + calls + [FakeAgentd.text("都派出去了", id: "t")])
        await waitFor("结束") { session.phase == .idle }
        XCTAssertEqual(feed.backgroundRuns.map(\.id), ["a", "b"])
        XCTAssertEqual(ConsoleRemote.runs(of: session)?.map(\.id), ["a", "b"])
        agentd.send("background.updated", data: ["tasks": [agent("a", "completed", ["completedAt": "2026-12-27T03:01:42Z"])]])
        await waitFor("一个做完") { feed.backgroundRuns.map(\.id) == ["b"] }
        XCTAssertEqual(session.background.first?.duration, 102)

        // 用户接着说：做完的 `agentd` 不再列，这里还留着给上一轮看；没做完的照样在常驻条里。
        await startTurn(session, "接着")
        agentd.send("background.updated", data: ["reset": true, "tasks": [agent("b", "running")]])
        await waitFor("开始了") { session.background.count == 2 && session.isBusy }
        XCTAssertEqual(feed.backgroundRuns.map(\.id), ["b"])
        XCTAssertEqual(feed.liveWork.runs, [], "同一个只出现在一处")
        XCTAssertEqual(session.run(ofCall: "c-a")?.status, .completed)
        // `agentd` 重启过，没有它了。
        agentd.send("background.updated", data: ["reset": true, "tasks": []])
        await waitFor("中断") { session.run(ofCall: "c-b")?.status == .interrupted }
    }

    func testEndingSessionsAndTasks() async {
        agentd.states = [
            FakeAgentd.state("s1", ["nativeSessionId": "abc"]),
            FakeAgentd.state("s2", provider: "codex", ["task": FakeAgentd.task("a", session: "s2", status: "queued")]),
            FakeAgentd.state("s3", provider: "codex", ["task": FakeAgentd.task("b", session: "s3", status: "completed")]),
        ]
        let host = makeHost()
        await host.start()
        let (main, queued, finished) = (host.sessions[0], host.sessions[1], host.sessions[2])
        host.close(queued)
        await waitFor("排队的是取消") { self.agentd.params("turn.cancel")?["sessionId"] as? String == "s2" }
        XCTAssertTrue(host.sessions.contains { $0 === queued }, "取消了还看得到")
        host.close(finished)
        await waitFor("做完的是移除") { self.agentd.params("session.close")?["sessionId"] as? String == "s3" }
        host.close(main)
        XCTAssertEqual(host.sessions.map(\.id), [queued.id])
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "abc")))
    }

    /// 上一轮留下的几个任务：点批准、答问题、发消息都开始新的一轮，常驻条一直在、数量对得上，任务没停过；新开的先在过程里，结束后归过来。
    func testBackgroundBarStaysThroughNewTurns() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        let feed = AgentdSessionFeed(session: session)
        func run(_ id: String, _ status: String = "running", kind: String = "command", call: String? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
            ["id": id, "toolCallId": call ?? "c-" + id, "kind": kind, "status": status, "description": "跑 " + id, "startedAt": "2026-12-27T03:00:00Z"].merging(more) { $1 }
        }
        func update(_ tasks: [String: Any]...) { agentd.send("background.updated", data: ["tasks": tasks]) }
        var bar: [String] { feed.backgroundRuns.map(\.id) }
        var live: [String] { feed.liveWork.runs.map(\.id) }
        await startTurn(session, "都跑起来")
        update(run("a"), run("b", kind: "subagent"), run("c"), run("d"))
        await waitFor("在过程里") { live == ["a", "b", "c", "d"] }
        XCTAssertEqual(bar, [])
        finish("completed", parts: [FakeAgentd.text("好")])
        await waitFor("归到常驻条") { bar == ["a", "b", "c", "d"] }
        XCTAssertEqual(AgentProcessText.background(feed.backgroundRuns), "后台还有 4 个任务")

        // 一次点批准、一次答问题、一次发消息：交过去的那一刻、那边报开始、结束，条都在。
        for (turn, prompt) in [("t2", "批准"), ("t3", "选第一个"), ("t4", "接着做")] {
            XCTAssertTrue(session.send(prompt))
            XCTAssertEqual(bar, ["a", "b", "c", "d"], "刚交过去就在")
            await waitFor("收下") { (self.agentd.params("turn.send")?["prompt"] as? String) == prompt }
            agentd.send("background.updated", turn: turn, data: ["reset": true, "tasks": [run("a"), run("b", kind: "subagent"), run("c"), run("d")]])
            agentd.send("turn.updated", turn: turn, data: ["parts": [FakeAgentd.text("在做")]])
            await waitFor("有输出") { session.turns.last?.transcript.items.isEmpty == false }
            XCTAssertEqual(bar, ["a", "b", "c", "d"])
            XCTAssertEqual(live, [])
            XCTAssertNotNil(feed.liveWork.thinkingSince, "留在后台的不算这一轮在做的")
            if turn != "t4" {
                finish("completed", turn: turn, parts: [FakeAgentd.text("好")])
                await waitFor("结束") { session.phase == .idle }
                XCTAssertEqual(bar, ["a", "b", "c", "d"])
            }
        }
        // 第三轮中间：一个做完、一个失败、一个停了，又新开一个，还唤起了留着的子代理。
        let call = FakeAgentd.tool(["id": "again", "name": "SendMessage", "status": "completed", "input": ["message": "再看看"]], id: "p-again")
        agentd.send("turn.updated", turn: "t4", data: ["parts": [call]])
        update(run("a", "completed"), run("c", "failed", ["summary": "exit 1"]), run("d", "interrupted", ["stopped": true]), run("e"), run("b", kind: "subagent", call: "again"))
        await waitFor("各归各处") { live == ["b", "e"] }
        XCTAssertEqual(bar, ["c", "d"], "做完的拿掉，失败、停了的看得到结果")
        XCTAssertEqual(feed.backgroundRuns.map(AgentProcessText.state), ["exit 1", "已停止"])
        XCTAssertEqual(AgentProcessText.background(feed.backgroundRuns), "2 个后台任务没有完成")
        // bot 的任务条、手机上看到的：没有过程可看，这一轮里在跑的也在。
        XCTAssertEqual(session.chatRuns.map(\.id), ["b", "c", "d", "e"])
        let sent = try? JSONDecoder().decode([RemoteConsoleInfo.Run].self, from: JSONEncoder().encode(ConsoleRemote.runs(of: session)))
        XCTAssertEqual(sent?.map(\.agentRun.status), [.running, .failed, .interrupted, .running])
        finish("completed", turn: "t4", parts: [call])
        await waitFor("都归过来") { bar == ["b", "c", "d", "e"] }
        XCTAssertEqual(AgentProcessText.background(feed.backgroundRuns), "后台还有 2 个任务，2 个没有完成")

        // 它自己接着做的一轮（后台的做完了）：失败的还留着；用户再说话才算看过。
        agentd.send("turn.started", turn: "t5", data: ["prompt": "", "origin": "background"])
        await waitFor("自己开始") { session.isBusy }
        XCTAssertEqual(bar, ["b", "c", "d", "e"])
        finish("completed", turn: "t5")
        await waitFor("结束") { session.phase == .idle }
        await startTurn(session, "知道了")
        XCTAssertEqual(bar, ["b", "e"])
    }

    /// App 重开、`agentd` 没了：分得清哪些是这一轮的，断了的写明中断，不当成还在跑。
    func testBackgroundBarAfterReconnecting() async {
        func run(_ id: String, _ at: String) -> [String: Any] { ["id": id, "toolCallId": "c-" + id, "kind": "command", "status": "running", "startedAt": at] }
        agentd.states = [FakeAgentd.state("s1", ["nativeSessionId": "n", "background": [run("old", "2026-12-27T03:00:00Z"), run("new", "2026-12-27T03:02:00Z")],
                                                "turn": ["turnId": "t1", "prompt": "做", "status": "running", "startedAt": "2026-12-27T03:01:00Z"]])]
        let host = makeHost()
        await host.start()
        let session = host.sessions[0], feed = AgentdSessionFeed(session: session)
        XCTAssertEqual(feed.backgroundRuns.map(\.id), ["old"])
        XCTAssertEqual(feed.liveWork.runs.map(\.id), ["new"])
        agentd.states = []
        agentd.disconnect()
        await waitFor("断开") { !host.isConnected }
        await host.reconnect()
        XCTAssertEqual(feed.backgroundRuns.map(\.status), [.interrupted, .interrupted])
        XCTAssertEqual(AgentProcessText.background(feed.backgroundRuns), "2 个后台任务没有完成")
    }

    func testModelsAreReadOnce() async {
        agentd.models = [["id": "opus", "name": "Opus"], ["id": "haiku"], ["name": "没有编号"]]
        let host = makeHost()
        await host.loadModels(for: .claude)
        await host.loadModels(for: .claude)
        XCTAssertEqual(host.models[.claude]?.map(\.name), ["Opus", "haiku"])
        XCTAssertEqual(agentd.methods.filter { $0 == "models.list" }.count, 1)
    }
}
