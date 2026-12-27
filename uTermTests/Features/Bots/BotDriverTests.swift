import XCTest
@testable import uTerm

/// bot 的聊天接着 `agentd` 里的会话：真 socket、假的 `agentd`，不起进程、不花额度。
@MainActor
final class BotDriverTests: XCTestCase {
    private let agentd = FakeAgentd()
    private let suite = "BotDriverTests-\(UUID().uuidString)"
    private var directory: URL!
    private var defaults: UserDefaults!
    private var store: BotStore!
    private var runtime: BotRuntime!
    private var host: AgentdHost!
    private var isOpenElsewhere = false
    private var files: [String: Data] = [:]
    private let writers = AgentSessionWriters()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "bot-driver-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defaults = UserDefaults(suiteName: suite)
        store = BotStore(defaults: defaults)
        makeRuntime()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    /// 像 App 重启那样从头来一套，存着的数据还是那份。
    private func makeRuntime(retryDelays: [Duration] = [.milliseconds(10)]) {
        host = AgentdHost(writers: writers, retryDelays: retryDelays, connect: { [agentd] in try agentd.connect() })
        let base = directory!
        runtime = BotRuntime(store: store, environment: .fake(
            host: host, attachments: base.appending(path: "inbox", directoryHint: .isDirectory),
            isOpenElsewhere: { [unowned self] in isOpenElsewhere },
            readFile: { [unowned self] path in
                guard let data = files[path] else { throw BotTools.Failure("no such file: \(path)") }
                return data
            }), makeHub: { ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(botID: $0, base: base)) })
    }

    private func addBot(_ change: (inout BotProfile) -> Void = { _ in }) async throws -> (BotDriver, ConsoleChatHub) {
        var profile = BotProfile(name: "triage", directory: "/srv/shop")
        change(&profile)
        store.upsert(profile)
        return try await activate(profile.id)
    }

    private func activate(_ id: UUID) async throws -> (BotDriver, ConsoleChatHub) {
        let driver = try XCTUnwrap(runtime.driver(for: id))
        runtime.startAll()
        await waitFor("连上") { driver.state != .starting }
        return (driver, driver.hub)
    }

    /// 说一句，等它到 `agentd`。
    private func say(_ hub: ConsoleChatHub, _ text: String, session: String = "s1", turn: String = "t1") async throws {
        let sent = turns
        try hub.send(text: text, files: [])
        await waitFor("交过去") { self.turns == sent + 1 && hub.pendingEvents.isEmpty }
        agentd.send("session.opened", session: session, turn: turn, data: ["nativeSessionId": "native-1"])
    }

    private var turns: Int { agentd.methods.filter { $0 == "turn.send" }.count }

    private func finish(_ text: String, id: String = "p1", session: String = "s1", turn: String = "t1", status: String = "completed") {
        agentd.send("turn.finished", session: session, turn: turn, data: ["status": status, "transcript": ["parts": [FakeAgentd.text(text, id: id)]]])
    }

    private func texts(_ hub: ConsoleChatHub, _ role: ConsoleChatItem.Role = .claude) -> [String] {
        hub.items.filter { $0.role == role }.map(\.text)
    }

    // MARK: 说话

    func testFirstMessageOpensOneSessionThatStays() async throws {
        let (driver, hub) = try await addBot { $0.model = "haiku"; $0.approvalMode = .auto }
        XCTAssertEqual(driver.state, .running)
        XCTAssertEqual(turns, 0, "没说话之前不开会话")
        try await say(hub, "你好")
        let opened = try XCTUnwrap(agentd.params("session.new"))
        XCTAssertEqual(opened["provider"] as? String, "claude")
        XCTAssertEqual(opened["approvalMode"] as? String, "auto")
        XCTAssertEqual(opened["dispatch"] as? Bool, true, "能派任务给别的模型")
        XCTAssertEqual(opened["tag"] as? String, "uterm-bot:" + driver.id.uuidString.lowercased())
        XCTAssertEqual((opened["hostTools"] as? [String: Any])?["name"] as? String, "uterm_bot")
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "haiku")
        await waitFor("在忙") { hub.isWorking }
        XCTAssertEqual(hub.items.first?.receipt, ConsoleWire.Receipt.read)

        // 写完一段放一段：后面还没有别的，说明还在写。
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("先看", id: "a")]])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("先看一下。", id: "a"), FakeAgentd.tool(["id": "1", "name": "Bash", "status": "running"])]])
        await waitFor("第一段") { self.texts(hub) == ["先看一下。"] }
        agentd.send("turn.finished", data: ["status": "completed", "transcript": ["parts": [FakeAgentd.text("先看一下。", id: "a"), FakeAgentd.text("好了", id: "b")]]])
        await waitFor("第二段") { self.texts(hub) == ["先看一下。", "好了"] }
        await waitFor("空下来") { !hub.isWorking }
        XCTAssertEqual(store.profile(driver.id)?.sessionID, "native-1")
        XCTAssertEqual(hub.sessionIDs, ["native-1"])

        try await say(hub, "接着", turn: "t2")
        XCTAssertEqual(agentd.methods.filter { $0.hasPrefix("session.new") || $0 == "session.resume" }.count, 1, "一直是同一个会话")
        XCTAssertTrue(AgentChatLedger.sessionIDs(in: defaults).isEmpty)
    }

    /// 忙着的时候说的排着，一句一轮；排着的能插进去、能打断。
    func testMessagesWaitTheirTurn() async throws {
        let (_, hub) = try await addBot()
        try await say(hub, "一")
        try hub.send(text: "二", files: [])
        try hub.send(text: "三", files: [])
        await waitFor("排着") { hub.items.filter(\.isQueued).count == 2 }
        XCTAssertEqual(turns, 1)
        try hub.steer(messageID: hub.items[1].id)
        await waitFor("插进去") { hub.items[1].steered == true }
        XCTAssertEqual(agentd.params("turn.steer")?["prompt"] as? String, "二")
        try hub.interrupt(messageID: hub.items[2].id)
        await waitFor("停") { self.agentd.methods.contains("turn.cancel") }
        finish("", status: "cancelled")
        await waitFor("下一句") { self.turns == 2 }
        XCTAssertEqual(agentd.params("turn.send")?["prompt"] as? String, "三", "插进去的不再单独交")
    }

    /// 正好有任务的结果先开了一轮，这一句被拒绝：不算出错，排着等下一轮。
    func testAReportThatStartsFirstDoesNotLoseTheMessage() async throws {
        let (driver, hub) = try await addBot()
        try await say(hub, "一")
        finish("好")
        await waitFor("空下来") { !driver.isWorking }
        agentd.answersRequests = false
        try hub.send(text: "二", files: [])
        await waitFor("交过去") { self.turns == 2 }
        let request = agentd.requests.last?["id"] as? String
        agentd.send("turn.started", turn: "t9", data: ["prompt": "[agentd task report: x", "origin": "tasks"])
        agentd.send("error", requestID: request, data: ["code": "invalid_request", "message": "Session already has a running turn"])
        await waitFor("排着") { hub.items.contains(where: \.isQueued) }
        XCTAssertEqual(driver.state, .running)
        agentd.answersRequests = true
        finish("汇总", id: "p9", turn: "t9")
        await waitFor("重新交") { self.turns == 3 && hub.pendingEvents.isEmpty }
        XCTAssertEqual(texts(hub), ["好", "汇总"])
        XCTAssertEqual(texts(hub, .user), ["一", "二"])
    }

    func testAttachmentsAreCopiedWhereTheSessionCanReadThem() async throws {
        let (driver, hub) = try await addBot()
        try hub.send(text: "看图", files: [("a b.png", Data([7]))])
        await waitFor("交过去") { self.turns == 1 }
        let prompt = try XCTUnwrap(agentd.params("turn.send")?["prompt"] as? String)
        let path = try XCTUnwrap(prompt.components(separatedBy: "\n- ").last)
        XCTAssertTrue(path.contains(driver.id.uuidString.lowercased()))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data([7]))
        // 读自己收到的附件不用再问；读别的照问。
        func ask(_ id: String, _ path: String) {
            agentd.send("approval.requested", data: ["approvalId": id, "request": ["kind": "approval", "params": ["tool": "Read", "details": path]]])
        }
        ask("a1", path)
        ask("a2", (path as NSString).deletingLastPathComponent + "/../../secret")
        await waitFor("只问第二个") { hub.items.contains { $0.permission?.requestID == "a2" } }
        await waitFor("答了第一个") { self.agentd.params("approval.respond")?["approvalId"] as? String == "a1" }
        XCTAssertFalse(hub.items.contains { $0.permission?.requestID == "a1" })
    }

    // MARK: 卡片、审批、提问

    func testPermissionAndQuestionsGoThroughTheChat() async throws {
        let (_, hub) = try await addBot()
        try await say(hub, "做")
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "rm x", "reason": "清理"]]])
        await waitFor("权限卡") { hub.isAwaitingPermission }
        let card = try XCTUnwrap(hub.items.last)
        XCTAssertEqual(card.permission, ConsolePermissionRequest(requestID: "a1", toolName: "Bash", description: "清理", inputPreview: "rm x"))
        XCTAssertEqual(hub.attention?.kind, "permission", "系统通知和手机通知照这个发")
        hub.answerPermission(itemID: card.id, allow: true)
        await waitFor("答过去") { self.agentd.params("approval.respond") != nil }
        XCTAssertEqual((agentd.params("approval.respond")?["response"] as? [String: String])?["decision"], "accept")

        agentd.send("approval.requested", data: ["approvalId": "s1", "request": [
            "kind": "approval", "params": ["tool": "Bash", "details": "npm run a"], "session": ["Bash(npm run *)"]]])
        await waitFor("能放行一个会话的") { hub.items.last?.permission?.sessionScope?.contains("npm run *") == true }
        hub.answerPermission(itemID: try XCTUnwrap(hub.items.last).id, .allowForSession)
        await waitFor("放行") { self.agentd.params("approval.respond")?["approvalId"] as? String == "s1" }
        XCTAssertEqual((agentd.params("approval.respond")?["response"] as? [String: String])?["decision"], "acceptForSession")
        XCTAssertEqual(hub.items.last?.verdict, "allow")

        agentd.send("approval.requested", data: ["approvalId": "a2", "request": ["kind": "question", "params": ["questions": [
            ["question": "哪个", "options": [["label": "甲"], ["label": "乙"]]], ["question": "几个", "options": [["label": "1"], ["label": "2"]]]]]]])
        await waitFor("提问卡") { hub.items.last?.kind == .plan }
        let question = try XCTUnwrap(hub.items.last)
        XCTAssertEqual(hub.waitingCount, 2)
        hub.planAction(itemID: question.id, key: "q1", action: .choose, option: "o1")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(agentd.params("approval.respond")?["approvalId"] as? String, "s1", "答完全部才交")
        XCTAssertTrue(hub.planAnswer(itemID: question.id, key: "q2", text: "三个"))
        await waitFor("答过去") { self.agentd.params("approval.respond")?["approvalId"] as? String == "a2" }
        let answers = (agentd.params("approval.respond")?["response"] as? [String: Any])?["answers"] as? [String: [String: [String]]]
        XCTAssertEqual(answers, ["哪个": ["answers": ["乙"]], "几个": ["answers": ["三个"]]])
        XCTAssertTrue(hub.pendingEvents.isEmpty, "答案不再当成一句话交一遍")
        await waitFor("收起") { hub.items.last?.itemStates?["q1"]?.status == ConsoleWire.ItemStatus.executed }

        // 没答就停了：卡片收起。
        agentd.send("approval.requested", data: ["approvalId": "a3", "request": ["kind": "approval", "params": ["tool": "Bash"]]])
        await waitFor("第三张") { hub.items.last?.permission?.requestID == "a3" }
        agentd.send("approval.expired", data: ["approvalId": "a3"])
        await waitFor("作废") { hub.items.last?.verdict == "resolved" }
    }

    func testToolsPostCardsAndFiles() async throws {
        files["/srv/shop/report.md"] = Data("# r".utf8)
        let (_, hub) = try await addBot()
        try await say(hub, "出计划")
        func request(_ id: String, _ tool: String, _ arguments: [String: Any]) async -> (String?, Bool?) {
            agentd.send("hostTool.requested", data: ["callId": id, "tool": tool, "arguments": arguments])
            await waitFor("答复 \(id)") { self.agentd.params("hostTool.respond")?["callId"] as? String == id }
            let reply = agentd.params("hostTool.respond")
            return (reply?["content"] as? String, reply?["isError"] as? Bool)
        }
        var reply = await request("c1", "send_plan_card", ["plan_id": "P1", "title": "一项", "items": [["key": "pr#1", "summary": "合并"]]])
        XCTAssertEqual(reply.1, false)
        let card = try XCTUnwrap(hub.items.last)
        reply = await request("c2", "update_plan_item", ["plan_id": "P1", "item_key": "nope", "status": "executed"])
        XCTAssertEqual(reply.1, true, "对不上的报错，让它自己改")
        reply = await request("c3", "notify", ["text": "好了", "files": ["/srv/shop/report.md"]])
        XCTAssertEqual(reply.1, false)
        XCTAssertEqual(hub.items.last?.kind, .notify)
        XCTAssertEqual(hub.items.last?.attachments.first?.info.name, "report.md")
        reply = await request("c4", "send_files", ["files": ["/missing"]])
        XCTAssertEqual(reply.0?.contains("no such file"), true)

        // 批准：空下来以后当成一轮交过去。
        hub.planAction(itemID: card.id, key: "pr#1", action: .approve)
        finish("计划在上面")
        await waitFor("交过去") { self.turns == 2 }
        XCTAssertEqual(agentd.params("turn.send")?["prompt"] as? String, "[plan-action] approve pr#1 plan=P1")
    }

    /// 派给别的模型的任务：聊天里说一声（手机上也看得到），它要的批准也在这里答。
    func testDispatchedTasksShowInTheChat() async throws {
        let (driver, hub) = try await addBot()
        try await say(hub, "分头做")
        let task = FakeAgentd.task("k1", session: "s7", status: "running")
        agentd.send("session.added", session: "s7", data: FakeAgentd.state("s7", provider: "codex", ["task": task]))
        await waitFor("派出去") { driver.tasks.count == 1 }
        await waitFor("说一声") { self.texts(hub, .system).contains { $0.contains("任务 k1") && $0.contains("gpt-6.3-astra") } }
        agentd.send("approval.requested", session: "s7", turn: "t7", data: ["approvalId": "b1", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "make"]]])
        await waitFor("它的权限") { hub.items.last?.permission?.requestID == "b1" }
        XCTAssertEqual(hub.items.last?.permission?.description.contains("任务 k1"), true)
        hub.answerPermission(itemID: try XCTUnwrap(hub.items.last).id, allow: false)
        await waitFor("答给任务") { self.agentd.params("approval.respond")?["sessionId"] as? String == "s7" }
        agentd.send("task.updated", session: "s7", data: FakeAgentd.task("k1", session: "s7", status: "completed"))
        await waitFor("做完") { self.texts(hub, .system).contains { $0.contains(AgentSessionText.status(.completed)) } }
        finish("派了")
        agentd.send("turn.started", turn: "t2", data: ["prompt": "[agentd task report: x", "origin": "tasks"])
        finish("汇总好了", id: "p2", turn: "t2")
        await waitFor("汇总") { self.texts(hub).last == "汇总好了" }
        XCTAssertEqual(texts(hub, .user), ["分头做"], "任务的结果不当成用户说的")
    }

    // MARK: 断开、重启

    /// App 重启：按名字认回来，离开时跑完的补上，看过的不重复，等着的审批和工具调用接着办。
    func testReattachesAfterAnAppRestart() async throws {
        let (first, hub) = try await addBot()
        try await say(hub, "一")
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("看过的", id: "a"), FakeAgentd.tool(["id": "1", "name": "Bash", "status": "running"])]])
        await waitFor("第一段") { self.texts(hub) == ["看过的"] }
        hub.saveNow()
        let turn: (String, String, [String: Any]) -> [String: Any] = { id, prompt, more in ["turnId": id, "prompt": prompt].merging(more) { $1 } }
        agentd.states = [FakeAgentd.state("s1", ["tag": "uterm-bot:" + first.id.uuidString.lowercased(), "nativeSessionId": "native-1",
            "earlierTurns": [turn("t1", "一", ["status": "completed", "transcript": ["parts": [FakeAgentd.text("看过的", id: "a"), FakeAgentd.text("错过的", id: "b")]]])],
            "turn": turn("t2", "[agentd task report: x", ["origin": "tasks", "status": "running",
                "transcript": ["parts": [] as [Any]],
                "approvals": [["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash"]]]],
                "hostCalls": [["callId": "c1", "tool": "notify", "arguments": ["text": "离开时"]]]])])]
        agentd.disconnect()
        makeRuntime()
        let (driver, again) = try await activate(first.id)
        await waitFor("补上") { self.texts(again).contains("错过的") }
        XCTAssertEqual(texts(again).filter { $0 == "看过的" }.count, 1)
        await waitFor("工具") { self.agentd.params("hostTool.respond")?["callId"] as? String == "c1" }
        XCTAssertTrue(again.isAwaitingPermission)
        XCTAssertTrue(driver.isWorking)
        XCTAssertEqual(driver.session?.remoteID, "s1")
        XCTAssertFalse(agentd.methods.contains("session.resume"), "会话还在，不用续接")
    }

    /// `agentd` 自己重启过：下一句话按会话 ID 续接，还是同一个上下文。
    func testResumesAfterAgentdRestarted() async throws {
        let (driver, hub) = try await addBot()
        try await say(hub, "一")
        finish("好")
        await waitFor("空下来") { !driver.isWorking }
        agentd.disconnect()
        await waitFor("重新连上") { self.agentd.connections == 2 && driver.state == .running }
        try hub.send(text: "二", files: [])
        await waitFor("续接") { self.agentd.params("session.resume") != nil }
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "native-1")
        XCTAssertNotNil(agentd.params("session.resume")?["hostTools"])
        await waitFor("交过去") { self.turns == 2 }
        XCTAssertEqual(texts(hub), ["好"])
    }

    /// 正交着断开了：那边收到过就不再交，没收到就重新交，都只有一遍。
    func testAMessageCutOffByADisconnectIsSentOnce() async throws {
        for isReceived in [true, false] {
            let (driver, hub) = try await addBot()
            let session = "s\(agentd.methods.filter { $0 == "session.new" }.count + 1)"
            try await say(hub, "一", session: session)
            finish("好", session: session)
            await waitFor("空下来") { !driver.isWorking }
            let before = turns
            agentd.answersRequests = false
            try hub.send(text: "二", files: [])
            await waitFor("交过去") { self.turns == before + 1 }
            let last: [String: Any] = isReceived ? ["turnId": "t2", "prompt": "二", "status": "running"] : ["turnId": "t1", "prompt": "一", "status": "completed"]
            agentd.states = [FakeAgentd.state(session, ["tag": "uterm-bot:" + driver.id.uuidString.lowercased(), "nativeSessionId": "native-1", "turn": last])]
            agentd.answersRequests = true
            agentd.disconnect()
            await waitFor("对上（收到过：\(isReceived)）") { hub.pendingEvents.isEmpty }
            XCTAssertEqual(turns, before + (isReceived ? 1 : 2))
            XCTAssertEqual(driver.session?.turns.filter { $0.prompt == "二" }.count, 1)
            agentd.states = []
            runtime.remove(driver.id)
        }
    }

    // MARK: 自动运行

    private func canRunAlone(approval: String? = nil) {
        agentd.capabilities += [AgentdWire.autoRunCapability, AgentdWire.approvalDefaultsCapability]
        agentd.approvalDefault = approval
    }

    private func auto(_ more: [String: Any] = [:]) -> [String: Any] {
        ["enabled": true, "turns": 0, "limit": 20].merging(more) { $1 }
    }

    /// 打开 uTerm、重启电脑之后：不用谁说话就把会话接上，定好的时间才到得了。
    func testRunningAloneOpensTheSessionWithoutSayingAnything() async throws {
        canRunAlone()
        let (driver, hub) = try await addBot { $0.sessionID = "native-1" }
        await waitFor("接上") { driver.session?.remoteID != nil }
        XCTAssertEqual(agentd.params("session.resume")?["autoRun"] as? Bool, true)
        XCTAssertEqual(turns, 0, "不花额度")
        XCTAssertEqual(BotCopy.idle(driver), ["自动运行已开启 · 有事会接着做", "自动运行已开启"])

        let next = Date(timeIntervalSince1970: 1_800_000_000)
        agentd.send("session.auto", data: auto(["nextRunAt": "2027-01-15T08:00:00Z", "missed": ["2026-12-24T01:02:03.4567Z"]]))
        await waitFor("下次") { driver.session?.auto?.nextRunAt == next }
        XCTAssertEqual(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first?.nextRunAt, next, "手机上也看得到")
        let lines = BotCopy.idle(driver)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("自动运行已开启 · 有事会接着做 · 下一个定时 "), lines[0])
        XCTAssertFalse(lines.contains { $0.contains("待命") }, "像是要到下一个定时才动")
        XCTAssertEqual(hub.items.filter { $0.text.hasPrefix("错过了") }.count, 1)

        agentd.send("turn.started", turn: "t1", data: ["prompt": "", "origin": "schedule"])
        finish("巡检好了")
        await waitFor("放进聊天") { self.texts(hub) == ["巡检好了"] }
        XCTAssertTrue(hub.items.contains { $0.text == AgentSessionText.notice(.schedule) })
        XCTAssertEqual(hub.items.filter { $0.text.hasPrefix("错过了") }.count, 1, "只说一次")

        agentd.send("session.auto", data: auto(["paused": true]))
        await waitFor("到上限") { driver.session?.auto?.isPaused == true }
        XCTAssertEqual(BotCopy.idle(driver).last, AgentSessionText.neverRuns)
        runtime.setRunsAlone(true, for: driver.id)
        await waitFor("接着") { self.agentd.params("session.auto")?["autoRun"] as? Bool == true }
        XCTAssertEqual(agentd.params("session.auto")?["start"] as? Bool, true)
    }

    /// 迁来的没点「开始」之前什么都不做；点了就接上、马上开工，不等定时。
    func testMigratedBotWaitsForTheUserToStart() async throws {
        canRunAlone()
        let (driver, _) = try await addBot { ($0.sessionID, $0.runsAlone) = ("native-1", nil) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(agentd.methods.contains("session.resume"))
        XCTAssertEqual(BotCopy.idle(driver).last, AgentSessionText.neverRuns)
        runtime.setRunsAlone(true, for: driver.id)
        await waitFor("马上开工") { self.agentd.params("session.auto")?["start"] as? Bool == true }
        XCTAssertEqual(turns, 0, "话由 agentd 说")
        agentd.send("turn.started", turn: "t1", data: ["prompt": "[agentd continue: x]", "origin": "continue"])
        finish("都做完了")
        await waitFor("放进聊天") { driver.hub.items.contains { $0.text == AgentSessionText.notice(.resume) } && !driver.isWorking }
        runtime.setRunsAlone(false, for: driver.id)
        await waitFor("关掉") { self.agentd.params("session.auto")?["autoRun"] as? Bool == false }
    }

    /// 只有 Claude Code 有；`agentd` 旧的一份没有。
    func testDoesNotClaimToRunAlone() async throws {
        let (old, _) = try await addBot { $0.sessionID = "native-1" }
        XCTAssertEqual(BotCopy.idle(old).last, AgentSessionText.neverRuns, "旧的一份还没退：不说已经开启")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(agentd.methods.contains("session.resume"))
    }

    func testCodexDoesNotRunAlone() async throws {
        canRunAlone()
        let (codex, _) = try await addBot { ($0.tool, $0.sessionID) = (.codex, "native-2") }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(agentd.methods.contains("session.resume"))
        XCTAssertEqual(BotCopy.idle(codex).last, AgentSessionText.neverRuns)
        XCTAssertEqual(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).last?.runsAlone, false)
    }

    // MARK: 迁移来的审批方式

    /// 刚迁来：照原来在终端里的。
    func testFreshMigrationKeepsTheOriginalApproval() async throws {
        canRunAlone(approval: "ai")
        let (driver, _) = try await addBot { ($0.runsAlone, $0.approvalSource) = (nil, .console) }
        await waitFor("照原来的") { self.store.profile(driver.id)?.approvalMode == .ai }
        XCTAssertNil(driver.originalApproval, "不用问")
    }

    /// 更早迁来的：不替用户改，点了才恢复；点现在这一种 = 保持。
    func testEarlierMigrationAsksBeforeRestoring() async throws {
        canRunAlone(approval: "ai")
        for chosen in [AgentdApprovalMode.ai, .ask] {
            let (driver, _) = try await addBot { ($0.runsAlone, $0.approvalSource) = (nil, nil) }
            await waitFor("标记") { driver.originalApproval == .ai }
            XCTAssertEqual(store.profile(driver.id)?.approvalMode, .ask)
            XCTAssertEqual(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first?.originalApproval, "ai")
            // 从手机上选也一样。
            let reply = await ConsoleRemote.perform(.init(action: .configure, console: driver.id, options: .init(approvalMode: chosen.rawValue)),
                                                    store: store, runtime: runtime, allowed: true)
            XCTAssertNil(reply.error)
            XCTAssertEqual(store.profile(driver.id)?.approvalMode, chosen)
            XCTAssertEqual(store.profile(driver.id)?.approvalSource, .settled)
            XCTAssertNil(driver.originalApproval)
            runtime.remove(driver.id)
        }
    }

    /// 输入框里换的和「编辑 bot…」是同一份；正在跑的一轮不动，下一条起生效；它自己开始的几轮现在就告诉 `agentd`。
    func testComposerOptionsAreTheProfile() async throws {
        canRunAlone()
        let (driver, hub) = try await addBot { ($0.sessionID, $0.model) = ("native-1", "opus") }
        await waitFor("接上") { driver.session?.remoteID != nil }
        var options = driver.options
        XCTAssertEqual(options.model, "opus")
        options.approvalMode = .auto
        driver.choose(options)
        XCTAssertEqual(store.profile(driver.id)?.approvalMode, .auto)
        await waitFor("告诉那边") { self.agentd.params("session.auto")?["approvalMode"] as? String == "auto" }
        XCTAssertEqual(agentd.params("session.auto")?["start"] as? Bool, false, "只是换设置，不开工")

        // 手机上换模型：审批方式不动。
        let reply = await ConsoleRemote.perform(.init(action: .configure, console: driver.id, options: .init(model: "haiku", effort: "low")),
                                                store: store, runtime: runtime, allowed: true)
        XCTAssertNil(reply.error)
        XCTAssertEqual(driver.options, .init(model: "haiku", effort: "low", approvalMode: .auto))
        try await say(hub, "接着")
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "haiku")
        XCTAssertEqual(agentd.params("turn.send")?["approvalMode"] as? String, "auto")

        // 这种工具没有的方式不收。
        let (agy, _) = try await addBot { $0.tool = .antigravity }
        let refused = await ConsoleRemote.perform(.init(action: .configure, console: agy.id, options: .init(approvalMode: "readonly")),
                                                  store: store, runtime: runtime, allowed: true)
        XCTAssertNotNil(refused.error)
        XCTAssertEqual(store.profile(agy.id)?.approvalMode, .ask)
    }

    /// 原来就不问任何事：迁移时也不自己放开。
    func testFullAccessIsNeverRestoredByItself() async throws {
        canRunAlone(approval: "full-access")
        let (driver, _) = try await addBot { ($0.runsAlone, $0.approvalSource) = (nil, .console) }
        await waitFor("提示") { driver.originalApproval == .fullAccess }
        XCTAssertEqual(store.profile(driver.id)?.approvalMode, .ask)
    }

    // MARK: 旧控制台还在跑

    func testWaitsWhileTheSessionIsOpenElsewhere() async throws {
        isOpenElsewhere = true
        let (driver, hub) = try await addBot { $0.sessionID = "legacy" }
        await waitFor("占着") { driver.state == .occupied }
        try hub.send(text: "接着", files: [])
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(agentd.methods.contains("session.resume"), "两边不能同时写同一个会话")
        XCTAssertEqual(hub.pendingEvents.count, 1, "话留着")
        let info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertEqual(info.failure, BotCopy.occupied, "手机上说清楚为什么")

        isOpenElsewhere = false
        await waitFor("接上") { self.agentd.params("session.resume") != nil }
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "legacy")
        await waitFor("交过去") { hub.pendingEvents.isEmpty }
        XCTAssertEqual(driver.state, .running)
        // 接上之后别的地方开不了它。
        XCTAssertNotNil(writers.chat(holding: .init(tool: .claude, sessionID: "legacy")))
    }

    // MARK: 起停、换设置

    func testStopKeepsTheMessagesAndTheSession() async throws {
        let (driver, hub) = try await addBot()
        try await say(hub, "一")
        finish("好")
        await waitFor("空下来") { !driver.isWorking }
        runtime.stop(driver.id)
        XCTAssertEqual(driver.state, .stopped)
        await waitFor("放掉") { self.agentd.methods.contains("session.close") }
        try hub.send(text: "二", files: [])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(turns, 1)
        runtime.start(driver.id)
        await waitFor("启动后再交") { self.turns == 2 }
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "native-1")
    }

    func testChangingTheToolStartsOverButTheModelDoesNot() async throws {
        let (driver, hub) = try await addBot { $0.startPrompt = "/triage" }
        try await say(hub, "一")
        finish("好")
        await waitFor("空下来") { !driver.isWorking }
        var profile = try XCTUnwrap(store.profile(driver.id))
        profile.model = "opus"
        runtime.save(profile)
        XCTAssertEqual(store.profile(driver.id)?.sessionID, "native-1")
        try await say(hub, "二", turn: "t2")
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "opus")
        finish("好", id: "p2", turn: "t2")
        await waitFor("空下来") { !driver.isWorking }

        profile.tool = .codex
        profile.model = nil
        runtime.save(profile)
        XCTAssertNil(store.profile(driver.id)?.sessionID, "Codex 接不上 Claude 的会话")
        XCTAssertEqual(hub.agentName, AgentHistoryTool.codex.displayName)
        try hub.send(text: "三", files: [])
        await waitFor("新会话") { self.agentd.params("session.new")?["provider"] as? String == "codex" }
        XCTAssertNil(agentd.params("session.new")?["onlyHostMcpServers"])
    }

    /// 换工具：聊天留着，开新会话，最近的聊天随下一句带过去一次；换回来接着用原来的会话，只带离开期间的。
    func testChangingTheToolCarriesTheRecentChat() async throws {
        agentd.capabilities.append(AgentdWire.antigravityToolsCapability)
        let (driver, hub) = try await addBot()
        try await say(hub, "部署到哪台？")
        XCTAssertFalse(runtime.canChangeTool(of: driver.id), "正忙")
        var profile = try XCTUnwrap(store.profile(driver.id))
        profile.tool = .antigravity
        profile.name = "改名"
        runtime.save(profile)
        XCTAssertEqual(store.profile(driver.id)?.tool, .claude, "忙的时候不换")
        XCTAssertEqual(store.profile(driver.id)?.name, "改名")
        finish("web-1")
        await waitFor("空下来") { !hub.isWorking && self.texts(hub) == ["web-1"] }
        XCTAssertTrue(runtime.canChangeTool(of: driver.id))

        profile = try XCTUnwrap(store.profile(driver.id))
        profile.tool = .antigravity
        runtime.save(profile)
        XCTAssertNil(store.profile(driver.id)?.sessionID)
        XCTAssertEqual(texts(hub).first, "web-1", "聊天留着")
        XCTAssertEqual(hub.items.first { $0.text == "web-1" }?.agent, "Claude", "说这句的不是新来的")
        XCTAssertTrue(texts(hub, .system).last?.contains("2") == true, "界面上看得到带了几条：\(texts(hub, .system))")

        let sent = turns
        try hub.send(text: "那就部署", files: [])
        await waitFor("交过去") { self.turns == sent + 1 && hub.pendingEvents.isEmpty }
        XCTAssertEqual(agentd.params("session.new")?["provider"] as? String, "antigravity")
        XCTAssertEqual(agentd.params("session.new")?["dispatch"] as? Bool, true)
        let prompt = try XCTUnwrap(agentd.params("turn.send")?["prompt"] as? String)
        XCTAssertTrue(prompt.contains("User: 部署到哪台？\n\nClaude: web-1\n[End"), prompt)
        XCTAssertTrue(prompt.hasSuffix("\n\n那就部署"), prompt)
        XCTAssertEqual(prompt.components(separatedBy: "那就部署").count, 2, "这一句不算之前的聊天")
        agentd.send("session.opened", session: "s2", turn: "t2", data: ["nativeSessionId": "agy-1"])
        finish("部署好了", id: "p2", session: "s2", turn: "t2")
        await waitFor("答完") { !hub.isWorking && self.store.profile(driver.id)?.sessionID == "agy-1" }
        try hub.send(text: "再看看", files: [])
        await waitFor("第二句") { self.agentd.params("turn.send")?["prompt"] as? String == "再看看" }
        finish("好的", id: "p3", session: "s2", turn: "t3")
        await waitFor("答完") { !hub.isWorking }

        profile = try XCTUnwrap(store.profile(driver.id))
        profile.tool = .claude
        runtime.save(profile)
        try hub.send(text: "回来了", files: [])
        await waitFor("续接") { self.agentd.params("session.resume")?["nativeSessionId"] as? String == "native-1" }
        await waitFor("交过去") { hub.pendingEvents.isEmpty }
        let back = try XCTUnwrap(agentd.params("turn.send")?["prompt"] as? String)
        XCTAssertTrue(back.contains("Antigravity: 部署好了"), back)
        XCTAssertFalse(back.contains("web-1"), "它自己记得的不再带：\(back)")
    }

    /// 等着批准时不换；换过之后批准旧卡片，把那一项的内容一起带给没见过它的会话。
    func testOldCardsKeepTheirMeaningAfterAChange() async throws {
        let (driver, hub) = try await addBot()
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(planID: "P1", title: "发布", items: [
            ConsolePlanItem(key: "pr#1", summary: "合并 #1", draft: "Thanks!"), ConsolePlanItem(key: "pr#2", summary: "合并 #2")])), files: [])
        XCTAssertTrue(runtime.canChangeTool(of: driver.id), "没批的计划卡片不挡着")
        var profile = try XCTUnwrap(store.profile(driver.id))
        profile.tool = .codex
        runtime.save(profile)
        hub.planAction(itemID: try XCTUnwrap(hub.items.first?.id), key: "pr#1", action: .approve)
        await waitFor("交过去") { self.turns == 1 }
        let prompt = try XCTUnwrap(agentd.params("turn.send")?["prompt"] as? String)
        XCTAssertTrue(prompt.contains("[plan-action] approve pr#1 plan=P1"), prompt)
        XCTAssertTrue(prompt.contains("pr#1: 合并 #1") && prompt.contains("Thanks!"), prompt)

        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash", "command": "ls"]]])
        await waitFor("审批") { hub.isAwaitingPermission }
        XCTAssertFalse(runtime.canChangeTool(of: driver.id))
    }

    func testCarriedChatIsBounded() {
        let items = (0..<200).map { ConsoleChatItem(role: $0 % 2 == 0 ? .user : .claude, kind: .message, text: "第 \($0) 条" + String(repeating: "字", count: $0 == 199 ? 5000 : 100)) }
        let carried = BotPrompt.carried(items, carry: .init(from: "Claude"))
        XCTAssertLessThanOrEqual(carried?.count ?? 0, 30)
        XCTAssertLessThan(carried?.text.count ?? .max, 9_000)
        XCTAssertTrue(carried?.text.contains("第 199 条") == true)
        XCTAssertNil(BotPrompt.carried([], carry: .init(from: "Claude")))
    }

    /// 旧的 `agentd` 不能给 Antigravity 加工具：说清楚，不在没有工具的样子下跑。
    func testAntigravityNeedsANewerAgentd() async throws {
        let (driver, hub) = try await addBot { $0.tool = .antigravity }
        XCTAssertEqual(driver.state, .failed(AgentSessionText.message(for: AgentdWire.Failure.outdated)))
        try hub.send(text: "在吗", files: [])
        XCTAssertEqual(turns, 0)
        XCTAssertFalse(AgentHistoryTool.antigravity.approvalModes.contains(.readOnly))
    }

    func testANewBotSaysItsOpening() async throws {
        let profile = BotProfile(name: "triage", directory: "/srv/shop", startPrompt: "/triage")
        runtime.create(profile)
        await waitFor("开场白") { self.turns == 1 }
        XCTAssertEqual(agentd.params("turn.send")?["prompt"] as? String, "/triage")
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        XCTAssertEqual(texts(hub, .user), ["/triage"])
        agentd.send("session.opened", data: ["nativeSessionId": "native-1"])
        finish("好")
        await waitFor("记下会话") { self.store.profile(profile.id)?.sessionID == "native-1" }
        runtime.newSession(profile.id)
        XCTAssertNil(store.profile(profile.id)?.sessionID)
        await waitFor("新会话也说") { self.turns == 2 }
        XCTAssertFalse(agentd.methods.contains("session.resume"))
    }

    func testRemovingClosesTheSessionAndDeletesTheChat() async throws {
        let (driver, hub) = try await addBot()
        try await say(hub, "一")
        hub.saveNow()
        let chat = ConsoleChatStorage(botID: driver.id, base: directory).directory
        XCTAssertTrue(FileManager.default.fileExists(atPath: chat.path))
        runtime.remove(driver.id)
        await waitFor("放掉") { self.agentd.methods.contains("session.close") }
        XCTAssertNil(runtime.driver(for: driver.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: chat.path))
    }

    /// App 更新了、旧的 `agentd` 还驻留着：不在它上面开会话，说清楚怎么办；换成新的一份之后接着来。
    func testAnOlderAgentdIsNotUsed() async throws {
        agentd.capabilities = []
        let (driver, hub) = try await addBot()
        await waitFor("说明原因") { if case .failed = driver.state { true } else { false } }
        try hub.send(text: "在吗", files: [])
        XCTAssertFalse(agentd.methods.contains("session.new"))
        XCTAssertEqual(hub.pendingEvents.count, 1)

        agentd.disconnect()
        agentd.capabilities = [AgentdWire.hostToolsCapability]
        await waitFor("断开") { self.agentd.isDisconnected }
        driver.activate()
        await waitFor("排着的交过去") { self.agentd.methods.contains("turn.send") }
    }

    /// 没带执行程序的构建：说清楚，不假装在跑；消息排着。
    func testWithoutTheHelper() async throws {
        runtime = BotRuntime(store: store, environment: .fake(host: host, isAvailable: false), makeHub: { [directory] in
            ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(botID: $0, base: directory!))
        })
        let (driver, hub) = try await addBot()
        guard case .failed = driver.state else { return XCTFail("\(driver.state)") }
        try hub.send(text: "在吗", files: [])
        XCTAssertEqual(agentd.connections, 0)
        XCTAssertEqual(hub.pendingEvents.count, 1)
    }
}
