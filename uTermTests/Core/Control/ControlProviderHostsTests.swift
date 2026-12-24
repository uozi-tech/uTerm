import LocalAuthentication
import SwiftData
import XCTest
@testable import uTerm

/// 命令行里的 Provider 目标：和 SSH 主机一起列、一起解析，`run` / `run-many` / `sftp` / `terminal` 走同一套，
/// 只有 SSH 才有的动作回清楚的「不支持」。连接池是假的（按走法记下请求），目录来自假的 Provider（`ProviderFakeTransport`）。
@MainActor
final class ControlProviderHostsTests: XCTestCase {

    // MARK: - 夹具

    /// 远端：记下每次执行的命令与标准输入（`run --sudo` 送密码），按脚本回输出；没给脚本时 SSH 与 Provider 各回一段固定的。
    /// `hangUntilKilled` 为真时吐完不结束，等看门狗经 `runRaw` 发出终止命令才收尾（模拟 sudo 卡在第二次要密码）。
    final class Wire: @unchecked Sendable {
        struct Exec: Sendable {
            let hostID: UUID
            let provider: Bool
            let command: String
            let stdin: Data?
            var sudo: Bool = false
        }

        private let lock = NSLock()
        private var execs: [Exec] = []
        private var raws: [String] = []
        private var reply: (@Sendable (Exec) -> (chunks: [String], hangUntilKilled: Bool))?

        var recorded: [Exec] { lock.withLock { execs } }
        var rawCommands: [String] { lock.withLock { raws } }

        func script(_ reply: @escaping @Sendable (Exec) -> (chunks: [String], hangUntilKilled: Bool)) {
            lock.withLock { self.reply = reply }
        }

        func run(_ exec: Exec, fallback: String, onOutput: @escaping @Sendable (Data) -> Void) async {
            let reply = lock.withLock { () -> (@Sendable (Exec) -> (chunks: [String], hangUntilKilled: Bool))? in
                execs.append(exec)
                return self.reply
            }
            guard let plan = reply?(exec) else {
                onOutput(Data(fallback.utf8))
                return
            }
            for chunk in plan.chunks { onOutput(Data(chunk.utf8)) }
            guard plan.hangUntilKilled else { return }
            while lock.withLock({ raws.isEmpty }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        func raw(_ command: String) {
            lock.withLock { raws.append(command) }
        }
    }

    /// 记下每次要执行器时的走法；SSH 与 Provider 各回一段脚本化的输出。
    actor RoutePool: ControlConnectionPooling {
        private(set) var routes: [(id: UUID, provider: Bool)] = []
        private var held: [UUID] = []
        private var errors: [UUID: ControlConnectError] = [:]
        nonisolated let wire = Wire()

        func setHeld(_ ids: [UUID]) { held = ids }
        func setError(_ error: ControlConnectError, for id: UUID) { errors[id] = error }

        func executor(for host: HostConnectionSpec, maxLines: Int, maxBytes: Int) async throws -> SSHCommandExecutor {
            let isProvider: Bool
            if case .provider = host.route { isProvider = true } else { isProvider = false }
            routes.append((host.id, isProvider))
            if let error = errors[host.id] { throw error }
            let text = isProvider ? "from-provider" : "from-ssh"
            let fallback = "\(text)\n\(SSHCommandExecutor.sentinel):0\n"
            let wire = wire, id = host.id
            return SSHCommandExecutor(
                maxLines: maxLines,
                maxBytes: maxBytes,
                exec: { command in
                    wire.raw(command)
                    return fallback
                },
                execStream: { command, onOutput in
                    await wire.run(Wire.Exec(hostID: id, provider: isProvider, command: command, stdin: nil),
                                   fallback: fallback, onOutput: onOutput)
                },
                execStreamWithInput: { command, stdin, onOutput in
                    await wire.run(Wire.Exec(hostID: id, provider: isProvider, command: command, stdin: stdin),
                                   fallback: fallback, onOutput: onOutput)
                },
                execStreamWithSudo: { command, onOutput in
                    await wire.run(Wire.Exec(hostID: id, provider: isProvider, command: command, stdin: nil, sudo: true),
                                   fallback: fallback, onOutput: onOutput)
                }
            )
        }

        func borrowSFTP(for host: HostConnectionSpec) async throws -> any SFTPProviding {
            routes.append((host.id, host.ssh == nil))
            return MockSFTP()
        }

        func returnSFTP(_ session: any SFTPProviding, for hostID: UUID) async {}
        func disconnect(hostID: UUID) async {}
        func disconnectAll() async {}
        func heldHostIDs() async -> [UUID] { held }
        func lastHostKeyChallenge(hostID: UUID) async -> HostKeyChallenge? { nil }
        func recordChallenge(hostID: UUID, _ challenge: HostKeyChallenge) async {}
        func trustHostKey(host: HostConnectionSpec, fingerprint: String) async throws {}
    }

    private struct StubKeychain: KeychainReading {
        func load(profileID: UUID, kind: SecretKind) throws -> String? { kind == .password ? "pw" : nil }
    }

    @MainActor
    private final class FakeAuthenticator: BiometricAuthenticator {
        var outcome: AuthOutcome = .success
        private(set) var asked = 0
        func availability() -> BiometryAvailability { .biometrics }
        func authenticate(policy: LAPolicy, reason: String) async -> AuthOutcome {
            asked += 1
            return outcome
        }
    }

    /// 没有配对过的 Mac：`macs` 里只有 Provider 的。
    @MainActor
    private final class NoMacs: ControlRemoteMacs {
        var paired: [ControlMacSnapshot] = []
        func snapshots(session: UUID?) -> [ControlMacSnapshot] { paired }
        func provider(for needle: String, session: UUID?) async throws(ControlFailure) -> ControlMacSession {
            throw ControlFailure(code: .host_not_found, message: "没有配对过的 Mac「\(needle)」")
        }
        func finished(_ session: ControlMacSession) {}
        func release(_ needle: String?) -> Int { 0 }
    }

    private nonisolated static func target(_ id: String, kind: String = "host", privilege: String = "control",
                               features: [String], ready: Bool = true) -> [String: Any] {
        ["id": id, "kind": kind, "name": id, "group": "Fleet", "privilege": privilege, "features": features,
         "availability": ready ? ["state": "ready"] : ["state": "unavailable", "code": "not_ready", "reason": "always parked"]]
    }

    nonisolated(unsafe) static let catalog: [[String: Any]] = [
        target("shell", features: ["terminal", "files", "exec"]),
        target("readonly", privilege: "view", features: ["files"]),
        target("parked", features: ["terminal"], ready: false),
        target("display", kind: "mac", features: ["screen", "pointer"]),
        target("macbox", kind: "mac", features: ["screen", "pointer", "files", "exec"]),
        target("build-2", features: ["exec"]),
    ]

    private var container: ModelContainer!
    private var settings: ControlSettings!
    /// Provider 账户的存储：`setLocked("elevation.")` 让「命令行自动 sudo」那一条读不出来。
    private var storage: ProviderLockableStorage!
    private var pool: RoutePool!
    private var registry: TerminalSessionRegistry!
    private var directory: ProviderDirectory!
    private var authenticator: FakeAuthenticator!
    private var account: ProviderAccount!
    private var transport: ProviderFakeTransport!
    private var macs: NoMacs!
    private var handler: ControlHandler!
    private let responses = Responses()

    /// 假 Provider 现在怎么答 `GET /v1/targets`。
    private final class Responses: @unchecked Sendable {
        private let lock = NSLock()
        private var current = ProviderFakeTransport.json(200, ["revision": "r1", "targets": ControlProviderHostsTests.catalog])
        var targets: ProviderHTTPResponse {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private final class Opened: @unchecked Sendable {
        var ids: [UUID] = []
    }

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(
            for: ServerProfile.self, KnownHost.self, QuickCommand.self, QuickCommandRun.self, ForwardingRule.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "control-provider-hosts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        self.account = account
        let responses = responses
        transport = ProviderFakeTransport { _, _ in responses.targets }
        authenticator = FakeAuthenticator()
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("control-provider-\(UUID().uuidString)"))
        directory = ProviderDirectory(store: store, cache: cache, transport: transport, defaults: defaults,
                                      authenticator: authenticator)
        await directory.refresh(force: true)
        pool = RoutePool()
        registry = TerminalSessionRegistry()
        macs = NoMacs()
        handler = ControlHandler(settings: settings, modelContainer: container, forwardingCoordinator: ForwardingCoordinator(),
                                 pool: pool, registry: registry, macs: macs,
                                 providers: ControlProviders(directory: directory,
                                                             enrollment: ProviderEnrollment(directory: directory)))
        HostConnectionSpec.keychainOverride = StubKeychain()
    }

    override func tearDown() async throws {
        HostConnectionSpec.keychainOverride = nil
        try await super.tearDown()
    }

    @discardableResult
    private func makeProfile(_ name: String) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = name
        profile.host = "10.0.0.1"
        profile.port = 22
        profile.username = "root"
        profile.authMethod = .password
        container.mainContext.insert(profile)
        try? container.mainContext.save()
        return profile
    }

    private func hostID(_ target: String) -> UUID {
        ProviderHostID.make(base: account.baseURL, targetID: target)
    }

    private func run(_ action: ControlAction, host: String? = nil, _ configure: (inout ControlRequest) -> Void = { _ in })
        async -> ControlResponse {
        var request = ControlRequest(id: "t", action: action, host: host)
        configure(&request)
        return await handler.handle(request)
    }

    // MARK: - 主机编号

    func testHostIDIsStableVersion8AndSeparatesTargets() {
        let a = ProviderHostID.make(base: "https://p.example.com", targetID: "shell")
        XCTAssertEqual(a, ProviderHostID.make(base: "https://p.example.com", targetID: "shell"), "同一个目标总是同一个编号")
        XCTAssertNotEqual(a, ProviderHostID.make(base: "https://p.example.com", targetID: "shell2"))
        XCTAssertNotEqual(a, ProviderHostID.make(base: "https://q.example.com", targetID: "shell"))
        // 拼接不会有歧义：地址与目标编号的边界挪一下不该撞上。
        XCTAssertNotEqual(ProviderHostID.make(base: "https://p.example.com/a", targetID: "b"),
                          ProviderHostID.make(base: "https://p.example.com", targetID: "/ab"))
        XCTAssertEqual(a.uuid.6 >> 4, 0x8, "版本位是 8")
        XCTAssertEqual(a.uuid.8 >> 6, 0b10, "变体位是 10")
        XCTAssertEqual(directory.row(hostID: hostID("shell"))?.target.id, "shell")
    }

    // MARK: - hosts

    func testHostsListsProviderTargetsAfterSSHHostsWithSourceFields() async throws {
        makeProfile("web")
        let response = await run(.hosts)
        XCTAssertTrue(response.ok, response.message)
        let hosts = try XCTUnwrap(response.hosts)
        // 只有画面的 display 不列：命令行用不了它。
        XCTAssertEqual(hosts.map(\.name), ["web", "shell", "readonly", "parked", "macbox", "build-2"])

        let ssh = hosts[0]
        XCTAssertNil(ssh.kind)
        let encoded = String(decoding: try JSONEncoder().encode(ssh), as: UTF8.self)
        for key in ["kind", "provider", "targetKind", "features", "available", "unavailableReason"] {
            XCTAssertFalse(encoded.contains("\"\(key)\""), "SSH 主机的快照不带 \(key)：输出和以前一样")
        }

        let shell = hosts[1]
        XCTAssertEqual(shell.id, hostID("shell").uuidString)
        XCTAssertEqual(shell.kind, "provider")
        XCTAssertEqual(shell.provider, "Example Fleet")
        XCTAssertEqual(shell.targetKind, "host")
        XCTAssertEqual(shell.features, ["terminal", "files", "exec"])
        XCTAssertEqual(shell.available, true)
        XCTAssertNil(shell.unavailableReason)
        XCTAssertEqual(shell.authMethod, "provider")
        XCTAssertEqual(shell.host, "provider.example.com")
        XCTAssertEqual(shell.port, 443)
        XCTAssertEqual(shell.username, "jacky")
        XCTAssertEqual(shell.sftpOnly, false)

        XCTAssertEqual(hosts[2].sftpOnly, true, "只有文件的目标在旧字段里就是仅 SFTP")
        XCTAssertEqual(hosts[3].available, false)
        XCTAssertTrue(hosts[3].unavailableReason?.contains("always parked") == true)
    }

    // MARK: - 解析

    func testNamesResolveAcrossBothKindsAndAmbiguityListsBoth() async throws {
        makeProfile("build-1")
        let ambiguous = await run(.run, host: "build") { $0.command = "true" }
        XCTAssertEqual(ambiguous.code, ControlErrorCode.host_ambiguous.rawValue)
        XCTAssertEqual(Set(ambiguous.hosts?.map(\.name) ?? []), ["build-1", "build-2"])
        XCTAssertEqual(ambiguous.hosts?.first { $0.name == "build-2" }?.kind, "provider")

        let byID = await run(.run, host: hostID("build-2").uuidString) { $0.command = "true" }
        XCTAssertTrue(byID.ok, byID.message)
        let routes = await pool.routes
        XCTAssertEqual(routes.last?.id, hostID("build-2"))
        XCTAssertEqual(routes.last?.provider, true)
    }

    // MARK: - run / run-many

    func testRunOnProviderTargetGoesThroughTheProviderRoute() async throws {
        let response = await run(.run, host: "shell") { $0.command = "uname" }
        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.result?.output, "from-provider")
        XCTAssertEqual(response.result?.exitCode, 0)
        XCTAssertEqual(response.result?.host, "shell")
        XCTAssertEqual(response.result?.hostID, hostID("shell").uuidString)
    }

    func testRunManyMixesSSHHostsAndProviderTargets() async throws {
        makeProfile("web")
        let response = await run(.runMany) {
            $0.hosts = ["web", "shell", "SHELL"]
            $0.command = "uptime"
        }
        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.results?.map(\.host), ["web", "shell"], "按主机去重，顺序同请求")
        XCTAssertEqual(response.results?.map(\.output), ["from-ssh", "from-provider"])
        XCTAssertTrue(response.message.contains("1"), "合并了几个写进 message")
    }

    func testRunManyReportsOneUnavailableTargetAsPartialFailure() async throws {
        makeProfile("web")
        let response = await run(.runMany) {
            $0.hosts = ["web", "build-2"]
            $0.command = "true"
        }
        XCTAssertTrue(response.ok)
        await pool.setError(.channelLimit("满了"), for: hostID("build-2"))
        let partial = await run(.runMany) {
            $0.hosts = ["web", "build-2"]
            $0.command = "true"
        }
        XCTAssertEqual(partial.code, ControlErrorCode.run_partial_failure.rawValue)
        XCTAssertEqual(partial.results?.last?.errorCode, ControlErrorCode.server_busy.rawValue)
    }

    // MARK: - 门槛

    func testMissingChannelsAndSSHOnlyActionsAreRefusedClearly() async throws {
        let noExec = await run(.run, host: "readonly") { $0.command = "true" }
        XCTAssertEqual(noExec.code, ControlErrorCode.host_sftp_only.rawValue)
        XCTAssertTrue(noExec.message.contains("Example Fleet"))

        let noTerminal = await run(.terminalOpen, host: "build-2")
        XCTAssertEqual(noTerminal.code, ControlErrorCode.host_sftp_only.rawValue)

        let noFiles = await run(.sftpLs, host: "build-2")
        XCTAssertEqual(noFiles.code, ControlErrorCode.invalid_request.rawValue)

        let sudo = await run(.run, host: "shell") {
            $0.command = "id"
            $0.sudo = true
        }
        XCTAssertEqual(sudo.code, ControlErrorCode.sudo_not_enabled.rawValue)
        XCTAssertTrue(sudo.message.contains("terminal open"))

        let hostKey = await run(.hostKey, host: "shell")
        XCTAssertEqual(hostKey.code, ControlErrorCode.invalid_request.rawValue)
        let trust = await run(.trust, host: "shell") { $0.fingerprint = "SHA256:x" }
        XCTAssertEqual(trust.code, ControlErrorCode.invalid_request.rawValue)

        let forward = await run(.forwardAdd, host: "shell") {
            $0.name = "db"
            $0.forward = ControlForwardSpec(kind: "local", listenPort: 15432, destHost: "127.0.0.1", destPort: 5432)
        }
        XCTAssertEqual(forward.code, ControlErrorCode.invalid_request.rawValue)
        let routes = await pool.routes
        XCTAssertTrue(routes.isEmpty, "被拒的动作不建连")
    }

    // MARK: - run --sudo

    /// 在 Provider 页里给目标打开「命令行自动 sudo」，可选地填它自己的 sudo 密码。
    private func grantSudo(_ target: String, password: String? = nil) throws {
        try directory.updateSudoSettings(for: account.id) { settings in
            settings.setAllowed(true, for: hostID(target))
            if let password { settings.setOwnPassword(password, for: hostID(target)) }
        }
    }

    private func sudoRun(_ host: String, _ command: String = "id") async -> ControlResponse {
        await run(.run, host: host) {
            $0.command = command
            $0.sudo = true
        }
    }

    func testSudoOnProviderTargetSendsItsPasswordOnlyOnStandardInput() async throws {
        try grantSudo("shell", password: "target-pw")
        pool.wire.script { exec in
            let marker = ControlSudoTests.marker(in: exec.command) ?? "?"
            let started = ControlSudoTests.started(in: exec.command) ?? "?"
            return (ControlSudoTests.wire("\(marker)\(started)\nuid=0(root) target-pw", exit: 0), false)
        }

        let response = await sudoRun("shell")

        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.result?.sudo, true)
        XCTAssertEqual(response.result?.output, "uid=0(root) ******", "提示、哨兵剥掉，回显出来的密码抹掉")
        let exec = try XCTUnwrap(pool.wire.recorded.first)
        XCTAssertTrue(exec.provider, "走 Provider 的命令通道")
        XCTAssertEqual(exec.hostID, hostID("shell"))
        XCTAssertEqual(exec.stdin, Data("target-pw\n".utf8), "密码只经标准输入送一行")
        XCTAssertTrue(exec.command.contains("sudo -S -k -p __UTERM_SUDO_"), exec.command)
        XCTAssertTrue(exec.command.contains("-- /bin/sh -c"), exec.command)
        XCTAssertFalse(exec.command.contains("target-pw"), "密码不能进命令行")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("target-pw"))
    }

    func testSudoOnProviderTargetWithoutGrantIsRefusedBeforeConnecting() async throws {
        // 授权是按目标的：同一个账户里另一个目标打开了、账户也有默认密码，这一个仍然不行。
        try grantSudo("build-2")
        try directory.updateSudoSettings(for: account.id) { $0.sharedPassword = "shared-pw" }

        let response = await sudoRun("shell")

        XCTAssertEqual(response.code, ControlErrorCode.sudo_not_enabled.rawValue)
        XCTAssertTrue(response.message.contains("Provider"), response.message)
        XCTAssertTrue(response.message.contains("terminal open"), "要给出没授权时的退路：\(response.message)")
        let routes = await pool.routes
        XCTAssertTrue(routes.isEmpty, "没授权就不该建连")
    }

    func testProviderTargetWithoutAnyPasswordTriesPasswordlessSudo() async throws {
        try grantSudo("shell")
        let response = await sudoRun("shell", "id -u")
        XCTAssertTrue(response.ok, response.message)
        let exec = try XCTUnwrap(pool.wire.recorded.first)
        XCTAssertTrue(exec.command.contains("sudo -n -- /bin/sh -c"), exec.command)
        XCTAssertNil(exec.stdin, "没有密码就不写标准输入")
    }

    func testTargetPasswordOverridesTheAccountDefault() async throws {
        try grantSudo("shell")
        try grantSudo("build-2", password: "own-pw")
        try directory.updateSudoSettings(for: account.id) { $0.sharedPassword = "shared-pw" }
        pool.wire.script { _ in (ControlSudoTests.wire("ok", exit: 0), false) }

        let response = await run(.runMany) {
            $0.hosts = ["shell", "build-2"]
            $0.command = "id"
            $0.sudo = true
        }

        XCTAssertTrue(response.ok, response.message)
        let execs = pool.wire.recorded
        XCTAssertEqual(execs.first { $0.hostID == hostID("shell") }?.stdin, Data("shared-pw\n".utf8),
                       "没有自己的密码：用账户的默认")
        XCTAssertEqual(execs.first { $0.hostID == hostID("build-2") }?.stdin, Data("own-pw\n".utf8), "有自己的密码：用自己的")
    }

    func testRunManyMixesSSHHostsAndProviderTargetsWithSudo() async throws {
        let web = makeProfile("web")
        settings.sudoGrants.set(true, for: web.id)
        try grantSudo("shell", password: "target-pw")
        pool.wire.script { exec in
            let marker = ControlSudoTests.marker(in: exec.command) ?? "?"
            return (ControlSudoTests.wire("\(marker)root", exit: 0), false)
        }

        let response = await run(.runMany) {
            $0.hosts = ["web", "shell"]
            $0.command = "whoami"
            $0.sudo = true
        }

        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.results?.map(\.host), ["web", "shell"])
        XCTAssertEqual(response.results?.map(\.sudo), [true, true])
        XCTAssertEqual(response.results?.map(\.output), ["root", "root"])
        let execs = pool.wire.recorded
        XCTAssertEqual(execs.first { !$0.provider }?.stdin, Data("pw\n".utf8), "SSH 主机：登录密码")
        XCTAssertEqual(execs.first { $0.provider }?.stdin, Data("target-pw\n".utf8), "Provider 目标：它自己的 sudo 密码")
    }

    func testRunManyRefusesTheWholeBatchWhenAProviderTargetIsNotGranted() async throws {
        let web = makeProfile("web")
        settings.sudoGrants.set(true, for: web.id)
        let response = await run(.runMany) {
            $0.hosts = ["web", "shell"]
            $0.command = "id"
            $0.sudo = true
        }
        XCTAssertEqual(response.code, ControlErrorCode.sudo_not_enabled.rawValue)
        XCTAssertTrue(pool.wire.recorded.isEmpty, "一台都不该跑")
    }

    func testQuickRunWithSudoOnAProviderTarget() async throws {
        try grantSudo("shell", password: "target-pw")
        let command = QuickCommand()
        command.name = "重启"
        command.command = "systemctl restart nginx"
        command.serverIDs = [hostID("shell")]
        container.mainContext.insert(command)
        try container.mainContext.save()
        pool.wire.script { _ in (ControlSudoTests.wire("", exit: 0), false) }

        let response = await run(.quickRun) {
            $0.command = "重启"
            $0.sudo = true
        }

        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(pool.wire.recorded.first?.stdin, Data("target-pw\n".utf8))
        let runs = try container.mainContext.fetch(FetchDescriptor<QuickCommandRun>())
        XCTAssertEqual(runs.first?.results.first?.sudo, true)
    }

    func testRejectionOverTheProviderRouteStopsTheRun() async throws {
        try grantSudo("shell", password: "wrong")
        pool.wire.script { exec in
            let marker = ControlSudoTests.marker(in: exec.command) ?? "?"
            return (["\(SSHCommandExecutor.pidMarker):4242\n", marker, "Sorry, try again.\n", marker], true)
        }

        let response = await sudoRun("shell")

        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_rejected.rawValue)
        XCTAssertEqual(response.results?.first?.killed, true)
        XCTAssertTrue(response.message.contains("Provider"), "要说去 Provider 页核对，而不是去编辑主机：\(response.message)")
        XCTAssertFalse(response.results?.first?.output.contains("__UTERM_SUDO_") ?? true)
        XCTAssertTrue(pool.wire.rawCommands.contains { $0.contains("kill -TERM -4242") }, "要终止 sudo 的进程组")
    }

    func testRejectionAfterSudoGivesUpOverTheProviderRoute() async throws {
        try grantSudo("shell", password: "wrong")
        pool.wire.script { exec in
            let marker = ControlSudoTests.marker(in: exec.command) ?? "?"
            return (ControlSudoTests.wire("\(marker)\nsudo: 1 incorrect password attempt", exit: 1), false)
        }
        let response = await sudoRun("shell")
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_rejected.rawValue)
    }

    func testPasswordlessSudoThatNeedsAPasswordPointsToTheProviderPage() async throws {
        try grantSudo("shell")
        pool.wire.script { _ in (ControlSudoTests.wire("sudo: a password is required", exit: 1), false) }
        let response = await sudoRun("shell")
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_unavailable.rawValue)
        XCTAssertTrue(response.message.contains("Provider"), response.message)
    }

    func testProviderPasswordWithALineBreakIsRefusedWithoutRunning() async throws {
        try grantSudo("shell", password: "two\nlines")
        let response = await sudoRun("shell")
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_unavailable.rawValue)
        XCTAssertTrue(pool.wire.recorded.isEmpty)
    }

    /// 钥匙串读不出来：不当成「没授权」（那会让用户去开一个已经开着的开关），也不当成「没有密码」去跑 `sudo -n`，
    /// 只算这一台失败；同批的 SSH 主机照常跑。
    func testUnreadableProviderSudoSettingsFailOnlyThatTarget() async throws {
        let web = makeProfile("web")
        settings.sudoGrants.set(true, for: web.id)
        try grantSudo("shell", password: "target-pw")
        storage.setLocked("elevation.")

        let single = await sudoRun("shell")
        XCTAssertEqual(single.code, ControlErrorCode.sudo_password_unavailable.rawValue)

        let batch = await run(.runMany) {
            $0.hosts = ["web", "shell"]
            $0.command = "id"
            $0.sudo = true
        }
        XCTAssertEqual(batch.code, ControlErrorCode.run_partial_failure.rawValue)
        XCTAssertEqual(batch.results?.map(\.errorCode), [nil, ControlErrorCode.sudo_password_unavailable.rawValue])
        XCTAssertEqual(pool.wire.recorded.map(\.provider), [false], "只有 SSH 主机跑了")
    }

    func testHostsReportTheProviderSudoGrant() async throws {
        let web = makeProfile("web")
        settings.sudoGrants.set(true, for: web.id)
        try grantSudo("build-2")
        let response = await run(.hosts)
        let hosts = try XCTUnwrap(response.hosts)
        XCTAssertEqual(hosts.first { $0.name == "web" }?.cliSudo, true)
        XCTAssertEqual(hosts.first { $0.name == "build-2" }?.cliSudo, true)
        XCTAssertEqual(hosts.first { $0.name == "shell" }?.cliSudo, false)

        storage.setLocked("elevation.")
        let locked = await run(.hosts)
        XCTAssertEqual(locked.hosts?.first { $0.name == "build-2" }?.cliSudo, false, "读不出来时按没有")
    }

    /// Provider 声明了 `sudo` feature 的目标：不需要在 uTerm 里打开 `cliSudo` 开关，也不需要填本地 sudo 密码，
    /// `hosts` 直接报 `cliSudo == true`，`run --sudo` 直接走 `exec-v1` 的 `sudo: true`（不包 `sudo -S`）。
    func testProviderManagedSudoRunsWithoutLocalToggleOrPassword() async throws {
        responses.targets = ProviderFakeTransport.json(200, [
            "revision": "r-sudo",
            "targets": Self.catalog + [Self.target("mac-sudo", kind: "mac", features: ["screen", "pointer", "terminal", "files", "exec", "sudo"])],
        ])
        await directory.refresh(force: true)

        let hostsResp = await run(.hosts)
        XCTAssertEqual(hostsResp.hosts?.first { $0.name == "mac-sudo" }?.cliSudo, true)

        let resp = await sudoRun("mac-sudo", "shutdown -h now")
        XCTAssertTrue(resp.ok, resp.message)
        XCTAssertEqual(resp.result?.sudo, true)
        let sent = try XCTUnwrap(pool.wire.recorded.last)
        XCTAssertTrue(sent.provider)
        XCTAssertTrue(sent.sudo)
        XCTAssertNil(sent.stdin, "Provider 托管 sudo 时客户端不经手密码")
        XCTAssertFalse(sent.command.contains("sudo -S"), "不再由客户端包 sudo -S：\(sent.command)")
        XCTAssertTrue(sent.command.contains("shutdown -h now"))
    }

    func testUnavailableTargetAndLostAuthorizationAreConnectErrors() async throws {
        let parked = await run(.terminalOpen, host: "parked")
        XCTAssertEqual(parked.code, ControlErrorCode.connect_failed.rawValue)
        XCTAssertTrue(parked.message.contains("always parked"), parked.message)

        // 授权在 Provider 那边被撤了：取目录时知道，之后的命令回 auth_failed。
        responses.targets = ProviderFakeTransport.failure(401, "DEVICE_AUTH_INVALID")
        await directory.refresh(force: true)
        let lost = await run(.run, host: "shell") { $0.command = "true" }
        XCTAssertEqual(lost.code, ControlErrorCode.auth_failed.rawValue)
        XCTAssertTrue(lost.message.contains("重新授权"), lost.message)
    }

    func testLocalConfirmGuardsTheFirstConnectionOnly() async throws {
        directory.requiresLocalConfirm = true
        authenticator.outcome = .canceled
        let denied = await run(.run, host: "shell") { $0.command = "true" }
        XCTAssertEqual(denied.code, ControlErrorCode.authorization_denied.rawValue)
        XCTAssertEqual(authenticator.asked, 1)
        let routes = await pool.routes
        XCTAssertTrue(routes.isEmpty, "没验证过不建连")

        // 连接池已经握着这台：不再验。
        await pool.setHeld([hostID("shell")])
        let held = await run(.run, host: "shell") { $0.command = "true" }
        XCTAssertTrue(held.ok, held.message)
        XCTAssertEqual(authenticator.asked, 1)
    }

    // MARK: - terminal open

    func testTerminalOpenHandsTheProviderHostIDToTheWindow() async throws {
        let opened = Opened()
        registry.openTerminal = { id in
            opened.ids.append(id)
            return nil
        }
        let response = await run(.terminalOpen, host: "shell")
        XCTAssertEqual(opened.ids, [hostID("shell")])
        XCTAssertEqual(response.code, ControlErrorCode.operation_failed.rawValue, "窗口那头没开出来就如实说")
    }

    // MARK: - macs

    func testMacsListsProviderMacsAndScreenActionsAreUnsupported() async throws {
        let listing = await run(.macs)
        XCTAssertTrue(listing.ok, listing.message)
        let mac = try XCTUnwrap(listing.mac?.macs?.first { $0.name == "macbox" })
        XCTAssertEqual(mac.role, ControlMacRole.provider)
        XCTAssertEqual(mac.provider, "Example Fleet")
        XCTAssertEqual(mac.supportsFiles, true)
        XCTAssertEqual(mac.id, hostID("macbox").uuidString)
        XCTAssertEqual(listing.mac?.macs?.count, 1, "只有画面的 Mac、host 类的目标不进 macs")

        let screen = await run(.macScreen) { $0.mac = ControlMacArguments(target: "macbox") }
        XCTAssertEqual(screen.code, ControlErrorCode.invalid_request.rawValue)
        XCTAssertTrue(screen.message.contains("mac screen"), screen.message)
    }

    func testMacNamesAreAmbiguousAcrossPairedAndProviderMacs() async throws {
        macs.paired = [ControlMacSnapshot(id: UUID().uuidString, name: "macbox-paired", role: ControlMacRole.host,
                                          onLocalNetwork: true, connected: false)]
        let response = await run(.macLs) { $0.mac = ControlMacArguments(target: "macb") }
        XCTAssertEqual(response.code, ControlErrorCode.host_ambiguous.rawValue)
        XCTAssertTrue(response.message.contains("macbox-paired") && response.message.contains(hostID("macbox").uuidString),
                      response.message)
        // 名字精确的那台没有歧义：Provider 的走 Provider，配对过的交给原来的那条路（这里是假的，回找不到）。
        let provider = await run(.macLs) { $0.mac = ControlMacArguments(target: "macbox") }
        XCTAssertTrue(provider.ok, provider.message)
        let routes = await pool.routes
        XCTAssertEqual(routes.last?.id, hostID("macbox"))
        let paired = await run(.macLs) { $0.mac = ControlMacArguments(target: "macbox-paired") }
        XCTAssertEqual(paired.code, ControlErrorCode.host_not_found.rawValue)
    }
}
