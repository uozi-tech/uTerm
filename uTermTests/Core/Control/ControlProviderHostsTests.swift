import LocalAuthentication
import SwiftData
import XCTest
@testable import uTerm

/// 命令行里的 Provider 目标：和 SSH 主机一起列、一起解析，`run` / `run-many` / `sftp` / `terminal` 走同一套，
/// 只有 SSH 才有的动作回清楚的「不支持」。连接池是假的（按走法记下请求），目录来自假的 Provider（`ProviderFakeTransport`）。
@MainActor
final class ControlProviderHostsTests: XCTestCase {

    // MARK: - 夹具

    /// 记下每次要执行器时的走法；SSH 与 Provider 各回一段脚本化的输出。
    actor RoutePool: ControlConnectionPooling {
        private(set) var routes: [(id: UUID, provider: Bool)] = []
        private var held: [UUID] = []
        private var errors: [UUID: ControlConnectError] = [:]

        func setHeld(_ ids: [UUID]) { held = ids }
        func setError(_ error: ControlConnectError, for id: UUID) { errors[id] = error }

        func executor(for host: HostConnectionSpec, maxLines: Int, maxBytes: Int) async throws -> SSHCommandExecutor {
            let isProvider: Bool
            if case .provider = host.route { isProvider = true } else { isProvider = false }
            routes.append((host.id, isProvider))
            if let error = errors[host.id] { throw error }
            let text = isProvider ? "from-provider" : "from-ssh"
            return SSHCommandExecutor(maxLines: maxLines, maxBytes: maxBytes) { _ in
                "\(text)\n\(SSHCommandExecutor.sentinel):0\n"
            }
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
        let settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        let (store, account) = try ProviderTestFixture.authorizedStore()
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
