import XCTest
@testable import uTerm

/// Code 标签页里经 `agentd` 跑的会话：新开、从记录直接续接、同一个会话只有一边在写、派出的任务放在哪、跑过的照样列出来。
@MainActor
final class CodeTabChatTests: XCTestCase {
    /// 旧版 Code 留下、接回成普通终端的会话。
    private final class OldTerminal: AgentTerminalActivity { var agentHasExited = false }

    private static let shop = "/srv/shop"
    private let agentd = FakeAgentd()
    private let writers = AgentSessionWriters()
    private var isBundled = true
    private lazy var host: AgentdHost = {
        let host = AgentdHost(writers: writers, retryDelays: [], connect: { [agentd] in try agentd.connect() })
        host.onNativeSession = { [defaults] in AgentChatLedger.record($0, in: defaults!) }
        return host
    }()
    private var use = AgentSessionUse.free
    private var asked: [AgentSessionUse.Target] = []
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "CodeTabChatTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func session(_ id: String, isListed: Bool = true) -> AgentHistoryFakeSource.Session {
        .init(id: id, projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "会话 \(id)",
              modifiedAt: Date().addingTimeInterval(-60), isListed: isListed)
    }

    private func makeCode(_ sessions: [AgentHistoryFakeSource.Session], chat: Bool = true) async -> (CodeTabModel, AgentHistoryModel) {
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions),
                                        preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        let code = CodeTabModel(hostName: "mac", directory: Self.shop)
        if chat {
            code.chatHost = CodeTabChatHost(isAvailable: { [unowned self] in isBundled }, host: host,
                                            use: { [unowned self] in
                asked.append($0)
                return use
            }, defaults: defaults)
        }
        code.install(AgentHistoryConnection(history: history))
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(10)) }
        return (code, history)
    }

    private func file(_ history: AgentHistoryModel, _ id: String) throws -> AgentHistorySessionFile {
        try XCTUnwrap(history.files.first { $0.sessionID == id })
    }

    private func say(_ code: CodeTabModel, _ file: AgentHistorySessionFile, _ prompt: String = "接着") async -> Bool {
        await code.continueRecord(file, prompt: prompt, options: .init())
    }

    /// 跑不了会话的主机：什么都不开、不替用户开终端，说明原因。
    func testSaysWhyWhereUnsupported() async throws {
        let (code, history) = await makeCode([session("a")])
        var terminals = 0
        code.openTerminal = { _ in terminals += 1 }
        isBundled = false
        let a = try file(history, "a")
        XCTAssertFalse(code.canChat(with: .claude))
        XCTAssertFalse(code.continuesInline(a))
        code.resume(a)
        XCTAssertEqual(code.detail, .transcript, "记录照样看")
        XCTAssertNotNil(code.notice)
        code.startNewSession(tool: .claude, in: Self.shop)
        XCTAssertTrue(code.chats.isEmpty)
        XCTAssertEqual(terminals, 0)
        XCTAssertEqual(agentd.connections, 0)
        let (ssh, _) = await makeCode([session("a")], chat: false)
        XCTAssertFalse(ssh.canChat(with: .claude))
        isBundled = true
        XCTAssertFalse(code.canChat(with: .antigravity), "还没连上，不知道 `agentd` 认不认它")
    }

    /// Antigravity：`agentd` 认得才能跑；不能派任务。旧的一份跑不了。
    func testAntigravityNeedsAnAgentdThatKnowsIt() async throws {
        let (code, _) = await makeCode([])
        await code.connectChats()
        code.startNewSession(tool: .antigravity, in: Self.shop)
        let chat = try XCTUnwrap(code.chats.first)
        XCTAssertTrue(chat.send("你好"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.params("session.new")?["provider"] as? String, "antigravity")
        XCTAssertEqual(agentd.params("session.new")?["dispatch"] as? Bool, false)

        agentd.capabilities = [AgentdWire.hostToolsCapability]
        agentd.disconnect()
        await waitFor("断开") { chat.isEnded }
        await code.reconnectChats()
        XCTAssertFalse(code.canChat(with: .antigravity))
        XCTAssertTrue(code.canChat(with: .claude))
    }

    func testBlankSessionIsDropped() async throws {
        let (code, _) = await makeCode([session("a")])
        code.startNewSession(tool: .claude, in: Self.shop)
        let chat = try XCTUnwrap(code.chats.first)
        XCTAssertEqual(code.detail, .chat(chat.id))

        // 什么都没说就离开：不留着。打了字的留着。
        code.showNewSessionPage()
        code.dropBlankChat(chat.id)
        XCTAssertTrue(code.chats.isEmpty)
        let kept = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        kept.draft = "想一想"
        code.dropBlankChat(kept.id)
        XCTAssertEqual(code.chats.map(\.id), [kept.id])
        XCTAssertEqual(agentd.connections, 0, "没说话之前什么都不起")
    }

    // MARK: 先用哪种审批方式

    func testNewSessionsStartInTheModeOfTheTerminal() async throws {
        agentd.capabilities.append(AgentdWire.approvalDefaultsCapability)
        agentd.approvalDefault = "ai"
        let (code, _) = await makeCode([])
        await host.start()
        let first = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        await waitFor("照终端里的") { first.options.approvalMode == .ai }

        // 选过的记住，同一个项目的下一个会话沿用；别的项目、别的工具不受影响。
        first.options.approvalMode = .auto
        code.chatHost?.choseApproval(.auto, in: first)
        let second = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop + "/"))
        await waitFor("沿用") { second.options.approvalMode == .auto }
        let other = try XCTUnwrap(code.startChat(tool: .claude, in: "/srv/other"))
        await waitFor("别的项目") { other.options.approvalMode == .ai }

        // 完全访问每次都要自己选。
        code.chatHost?.choseApproval(.fullAccess, in: first)
        let third = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        await waitFor("不沿用完全访问") { third.options.approvalMode == .ai }
    }

    /// 说不出来的（旧的 `agentd`、没连上）每次询问，也不为了问这个去连。
    func testUnknownModeAsks() async throws {
        let (code, _) = await makeCode([])
        let chat = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(chat.options.approvalMode, .ask)
        XCTAssertEqual(agentd.connections, 0)
    }

    /// 关掉标签页，会话照旧跑着；别的标签页看到的是同一批。
    func testSessionsOutliveTheTab() async throws {
        let (code, _) = await makeCode([])
        let chat = try XCTUnwrap(code.startChat(tool: .codex, in: Self.shop))
        XCTAssertTrue(chat.send("你好"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        code.close()
        XCTAssertEqual(chat.phase, .running)
        XCTAssertFalse(agentd.isDisconnected)
        let (other, _) = await makeCode([])
        XCTAssertEqual(other.chats.map(\.id), [chat.id])
        XCTAssertEqual(other.busyChatCount, 1)
    }

    // MARK: 从记录续接

    func testTypingUnderARecordContinuesIt() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        code.resume(a)
        XCTAssertEqual(code.detail, .transcript, "「继续」只是打开它的记录")
        XCTAssertTrue(code.continuesInline(a))
        let sent = await say(code, a)
        XCTAssertTrue(sent)
        await waitFor("续接") { self.agentd.params("session.resume")?["nativeSessionId"] as? String == "a" }
        let chat = try XCTUnwrap(code.chats.first)
        XCTAssertEqual(code.detail, .chat(chat.id))
        XCTAssertEqual(code.title(of: chat), "会话 a")
        XCTAssertEqual(code.record(of: chat), a, "侧栏里就是它那份记录的那一行")

        code.endChat(chat.id)
        XCTAssertEqual(history.selectedFile, a, "结束之后回到记录")
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "a")))
    }

    func testRunningSessionIsNotOpenedTwice() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        _ = await say(code, a)
        let chat = try XCTUnwrap(code.chats.first)
        history.select(a)
        code.historySelectionChanged()
        code.resume(a)
        XCTAssertEqual(code.detail, .chat(chat.id), "切到它那里")
        let again = await say(code, a, "再说一句")
        XCTAssertFalse(again, "上一轮没完，字留着")
        XCTAssertEqual(code.chats.count, 1, "不开第二个")
    }

    /// 旧版 Code 留下的终端里，或者别的终端 App 里，它还开着：不能再接着同一份记录写。退出之后就可以。
    func testTerminalBlocksTheSession() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        let terminal = OldTerminal()
        writers.noteTerminal(terminal, writing: .init(tool: .claude, sessionID: "a"))
        var sent = await say(code, a)
        XCTAssertFalse(sent)
        XCTAssertEqual(code.notice, AgentSessionText.busyInTerminal)

        terminal.agentHasExited = true
        use = .open(.init(app: "Terminal", tty: "ttys003", pid: 1234))
        code.notice = nil
        sent = await say(code, a)
        XCTAssertFalse(sent)
        for part in ["Terminal", "ttys003", "1234"] { XCTAssertTrue(code.notice?.contains(part) == true, "说得出在哪里：\(code.notice ?? "")") }
        XCTAssertEqual(asked.last, .init(tool: .claude, sessionID: "a", directory: Self.shop))
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "a")), "没开成就不占着")

        use = .free
        sent = await say(code, a)
        XCTAssertTrue(sent)
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.connections, 1, "前面几次都没去连")
    }

    /// 只是可能有人在用：先问，不继续就什么都没发生，继续就照常。
    func testAsksWhenItMayBeOpen() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        use = .suspected(.init(tty: "ttys003", pid: 1234))
        for goesOn in [false, true] {
            let sending = Task { await say(code, a) }
            await waitFor("问") { code.usePrompt.message != nil }
            XCTAssertTrue(code.usePrompt.message?.contains("ttys003") == true)
            XCTAssertEqual(agentd.connections, 0, "没回答之前不发")
            code.usePrompt.answer(goesOn)
            let result = await sending.value
            XCTAssertEqual(result, goesOn)
            XCTAssertNil(code.notice, "用户自己不继续的，不再弹一句")
            XCTAssertEqual(code.chats.count, goesOn ? 1 : 0)
        }
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertNil(agentd.params("session.resume")?[AgentSessionUse.ignoresSuspicion], "`agentd` 不认这一项")
    }

    /// 问着的时候关了窗口：当没继续。
    func testClosingWhileAskingSendsNothing() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        use = .suspected(.init(pid: 1))
        let sending = Task { await say(code, a) }
        await waitFor("问") { code.usePrompt.message != nil }
        code.close()
        let result = await sending.value
        XCTAssertFalse(result)
        XCTAssertEqual(agentd.connections, 0)
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "a")))
    }

    // MARK: 历史列表

    /// 经 `agentd` 跑的会话被编码工具记成「程序调用的」，照样列出来；别的程序调用的仍然不列。
    func testSessionsStayListed() async throws {
        let (code, history) = await makeCode([session("a"), session("sdk", isListed: false), session("other", isListed: false)])
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["a"])
        let chat = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        XCTAssertTrue(chat.send("你好"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        agentd.send("session.opened", data: ["nativeSessionId": "sdk", "resumed": false])
        await waitFor("知道 ID") { code.chatRecordRevision == 1 }
        await code.chatRecordsChanged()
        XCTAssertEqual(Set(history.visibleFiles.map(\.sessionID)), ["a", "sdk"])

        let (reopened, reopenedHistory) = await makeCode([session("sdk", isListed: false)])
        XCTAssertEqual(reopenedHistory.visibleFiles.map(\.sessionID), ["sdk"], "重启之后还在")
        reopened.close()
    }

    // MARK: 派出的任务

    /// 任务在主会话下面，自己的记录不另占一行；主会话没在跑时在它的记录下面；都找不到时自己占一行。
    func testWhereTasksGo() async throws {
        agentd.states = [
            FakeAgentd.state("s1", ["nativeSessionId": "a"]),
            FakeAgentd.state("s2", ["nativeSessionId": "t-live", "task": FakeAgentd.task("1", session: "s2", status: "running")]),
            FakeAgentd.state("s3", ["nativeSessionId": "t-old", "task": FakeAgentd.task("2", session: "s3", status: "interrupted", parent: "gone",
                                                                                         ["parentNativeSessionId": "B"])]),
            FakeAgentd.state("s4", ["nativeSessionId": "t-lost", "task": FakeAgentd.task("3", session: "s4", status: "completed", parent: "gone")]),
        ]
        let (code, _) = await makeCode([session("a"), session("b")])
        await code.connectChats()
        XCTAssertEqual(code.topLevelChats.compactMap(\.remoteID), ["s1", "s4"])
        XCTAssertEqual(code.chats.first?.tasks.compactMap(\.remoteID), ["s2"])
        XCTAssertEqual(code.chats[2].task.flatMap(code.parentRecord)?.sessionID, "b", "ID 不分大小写")
        XCTAssertEqual(code.taskSessionIDs, ["t-live", "t-old"])
        XCTAssertEqual(AgentChatLedger.sessionIDs(in: defaults), ["a"], "任务不记：移除之后不冒到历史里")
    }

    func testTaskRowsFollowTheirParent() {
        func run(_ title: String, path: String? = nil) -> AgentHistoryRunRow {
            AgentHistoryRunRow(id: UUID(), title: title, tool: .claude, directory: Self.shop, isSelected: false, path: path,
                               status: AgentHistoryRunStatus { .unreported })
        }
        func record(_ id: String) -> AgentHistorySessionFile {
            AgentHistorySessionFile(sessionID: id, project: AgentHistoryProject(id: "p", path: "/r", modifiedAt: nil), path: "/r/\(id).jsonl",
                                    size: 1, modifiedAt: Date())
        }
        let file = record("a"), other = record("b")
        let live = run("主会话", path: file.path), new = run("新会话")
        let group = AgentHistoryGroup(id: "g", kind: .all, files: [file, other])
        let placement = AgentHistoryRunPlacement(runs: [live, new], path: \.path, listed: [file.path, other.path], home: { _ in "g" })
        var children = AgentHistoryRunChildren()
        children.byRun[live.id] = [run("任务一"), run("任务二")]
        children.byRun[new.id] = [run("任务三")]
        children.byPath[other.path] = [run("任务四")]
        func titles(collapsed: Set<String>) -> [String] {
            AgentHistoryListing.rows(groups: [group], placement: placement, tool: \.tool, collapsed: collapsed, isMultiTool: false,
                                     children: { children.rows(run: $0?.id, path: $1) }).compactMap {
                switch $0 {
                case .run(let run, _): run.title
                case .file(let file, _, _): file.path
                default: nil
                }
            }
        }
        XCTAssertEqual(titles(collapsed: []), ["新会话", "任务三", "/r/a.jsonl", "任务一", "任务二", "/r/b.jsonl", "任务四"])
    }
}
