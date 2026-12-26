import SwiftData
import XCTest
@testable import uTermMobile

/// 手机直连 SSH 主机、经 Mac 用 SSH 主机时，Code 里不进终端的会话（`docs/agent-ssh.md`）。
@MainActor
final class MobileSSHSessionTests: XCTestCase {
    private var suite = ""
    private var consent: RemoteInstallConsentCenter!

    override func setUp() async throws {
        suite = "MobileSSHSessionTests-\(UUID().uuidString)"
        consent = RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: UserDefaults(suiteName: suite)!))
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    private func reached(within seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeTab(_ ssh: AgentdSSHHost?) async -> ClaudeHistoryTab {
        let host = ServerProfile()
        host.name = "web-1"
        let tree = MobileClaudeFixture.standard()
        let tab = ClaudeHistoryTab(host: host, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false) { _ in tree })
        tab.serverChatHost = ssh.map(CodeTabChatHost.server)
        addTeardownBlock { @MainActor in tab.close() }
        await tab.connection.open()
        await MobileFakeClaudeHistory.settle(tab)
        return tab
    }

    // MARK: 装不装

    /// 假主机：没装过；装好之后连到假的 `agentd`。
    private final class FakeConnection: AgentdSSHConnection, @unchecked Sendable {
        var uploads = 0
        var processes = ""
        let answer: @MainActor () throws -> AgentdSocket

        init(answer: @escaping @MainActor () throws -> AgentdSocket) { self.answer = answer }
        func exec(_ command: String) async throws -> String {
            command == AgentdHostPackage.inspectCommand ? "Linux x86_64\nagentd-build 0\n" : command.contains("ps -axww") ? processes : ""
        }
        func upload(_ data: Data, command: String) async throws -> String {
            uploads += 1
            return #"{"agentd":3,"sha256":"SHA","survivesLogout":"yes"}"# + "\n"
        }
        func attach(_ command: String) async throws -> AgentdSocket { try await answer() }
        func close() async {}
    }

    private func fakeHost(_ connection: FakeConnection) -> AgentdSSHHost {
        AgentdSSHHost(environment: .init(connect: { connection }, consent: consent, host: { RemoteInstallHost(key: "h", name: "web-1") },
                                         manifest: .init(build: 3, files: ["linux-amd64": .init(sha256: "SHA", size: 3)]), binary: { _ in Data([1, 2, 3]) }),
                      retryDelays: [])
    }

    /// 打开只看一眼；要继续、新开时才问。不装的说明原因。
    func testAsksBeforeInstallingOnTheHost() async throws {
        let connection = FakeConnection { throw AgentdWire.Failure.disconnected }
        let tab = await makeTab(fakeHost(connection))
        await tab.connectChats()
        XCTAssertFalse(tab.canChat(with: .claude))
        XCTAssertNil(tab.chatFallbackReason)

        var asked = 0
        consent.presentHandler = { [unowned self] request in
            asked += 1
            XCTAssertEqual(request.item, .agentRunner)
            Task { @MainActor in self.consent.resolve(false, for: request) }
        }
        var continued = 0
        XCTAssertTrue(tab.offersInstall { continued += 1 })
        XCTAssertTrue(tab.isOfferingInstall)
        let answered = await reached { continued == 1 }
        XCTAssertTrue(answered)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(connection.uploads, 0)
        XCTAssertNotNil(tab.chatFallbackReason)
        XCTAssertTrue(tab.canOpenTerminal, "给「打开终端」")
        XCTAssertFalse(tab.offersInstall { XCTFail("拒绝过了，不再问") })
    }

    /// 接着聊之前看主机上有没有别人用着：确定的拦住、说在哪里，看不准的先问。
    func testLooksForTheSessionBeforeContinuing() async throws {
        let connection = FakeConnection { throw AgentdWire.Failure.disconnected }
        let tab = await makeTab(fakeHost(connection))
        let file = try XCTUnwrap(tab.connection.history?.files.first { tab.connection.history?.resumeDirectory(for: $0) != nil })
        let directory = try XCTUnwrap(tab.connection.history?.resumeDirectory(for: file))
        connection.processes = "P|7|claude|pts/1|05:00|1|0|0|0|\n"
        do {
            try await tab.continueRecord(file, prompt: "接着", options: .init())
            XCTFail("该拦住")
        } catch { XCTAssertTrue(AgentSessionText.message(for: error).contains("pts/1")) }

        connection.processes = "P|7|claude|pts/1|05:00|0|0|1|0|\nC|7|\(directory)\n"
        for goesOn in [false, true] {
            let sending = Task { try await tab.continueRecord(file, prompt: "接着", options: .init()) }
            let asked = await reached { tab.usePrompt.message != nil }
            XCTAssertTrue(asked)
            tab.usePrompt.answer(goesOn)
            do {
                try await sending.value
                XCTAssertTrue(goesOn)
            } catch { XCTAssertTrue(error is CancellationError && !goesOn, "\(error)") }
            XCTAssertEqual(tab.chatHost?.host.sessions.count, goesOn ? 1 : 0)
        }
    }

    /// 包里带着给主机用的程序，和清单对得上。
    func testThePackageCarriesTheProgramForHosts() throws {
        let manifest = try XCTUnwrap(AgentdHostPackage.manifest(), "先跑 scripts/build-agentd.sh")
        for platform in ["linux-amd64", "linux-arm64"] {
            let data = try XCTUnwrap(AgentdHostPackage.binary(platform, manifest: manifest), platform)
            XCTAssertEqual(data.count, manifest.files[platform]?.size)
        }
    }

    // MARK: 经 Mac

    func testGoesThroughAMacWhenTheHostIsOutOfReach() async throws {
        let agentd = FakeRemoteAgentd()
        agentd.states = [["sessionId": "s1", "provider": "claude", "directory": "/srv", "approvalMode": "ask",
                          "turn": ["turnId": "t1", "status": "completed", "prompt": "之前的话", "transcript": ["parts": [[String: Any]]()]]]]
        let client = RemoteMacClient(macName: "Mac Studio", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let host = ServerProfile()
        host.name = "web-1"
        let container = try MobileFixtures.emptyContainer()
        container.mainContext.insert(host)
        client.adoptAgentLinkForTesting(agentd.link(), server: host.id)
        let tab = ClaudeHistoryTab(server: host, directory: nil, container: container)
        addTeardownBlock { @MainActor in tab.close() }
        XCTAssertEqual(tab.displayHostName, "web-1")

        // 那台 Mac 也连不上时说原因，仍能换回直连。
        await tab.connect(through: client)
        XCTAssertTrue(tab.macRoute === client)
        XCTAssertNotNil(tab.connection.failureMessage)
        XCTAssertTrue(tab.displayHostName.contains("Mac Studio"))
        XCTAssertFalse(tab.canOpenTerminal, "手机自己连不上它，开不了终端")

        await tab.connectChats()
        XCTAssertTrue(tab.canChat(with: .claude))
        XCTAssertEqual(tab.chats.map(\.remoteID), ["s1"])
        XCTAssertTrue(tab.startChat(tool: .codex, in: "/srv"))
        XCTAssertTrue(try XCTUnwrap(tab.selectedChat).send("看看"))
        let sent = await reached { agentd.params("turn.send") != nil }
        XCTAssertTrue(sent)
    }

    // MARK: 真的主机

    /// 手机对着一台隔离的 SSH 主机（`scripts/agentd-ssh-host.sh`）：问、装、开、审批、断线接回。只连 127.0.0.1，默认跳过。
    func testInstallsAndRunsOnARealHost() async throws {
        guard let port = ProcessInfo.processInfo.environment["UTERM_AGENTD_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("没有测试用的 SSH 主机")
        }
        let container = try ModelContainer(for: ServerProfile.self, KnownHost.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        func connect() async throws -> ConnectedClient {
            try await SSHClientFactory.connect(
                profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: port, jumpHost: nil),
                auth: .password(username: "dev", password: "dev"), jumpHostAuth: nil,
                hostKeyVerifier: HostKeyVerifier(modelContainer: container), hostKeyApprover: { _ in true })
        }
        func run(_ command: String) async throws {
            let client = try await connect()
            _ = try? await client.exec("sh -c '\(command); true'")
            await client.close()
        }
        try await run("pkill -f \"[u]term-agentd\"; sleep 0.3; rm -rf ~/.local/share/uterm")
        let manifest = try XCTUnwrap(AgentdHostPackage.manifest())
        let ssh = AgentdSSHHost(environment: .init(connect: { try await connect() }, consent: consent, host: { RemoteInstallHost(key: "live", name: "测试主机") },
                                                   manifest: manifest, binary: { AgentdHostPackage.binary($0, manifest: manifest) }),
                                retryDelays: [.milliseconds(200), .seconds(1), .seconds(2)])
        let tab = await makeTab(ssh)
        await tab.connectChats()
        XCTAssertEqual(ssh.availability, .notInstalled)
        consent.presentHandler = { [unowned self] request in Task { @MainActor in self.consent.resolve(true, for: request) } }
        var isReady = false
        XCTAssertTrue(tab.offersInstall { isReady = true })
        let installed = await reached(within: 20) { isReady }
        XCTAssertTrue(installed)
        XCTAssertTrue(tab.canChat(with: .antigravity), tab.chatFallbackReason ?? "")

        XCTAssertTrue(tab.startChat(tool: .antigravity, in: "/home/dev/shop"))
        let chat = try XCTUnwrap(tab.selectedChat)
        XCTAssertTrue(chat.send("部署"))
        var arrived = await reached(within: 15) { chat.approvals.first?.detail == "make deploy" }
        XCTAssertTrue(arrived)
        try? await run("pkill -f \"[a]gentd-[0-9]* attach\"")
        arrived = await reached(within: 10) { chat.isEnded }
        XCTAssertTrue(arrived, "断开")
        arrived = await reached(within: 15) { chat.phase == .running && !chat.approvals.isEmpty }
        XCTAssertTrue(arrived, "自己接回来")
        chat.answer(try XCTUnwrap(chat.approvals.first).id, allow: true)
        arrived = await reached(within: 15) { chat.phase == .idle }
        XCTAssertTrue(arrived)
        XCTAssertEqual(chat.turns.last?.transcript.items.last?.kind, .assistantText("answered yes"))
    }
}
