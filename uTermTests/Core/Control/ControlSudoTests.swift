import SwiftData
import XCTest
@testable import uTerm

/// `run --sudo`：命令怎么包、密码只走标准输入、认出密码被拒、输出里抹掉提示与密码、按主机的授权，以及
/// 没有密码时退到 `sudo -n`。连接池是注入的假货（脚本化输出、记下标准输入），不碰网络与真实钥匙串。
@MainActor
final class ControlSudoTests: XCTestCase {

    // MARK: - 夹具

    /// 一次远端执行：发出去的命令与写进标准输入的字节。
    struct Exec: Sendable {
        let command: String
        let stdin: Data?
    }

    /// 记下每次执行，按脚本回输出。脚本拿到命令与标准输入，返回要吐的几块输出；`hangUntilKilled` 为真时吐完不结束，
    /// 等看门狗经 `runRaw` 发出终止脚本才收尾（模拟 sudo 卡在第二次要密码）。
    final class Remote: @unchecked Sendable {
        private let lock = NSLock()
        private var execs: [Exec] = []
        private var kills: [String] = []
        var script: @Sendable (Exec) -> (chunks: [String], hangUntilKilled: Bool) = { _ in ([], false) }

        var recorded: [Exec] { lock.withLock { execs } }
        var killScripts: [String] { lock.withLock { kills } }

        func run(_ exec: Exec, onOutput: @escaping @Sendable (Data) -> Void) async {
            lock.withLock { execs.append(exec) }
            let plan = script(exec)
            for chunk in plan.chunks { onOutput(Data(chunk.utf8)) }
            guard plan.hangUntilKilled else { return }
            while lock.withLock({ kills.isEmpty }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        func raw(_ command: String) -> String {
            lock.withLock { kills.append(command) }
            return ""
        }
    }

    actor FakePool: ControlConnectionPooling {
        let remote: Remote
        private(set) var executorRequests = 0

        init(remote: Remote) { self.remote = remote }

        func executor(for host: HostConnectionSpec, maxLines: Int, maxBytes: Int) async throws -> SSHCommandExecutor {
            executorRequests += 1
            let remote = remote
            return SSHCommandExecutor(
                maxLines: maxLines,
                maxBytes: maxBytes,
                exec: { command in remote.raw(command) },
                execStream: { command, onOutput in
                    await remote.run(Exec(command: command, stdin: nil), onOutput: onOutput)
                },
                execStreamWithInput: { command, stdin, onOutput in
                    await remote.run(Exec(command: command, stdin: stdin), onOutput: onOutput)
                }
            )
        }

        func borrowSFTP(for host: HostConnectionSpec) async throws -> any SFTPProviding {
            throw ControlConnectError.connectFailed("测试不建 SFTP")
        }
        func returnSFTP(_ session: any SFTPProviding, for hostID: UUID) async {}
        func disconnect(hostID: UUID) async {}
        func disconnectAll() async {}
        func heldHostIDs() async -> [UUID] { [] }
        func lastHostKeyChallenge(hostID: UUID) async -> HostKeyChallenge? { nil }
        func recordChallenge(hostID: UUID, _ challenge: HostKeyChallenge) async {}
        func trustHostKey(host: HostConnectionSpec, fingerprint: String) async throws {}
    }

    /// 按主机与用途配的钥匙串。
    final class StubKeychain: KeychainReading, @unchecked Sendable {
        var secrets: [String: String] = [:]
        var failing = false

        func set(_ value: String?, _ id: UUID, _ kind: SecretKind) {
            secrets["\(id.uuidString)/\(kind.rawValue)"] = value
        }

        func load(profileID: UUID, kind: SecretKind) throws -> String? {
            if failing, kind == .sudoPassword { throw KeychainError.unexpectedStatus(-25308) }
            if let value = secrets["\(profileID.uuidString)/\(kind.rawValue)"] { return value }
            // 建连（不是 sudo）用：密码主机都用 "pw"，密钥主机（旧式按 profile.id 存私钥）用测试私钥。
            switch kind {
            case .password: return "pw"
            case .privateKey: return KeyImportFixtures.ed25519OpenSSH
            default: return nil
            }
        }
    }

    private var container: ModelContainer!
    private var settings: ControlSettings!
    private var remote: Remote!
    private var pool: FakePool!
    private var handler: ControlHandler!
    private var keychain: StubKeychain!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(
            for: ServerProfile.self, KnownHost.self, QuickCommand.self, QuickCommandRun.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "control-sudo-tests-\(UUID().uuidString)"))
        settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        remote = Remote()
        pool = FakePool(remote: remote)
        handler = ControlHandler(
            settings: settings,
            modelContainer: container,
            forwardingCoordinator: ForwardingCoordinator(),
            pool: pool,
            registry: TerminalSessionRegistry()
        )
        keychain = StubKeychain()
        HostConnectionSpec.keychainOverride = keychain
    }

    override func tearDown() async throws {
        HostConnectionSpec.keychainOverride = nil
        try await super.tearDown()
    }

    @discardableResult
    private func makeProfile(
        _ name: String,
        auth: AuthMethod = .password,
        granted: Bool = true,
        sortOrder: Int = 0
    ) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = name
        profile.host = "10.0.0.\(sortOrder + 1)"
        profile.port = 22
        profile.username = "deploy"
        profile.authMethod = auth
        profile.sortOrder = sortOrder
        container.mainContext.insert(profile)
        try? container.mainContext.save()
        settings.sudoGrants.set(granted, for: profile.id)
        return profile
    }

    /// 从包好的命令里取出这次的提示标记（`-p <标记>`）。`ControlProviderHostsTests` 的 sudo 用例也用这三个。
    nonisolated static func marker(in command: String) -> String? {
        guard let range = command.range(of: "-p __UTERM_SUDO_") else { return nil }
        let start = command.index(range.lowerBound, offsetBy: 3)
        return String(command[start...].prefix { $0 != " " })
    }

    /// 从包好的命令里取出开始哨兵：命令行里它被 `''` 断开（外层再转义成 `'\''`），去掉引号与反斜杠拼回去。
    nonisolated static func started(in command: String) -> String? {
        guard let range = command.range(of: "echo __UTERM_") else { return nil }
        let raw = command[range.upperBound...].prefix { $0.isHexDigit || "_'\\ABCDEFGHIJKLMNOPQRSTUVWXYZ".contains($0) }
        return "__UTERM_" + raw.filter { $0 != "'" && $0 != "\\" }
    }

    /// 模拟远端：先报 pid，再按 `body` 吐输出，最后带上退出码哨兵。
    nonisolated static func wire(_ body: String, exit: Int) -> [String] {
        ["\(SSHCommandExecutor.pidMarker):4242\n", body, "\n\(SSHCommandExecutor.sentinel):\(exit)\n"]
    }

    // MARK: - 命令怎么包

    func testPasswordPlanSendsThePasswordOnlyOnStandardInput() {
        let plan = ControlSudo.plan("systemctl restart nginx", mode: .password("s3cr3t'pw"), marker: "__UTERM_SUDO_ab__")
        XCTAssertTrue(plan.command.hasPrefix("sudo -S -k -p __UTERM_SUDO_ab__ -- /bin/sh -c "), plan.command)
        XCTAssertTrue(plan.command.hasSuffix(ControlHandler.shellJoin(
            ["/bin/sh", "-c", "exec </dev/null\n" + ControlSudo.announce(plan.started) + "systemctl restart nginx"])),
            "sudo 放行后先打印开始哨兵、再跑命令：\(plan.command)")
        XCTAssertFalse(plan.command.contains(plan.started), "命令行里拼不出完整的哨兵，echo 真的跑了才印得出来")
        XCTAssertEqual(Self.started(in: plan.command), plan.started)
        XCTAssertFalse(plan.command.contains("s3cr3t"), "密码不能进命令行")
        XCTAssertEqual(plan.stdin, Data("s3cr3t'pw\n".utf8))
        XCTAssertEqual(plan.marker, "__UTERM_SUDO_ab__")
    }

    func testPasswordlessPlanUsesNonInteractiveSudo() {
        let plan = ControlSudo.plan("id -u", mode: .passwordless)
        XCTAssertTrue(plan.command.hasPrefix("sudo -n -- /bin/sh -c "), plan.command)
        XCTAssertNil(plan.stdin)
        XCTAssertNil(plan.marker)
    }

    func testMarkersDifferEachTime() {
        XCTAssertNotEqual(ControlSudo.makeMarker(), ControlSudo.makeMarker())
        let marker = ControlSudo.makeMarker()
        let started = ControlSudo.makeStartedMarker()
        XCTAssertFalse(started.contains(marker), "开始哨兵里不能含提示标记，否则会被数成一次提示")
        XCTAssertFalse(marker.contains(started))
    }

    func testPasswordsWithLineBreaksAreNotUsable() {
        XCTAssertTrue(ControlSudo.isUsablePassword("pa ss"))
        XCTAssertFalse(ControlSudo.isUsablePassword("pa\nss"))
        XCTAssertFalse(ControlSudo.isUsablePassword("pass\r"))
        XCTAssertFalse(ControlSudo.isUsablePassword(""))
    }

    // MARK: - 认出密码被拒、抹掉输出

    func testPromptWatchCountsAMarkerSplitAcrossChunks() {
        let watch = ControlSudo.PromptWatch(marker: "__M__", started: "__RUN__")
        XCTAssertFalse(watch.observe(Data("__M".utf8)))
        XCTAssertFalse(watch.observe(Data("__ok\n__".utf8)), "第一次提示（跨两块）")
        XCTAssertEqual(watch.promptsSeen, 1)
        XCTAssertTrue(watch.observe(Data("M__".utf8)), "第二次提示：该停了")
        XCTAssertEqual(watch.promptsSeen, 2)
    }

    func testMarkersAfterTheCommandStartedAreNotPrompts() {
        let watch = ControlSudo.PromptWatch(marker: "__M__", started: "__RUN__")
        XCTAssertFalse(watch.observe(Data("__M__".utf8)))
        XCTAssertFalse(watch.observe(Data("__R".utf8)))
        XCTAssertFalse(watch.observe(Data("UN__\nsudo -S -k -p __M__ -- /bin/sh".utf8)), "哨兵跨两块，之后的标记是 ps 的输出")
        XCTAssertTrue(watch.commandStarted)
        XCTAssertFalse(watch.observe(Data("__M____M____M__".utf8)))
        XCTAssertEqual(watch.promptsSeen, 1)
    }

    func testAnnounceSplitsTheSentinel() {
        XCTAssertEqual(ControlSudo.announce("__RUN__"), "echo __R''UN__\n")
    }

    /// 传统 sudo 认证通过、但 sudoers 不许跑 `/bin/sh` 时，会把整条命令行印出来。命令行里的哨兵是断开的，不算开始。
    func testSudoEchoingTheCommandLineIsNotAStart() throws {
        let plan = ControlSudo.plan("id", mode: .password("pw"))
        let watch = ControlSudo.PromptWatch(plan: plan)
        let marker = try XCTUnwrap(plan.marker)
        let refusal = "\(marker)Sorry, user deploy is not allowed to execute '/bin/sh -c exec </dev/null\n"
            + ControlSudo.announce(plan.started) + "id' as root on web.\n"
        for byte in Data(refusal.utf8) { _ = watch.observe(Data([byte])) }
        XCTAssertFalse(watch.commandStarted)
        XCTAssertEqual(watch.promptsSeen, 1)
    }

    /// 真实长度的标记与哨兵、逐字节喂：提示一次、开始、之后 ps 列出的标记不算。
    func testRealMarkersFedByteByByte() throws {
        let plan = ControlSudo.plan("ps", mode: .password("pw"))
        let watch = ControlSudo.PromptWatch(plan: plan)
        let marker = try XCTUnwrap(plan.marker)
        let stream = "[sudo: \(marker)] Password: \n\(plan.started)\n1 sudo -S -k -p \(marker) -- /bin/sh\n\(marker)"
        var aborted = false
        for byte in Data(stream.utf8) where watch.observe(Data([byte])) { aborted = true }
        XCTAssertFalse(aborted)
        XCTAssertTrue(watch.commandStarted)
        XCTAssertEqual(watch.promptsSeen, 1)
    }

    func testMarkerBeforeTheSentinelInTheSameChunkStillCounts() {
        let watch = ControlSudo.PromptWatch(marker: "__M__", started: "__RUN__")
        XCTAssertFalse(watch.observe(Data("__M__\n__RUN__\n__M__".utf8)))
        XCTAssertEqual(watch.promptsSeen, 1)
        XCTAssertTrue(watch.commandStarted)
    }

    func testScrubRemovesTheStartedSentinel() {
        let plan = ControlSudo.plan("id -u", mode: .password("hunter2"), marker: "__UTERM_SUDO_ab__",
                                    started: "__UTERM_SUDO_RUN_cd__")
        XCTAssertEqual(
            ControlSudo.scrub("[sudo: __UTERM_SUDO_ab__] Password: \n__UTERM_SUDO_RUN_cd__\n0", plan: plan), "0")
        XCTAssertEqual(ControlSudo.scrub("__UTERM_SUDO_RUN_cd__\r\n0", plan: plan), "0")
    }

    func testScrubRemovesPromptAndPassword() {
        let plan = ControlSudo.plan("cat x", mode: .password("hunter2"), marker: "__UTERM_SUDO_ab__")
        let text = ControlSudo.scrub("__UTERM_SUDO_ab__\nline hunter2 end\n__UTERM_SUDO_ab__done", plan: plan)
        XCTAssertEqual(text, "line ****** end\ndone")
    }

    func testScrubRemovesSudoRsPromptWrapper() {
        let plan = ControlSudo.plan("id -u", mode: .password("hunter2"), marker: "__UTERM_SUDO_ab__")
        XCTAssertEqual(ControlSudo.scrub("[sudo: __UTERM_SUDO_ab__] Password: \n0", plan: plan), "0")
        XCTAssertEqual(ControlSudo.scrub("[sudo: __UTERM_SUDO_ab__] Password: ", plan: plan), "")
        XCTAssertEqual(
            ControlSudo.scrub("[sudo: other] Password: \n0", plan: plan), "[sudo: other] Password: \n0",
            "别的提示不是我们的标记，原样保留")
    }

    func testRejectionNeedsASecondPromptOrSudosOwnWords() {
        XCTAssertTrue(ControlSudo.passwordRejected(promptsSeen: 2, commandStarted: false, output: "", exitCode: nil))
        XCTAssertTrue(ControlSudo.passwordRejected(
            promptsSeen: 1, commandStarted: false, output: "sudo: 1 incorrect password attempt", exitCode: 1))
        XCTAssertFalse(ControlSudo.passwordRejected(
            promptsSeen: 1, commandStarted: false, output: "curl: Authentication failed", exitCode: 1),
            "命令自己的认证失败不算")
        XCTAssertFalse(ControlSudo.passwordRejected(
            promptsSeen: 1, commandStarted: false, output: "Sorry, try again.", exitCode: 0))
        XCTAssertFalse(ControlSudo.passwordRejected(
            promptsSeen: 1, commandStarted: true, output: "sudo: 1 incorrect password attempt", exitCode: 1),
            "命令开始了说明 sudo 放行过，输出里的原话是命令自己的（比如它又跑了一次 sudo）")
    }

    func testPasswordRequiredIsRecognisedForBothSudos() {
        XCTAssertTrue(ControlSudo.requiresPassword(
            commandStarted: false, output: "sudo: a password is required", exitCode: 1))
        XCTAssertTrue(ControlSudo.requiresPassword(
            commandStarted: false, output: "sudo: interactive authentication is required", exitCode: 1))
        XCTAssertFalse(ControlSudo.requiresPassword(
            commandStarted: false, output: "a password is required", exitCode: 0))
        XCTAssertFalse(ControlSudo.requiresPassword(
            commandStarted: true, output: "sudo: a password is required", exitCode: 1))
    }

    // MARK: - 门禁

    func testHostWithoutGrantIsRefusedBeforeConnecting() async {
        makeProfile("web", granted: false)
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.sudo_not_enabled.rawValue)
        XCTAssertTrue(response.message.contains("terminal open"), "要给出没授权时的退路：\(response.message)")
        let requests = await pool.executorRequests
        XCTAssertEqual(requests, 0, "没授权就不该建连")
    }

    func testMutationSwitchStillGatesSudoRuns() async {
        makeProfile("web")
        settings.allowMutations = false
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.mutations_disabled.rawValue)
    }

    func testRunManyRefusesTheWholeBatchWhenOneHostIsNotGranted() async {
        makeProfile("a", sortOrder: 0)
        makeProfile("b", granted: false, sortOrder: 1)
        let response = await handler.handle(
            ControlRequest(action: .runMany, hosts: ["a", "b"], command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.sudo_not_enabled.rawValue)
        XCTAssertTrue(remote.recorded.isEmpty, "一台都不该跑")
    }

    func testHostsReportTheGrant() async {
        makeProfile("a", sortOrder: 0)
        makeProfile("b", granted: false, sortOrder: 1)
        let response = await handler.handle(ControlRequest(action: .hosts))
        XCTAssertEqual(response.hosts?.map(\.cliSudo), [true, false])
    }

    // MARK: - 执行

    func testLoginPasswordAnswersSudoAndNeverComesBack() async throws {
        let host = makeProfile("web")
        keychain.set("login-pw", host.id, .password)
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            return (Self.wire("\(marker)uid=0(root) login-pw\n", exit: 0), false)
        }

        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))

        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.result?.sudo, true)
        XCTAssertEqual(response.result?.exitCode, 0)
        XCTAssertEqual(response.result?.output, "uid=0(root) ******", "提示标记要剥掉、回显出来的密码要抹掉")
        let exec = try XCTUnwrap(remote.recorded.first)
        XCTAssertEqual(exec.stdin, Data("login-pw\n".utf8), "密码只经标准输入送一行")
        XCTAssertTrue(exec.command.contains("sudo -S -k -p __UTERM_SUDO_"), exec.command)
        XCTAssertFalse(exec.command.contains("login-pw"), "密码不能进命令行")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("login-pw"),
                       "响应里任何地方都不能有密码")
    }

    func testSeparateSudoPasswordWinsOverTheLoginPassword() async throws {
        let host = makeProfile("web")
        keychain.set("login-pw", host.id, .password)
        keychain.set("root-pw", host.id, .sudoPassword)
        remote.script = { _ in (Self.wire("ok", exit: 0), false) }
        _ = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(remote.recorded.first?.stdin, Data("root-pw\n".utf8))
    }

    func testSecondPromptKillsTheRunAndReportsRejection() async {
        makeProfile("web")
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            return (["\(SSHCommandExecutor.pidMarker):4242\n", marker, "Sorry, try again.\n", marker], true)
        }

        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))

        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_rejected.rawValue)
        XCTAssertEqual(response.results?.first?.killed, true)
        XCTAssertEqual(response.results?.first?.timedOut, false, "这不是超时")
        XCTAssertFalse(response.results?.first?.output.contains("__UTERM_SUDO_") ?? true)
        XCTAssertTrue(remote.killScripts.first?.contains("kill -TERM -4242") == true, "要终止 sudo 的进程组")
    }

    /// 2026-12-04 awm：命令里有 `ps` / `pgrep -af`，把 sudo 自己的命令行（带着 `-p <标记>`）列了出来，
    /// 认证通过、跑完的命令被报成了「主机拒绝了 sudo 密码，命令没有执行」。
    func testProcessListingThatShowsThePromptMarkerIsNotARejection() async {
        makeProfile("web")
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            let started = Self.started(in: exec.command) ?? "?"
            let ps = "92277 sudo -S -k -p \(marker) -- /bin/sh -c exec </dev/null\n"
                + ControlSudo.announce(started) + "pgrep -af sudo\n"
            return (["\(SSHCommandExecutor.pidMarker):4242\n", "[sudo: \(marker)] Password: \n",
                     "\(started)\n", ps, "\n\(SSHCommandExecutor.sentinel):0\n"], false)
        }

        let response = await handler.handle(
            ControlRequest(action: .run, host: "web", command: "pgrep -af sudo", sudo: true))

        XCTAssertTrue(response.ok, response.message)
        XCTAssertNil(response.result?.errorCode)
        XCTAssertEqual(response.result?.exitCode, 0)
        let started = Self.started(in: remote.recorded.first?.command ?? "") ?? "?"
        XCTAssertEqual(response.result?.output,
                       "92277 sudo -S -k -p  -- /bin/sh -c exec </dev/null\n" + ControlSudo.announce(started)
                       + "pgrep -af sudo",
                       "ps 列出的命令行原样保留（只抹掉提示标记），不会被当成哨兵那一行删掉")
        XCTAssertTrue(remote.killScripts.isEmpty, "命令正常结束，不该去杀进程组")
    }

    func testSudosWordsFromTheCommandItselfAreNotARejection() async {
        makeProfile("web")
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            let started = Self.started(in: exec.command) ?? "?"
            return (Self.wire("\(marker)\(started)\ngrep: Sorry, try again.", exit: 1), false)
        }
        let response = await handler.handle(
            ControlRequest(action: .run, host: "web", command: "grep -r Sorry /var/log", sudo: true))
        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.result?.exitCode, 1)
        XCTAssertNil(response.result?.errorCode)
    }

    func testRejectionAfterSudoGivesUpIsStillRecognised() async {
        makeProfile("web")
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            return (Self.wire("\(marker)\nsudo: 1 incorrect password attempt", exit: 1), false)
        }
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_rejected.rawValue)
    }

    func testCommandExitCodeIsNotMistakenForSudo() async {
        makeProfile("web")
        remote.script = { exec in
            let marker = Self.marker(in: exec.command) ?? "?"
            return (Self.wire("\(marker)no such unit", exit: 5), false)
        }
        let response = await handler.handle(
            ControlRequest(action: .run, host: "web", command: "systemctl status x", sudo: true))
        XCTAssertTrue(response.ok, "命令自己的非零退出照常是结果：\(response.message)")
        XCTAssertEqual(response.result?.exitCode, 5)
        XCTAssertNil(response.result?.errorCode)
    }

    func testKeyHostWithoutSudoPasswordTriesPasswordlessSudo() async throws {
        makeProfile("web", auth: .privateKey)
        remote.script = { _ in (Self.wire("0", exit: 0), false) }
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id -u", sudo: true))
        XCTAssertTrue(response.ok, response.message)
        let exec = try XCTUnwrap(remote.recorded.first)
        XCTAssertTrue(exec.command.contains("sudo -n -- /bin/sh -c"), exec.command)
        XCTAssertNil(exec.stdin, "没有密码就不写标准输入")
    }

    func testPasswordlessSudoThatNeedsAPasswordSaysSo() async {
        makeProfile("web", auth: .privateKey)
        remote.script = { _ in (Self.wire("sudo: interactive authentication is required", exit: 1), false) }
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_unavailable.rawValue)
    }

    func testPasswordlessCommandThatPrintsSudosWordsIsNotMistakenForSudo() async {
        makeProfile("web", auth: .privateKey)
        remote.script = { exec in
            let started = Self.started(in: exec.command) ?? "?"
            return (Self.wire("\(started)\nsudo: a password is required", exit: 1), false)
        }
        let response = await handler.handle(
            ControlRequest(action: .run, host: "web", command: "sudo -n -u other id", sudo: true))
        XCTAssertTrue(response.ok, response.message)
        XCTAssertNil(response.result?.errorCode)
        XCTAssertEqual(response.result?.output, "sudo: a password is required")
    }

    func testPasswordWithALineBreakIsRefusedWithoutRunning() async {
        let host = makeProfile("web")
        keychain.set("two\nlines", host.id, .sudoPassword)
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.sudo_password_unavailable.rawValue)
        XCTAssertTrue(remote.recorded.isEmpty)
    }

    func testKeychainFailureIsReportedPerHostInABatch() async {
        makeProfile("a", sortOrder: 0)
        makeProfile("b", sortOrder: 1)
        keychain.failing = true
        let response = await handler.handle(
            ControlRequest(action: .runMany, hosts: ["a", "b"], command: "id", sudo: true))
        XCTAssertEqual(response.code, ControlErrorCode.run_failed.rawValue)
        XCTAssertEqual(response.results?.map(\.errorCode),
                       [ControlErrorCode.sudo_password_unavailable.rawValue,
                        ControlErrorCode.sudo_password_unavailable.rawValue])
    }

    func testRunWithoutSudoIsUnchanged() async throws {
        makeProfile("web")
        remote.script = { _ in (Self.wire("ok", exit: 0), false) }
        let response = await handler.handle(ControlRequest(action: .run, host: "web", command: "id"))
        XCTAssertTrue(response.ok, response.message)
        XCTAssertNil(response.result?.sudo)
        let exec = try XCTUnwrap(remote.recorded.first)
        XCTAssertFalse(exec.command.contains("sudo"), exec.command)
        XCTAssertNil(exec.stdin)
    }

    func testQuickRunMarksSudoInTheRunLog() async throws {
        let host = makeProfile("web")
        let command = QuickCommand()
        command.name = "重启"
        command.command = "systemctl restart nginx"
        command.serverIDs = [host.id]
        container.mainContext.insert(command)
        try container.mainContext.save()
        remote.script = { _ in (Self.wire("", exit: 0), false) }

        let response = await handler.handle(ControlRequest(action: .quickRun, command: "重启", sudo: true))

        XCTAssertTrue(response.ok, response.message)
        let runs = try container.mainContext.fetch(FetchDescriptor<QuickCommandRun>())
        XCTAssertEqual(runs.first?.results.first?.sudo, true)
    }
}
