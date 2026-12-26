import XCTest
@preconcurrency import Network
@testable import uTerm

/// 设备经远控链路用 Mac 上的 `agentd`（97 / 98 号消息）：真的 `RemoteMacClient` 对真的 `RemoteHostServer`，两头跑的都是 App 里
/// 那一套，只有 `agentd` 是假的。
@MainActor
final class RemoteAgentSessionTests: XCTestCase {
    /// Mac 上 App 自己的连接，和替设备开的那条。
    private let own = FakeAgentd(), agentd = FakeAgentd()
    private let writers = AgentSessionWriters()
    private var isAllowed = true, isAvailable = true, use = AgentSessionUse.free
    private var server: RemoteHostServer!
    private var client: RemoteMacClient!
    private var relay: AgentdRelay!
    private var macHost: AgentdHost!

    override func tearDown() async throws {
        client?.disconnect()
        server?.stop()
    }

    private func reached(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func connect(macFeatures: [String] = RemoteConstants.localFeatures, idleLimit: Duration = .seconds(60)) async throws {
        macHost = AgentdHost(writers: writers, retryDelays: [], connect: { [own] in try own.connect() })
        relay = AgentdRelay(environment: .init(
            isAllowed: { [unowned self] in isAllowed }, isAvailable: { [unowned self] in isAvailable }, host: macHost,
            connect: { [agentd] in try agentd.connect() }, use: { [unowned self] _ in use },
            listedSessions: { ["seen-1"] }, server: { [unowned self] id in id == serverID ? sshServer : nil }, pollWait: .milliseconds(300), idleLimit: idleLimit))
        server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                  identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                  localName: "测试 Mac", localID: UUID(), advertises: false, localFeatures: macFeatures)
        server.agentActions = RemoteAgentActor { [relay] in await relay!.perform($0) }
        server.start()
        let started = await reached { self.server.port != nil }
        XCTAssertTrue(started)
        client = RemoteMacClient(macName: "测试 Mac",
                                 endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                 identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let connecting = Task { await client.connect() }
        _ = await reached { !self.server.pairingRequests.isEmpty }
        server.approvePairing(try XCTUnwrap(server.pairingRequests.first?.id))
        await connecting.value
        XCTAssertEqual(client.state, .connected)
    }

    private func state(_ id: String, native: String, tag: String? = nil, prompt: String = "之前的话", text: String = "之前的回答",
                       running: Bool = false) -> [String: Any] {
        var turn: [String: Any] = ["turnId": id + "-t0", "prompt": prompt, "transcript": ["parts": [FakeAgentd.text(text, id: id + "-p0")]]]
        if !running { turn["status"] = "completed" }
        var state: [String: Any] = ["sessionId": id, "provider": "claude", "directory": "/srv/shop", "approvalMode": "ask",
                                    "nativeSessionId": native, "turn": turn]
        if let tag { state["tag"] = tag }
        return state
    }

    private var link: AgentdRemoteLink { client.agentLink }

    // MARK: Mac 上的 SSH 主机

    private let serverID = UUID()
    private let sshAgentd = FakeAgentd(), sshOwn = FakeAgentd()
    private let files = MockSFTP(tree: [:])
    private var serverProblem: String?
    private var serverUsers = 0
    private lazy var sshHost = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [sshOwn] in try sshOwn.connect() })

    private var sshServer: AgentdRelay.Server {
        AgentdRelay.Server(prepare: { [unowned self] _ in
            serverUsers += 1
            return serverProblem
        }, release: { [unowned self] _ in serverUsers -= 1 }, host: sshHost, connect: { [sshAgentd] in try sshAgentd.connect() },
           use: { _ in .free }, files: { [files] in files })
    }

    /// 设备指明了哪台主机：连的是那台主机上的 `agentd`，不是 Mac 自己的；用完放掉。
    func testUsesAServerThroughTheMac() async throws {
        sshAgentd.states = [state("r1", native: "remote-1")]
        try await connect()
        let link = client.agentLink(server: serverID)
        XCTAssertTrue(client.agentLink(server: serverID) === link)
        await link.start()
        XCTAssertEqual(link.availability, .available)
        XCTAssertEqual(link.host.sessions.map(\.nativeSessionID), ["remote-1"])
        XCTAssertEqual(agentd.connections, 0, "没碰 Mac 自己的")
        let chat = link.host.makeSession(tool: .codex, directory: "/srv/app")
        XCTAssertTrue(chat.send("看一下"))
        let arrived = await reached { self.sshAgentd.params("turn.send")?["prompt"] as? String == "看一下" }
        XCTAssertTrue(arrived)
        XCTAssertEqual(serverUsers, 1)
        link.host.disconnect()
        let released = await reached { self.serverUsers == 0 && self.relay.linkCount == 0 }
        XCTAssertTrue(released, "设备走了就放掉那台主机")
    }

    func testSaysWhyAServerCannotBeUsed() async throws {
        try await connect()
        serverProblem = "还没装"
        let link = client.agentLink(server: serverID)
        await link.start()
        XCTAssertEqual(link.availability, .unavailable("还没装"))
        XCTAssertEqual(serverUsers, 0)
        let unknown = client.agentLink(server: UUID())
        await unknown.start()
        guard case .unavailable = unknown.availability else { return XCTFail("\(unknown.availability)") }
    }

    /// 历史记录经 Mac 读：看得到文件、跑得了命令，改不了。
    func testReadsAServersFilesThroughTheMac() async throws {
        try await connect()
        try await files.write("/home/dev/.claude/a.jsonl", data: Data("一二三四".utf8))
        await files.setExecHandler { "ran: " + $0 }
        let provider = try await AgentHistoryAccess.server(serverID, through: client)(ClaudeHistoryHostKeyGate())
        XCTAssertEqual(provider.execOutputLimit, 64_000, "按 SSH 的上限分批")
        let stat = try await provider.stat("/home/dev/.claude/a.jsonl")
        XCTAssertEqual(stat.size, 12)
        let tail = try await provider.readRange("/home/dev/.claude/a.jsonl", offset: 6, length: 100)
        XCTAssertEqual(String(decoding: tail, as: UTF8.self), "三四")
        let said = try await provider.exec("ls")
        XCTAssertEqual(said, "ran: ls")
        do {
            try await provider.removeFile("/home/dev/.claude/a.jsonl")
            XCTFail("不该放行")
        } catch {}
        let left = try await provider.stat("/home/dev/.claude/a.jsonl")
        XCTAssertEqual(left.size, 12)
        do {
            _ = try await AgentHistoryAccess.server(UUID(), through: client)(ClaudeHistoryHostKeyGate())
            XCTFail("没有这台主机")
        } catch {}
    }

    /// 旧的 Mac 不读 `server`，会当成自己的做：一个请求也不发给它。
    func testAnOlderMacIsNeverAskedForAServer() async throws {
        try await connect(macFeatures: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.agentServers })
        let link = client.agentLink(server: serverID)
        await link.start()
        XCTAssertEqual(link.availability, .outdated)
        do {
            _ = try await AgentHistoryAccess.server(serverID, through: client)(ClaudeHistoryHostKeyGate())
            XCTFail("该说版本旧")
        } catch {}
        XCTAssertEqual(agentd.connections, 0)
        XCTAssertEqual(client.state, .connected)
    }

    func testNewSessionApprovalQuestionStopAndTask() async throws {
        try await connect()
        await link.start()
        XCTAssertEqual(link.availability, .available)
        XCTAssertEqual(link.listedSessions, ["seen-1"])

        let chat = link.host.makeSession(tool: .claude, directory: "/srv/shop")
        chat.options.model = "haiku"
        XCTAssertTrue(chat.send("改一下首页"))
        var arrived = await reached { self.agentd.methods.contains("turn.send") }
        XCTAssertTrue(arrived)
        XCTAssertEqual(agentd.params("session.new")?["directory"] as? String, "/srv/shop")
        XCTAssertEqual(agentd.params("session.new")?["dispatch"] as? Bool, true)
        XCTAssertEqual(agentd.params("turn.send")?["prompt"] as? String, "改一下首页")
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "haiku")

        agentd.send("session.opened", data: ["nativeSessionId": "native-1"])
        for count in 1...40 {
            agentd.send("turn.updated", data: ["parts": [FakeAgentd.text(String(repeating: "字🙂", count: count), id: "a1")]])
        }
        arrived = await reached { chat.turns.last?.transcript.items.first?.kind == .assistantText(String(repeating: "字🙂", count: 40)) }
        XCTAssertTrue(arrived, "输出到了设备上")
        XCTAssertTrue(link.listedSessions.contains("native-1"))

        agentd.send("approval.requested", data: ["approvalId": "ap1", "request": [
            "kind": "tool", "method": "x", "params": ["tool": "Bash", "command": "make deploy"]]])
        arrived = await reached { chat.approvals.count == 1 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(chat.approvals.first?.detail, "make deploy")
        chat.answer("ap1", allow: false)
        arrived = await reached { self.agentd.params("approval.respond") != nil }
        XCTAssertTrue(arrived)
        XCTAssertEqual((agentd.params("approval.respond")?["response"] as? [String: Any])?["decision"] as? String, "decline")

        agentd.send("approval.requested", data: ["approvalId": "q1", "request": ["kind": "question", "params": ["questions": [
            ["id": "c", "question": "哪种颜色？", "options": [["label": "红"], ["label": "蓝"]]]]]]])
        arrived = await reached { chat.approvals.first?.id == "q1" }
        XCTAssertTrue(arrived)
        chat.answer("q1", answers: ["c": ["蓝"]])
        arrived = await reached { self.agentd.params("approval.respond")?["approvalId"] as? String == "q1" }
        XCTAssertTrue(arrived)

        agentd.send("session.added", session: "s9", data: ["sessionId": "s9", "provider": "codex", "directory": "/srv/shop", "approvalMode": "ask",
                                                           "task": FakeAgentd.task("k1", session: "s9", status: "running")])
        arrived = await reached { chat.tasks.count == 1 }
        XCTAssertTrue(arrived, "派出的任务在主会话下面")

        chat.cancel()
        arrived = await reached { self.agentd.methods.contains("turn.cancel") }
        XCTAssertTrue(arrived)
        agentd.send("turn.finished", data: ["status": "cancelled", "transcript": ["parts": [[String: Any]]()]])
        arrived = await reached { chat.phase == .idle }
        XCTAssertTrue(arrived)
        XCTAssertEqual(client.state, .connected)
    }

    /// 接回 Mac 上已有的会话；bot 的不给，也动不了。
    func testExistingSessionsShowButBotsDoNot() async throws {
        let bot = UUID()
        let states = [state("s1", native: "n1", running: true), state("b1", native: "n2", tag: "uterm-bot:" + bot.uuidString.lowercased())]
        own.states = states
        agentd.states = states
        try await connect()
        await link.start()
        XCTAssertEqual(link.host.sessions.map(\.remoteID), ["s1"])
        let chat = try XCTUnwrap(link.host.sessions.first)
        XCTAssertEqual(chat.phase, .running)
        XCTAssertEqual(chat.turns.last?.prompt, "之前的话")

        agentd.send("turn.updated", session: "b1", turn: "x", data: ["parts": [FakeAgentd.text("bot 的话", id: "z")]])
        let request = try AgentdWire.request(id: "77", method: "turn.send", params: ["sessionId": "b1", "prompt": "冒充"])
        let spare = UUID()
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .open, link: spare))
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .send, link: spare, lines: [request]))
        XCTAssertFalse(agentd.methods.contains("turn.send"))
    }

    /// 设备只能用会话那几样：别的方法、能在 Mac 上起任意程序的参数都到不了 `agentd`。
    func testTheDeviceCannotReachPastSessions() async throws {
        try await connect()
        let link = UUID()
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .open, link: link))
        let lines = [
            try AgentdWire.request(id: "1", method: "session.new", params: [
                "provider": "claude", "directory": "/srv/shop", "approvalMode": "ask", "mcpServers": [["command": "/bin/sh"]],
                "hostTools": ["name": "x"], "tag": "uterm-bot:x", "instructions": "x", "onlyHostMcpServers": true]),
            try AgentdWire.request(id: "2", method: "hostTool.respond", params: ["sessionId": "s1"]),
            Data("不是 JSON".utf8),
        ]
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .send, link: link, lines: lines))
        let arrived = await reached { self.agentd.methods.contains("session.new") }
        XCTAssertTrue(arrived)
        XCTAssertEqual(Set(try XCTUnwrap(agentd.params("session.new")).keys), ["provider", "directory", "approvalMode"])
        XCTAssertFalse(agentd.methods.contains("hostTool.respond"))
        XCTAssertEqual(client.state, .connected)
    }

    func testResumingFollowsTheMacsRules() async throws {
        try await connect()
        await link.start()
        let file = AgentHistorySessionFile(sessionID: "AAAA-1", project: AgentHistoryProject(id: "-srv-shop", path: "/r", modifiedAt: nil), path: "/r/AAAA-1.jsonl", size: 1, modifiedAt: Date())
        func resume() async throws -> AgentdSession {
            try await link.host.resumeRemotely(file, in: "/srv/shop", title: "旧的", paging: nil, prompt: "接着", options: .init())
        }
        // 正开在 Mac 的终端里：不发，什么都不留下。
        use = .open(.init(app: "Terminal", pid: 1234))
        do {
            _ = try await resume()
            XCTFail("该被拒绝")
        } catch { XCTAssertEqual(AgentSessionText.message(for: error), AgentSessionText.open(at: .init(app: "Terminal", pid: 1234))) }
        XCTAssertFalse(agentd.methods.contains("session.resume"))
        XCTAssertTrue(link.host.sessions.isEmpty)
        let key = AgentSessionWriters.Key(tool: .claude, sessionID: "aaaa-1")
        XCTAssertNil(writers.chat(holding: key), "没开成就不占着")

        use = .free
        let chat = try await resume()
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "AAAA-1")
        XCTAssertEqual(chat.turns.map(\.prompt), ["接着"])
        XCTAssertNil(writers.chat(holding: key), "答复回来就交给 App 自己那份占")
        // App 自己那份收到「别处开了一个」，接着占住：Mac 上的终端开不了它。
        own.send("session.added", session: "s1", data: ["sessionId": "s1", "provider": "claude", "directory": "/srv/shop",
                                                        "approvalMode": "ask", "nativeSessionId": "AAAA-1"])
        let held = await reached { self.writers.chat(holding: key) != nil }
        XCTAssertTrue(held)
        // 第二台设备续接同一份：拒绝。
        let other = UUID()
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .open, link: other))
        let count = agentd.methods.filter { $0 == "session.resume" }.count
        _ = try await client.performAgentRequest(RemoteAgentRequest(action: .send, link: other, lines: [
            try AgentdWire.request(id: "1", method: "session.resume", params: ["provider": "claude", "directory": "/srv/shop", "nativeSessionId": "AAAA-1"])]))
        XCTAssertEqual(agentd.methods.filter { $0 == "session.resume" }.count, count)
    }

    /// 旧的 Mac：不发它不认得的消息，说明原因，别的照旧。
    func testAnOlderMacIsNotAsked() async throws {
        try await connect(macFeatures: RemoteConstants.localFeatures.filter { $0 != RemoteFeature.agentSessions })
        await link.start()
        XCTAssertEqual(link.availability, .outdated)
        XCTAssertNotNil(AgentSessionText.fallback(link.availability))
        XCTAssertEqual(relay.linkCount, 0)
        XCTAssertEqual(client.state, .connected)
    }

    func testWithoutTheHelperOrPermissionTheReasonIsShown() async throws {
        isAvailable = false
        try await connect()
        await link.start()
        guard case .unavailable(let reason) = link.availability else { return XCTFail("\(link.availability)") }
        XCTAssertFalse(reason.isEmpty)
        isAvailable = true
        await link.start()
        XCTAssertEqual(link.availability, .available, "Mac 换了带执行程序的包：再连就能用")

        // 用着的时候关掉了开关：线马上断。
        isAllowed = false
        let closed = await reached { self.relay.linkCount == 0 }
        XCTAssertTrue(closed)
    }

    /// Mac 上 `agentd` 断了，再连上接着用；设备不来了，Mac 收掉那条线。
    func testReconnectsAndExpires() async throws {
        agentd.states = [state("s1", native: "n1")]
        try await connect(idleLimit: .milliseconds(700))
        await link.start()
        let chat = try XCTUnwrap(link.host.sessions.first)
        agentd.disconnect()
        let ended = await reached { chat.isEnded }
        XCTAssertTrue(ended)
        await link.host.reconnect()
        XCTAssertEqual(chat.phase, .idle)
        XCTAssertEqual(link.host.sessions.count, 1)

        client.disconnect()
        let dropped = await reached { chat.isEnded }
        XCTAssertTrue(dropped)
        let expired = await reached { self.relay.linkCount == 0 }
        XCTAssertTrue(expired)
    }

    /// 这台 Mac 看不准：回给设备，设备问过用户再发一次；那一项不转给 `agentd`。
    func testTheDeviceAsksWhenItMayBeOpen() async throws {
        try await connect()
        await link.start()
        use = .suspected(.init(tty: "ttys003", pid: 1234))
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: [
            .init(id: "a", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop", title: "会话 a", modifiedAt: Date())]),
            preferredDirectory: "/srv/shop", followsCurrentProject: false)
        await history.start()
        let file = try XCTUnwrap(history.files.first), chatHost = CodeTabChatHost.pairedMac(client)
        var questions: [String] = []
        for goesOn in [false, true] {
            do {
                _ = try await chatHost.resume(file, in: "/srv/shop", title: "a", history: history, prompt: "接着", files: [], options: .init()) {
                    questions.append($0)
                    return goesOn
                }
                XCTAssertTrue(goesOn)
            } catch is CancellationError { XCTAssertFalse(goesOn) }
            XCTAssertEqual(link.host.sessions.count, goesOn ? 1 : 0)
            XCTAssertEqual(agentd.methods.contains("session.resume"), goesOn)
        }
        XCTAssertEqual(questions.count, 2)
        XCTAssertTrue(questions[0].contains("ttys003"))
        XCTAssertNil(agentd.params("session.resume")?[AgentSessionUse.ignoresSuspicion])
    }

    /// 控制着这台 Mac 的另一台 Mac 的 Code 窗口：和本机一样在记录下面直接接着聊；这台 Mac 不让的，字留着、说原因。
    func testTheOtherMacsCodeWindowUsesTheSameChat() async throws {
        try await connect()
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: [
            .init(id: "a", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop", title: "会话 a", modifiedAt: Date(), isListed: true)]),
            preferredDirectory: "/srv/shop", followsCurrentProject: false)
        await history.start()
        let code = CodeTabModel(hostName: "mac", directory: "/srv/shop")
        code.chatHost = .pairedMac(client)
        code.install(AgentHistoryConnection(history: history))
        XCTAssertFalse(code.canChat(with: .claude), "还没接上")
        await code.connectChats()
        XCTAssertTrue(code.canChat(with: .claude))
        XCTAssertTrue(code.canChat(with: .antigravity), "那台 Mac 的 `agentd` 有什么能力，这边知道")
        let listed = await reached { !history.files.isEmpty && !history.isListing }
        XCTAssertTrue(listed)
        let file = try XCTUnwrap(history.files.first)
        history.select(file)
        XCTAssertTrue(code.continuesInline(file))

        use = .open(.init(app: "Terminal", pid: 1234))
        var accepted = await code.continueRecord(file, prompt: "接着", options: .init())
        XCTAssertFalse(accepted)
        XCTAssertEqual(code.notice, AgentSessionText.open(at: .init(app: "Terminal", pid: 1234)))
        XCTAssertTrue(code.chats.isEmpty)

        use = .free
        accepted = await code.continueRecord(file, prompt: "接着", options: .init(approvalMode: .auto))
        XCTAssertTrue(accepted)
        XCTAssertEqual(agentd.params("session.resume")?["approvalMode"] as? String, "auto")
        XCTAssertEqual(code.selectedChatID, code.chats.first?.id)
        XCTAssertNil(agentd.params("session.resume")?[AgentSessionUse.ignoresSuspicion])
        code.startNewSession(tool: .codex, in: "/srv/shop")
        XCTAssertEqual(code.chats.last?.tool, .codex, "新开的也在这里聊")
        code.close()
    }
}
