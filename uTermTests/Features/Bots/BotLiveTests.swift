import XCTest
@testable import uTerm

/// 真的走一遍：bot → 辅助程序 → 包里的 `agentd` → 真的 Claude Code。会花少量额度，默认跳过，`TEST_RUNNER_UTERM_BOT_LIVE=1` 打开；
/// 要先 `scripts/build-agentd.sh` 再构建。旧控制台的数据是现造的，不碰用户的；`agentd` 是自己起的一份（`IsolatedAgentd`），不碰用户正开着的 App 的那一份。
@MainActor
final class BotLiveTests: XCTestCase {
    private var defaults: UserDefaults!
    private var base: URL!
    private let suite = "BotLiveTests-\(UUID().uuidString)"
    private var host: AgentdHost!
    private var agentd: IsolatedAgentd!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_BOT_LIVE"] == "1", "要花额度，默认不跑")
        try XCTSkipUnless(AgentdHelper.isBundled, "包里没有 agentd")
        defaults = UserDefaults(suiteName: suite)
        agentd = try await IsolatedAgentd.start()
        base = FileManager.default.temporaryDirectory.appending(path: "bot-live-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        await agentd?.stop()
        defaults?.removePersistentDomain(forName: suite)
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    /// 像 App 刚启动：新的连接、新的一套，存着的数据还是那份。
    private func launch() async throws -> BotRuntime {
        host = AgentdHost(writers: AgentSessionWriters(), connect: { [agentd] in try agentd!.connect() })
        var environment = BotRuntime.Environment.live
        environment.host = host
        environment.isAvailable = { true }
        let base = base!
        let store = BotStore(defaults: defaults)
        BotMigration.run(store: store, base: base)
        let runtime = BotRuntime(store: store, environment: environment, makeHub: {
            ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(botID: $0, base: base))
        })
        runtime.startAll()
        return runtime
    }

    /// 说一句，等它做完；路上要的权限都批准。返回这一轮说的话。
    private func ask(_ driver: BotDriver, _ text: String, files: [(name: String, data: Data)] = []) async throws -> String {
        let hub = driver.hub, before = hub.items.count
        try hub.send(text: text, files: files)
        return try await settle(driver, from: before)
    }

    private func settle(_ driver: BotDriver, from before: Int) async throws -> String {
        let hub = driver.hub
        let deadline = Date().addingTimeInterval(120)
        repeat {
            for item in hub.items where item.kind == .permission && item.verdict == nil {
                print("BOT-LIVE 权限 \(item.permission?.toolName ?? "") \(item.permission?.inputPreview?.prefix(120) ?? "")")
                hub.answerPermission(itemID: item.id, allow: true)
            }
            try await Task.sleep(for: .milliseconds(100))
            if case .failed(let message) = driver.state { throw BotTools.Failure(message) }
            guard Date() < deadline else { throw BotTools.Failure("等太久了：\(driver.state)") }
        } while !hub.pendingEvents.isEmpty || driver.isWorking || !(driver.session?.turns.last?.isFinished ?? false)
        try await Task.sleep(for: .milliseconds(200))
        let said = hub.items.dropFirst(before).filter { $0.role == .claude && $0.kind == .message }.map(\.text).joined(separator: "\n")
        print("BOT-LIVE 回复：\(said.prefix(300))")
        return said
    }

    func testMigratedConsoleKeepsItsContextAndWorks() async throws {
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-bot-live.XXXXXX)\" && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(directory.hasPrefix("/private/tmp/uterm-bot-live."), directory)

        // 一个有内容的会话，当成旧控制台留下的。
        let first = try await launch()
        let old = BotProfile(name: "旧的", directory: directory, model: "haiku")
        first.store.upsert(old)
        first.startAll()
        let oldDriver = try XCTUnwrap(first.driver(for: old.id))
        _ = try await ask(oldDriver, "暗号是 蓝鲸42。记住它，只回复：好")
        let sessionID = try XCTUnwrap(first.store.profile(old.id)?.sessionID)
        first.remove(old.id)
        try await Task.sleep(for: .seconds(1))

        // 造旧数据，迁移，接着原来的会话聊。
        let id = UUID()
        defaults.set(try JSONEncoder().encode([BotMigration.Console(id: id, name: "分诊", directory: directory, startPrompt: "", model: "haiku")]),
                     forKey: DefaultsKey.consoleProfiles)
        var archive = ConsoleChatArchive(items: [ConsoleChatItem(role: .claude, kind: .message, text: "旧聊天")])
        archive.sessionIDs = [sessionID]
        try ConsoleChatStorage.legacyConsole(id, base: base).save(archive)
        let runtime = try await launch()
        let driver = try XCTUnwrap(runtime.driver(for: id))
        XCTAssertEqual(driver.hub.items.map(\.text), ["旧聊天"])
        let recalled = try await ask(driver, "暗号是什么？只回复暗号。")
        XCTAssertTrue(recalled.contains("蓝鲸42"), recalled)
        XCTAssertEqual(runtime.store.profile(id)?.sessionID, sessionID, "还是同一个会话")

        // 发卡片，批准，它照做、把结果写回卡片。
        _ = try await ask(driver, "用 send_plan_card 发一张卡片：plan_id 是 P1，一项，key 是 k1，summary 是「在当前目录写 ok.txt，内容是 ok」。发完只回复：等批准")
        let card = try XCTUnwrap(driver.hub.items.last { $0.kind == .plan })
        let before = driver.hub.items.count
        driver.hub.planAction(itemID: card.id, key: "k1", action: .approve)
        _ = try await settle(driver, from: before)
        let written = try await shell.exec("cat \"\(directory)/ok.txt\"")
        XCTAssertEqual(written.trimmingCharacters(in: .whitespacesAndNewlines), "ok")
        XCTAssertEqual(driver.hub.items.first { $0.id == card.id }?.itemStates?["k1"]?.status, ConsoleWire.ItemStatus.executed)

        // 附件：读得到，不用批准。
        let permissions = driver.hub.items.filter { $0.kind == .permission }.count
        let read = try await ask(driver, "读附件，只回复里面的内容。", files: [("note.txt", Data("橙子7".utf8))])
        XCTAssertTrue(read.contains("橙子7"), read)
        XCTAssertEqual(driver.hub.items.filter { $0.kind == .permission }.count, permissions, "读自己收到的附件不问")

        // App 重启：会话还在 `agentd` 里，认回来接着聊，聊过的不重复。
        driver.hub.saveNow()
        let count = driver.hub.items.count
        let remote = driver.session?.remoteID
        let again = try await launch()
        let reattached = try XCTUnwrap(again.driver(for: id))
        await waitFor("认回来", within: 20) { reattached.session?.remoteID == remote }
        XCTAssertEqual(reattached.hub.items.count, count)

        // 派给别的会话，结果自己送回来。
        _ = try await ask(reattached, "用 dispatch_task 派一个任务：provider claude，model haiku，access read，提示词是「读 ok.txt，只回复它的内容」。派完就结束这一轮，等结果。")
        await waitFor("派出去", within: 60) { !reattached.tasks.isEmpty }
        await waitFor("结果送回", within: 120) { reattached.session?.turns.last?.isReport == true && !reattached.isWorking }
        XCTAssertEqual(reattached.tasks.first?.task?.status, .completed)
        print("BOT-LIVE 聊天：\(reattached.hub.items.map { "\($0.role.rawValue):\($0.text.prefix(60))" })")

        for task in reattached.tasks { host.close(task) }
        again.remove(id)
        try await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: BotRuntime.Environment.live.attachments(id).deletingLastPathComponent())
    }

    /// 后台任务做完了自己接着；定的时间写得出来；`agentd` 重启后不说话就恢复。
    func testGoesOnAlone() async throws {
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-bot-live.XXXXXX)\" && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let runtime = try await launch()
        let bot = BotProfile(name: "自己跑", directory: directory, model: "haiku", approvalMode: .auto)
        runtime.store.upsert(bot)
        runtime.startAll()
        let driver = try XCTUnwrap(runtime.driver(for: bot.id))
        _ = try await ask(driver, "用 Bash 工具（run_in_background: true）运行 sleep 8，然后立刻结束这一轮，不要等它，只回复：等着。它做完之后只回复：醒了")
        await waitFor("在等后台任务") { (driver.session?.auto?.background ?? 0) > 0 || driver.session?.turns.last?.origin == .background }
        await waitFor("自己接着", within: 60) { driver.session?.turns.last?.origin == .background && !driver.isWorking }
        XCTAssertTrue(driver.hub.items.contains { $0.text == AgentSessionText.notice(.background) })

        _ = try await ask(driver, "用 CronCreate 定一个每天 03:17 的任务，提示词是「只回复：早」。定好只回复：好")
        await waitFor("下次") { driver.session?.auto?.nextRunAt != nil }
        let next = try XCTUnwrap(driver.session?.auto?.nextRunAt)
        XCTAssertEqual(Calendar.current.component(.hour, from: next), 3)
        print("BOT-LIVE \(BotCopy.idle(driver)[0])")

        // 像重启过电脑：`agentd` 没了，App 也从头来。
        driver.hub.saveNow()
        await agentd.stop()
        agentd = try await IsolatedAgentd.start()
        let again = try await launch()
        let restored = try XCTUnwrap(again.driver(for: bot.id))
        await waitFor("不说话就恢复", within: 30) { restored.session?.auto?.nextRunAt == next }
        XCTAssertEqual(restored.session?.turns.count, 0, "没有花额度")
        again.setRunsAlone(false, for: bot.id)
        await waitFor("关掉", within: 10) { restored.session?.auto?.isEnabled == false }
        XCTAssertNil(restored.session?.auto?.nextRunAt)
        again.remove(bot.id)
        try await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: BotRuntime.Environment.live.attachments(bot.id).deletingLastPathComponent())
    }

    /// 后台的活跑到一半 `agentd` 没了：重新打开后自己接着做，不用等人说话。用户点「开始」马上开工，没有事就待命。
    func testGoesOnWithWorkThatWasCutOff() async throws {
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-bot-live.XXXXXX)\" && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let runtime = try await launch()
        let bot = BotProfile(name: "断了接着", directory: directory, model: "haiku", approvalMode: .auto)
        runtime.store.upsert(bot)
        runtime.startAll()
        let driver = try XCTUnwrap(runtime.driver(for: bot.id))
        _ = try await ask(driver, "用 Agent 工具（run_in_background: true，model haiku）派一个子代理，提示词是「运行 sleep 60，然后回复：好」。派完立刻结束这一轮，只回复：派了。如果以后发现它中断了，不要重新派，只回复：知道它断了")
        await waitFor("子代理在跑") { (driver.session?.auto?.background ?? 0) > 0 }
        driver.hub.saveNow()
        await agentd.stop()
        agentd = try await IsolatedAgentd.start()
        let again = try await launch()
        let restored = try XCTUnwrap(again.driver(for: bot.id))
        await waitFor("自己接着", within: 90) { restored.session?.turns.last?.origin == .resume && !restored.isWorking }
        print("BOT-LIVE 接着：\(restored.hub.items.suffix(2).map(\.text))")

        // 都了结了：再开一次不花额度。
        restored.hub.saveNow()
        await agentd.stop()
        agentd = try await IsolatedAgentd.start()
        let third = try await launch()
        let quiet = try XCTUnwrap(third.driver(for: bot.id))
        await waitFor("接上", within: 20) { quiet.session?.remoteID != nil }
        try await Task.sleep(for: .seconds(12))
        XCTAssertEqual(quiet.session?.turns.count, 0, "没有断掉的就不开工")

        third.setRunsAlone(true, for: bot.id)
        await waitFor("点了就开工", within: 60) { quiet.session?.turns.last?.origin == .resume && !quiet.isWorking }
        print("BOT-LIVE 开始：\(quiet.hub.items.suffix(1).map(\.text))")
        third.remove(bot.id)
        try await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: BotRuntime.Environment.live.attachments(bot.id).deletingLastPathComponent())
    }

    /// 两个子代理：一个等批准，另一个照常做；一轮结束后还看得到走到哪一步。
    func testSubagentsKeepReporting() async throws {
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-bot-live.XXXXXX)\" && echo 1 > one.txt && echo 2 > two.txt && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        let runtime = try await launch()
        let bot = BotProfile(name: "两个子代理", directory: directory, model: "haiku", approvalMode: .ask)
        runtime.store.upsert(bot)
        runtime.startAll()
        let driver = try XCTUnwrap(runtime.driver(for: bot.id))
        try driver.hub.send(text: "用 Agent 工具（run_in_background: true，model haiku）同时派两个子代理，派完立刻结束这一轮。甲的提示词：「用 Bash 运行 touch made.txt，然后回复：好」。乙的提示词：「用 Read 读当前目录的 one.txt，再用 Read 读 two.txt，然后回复：好」。", files: [])
        await waitFor("甲等批准", within: 90) { driver.session?.approvals.contains { $0.subagentID != nil } == true }
        let session = try XCTUnwrap(driver.session)
        let asking = try XCTUnwrap(session.approvals.first { $0.subagentID != nil }?.subagentID)
        print("BOT-LIVE \(AgentSessionText.title(of: session.approvals[0], owner: session, in: session))")
        await waitFor("乙照常做完", within: 60) { session.background.contains { $0.id != asking && $0.status == .completed } }
        let other = try XCTUnwrap(session.background.first { $0.id != asking })
        print("BOT-LIVE 乙：\(other.steps.map { AgentToolPresentation($0.toolCallForTesting).target }) 用时 \(other.duration ?? 0)")
        XCTAssertGreaterThanOrEqual(other.steps.count, 1)
        for item in driver.hub.items where item.kind == .permission && item.verdict == nil { driver.hub.answerPermission(itemID: item.id, allow: true) }
        await waitFor("甲做完", within: 60) { session.background.first { $0.id == asking }?.status == .completed }
        let made = try await shell.exec("ls \"\(directory)\"")
        XCTAssertTrue(made.contains("made.txt"))
        runtime.remove(bot.id)
        try await Task.sleep(for: .seconds(1))
        try? FileManager.default.removeItem(at: BotRuntime.Environment.live.attachments(bot.id).deletingLastPathComponent())
    }
}

private extension AgentTranscriptItem {
    var toolCallForTesting: AgentToolCall { if case .toolCall(let call) = kind { call } else { AgentToolCall(toolUseID: nil, name: "", summary: "") } }
}
