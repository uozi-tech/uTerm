import SwiftData
import XCTest
@testable import uTerm

/// 对着一台真的（隔离的）SSH 主机走一遍：装、权限、起、断线、接回、更新。主机上的编码工具是假的。
/// 要先 `scripts/agentd-ssh-host.sh start`，`TEST_RUNNER_UTERM_AGENTD_SSH_PORT` 给端口；默认跳过。只连 127.0.0.1。
@MainActor
final class AgentdSSHLiveTests: XCTestCase {
    private var container: ModelContainer!
    private var port = 0
    private var suite = ""
    private var consent: RemoteInstallConsentCenter!

    override func setUp() async throws {
        guard let raw = ProcessInfo.processInfo.environment["UTERM_AGENTD_SSH_PORT"], let port = Int(raw) else {
            throw XCTSkip("没有测试用的 SSH 主机")
        }
        self.port = port
        container = try ModelContainer(for: ServerProfile.self, KnownHost.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        suite = "AgentdSSHLiveTests-\(UUID().uuidString)"
        consent = RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: UserDefaults(suiteName: suite)!))
        _ = try await run("pkill -f \"[u]term-agentd\"; sleep 0.3; rm -rf ~/.local/share/uterm")
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    private func connect() async throws -> ConnectedClient {
        try await SSHClientFactory.connect(
            profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: port, jumpHost: nil),
            auth: .password(username: "dev", password: "dev"), jumpHostAuth: nil,
            hostKeyVerifier: HostKeyVerifier(modelContainer: container), hostKeyApprover: { _ in true })
    }

    private func run(_ command: String) async throws -> String {
        let client = try await connect()
        defer { Task { await client.close() } }
        return try await client.exec("sh -c '\(command); true'")
    }

    private func makeHost(_ manifest: AgentdHostPackage.Manifest) -> AgentdSSHHost {
        AgentdSSHHost(environment: .init(connect: { [unowned self] in try await connect() }, consent: consent,
                                         host: { RemoteInstallHost(key: "live", name: "测试主机") }, manifest: manifest,
                                         binary: { AgentdHostPackage.binary($0, manifest: manifest) }),
                      retryDelays: [.milliseconds(200), .seconds(1), .seconds(2)])
    }

    func testInstallRunLoseTheConnectionAndComeBack() async throws {
        let manifest = try XCTUnwrap(AgentdHostPackage.manifest(), "先跑 scripts/build-agentd.sh")
        let host = makeHost(manifest)
        await host.start(for: self)
        XCTAssertEqual(host.availability, .notInstalled)
        let untouched = try await run("ls -A ~/.local/share/uterm 2>/dev/null | wc -l")
        XCTAssertEqual(untouched.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces), "0", "没同意之前什么都不放")

        consent.presentHandler = { [unowned self] request in Task { @MainActor in self.consent.resolve(true, for: request) } }
        let clock = ContinuousClock(), begin = clock.now
        await host.offerInstall()
        XCTAssertEqual(host.availability, .available, host.note ?? "")
        print("[agentd-ssh] 装好并接上：\(clock.now - begin)")

        // 目录、程序、socket 都只有自己能进。
        let modes = try await run(#"cd ~/.local/share/uterm/agentd && stat -c "%a %n" . bin bin/* run run/agentd.sock data"#)
        for line in modes.split(whereSeparator: \.isNewline) where line.contains(" ") && !line.contains("Welcome") {
            XCTAssertNotNil(line.wholeMatch(of: /[0-7]?[76]00 .*/), String(line))
        }

        // 工具只有登录 shell 的 PATH 里有；停在审批上。
        let chat = host.host.makeSession(tool: .antigravity, directory: "/home/dev/shop")
        XCTAssertTrue(host.host.runs(.antigravity))
        XCTAssertTrue(chat.send("部署"))
        await waitFor("审批", within: 15) { !chat.approvals.isEmpty }
        XCTAssertEqual(chat.approvals.first?.detail, "make deploy")
        let native = try XCTUnwrap(chat.nativeSessionID)

        // 线断了：主机上那一轮还在，自己重连接回，接着批。
        _ = try? await run("pkill -f \"[a]gentd-[0-9]* attach\"")
        await waitFor("断开", within: 10) { chat.isEnded }
        await waitFor("接回来", within: 15) { chat.phase == .running && !chat.approvals.isEmpty }
        chat.answer(try XCTUnwrap(chat.approvals.first).id, allow: true)
        await waitFor("做完", within: 15) { chat.phase == .idle }
        XCTAssertEqual(chat.turns.last?.transcript.items.last?.kind, .assistantText("answered yes"))

        // 标签页都关了：断开，会话还在那边；另一次打开看得到。
        host.stop(for: self)
        let again = makeHost(manifest)
        await again.start(for: self)
        XCTAssertEqual(again.availability, .available)
        XCTAssertEqual(again.host.sessions.map(\.nativeSessionID), [native])
        let processes = try await run(#"pgrep -f "[u]term-agentd-[0-9]* --socket" | wc -l"#)
        XCTAssertEqual(processes.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces), "1", "一台主机一个")
        again.stop(for: self)
    }

    /// 传坏了、中途断了：不换上，也不留半份。
    func testACorruptUploadIsRefused() async throws {
        let manifest = try XCTUnwrap(AgentdHostPackage.manifest())
        let client = try await connect()
        defer { Task { await client.close() } }
        let uname = try await client.exec("uname -sm")
        let platform = try XCTUnwrap(uname.split(whereSeparator: \.isNewline).compactMap { AgentdHostPackage.platform(forUname: String($0)) }.first)
        var data = try XCTUnwrap(AgentdHostPackage.binary(platform, manifest: manifest))
        data[data.count / 2] ^= 0xFF
        let command = AgentdHostPackage.installCommand(build: manifest.build, size: data.count, sha256: manifest.files[platform]!.sha256)
        let output = try await client.upload(data, command: command)
        XCTAssertNil(AgentdHostPackage.parseProbe(output), output)
        let left = try await run("ls -A ~/.local/share/uterm/agentd/bin | wc -l")
        XCTAssertEqual(left.split(whereSeparator: \.isNewline).last?.trimmingCharacters(in: .whitespaces), "0")
    }
}
