import XCTest
@testable import uTerm

/// Code 标签页里的聊天：入口开关、从历史续接、同一个会话只有一边在写、聊过的会话照样列出来。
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
    private var isEnabled = true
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
            code.chatHost = CodeTabChatHost(isAvailable: { [unowned self] in isEnabled },
                                            connect: { [agentd] in try agentd.connect() },
                                            isOpenInProcess: { [unowned self] _ in isOpenInProcess },
                                            writers: writers, defaults: defaults)
        }
        code.install(AgentHistoryConnection(history: history))
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(10)) }
        return (code, history)
    }

    private func file(_ history: AgentHistoryModel, _ id: String) throws -> AgentHistorySessionFile {
        try XCTUnwrap(history.files.first { $0.sessionID == id })
    }

    func testOffByDefaultAndOnlyWhereSupported() async throws {
        let (code, history) = await makeCode([session("a")])
        isEnabled = false
        XCTAssertFalse(code.canChat)
        XCTAssertNil(code.startChat(tool: .claude, in: Self.shop))
        let blocked = await code.resumeInChat(try file(history, "a"))
        XCTAssertNil(blocked)
        XCTAssertEqual(agentd.connections, 0)
        let (ssh, _) = await makeCode([session("a")], chat: false)
        XCTAssertFalse(ssh.canChat, "SSH 主机、镜像的标签页没有")
        XCTAssertFalse(defaults.bool(forKey: DefaultsKey.codeChatEnabled))
    }

    func testNewChatIsShownAndEnds() async throws {
        let (code, _) = await makeCode([session("a")])
        let chat = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        XCTAssertEqual(code.detail, .chat(chat.id))
        XCTAssertEqual(code.closeShortcut, .endChat(chat.id))
        await waitFor("连上") { chat.phase == .idle }
        code.showNewSessionPage()
        XCTAssertEqual(code.detail, .empty, "看别的不结束它")
        XCTAssertFalse(chat.isEnded)
        code.selectChat(chat.id)
        code.endChat(chat.id)
        XCTAssertTrue(chat.isEnded)
        XCTAssertEqual(code.detail, .empty)
        XCTAssertTrue(code.chats.isEmpty)
    }

    func testClosingTheTabEndsChats() async throws {
        let (code, _) = await makeCode([])
        let chat = try XCTUnwrap(code.startChat(tool: .codex, in: Self.shop))
        await waitFor("连上") { chat.phase == .idle }
        code.close()
        XCTAssertTrue(chat.isEnded)
        await waitFor("执行程序断开") { self.agentd.isDisconnected }
    }

    // MARK: 同一个会话只有一边在写

    func testChatBlocksTheTerminal() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        let started = await code.resumeInChat(a)
        let chat = try XCTUnwrap(started)
        await waitFor("续接") { self.agentd.params("session.resume")?["nativeSessionId"] as? String == "a" }

        history.select(a)
        code.historySelectionChanged()
        XCTAssertEqual(code.detail, .transcript)
        XCTAssertNil(code.resume(a), "终端里不能再继续它")
        XCTAssertEqual(code.detail, .chat(chat.id), "切回开着的那个聊天")
        XCTAssertNil(code.resume(path: nil, tool: .claude, sessionID: "A", directory: Self.shop), "手机请 Mac 继续也不行，ID 不分大小写")
        XCTAssertTrue(terminals.isEmpty)
        let again = await code.resumeInChat(a)
        XCTAssertNil(again, "不开第二个")
        XCTAssertEqual(code.chats.count, 1)

        // 别的窗口里的 Code：没有这个聊天可切，说一句。
        let (other, otherHistory) = await makeCode([session("a")])
        XCTAssertNil(other.resume(try file(otherHistory, "a")))
        XCTAssertEqual(other.notice, AgentSessionText.busyInChat)

        code.endChat(chat.id)
        XCTAssertNotNil(code.resume(a), "聊天结束之后可以")
    }

    func testTerminalBlocksTheChat() async throws {
        let (code, history) = await makeCode([session("a")])
        let a = try file(history, "a")
        let run = try XCTUnwrap(code.resume(a))
        var chat = await code.resumeInChat(a)
        XCTAssertNil(chat)
        XCTAssertEqual(code.notice, AgentSessionText.busyInTerminal)

        // 挪去终端窗口：这里看不到它了，但它还在写。
        code.notice = nil
        let terminal = try XCTUnwrap(code.detach(run.id) as? FakeTerminal)
        chat = await code.resumeInChat(a)
        XCTAssertNil(chat)
        XCTAssertNotNil(code.notice)

        // 退出了，但别的终端 App 里还开着。
        terminal.codeCommandHasEnded = true
        isOpenInProcess = true
        code.notice = nil
        chat = await code.resumeInChat(a)
        XCTAssertNil(chat)
        XCTAssertNotNil(code.notice)
        XCTAssertNil(writers.chat(holding: .init(tool: .claude, sessionID: "a")), "没开成就不占着")

        isOpenInProcess = false
        chat = await code.resumeInChat(a)
        XCTAssertNotNil(chat)
        await waitFor("连上") { chat?.phase == .idle }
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

    /// 聊过的会话被编码工具记成「程序调用的」，照样列出来；别的程序调用的仍然不列。
    func testChattedSessionsStayListed() async throws {
        let (code, history) = await makeCode([session("a"), session("sdk", isListed: false), session("other", isListed: false)])
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["a"])
        let chat = try XCTUnwrap(code.startChat(tool: .claude, in: Self.shop))
        await waitFor("连上") { chat.phase == .idle }
        XCTAssertTrue(chat.send("你好"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        agentd.send("session.opened", data: ["nativeSessionId": "sdk", "resumed": false])
        await waitFor("列出来") { Set(history.visibleFiles.map(\.sessionID)) == ["a", "sdk"] }

        let (reopened, reopenedHistory) = await makeCode([session("sdk", isListed: false)])
        XCTAssertEqual(reopenedHistory.visibleFiles.map(\.sessionID), ["sdk"], "重启之后还在")
        reopened.close()
    }
}
