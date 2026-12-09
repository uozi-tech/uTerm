import Darwin
import Foundation
import XCTest
@testable import uTerm

/// 现读 Antigravity 额度（`AntigravityQuotaProbe`）。
///
/// - 真 shell：命令交给本机的各种登录 shell `-c` 跑，起的是一个假 `agy`（没有终端就退出，有终端就先报一份不带额度的
///   状态栏、再报一份带额度的，然后一直不走，同真的一样），装在 `$HOME/.local/bin`（`PATH` 里没有它，同 sshd 的 exec）。
///   核对：读到额度、假 `agy` 和它派生的进程都收掉了。
/// - 数据源：状态栏转接的那份旧了才现读，读到的和转接的按时间窗取更新的；起不了 `agy` 的主机不再试，没读到的隔一阵再试。
@MainActor
final class AntigravityQuotaProbeTests: XCTestCase {
    private typealias F = AntigravityFixture
    private typealias Probe = AntigravityQuotaProbe
    private var scratch: URL!
    private var home: String { scratch.appendingPathComponent("home dir 'q'").path }

    override func setUp() async throws {
        try await super.setUp()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-agy-probe-" + UUID().uuidString.prefix(8).lowercased())
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let pid = try? String(contentsOfFile: home + "/fake-agy.pid", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), let value = Int32(pid) {
            kill(-value, SIGKILL)
        }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        try await super.tearDown()
    }

    nonisolated private static let quotaJSON = #"{"conversation_id":"","quota":{"gemini-5h":{"remaining_fraction":0.93,"reset_time":"2026-11-30T17:31:45Z"},"gemini-weekly":{"remaining_fraction":0.475,"reset_time":"2026-12-03T07:02:55Z"},"3p-weekly":{"remaining_fraction":0.48,"reset_time":"2026-12-02T19:13:17Z"}},"plan_tier":"Google AI Ultra"}"#

    /// 假 `agy`：同真的一样打不开 `/dev/tty`（没有控制终端）就报错退出；状态栏命令从 `--settings` 的文件里取。记下自己的进程号，好核对收掉了。
    private func installFakeAgy() throws {
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        ( : < /dev/tty ) 2>/dev/null || { echo "bubbletea: could not open TTY" >&2; exit 1; }
        [ "$1" = --settings ] || exit 2
        echo $$ > "$HOME/fake-agy.pid"
        capture=$(dirname "$2")/capture.sh
        echo '{"model":{"id":"Gemini"},"agent_state":"initializing"}' | sh "$capture"
        sleep 1
        echo '\(Self.quotaJSON)' | sh "$capture"
        while :; do sleep 1; done

        """
        let path = bin + "/agy"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// 探测目录的三个文件写到盘上（App 经 SFTP 写的同一份）。
    private func installProbeFiles() throws {
        let directory = Probe.directory(home: home)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Probe.captureScript.write(toFile: directory + "/capture.sh", atomically: true, encoding: .utf8)
        // 带沙盒的测试宿主写出的文件带隔离属性，不能直接执行（`bad interpreter: Operation not permitted`），
        // 所以假 `agy` 交给 `sh` 读；和 App 装的 `launch.sh` 只差这一处。
        let launch = Probe.launchScript.replacingOccurrences(of: #"exec "$a" --settings"#, with: #"exec sh "$a" --settings"#)
        XCTAssertNotEqual(launch, Probe.launchScript)
        try launch.write(toFile: directory + "/launch.sh", atomically: true, encoding: .utf8)
        try Probe.settingsJSON(home: home).write(to: URL(fileURLWithPath: directory + "/settings.json"))
    }

    nonisolated private static func run(_ shell: String, _ command: String, home: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: shell)
                process.arguments = ["-c", command]
                process.environment = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": shell]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    private static var shells: [String] {
        ["/bin/sh", "/bin/zsh", "/bin/bash", "/bin/csh", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 伪终端里的程序拿不拿得到终端。带沙盒的测试宿主拿不到（`script` 起得来，子进程打不开 `/dev/tty`、终端的 ioctl
    /// 被拒，真的 `agy` 在这里也起不来）：跳过，把原因带出来。App 里命令经 SSH 或不带沙盒的辅助程序跑，没有这个限制；
    /// 这条在 macOS 与 Linux（Docker 里的 debian，util-linux 的 `script`）上用真的 `agy` / 这个假 `agy` 手工核过。
    private func requireControllingTerminal() async throws {
        let output = try await Self.run("/bin/sh",
            "script -q /dev/null /bin/sh -c '( : </dev/tty ) && echo uterm-tty-ok' </dev/null 2>&1", home: home)
        if !output.contains("uterm-tty-ok") {
            throw XCTSkip("测试宿主里伪终端的子进程拿不到终端（沙盒）：\(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    func testProbeReadsQuotaAndStopsAgyInEveryLoginShell() async throws {
        try await requireControllingTerminal()
        try installFakeAgy()
        try installProbeFiles()
        for shell in Self.shells {
            try? FileManager.default.removeItem(atPath: home + "/fake-agy.pid")
            let started = Date()
            let output = try await Self.run(shell, Probe.command(home: home, timeout: 10), home: home)
            let status = try ClaudeSearchCommand.payload(of: output).status
            XCTAssertEqual(Probe.outcome(status: status), .read, "\(shell)：\(output)")
            XCTAssertLessThan(Date().timeIntervalSince(started), 8, "\(shell)：拿到额度就结束，不等满时限")

            let data = try Data(contentsOf: URL(fileURLWithPath: Probe.resultPath(home: home)))
            let limits = try XCTUnwrap(AgentStatusLineSnapshot.parse(data, at: nil)?.rateLimits, shell)
            let weekly = try XCTUnwrap(limits.windows.first { $0.scope == "Gemini" && $0.windowMinutes == 7 * 24 * 60 })
            XCTAssertEqual(weekly.usedPercent, 52.5, accuracy: 1e-6)

            let pid = try XCTUnwrap(Int32(String(contentsOfFile: home + "/fake-agy.pid", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)), shell)
            XCTAssertEqual(kill(pid, 0), -1, "\(shell)：假 agy 还在跑")
            XCTAssertEqual(kill(-pid, 0), -1, "\(shell)：它派生的进程还在跑")
            XCTAssertFalse(FileManager.default.fileExists(atPath: Probe.directory(home: home) + "/pid"))
        }
    }

    func testSettingsPointTheStatusLineAtTheCaptureScript() throws {
        let object = try JSONSerialization.jsonObject(with: Probe.settingsJSON(home: home)) as? [String: Any]
        let line = try XCTUnwrap(object?["statusLine"] as? [String: Any])
        XCTAssertEqual(line["type"] as? String, "command")
        XCTAssertEqual(line["command"] as? String,
                       "sh \(AgentStatusLineBridge.quoted(Probe.directory(home: home) + "/capture.sh"))")
    }

    func testNoAgyIsUnavailable() async throws {
        try installProbeFiles()
        let output = try await Self.run("/bin/sh", Probe.command(home: home, timeout: 5), home: home)
        XCTAssertEqual(Probe.outcome(status: try ClaudeSearchCommand.payload(of: output).status), .unavailable)
    }

    func testAgyThatNeverReportsQuotaTimesOut() async throws {
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try "#!/bin/sh\necho $$ > \"$HOME/fake-agy.pid\"\nwhile :; do sleep 1; done\n"
            .write(toFile: bin + "/agy", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/agy")
        try installProbeFiles()
        let output = try await Self.run("/bin/sh", Probe.command(home: home, timeout: 2), home: home)
        XCTAssertEqual(Probe.outcome(status: try ClaudeSearchCommand.payload(of: output).status), .noQuota)
        let pid = try XCTUnwrap(Int32(String(contentsOfFile: home + "/fake-agy.pid", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "超时也要收掉")
    }

    // MARK: - 数据源

    nonisolated private static let statusLinePath = AgentStatusLineBridge.snapshotPath(.antigravity, home: F.home)
    nonisolated private static let probePath = Probe.resultPath(home: F.home)

    /// 用过命令行的主机（列过一次会话）；`exec` 由 `onExec` 答。
    private func cliHost(onExec: @escaping @Sendable (MockSFTP) async -> String) async throws
        -> (AntigravityHistorySource, MockSFTP) {
        let sftp = await F.host([.init(index: 1, data: F.file(F.conversation("命令行")), root: F.cliRoot)])
        await sftp.setExecHandler { [sftp] _ in await onExec(sftp) }
        let source = AntigravityHistorySource(provider: sftp, home: F.home)
        _ = try await source.projects()
        // 用户同意过往这台主机上放状态栏的东西（`RemoteInstallConsentCenter`）。
        source.statusLine.allowWrites()
        return (source, sftp)
    }

    private static func statusLine(gemini weeklyRemaining: Double) -> Data {
        Data(#"{"conversation_id":"s-1","quota":{"gemini-weekly":{"remaining_fraction":\#(weeklyRemaining),"reset_time":"2026-12-03T07:02:55Z"}}}"#.utf8)
    }

    nonisolated private static let read = "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) 0\n"

    private func weekly(_ snapshot: AgentStatusLineSnapshot?) -> AgentRateLimits.Window? {
        snapshot?.rateLimits?.windows.first { $0.scope == "Gemini" && $0.windowMinutes == 7 * 24 * 60 }
    }

    func testStaleStatusLineIsRefreshedByProbingAndTheNewerReadingWins() async throws {
        let (source, sftp) = try await cliHost { sftp in
            await sftp.setFile(Self.probePath, data: Data(Self.quotaJSON.utf8), mtime: Date())
            return Self.read
        }
        let old = Date().addingTimeInterval(-2 * 24 * 3600)
        await sftp.setFile(Self.statusLinePath, data: Self.statusLine(gemini: 0.895), mtime: old)

        let first = await source.statusLineSnapshot()
        XCTAssertEqual(try XCTUnwrap(weekly(first)).usedPercent, 10.5, accuracy: 1e-6, "这一次先照旧返回")
        await source.waitForQuotaProbe()
        let execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1)

        let second = await source.statusLineSnapshot()
        let window = try XCTUnwrap(weekly(second))
        XCTAssertEqual(window.usedPercent, 52.5, accuracy: 1e-6, "现读的更新")
        XCTAssertEqual(second?.sessionID, "s-1", "会话与上下文仍是状态栏那份的")
        XCTAssertGreaterThan(try XCTUnwrap(second?.at), Date().addingTimeInterval(-60), "「截至」是现读的时间")
        await source.waitForQuotaProbe()
        let after = await sftp.execCommands
        XCTAssertEqual(after.count, 1, "刚读过，不再起 agy")
    }

    func testFreshStatusLineIsNotProbed() async throws {
        let (source, sftp) = try await cliHost { _ in Self.read }
        await sftp.setFile(Self.statusLinePath, data: Self.statusLine(gemini: 0.5), mtime: Date())
        let snapshot = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        XCTAssertEqual(try XCTUnwrap(weekly(snapshot)).usedPercent, 50, accuracy: 1e-6)
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty, "uTerm 起的 agy 正在写状态栏：不用现读")
    }

    func testNoStatusLineAtAllStillProbes() async throws {
        let (source, sftp) = try await cliHost { sftp in
            await sftp.setFile(Self.probePath, data: Data(Self.quotaJSON.utf8), mtime: Date())
            return Self.read
        }
        let before = await source.statusLineSnapshot()
        XCTAssertNil(before?.rateLimits)
        await source.waitForQuotaProbe()
        let snapshot = await source.statusLineSnapshot()
        XCTAssertEqual(try XCTUnwrap(weekly(snapshot)).usedPercent, 52.5, accuracy: 1e-6)
        let execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1)
    }

    func testHostWithoutAgyIsNotProbedAgain() async throws {
        let (source, sftp) = try await cliHost { _ in
            "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) \(Probe.noAgyStatus)\n"
        }
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        let execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1)
    }

    func testFailedProbeWaitsBeforeRetrying() async throws {
        let (source, sftp) = try await cliHost { _ in
            "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) \(Probe.noQuotaStatus)\n"
        }
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        let execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1, "没读到：隔 \(Int(AntigravityHistorySource.quotaProbeRetry / 60)) 分钟再试")
    }

    func testAppOnlyHostIsNotProbed() async throws {
        let sftp = await F.host([.init(index: 1, data: F.file(F.conversation("桌面版")))])
        await sftp.setExecHandler { _ in Self.read }
        let source = AntigravityHistorySource(provider: sftp, home: F.home)
        _ = try await source.projects()
        source.statusLine.allowWrites()
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty, "没用过命令行 agy 的主机不起它")
    }

    /// 用户没同意往主机上放东西：探针要写脚本，一样不跑，主机上什么都不留。
    func testNoProbeWithoutInstallConsent() async throws {
        let sftp = await F.host([.init(index: 1, data: F.file(F.conversation("命令行")), root: F.cliRoot)])
        await sftp.setExecHandler { _ in Self.read }
        let source = AntigravityHistorySource(provider: sftp, home: F.home)
        _ = try await source.projects()
        await sftp.setFile(Self.statusLinePath, data: Self.statusLine(gemini: 0.895),
                           mtime: Date().addingTimeInterval(-2 * 24 * 3600))
        _ = await source.statusLineSnapshot()
        await source.waitForQuotaProbe()
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty)
        let writes = await sftp.wholeWriteCount
        let dirs = await sftp.createdDirs
        XCTAssertEqual(writes, 0, "没同意就不往主机上写")
        XCTAssertTrue(dirs.isEmpty, "没同意就不在主机上建目录：\(dirs)")
    }
}
