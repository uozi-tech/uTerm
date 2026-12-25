import XCTest
@testable import uTerm

/// Code 标签页里经 `agentd` 跑的会话：新开、从记录直接续接、同一个会话只有一边在写、派出的任务放在哪、跑过的照样列出来。
@MainActor
final class CodeTabChatTests: XCTestCase {
    private final class FakeTerminal: CodeTabTerminal {
        let id = UUID()
        var codeCommandHasEnded = false
        func runCodeCommand(_ command: String) {}
        func dispose() {}
    }

    private static let shop = "/srv/shop"
    private let agentd = FakeAgentd()
    private let writers = AgentSessionWriters()
    private var isBundled = true
    private lazy var host: AgentdHost = {
        let host = AgentdHost(writers: writers, retryDelays: [], connect: { [agentd] in try agentd.connect() })
        host.onNativeSession = { [defaults] in AgentChatLedger.record($0, in: defaults!) }
        return host
    }()
    private var isOpenInProcess = false
    private var terminals: [FakeTerminal] = []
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
        let code = CodeTabModel(hostName: "mac", directory: Self.shop) { [unowned self] _ in
            terminals.append(FakeTerminal())
            return terminals.last
        }
        if chat {
            code.chatHost = CodeTabChatHost(isAvailable: { [unowned self] in isBundled }, host: host,
                                            isOpenInProcess: { [unowned self] _ in isOpenInProcess }, defaults: defaults)
        }
        code.install(AgentHistoryConnection(history: history))
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(10)) }
        return (code, history)
    }

    private func file(_ history: AgentHistoryModel, _ id: String) throws -> AgentHistorySessionFile {
        try XCTUnwrap(history.files.first { $0.sessionID == id })
    }

    private func say(_ code: CodeTabModel, _ file: AgentHistorySessionFile, _ prompt: String = "接着") async -> Bool {
        await code.continueRecord(file, prompt: prompt, model: nil, approvalMode: .ask)
    }

    /// 包里没带执行程序、SSH 主机：照旧在终端里跑。
    func testFallsBackToTheTerminalWhereUnsupported() async throws {
        let (code, history) = await makeCode([session("a")])
        isBundled = false
        let a = try file(history, "a")
        XCTAssertFalse(code.canChat(with: .claude))
        XCTAssertFalse(code.continuesInline(a))
        XCTAssertNotNil(code.resume(a))
        XCTAssertNotNil(code.startNewSession(tool: .claude, in: Self.shop))
        XCTAssertEqual(terminals.count, 2)
        XCTAssertEqual(agentd.connections, 0)
        let (ssh, _) = await makeCode([session("a")], chat: false)
        XCTAssertFalse(ssh.canChat(with: .claude))
        isBundled = true
        XCTAssertFalse(code.canChat(with: .antigravity), "还没连上，不知道 `agentd` 认不认它")
    }

    /// Antigravity：`agentd` 认得才不进终端；不能派任务。旧的一份照旧在终端里。
    func testAntigravityNeedsAnAgentdThatKnowsIt() async throws {
        let (code, _) = await makeCode([])
        await code.connectChats()
        XCTAssertNil(code.startNewSession(tool: .antigravity, in: Self.shop))
        XCTAssertTrue(terminals.isEmpty)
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

    func testNewSessionNeedsNoTerminal() async throws {
        let (code, _) = await makeCode([session("a")])
        XCTAssertNil(code.startNewSession(tool: .claude, in: Self.shop))
        XCTAssertTrue(terminals.isEmpty)
        let chat = try XCTUnwrap(code.chats.first)
        XCTAssertEqual(code.detail, .chat(chat.id))
        XCTAssertEqual(code.closeShortcut, .closeTab, "会话不随标签页结束")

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
        XCTAssertNil(code.resume(a), "「继续」只是打开它的记录")
        XCTAssertEqual(code.detail, .transcript)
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

    func testRunningSessionBlocksTheTerminal() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        _ = await say(code, a)
        let chat = try XCTUnwrap(code.chats.first)
        history.select(a)
        code.historySelectionChanged()
        XCTAssertNil(code.resume(path: nil, tool: .claude, sessionID: "A", directory: Self.shop), "手机请 Mac 继续也不行，ID 不分大小写")
        XCTAssertEqual(code.detail, .chat(chat.id), "切到它那里")
        XCTAssertEqual(code.notice, AgentSessionText.busyElsewhere)
        XCTAssertTrue(terminals.isEmpty)
        let again = await say(code, a, "再说一句")
        XCTAssertFalse(again, "上一轮没完，字留着")
        XCTAssertEqual(code.chats.count, 1, "不开第二个")
    }

    /// 手机请 Mac 继续：它要接着看那个终端，仍在终端里跑。
    func testDevicesStillContinueInTheTerminal() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        XCTAssertNotNil(code.resume(path: a.path, tool: .claude, sessionID: "a", directory: Self.shop))
        XCTAssertEqual(terminals.count, 1)
        XCTAssertFalse(code.continuesInline(a), "终端里正跑着，记录下面没有输入框")
    }

    func testTerminalBlocksTheSession() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        let run = try XCTUnwrap(code.resume(path: a.path, tool: .claude, sessionID: "a", directory: Self.shop))
        var sent = await say(code, a)
        XCTAssertFalse(sent)
        XCTAssertEqual(code.notice, AgentSessionText.busyInTerminal)

        // 挪去终端窗口：这里看不到它了，但它还在写。
        code.notice = nil
        let terminal = try XCTUnwrap(code.detach(run.id) as? FakeTerminal)
        sent = await say(code, a)
        XCTAssertFalse(sent)
        XCTAssertNotNil(code.notice)

        // 退出了，但别的终端 App 里还开着。
        terminal.codeCommandHasEnded = true
        isOpenInProcess = true
        code.notice = nil
        sent = await say(code, a)
        XCTAssertFalse(sent)
        XCTAssertNotNil(code.notice)
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "a")), "没开成就不占着")

        isOpenInProcess = false
        sent = await say(code, a)
        XCTAssertTrue(sent)
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.connections, 1, "前面几次都没去连")
    }

    func testProcessCheckOnlyTakesUUIDs() {
        XCTAssertNil(AgentSessionWriters.processCheckCommand(sessionID: "a'; rm -rf ~; '"))
        XCTAssertNotNil(AgentSessionWriters.processCheckCommand(sessionID: UUID().uuidString))
    }

    /// 那条命令真的认得出：命令行里带着会话 ID 的 claude / codex 算，自己和别的程序不算。
    func testProcessCheckCommandFindsRealProcesses() throws {
        #if os(macOS)
        let id = UUID().uuidString.lowercased()
        let command = try XCTUnwrap(AgentSessionWriters.processCheckCommand(sessionID: id))
        let filter = try XCTUnwrap(command.range(of: " | ")).upperBound
        func matches(_ line: String) throws -> Bool {
            let process = Process(), output = Pipe(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", String(command[filter...])]
            process.standardOutput = output
            process.standardInput = input
            try process.run()
            input.fileHandleForWriting.write(Data((line + "\n").utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return !output.fileHandleForReading.readDataToEndOfFile().isEmpty
        }
        XCTAssertTrue(try matches("claude --resume \(id)"))
        XCTAssertTrue(try matches("node /opt/homebrew/bin/codex resume \(id.uppercased())"))
        XCTAssertFalse(try matches("claude --resume \(UUID().uuidString)"))
        XCTAssertFalse(try matches("vim /tmp/claude-notes-\(id).txt"))
        XCTAssertFalse(try matches("/bin/sh -c \(command)"), "查的时候自己那一行")
        #endif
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
