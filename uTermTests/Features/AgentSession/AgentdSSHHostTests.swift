import Synchronization
import XCTest
@testable import uTerm

/// SSH 主机上的 `agentd`：什么时候问、什么时候装、什么时候说用不了。连接是假的，不起进程。
@MainActor
final class AgentdSSHHostTests: XCTestCase {
    /// 假主机：按命令答。
    private final class FakeConnection: AgentdSSHConnection, @unchecked Sendable {
        var inspection = "Linux x86_64\nagentd-build 0\n"
        var probe = #"{"agentd":3,"sha256":"SHA","survivesLogout":"yes"}"#
        var commands: [String] = []
        var processes = ""
        var uploads = 0
        let agentd: FakeAgentd

        init(agentd: FakeAgentd) { self.agentd = agentd }

        func exec(_ command: String) async throws -> String {
            commands.append(command)
            return command == AgentdHostPackage.inspectCommand ? inspection : command.contains("ps -axww") ? processes : ""
        }

        func upload(_ data: Data, command: String) async throws -> String {
            uploads += 1
            return "Welcome!\n" + probe + "\n"
        }

        func attach(_ command: String) async throws -> AgentdSocket { try await agentd.connect() }
        func close() async {}
    }

    private let agentd = FakeAgentd()
    private lazy var connection = FakeConnection(agentd: agentd)
    private var suite = ""
    private var consent: RemoteInstallConsentCenter!
    private var asked: [RemoteInstallRequest] = []
    private let target = RemoteInstallHost(key: "h", name: "web-1")
    private var canConnect = true

    override func setUp() async throws {
        suite = "AgentdSSHHostTests-\(UUID().uuidString)"
        consent = RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: UserDefaults(suiteName: suite)!))
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    private func answer(_ allowed: Bool) {
        consent.presentHandler = { [unowned self] request in
            asked.append(request)
            Task { @MainActor in self.consent.resolve(allowed, for: request) }
        }
    }

    private func makeHost(build: Int = 3) -> AgentdSSHHost {
        let manifest = AgentdHostPackage.Manifest(build: build, files: ["linux-amd64": .init(sha256: "SHA", size: 3)])
        return AgentdSSHHost(environment: .init(connect: { [unowned self] in
            guard canConnect else { throw AgentdWire.Failure.disconnected }
            return connection
        }, consent: consent, host: { [target] in target }, manifest: manifest, binary: { _ in Data([1, 2, 3]) }), retryDelays: [])
    }

    /// 打开 Code 只看一眼；用户要开会话时才问，同意了才传，之后不再问。
    func testAsksOnlyWhenNeededAndInstallsAfterAYes() async throws {
        answer(true)
        let host = makeHost()
        await host.start(for: self)
        XCTAssertEqual(host.availability, .notInstalled)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(connection.uploads, 0)
        XCTAssertNil(host.note)

        await host.offerInstall()
        XCTAssertEqual(asked.map(\.item), [.agentRunner])
        XCTAssertTrue(asked[0].message.contains("~/.local/share/uterm/agentd/"), "说清楚放什么、放到哪")
        XCTAssertEqual(connection.uploads, 1)
        XCTAssertEqual(host.availability, .available)
        XCTAssertTrue(host.host.isConnected)

        // 下次打开：装着就接上；包里有了更新的，同意过就直接换。
        host.stop(for: self)
        XCTAssertFalse(host.host.isConnected)
        connection.inspection = "Linux x86_64\nagentd-build 3\n" + connection.probe
        await host.start(for: self)
        XCTAssertEqual(connection.uploads, 1)
        connection.probe = connection.probe.replacingOccurrences(of: ":3", with: ":4")
        let newer = makeHost(build: 4)
        await newer.start(for: self)
        XCTAssertEqual(connection.uploads, 2)
        XCTAssertEqual(asked.count, 1)
    }

    func testANoIsRememberedAndRemovesTheProgram() async throws {
        answer(false)
        let host = makeHost()
        await host.offerInstall()
        XCTAssertEqual(host.availability, .declined)
        XCTAssertEqual(connection.uploads, 0)
        XCTAssertNotNil(host.note)

        connection.inspection = "Linux x86_64\nagentd-build 3\n" + connection.probe
        await host.start(for: self)
        XCTAssertEqual(host.availability, .declined)
        XCTAssertTrue(connection.commands.contains(AgentdHostPackage.uninstallCommand))
        XCTAssertEqual(asked.count, 1)
    }

    /// 没地方问（没有窗口）：不装，也不当成拒绝。
    func testNoAnswerInstallsNothing() async throws {
        let host = makeHost()
        await host.offerInstall()
        XCTAssertEqual(host.availability, .notInstalled)
        XCTAssertEqual(connection.uploads, 0)
        XCTAssertNil(consent.store.decision(.agentRunner, on: target))
    }

    func testSaysWhyAHostCannotBeUsed() async throws {
        answer(true)
        connection.inspection = "FreeBSD amd64\nagentd-build 0\n"
        let mac = makeHost()
        await mac.offerInstall()
        guard case .unsupported(let reason) = mac.availability else { return XCTFail("\(mac.availability)") }
        XCTAssertTrue(reason.contains("FreeBSD amd64"), reason)
        XCTAssertTrue(asked.isEmpty, "用不了就不问")
        XCTAssertEqual(connection.uploads, 0)

        connection.inspection = "Linux x86_64\nagentd-build 0\n"
        connection.probe = connection.probe.replacingOccurrences(of: "yes", with: "no")
        let killed = makeHost()
        await killed.offerInstall()
        guard case .unsupported(let logout) = killed.availability else { return XCTFail("\(killed.availability)") }
        XCTAssertTrue(logout.contains("enable-linger"), logout)

        connection.probe = connection.probe.replacingOccurrences(of: "SHA", with: "OTHER")
        let broken = makeHost()
        await broken.offerInstall()
        guard case .unsupported = broken.availability else { return XCTFail("校验对不上不能用：\(broken.availability)") }

        canConnect = false
        let offline = makeHost()
        await offline.start(for: self)
        XCTAssertEqual(offline.availability, .unknown, "没连上不下结论")
    }

    /// 手机经这台 Mac 用它、还没装：马上返回，在 Mac 上问一次；同意了自己装好，拒绝了说明原因。
    func testAPhoneAsksOnThisMacWithoutWaiting() async throws {
        for allowed in [true, false] {
            asked = []
            consent.store.forget(target)
            consent.presentHandler = { [unowned self] in asked.append($0) }
            connection.inspection = "Linux x86_64\nagentd-build 0\n"
            let host = makeHost(), uploads = connection.uploads
            await host.start(for: self)
            host.offerInstallInBackground()
            host.offerInstallInBackground()
            await waitFor("问") { !self.asked.isEmpty }
            await host.start(for: self)
            XCTAssertEqual(asked.count, 1, "手机再试也不重复问")
            XCTAssertEqual(connection.uploads, uploads, "没回答之前不放东西")
            consent.resolve(allowed, for: asked[0])
            await waitFor("答完") { host.availability == (allowed ? .available : .declined) }
            XCTAssertEqual(connection.uploads, uploads + (allowed ? 1 : 0))
            host.stop(for: self)
        }
    }

    /// 主机上有没有别人用着这个会话：一条只读的命令；连不上、什么都没回当没有。
    func testLooksForTheSessionOnTheHost() async {
        let host = makeHost(), id = UUID().uuidString.lowercased()
        let wanted = AgentSessionUse.Target(tool: .codex, sessionID: id, directory: "/srv/shop")
        var use = await host.use(of: wanted)
        XCTAssertEqual(use, .free)
        connection.processes = "P|7|codex|pts/1|05:00|0|0|0|0|\nF|7|rollout-2026-12-26T10-00-00-\(id).jsonl\n"
        use = await host.use(of: wanted)
        XCTAssertEqual(use, .open(.init(tty: "pts/1", pid: 7)))
        XCTAssertEqual(connection.commands.count, 2)
        canConnect = false
        use = await host.use(of: wanted)
        XCTAssertEqual(use, .free)
    }

    /// App 更新过、旧的一份还驻留着：空闲就请它让位，有活在跑就先用着。
    func testAnOlderResidentProcessMakesWay() async throws {
        agentd.capabilities = [AgentdWire.retireCapability]
        agentd.build = 2
        agentd.onRetire = { $0.build = 3 }
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], bundledBuild: 3, connect: { [agentd] in try agentd.connect() })
        await host.start()
        XCTAssertTrue(host.isConnected)
        XCTAssertEqual(agentd.methods.filter { $0 == "daemon.retire" }.count, 1)
        XCTAssertGreaterThanOrEqual(agentd.connections, 2)

        agentd.build = 2
        agentd.onRetire = nil
        let busy = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], bundledBuild: 3, connect: { [agentd] in try agentd.connect() })
        await busy.start()
        XCTAssertTrue(busy.isConnected, "它说还有活在跑：先用着")
    }

    func testCommandsAreSafeForAnyLoginShell() throws {
        let commands = [AgentdHostPackage.inspectCommand, AgentdHostPackage.attachCommand, AgentdHostPackage.uninstallCommand,
                        AgentdHostPackage.installCommand(build: 3, size: 10, sha256: "abc")]
        for command in commands {
            XCTAssertTrue(command.hasPrefix("sh -c '") && command.hasSuffix("'"), command)
            XCTAssertFalse(command.dropFirst(7).dropLast().contains("'"), command)
            XCTAssertFalse(command.contains("!"), "csh 里会被展开：\(command)")
        }
        let output = "Last login: today\nLinux aarch64\nagentd-build 12\n" + #"{"agentd":12,"sha256":"x","survivesLogout":"unknown"}"#
        XCTAssertEqual(AgentdHostPackage.parseInspection(output), .init(system: "Linux aarch64", build: 12, survivesLogout: "unknown"))
        XCTAssertNil(AgentdHostPackage.parseInspection("command not found"))
        XCTAssertEqual(AgentdHostPackage.platform(forUname: "Linux aarch64"), "linux-arm64")
        XCTAssertEqual(AgentdHostPackage.platform(forUname: "Darwin arm64"), "darwin-arm64")
        XCTAssertEqual(AgentdHostPackage.platform(forUname: "Darwin x86_64"), "darwin-amd64")
        XCTAssertNil(AgentdHostPackage.platform(forUname: "Linux riscv64"))
        XCTAssertNil(AgentdHostPackage.platform(forUname: "FreeBSD amd64"))

        var preamble = AgentdPreamble()
        XCTAssertNil(preamble.append(Data("Welcome {\"to\"".utf8)))
        XCTAssertNil(preamble.append(Data(": 1}\n{\"proto".utf8)))
        XCTAssertEqual(preamble.append(Data("colVersion\":1}\n".utf8)), Data("{\"protocolVersion\":1}\n".utf8))
        XCTAssertEqual(preamble.append(Data("接着".utf8)), Data("接着".utf8))
    }

    /// 有一样没做完就不换；问不到的也不换。
    func testUnfinishedWorkHoldsTheUpdateBack() async {
        let soon = ISO8601DateFormatter().string(from: Date().addingTimeInterval(60)), later = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let command: [String: Any] = ["id": "b", "kind": "command", "status": "running"]
        let cases: [(String, [String: Any], Bool)] = [
            ("空着", [:], false),
            ("后台命令，旧内核的计数没跟上", ["background": [command], "auto": ["enabled": true, "background": 0]], true),
            ("后台命令，旧内核只有计数", ["auto": ["enabled": true, "background": 1]], true),
            ("做完了的", ["background": [command.merging(["status": "completed"]) { $1 }]], false),
            ("排着一句", ["queue": [["messageId": "m", "prompt": "接着"]]], true),
            ("一分钟后要自己开始", ["auto": ["enabled": true, "nextRunAt": soon]], true),
            ("一小时后", ["auto": ["enabled": true, "nextRunAt": later]], false),
            ("派出的任务在排队", ["task": FakeAgentd.task("k", session: "s1", status: "queued")], true),
        ]
        for (name, more, waits) in cases {
            let agentd = FakeAgentd()
            agentd.build = 2
            agentd.capabilities += [AgentdWire.retireCapability]
            agentd.states = [FakeAgentd.state("s1", more)]
            agentd.onRetire = { $0.build = 3; $0.states = [] }
            let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], bundledBuild: 3, connect: { try agentd.connect() })
            await host.start()
            XCTAssertEqual(agentd.methods.contains("daemon.retire"), !waits, name)
            XCTAssertEqual(host.isUpdateWaiting, waits, name)
        }
    }

    /// 刚连上时旧的一份在忙：不打断，空下来了自己换。
    func testOldAgentdIsReplacedOnceIdle() async throws {
        agentd.build = 2
        agentd.capabilities += [AgentdWire.retireCapability, AgentdWire.autoRunCapability]
        agentd.states = [FakeAgentd.state("s1", ["turn": ["turnId": "t1", "prompt": "一", "status": "running"], "auto": ["enabled": true, "background": 1]])]
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [.milliseconds(10)], bundledBuild: 3, connect: { [agentd] in try agentd.connect() })
        host.replaceDelay = .milliseconds(20)
        await host.start()
        let asked = { self.agentd.methods.filter { $0 == "daemon.retire" }.count }
        XCTAssertEqual(asked(), 0, "看得出它在忙：不去问，早先的几版自己查得不全")
        XCTAssertTrue(host.isUpdateWaiting)
        agentd.onRetire = { $0.build = 3; $0.states = [] }
        agentd.send("turn.finished", data: ["status": "completed"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked(), 0, "子代理、后台任务还在跑：不打断")
        agentd.send("session.auto", data: ["enabled": true, "background": 0])
        await waitFor("换掉") { asked() == 1 && self.agentd.connections >= 2 && host.isConnected }
        XCTAssertFalse(host.isUpdateWaiting)
    }
}
