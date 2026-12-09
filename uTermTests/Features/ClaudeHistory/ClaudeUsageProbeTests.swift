import Darwin
import Foundation
import XCTest
@testable import uTerm

/// 现读 Claude Code 的额度（`ClaudeUsageProbe`）。
///
/// - 真 shell：命令交给本机的各种登录 shell `-c` 跑，起的是一个假 `claude`（装在 `$HOME/.local/bin`，`PATH` 里没有它，
///   同 sshd 的 exec）：`--version` 报版本，别的记下收到的参数、当前目录、`USER`，像真的那样在 `~/.claude/projects/` 下
///   建一个空目录、把新额度写进 `~/.claude.json`。**绝不起真的 `claude`**：脚本里系统目录那几个候选位置在这里换掉。
/// - 数据源：缓存旧了才现读，读到的下一次刷新就有；跑完缓存没更新、起不了的主机隔很久再试，没跑完的隔一阵再试。
@MainActor
final class ClaudeUsageProbeTests: XCTestCase {
    private typealias Probe = ClaudeUsageProbe
    private var scratch: URL!
    private var home: String { scratch.appendingPathComponent("home dir 'q'").path }

    override func setUp() async throws {
        try await super.setUp()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-claude-probe-" + UUID().uuidString.prefix(8).lowercased())
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let pid = try? String(contentsOfFile: home + "/fake-claude.pid", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), let value = Int32(pid) {
            kill(value, SIGKILL)
        }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        try await super.tearDown()
    }

    nonisolated private static func usageJSON(fetchedAt: Date, session: Int, weekly: Int, fable: Int) -> String {
        let ms = Int(fetchedAt.timeIntervalSince1970 * 1000)
        return #"{"numStartups":3,"cachedUsageUtilization":{"fetchedAtMs":\#(ms),"utilization":{"limits":[{"kind":"session","group":"session","percent":\#(session),"severity":"normal","resets_at":"2099-01-01T05:00:00+00:00","scope":null},{"kind":"weekly_all","group":"weekly","percent":\#(weekly),"severity":"normal","resets_at":"2099-01-05T14:00:00+00:00","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":\#(fable),"resets_at":"2099-01-05T14:00:00+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}}}"#
    }

    private enum Behavior {
        /// 像真的：建空的项目目录、把新额度写进 `~/.claude.json`、退出。
        case refreshes
        /// 一直不退出。
        case hangs
    }

    private func installFakeClaude(version: String, _ behavior: Behavior = .refreshes) throws {
        let bin = home + "/.local/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let fresh = Self.usageJSON(fetchedAt: Date(), session: 27, weekly: 21, fable: 41)
        let work: String
        switch behavior {
        case .refreshes:
            work = """
            mkdir -p "$HOME/.claude/projects/$(pwd | sed 's/[^A-Za-z0-9]/-/g')/memory"
            printf '%s' '\(fresh)' > "$HOME/.claude.json"
            exit 0
            """
        case .hangs:
            work = "while :; do sleep 1; done"
        }
        let script = """
        #!/bin/sh
        if [ "$1" = --version ]; then echo "\(version) (Claude Code)"; exit 0; fi
        echo $$ > "$HOME/fake-claude.pid"
        printf '%s' "$*" > "$HOME/fake-claude.args"
        printf '%s' "$USER" > "$HOME/fake-claude.user"
        pwd > "$HOME/fake-claude.cwd"
        \(work)

        """
        let path = bin + "/claude"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func installProbeFiles() throws {
        let directory = Probe.directory(home: home)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Probe.settings.write(to: URL(fileURLWithPath: directory + "/settings.json"))
    }

    /// 和 App 跑的那一串只差两处：系统目录里的候选位置拿掉（这台机器上真装着 `claude`，不能起它）；带沙盒的测试宿主写出的
    /// 文件带隔离属性、不能直接执行，假 `claude` 交给 `sh` 读。
    private func command(timeout: Int, interval: Int = 0) -> String {
        var script = Probe.runScript
        for (from, to) in [(#" /opt/homebrew/bin/claude /usr/local/bin/claude; do"#, "; do"),
                           (#""$c" --version"#, #"sh "$c" --version"#),
                           (#""$c" -p /usage"#, #"sh "$c" -p /usage"#)] {
            XCTAssertTrue(script.contains(from), from)
            script = script.replacingOccurrences(of: from, with: to)
        }
        return ClaudeSearchCommand.command(script: script,
                                           arguments: [Probe.directory(home: home), String(timeout), String(interval)])
    }

    nonisolated private static func run(_ shell: String, _ command: String, home: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: shell)
                process.arguments = ["-c", command]
                // 没有 `USER`：辅助程序的环境里不一定有，脚本要自己补上。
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

    private func read(_ name: String) -> String? {
        (try? String(contentsOfFile: home + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: 真 shell

    func testProbeRunsUsageWithoutSideEffectsInEveryLoginShell() async throws {
        try installFakeClaude(version: "2.1.337")
        try installProbeFiles()
        let directory = Probe.directory(home: home)
        for shell in Self.shells {
            for name in ["fake-claude.args", ".claude.json"] { try? FileManager.default.removeItem(atPath: home + "/" + name) }
            let output = try await Self.run(shell, command(timeout: 10), home: home)
            let status = try ClaudeSearchCommand.payload(of: output).status
            XCTAssertEqual(Probe.outcome(status: status), .ran, "\(shell)：\(output)")
            XCTAssertEqual(read("fake-claude.args"),
                           "-p /usage --no-session-persistence --strict-mcp-config --settings \(directory)/settings.json", shell)
            XCTAssertEqual(read("fake-claude.cwd"), directory, shell)
            XCTAssertEqual(read("fake-claude.user"), NSUserName(), "\(shell)：环境里没有 USER 时补上")
            let cache = try XCTUnwrap(ClaudeUsageCache.parse(Data(contentsOf: URL(fileURLWithPath: home + "/.claude.json"))), shell)
            XCTAssertEqual(cache.limits.windows.map(\.usedPercent), [27, 21, 41], shell)
            let projects = try FileManager.default.contentsOfDirectory(atPath: home + "/.claude/projects")
            XCTAssertEqual(projects, [], "\(shell)：按当前目录建的那个空项目目录删掉了")
        }
    }

    /// 取额度的接口限得很紧（实测一小时里第 4 次就回 429、近一小时不给）：主机上记着上一次现读的时间，没隔够就不跑
    /// ——不管上一次是哪台设备读的、读没读到。
    func testASecondProbeTooSoonDoesNotRunClaude() async throws {
        try installFakeClaude(version: "2.1.337")
        try installProbeFiles()
        let first = try await Self.run("/bin/sh", command(timeout: 10, interval: 50), home: home)
        XCTAssertEqual(try ClaudeSearchCommand.payload(of: first).status, 0)
        try FileManager.default.removeItem(atPath: home + "/fake-claude.args")

        let second = try await Self.run("/bin/sh", command(timeout: 10, interval: 50), home: home)
        let status = try ClaudeSearchCommand.payload(of: second).status
        XCTAssertEqual(status, Probe.tooSoonStatus)
        XCTAssertEqual(Probe.outcome(status: status), .tooSoon)
        XCTAssertNil(read("fake-claude.args"), "没隔够：不起 claude")

        // 时间戳旧了（一小时前）：又可以读。
        let stamp = Probe.directory(home: home) + "/stamp"
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: stamp)
        let third = try await Self.run("/bin/sh", command(timeout: 10, interval: 50), home: home)
        XCTAssertEqual(try ClaudeSearchCommand.payload(of: third).status, 0)
        XCTAssertNotNil(read("fake-claude.args"))
    }

    func testOlderClaudeIsNotRun() async throws {
        try installFakeClaude(version: "2.1.336")
        try installProbeFiles()
        let output = try await Self.run("/bin/sh", command(timeout: 10), home: home)
        let status = try ClaudeSearchCommand.payload(of: output).status
        XCTAssertEqual(status, Probe.oldVersionStatus)
        XCTAssertEqual(Probe.outcome(status: status), .unavailable)
        XCTAssertNil(read("fake-claude.args"), "没核对过的版本不跑 /usage")
    }

    func testNewerMajorAndMinorVersionsRun() async throws {
        try installProbeFiles()
        for version in ["2.2.0", "3.0.1", "2.1.1000"] {
            try installFakeClaude(version: version)
            let output = try await Self.run("/bin/sh", command(timeout: 10), home: home)
            XCTAssertEqual(try ClaudeSearchCommand.payload(of: output).status, 0, version)
        }
    }

    func testNoClaudeIsUnavailable() async throws {
        try installProbeFiles()
        let output = try await Self.run("/bin/sh", command(timeout: 10), home: home)
        let status = try ClaudeSearchCommand.payload(of: output).status
        XCTAssertEqual(status, Probe.noClaudeStatus)
        XCTAssertEqual(Probe.outcome(status: status), .unavailable)
    }

    func testClaudeThatNeverExitsIsStoppedAtTheTimeLimit() async throws {
        try installFakeClaude(version: "2.1.337", .hangs)
        try installProbeFiles()
        let started = Date()
        let output = try await Self.run("/bin/sh", command(timeout: 2), home: home)
        let status = try ClaudeSearchCommand.payload(of: output).status
        XCTAssertEqual(status, Probe.timedOutStatus)
        XCTAssertEqual(Probe.outcome(status: status), .failed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        let pid = try XCTUnwrap(Int32(try XCTUnwrap(read("fake-claude.pid"))))
        XCTAssertEqual(kill(pid, 0), -1, "超时的那个进程收掉了")
    }

    // MARK: 数据源

    private let hostHome = "/home/user"
    private var cachePath: String { ClaudeUsageCache.path(home: hostHome) }
    nonisolated private static let ran = "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) 0\n"

    private func host(cachedAt: Date?, onExec: @escaping @Sendable (MockSFTP) async -> String) async
        -> (ClaudeHistorySource, MockSFTP) {
        let sftp = MockSFTP()
        if let cachedAt {
            await sftp.setFile(cachePath, data: Data(Self.usageJSON(fetchedAt: cachedAt, session: 3, weekly: 15, fable: 29).utf8),
                               mtime: cachedAt)
        }
        await sftp.setExecHandler { [sftp] _ in await onExec(sftp) }
        let source = ClaudeHistorySource(provider: sftp, home: hostHome)
        // 用户同意过往这台主机上放状态栏的东西（`RemoteInstallConsentCenter`）。
        source.statusLine.allowWrites()
        return (source, sftp)
    }

    private func percents(_ snapshot: AgentStatusLineSnapshot?) -> [Double]? {
        snapshot?.rateLimits?.windows.map(\.usedPercent)
    }

    /// 实机：侧栏 5 小时写着 3%（十七小时前取的缓存），真实已经 27%。缓存旧了就现读，下一次刷新是新的；刚读过不再读。
    func testStaleCacheIsRefreshedByProbing() async throws {
        let path = cachePath
        let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-17 * 3600)) { sftp in
            await sftp.setFile(path, data: Data(Self.usageJSON(fetchedAt: Date(), session: 27, weekly: 21, fable: 41).utf8),
                               mtime: Date())
            return Self.ran
        }
        let first = await source.statusLineSnapshot()
        XCTAssertEqual(percents(first), [3, 15, 29], "这一次先照旧返回")
        await source.waitForUsageProbe()
        var execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1)
        let settings = try await sftp.download(remotePath: ClaudeUsageProbe.directory(home: hostHome) + "/settings.json")
        XCTAssertEqual(settings, ClaudeUsageProbe.settings)

        let second = await source.statusLineSnapshot()
        XCTAssertEqual(percents(second), [27, 21, 41], "现读的")
        XCTAssertGreaterThan(try XCTUnwrap(second?.at), Date().addingTimeInterval(-60), "读数的时间是现读的时间")
        await source.waitForUsageProbe()
        execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1, "刚读过，不再跑")
        let retry = await source.usageProbeRetryInterval
        XCTAssertEqual(retry, ClaudeHistorySource.usageProbeAfter)
    }

    func testFreshCacheIsNotProbed() async throws {
        let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-60)) { _ in Self.ran }
        let snapshot = await source.statusLineSnapshot()
        await source.waitForUsageProbe()
        XCTAssertEqual(percents(snapshot), [3, 15, 29])
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty)
    }

    /// 没有缓存也没有状态栏的额度：这台主机上没用订阅登录过 Claude Code，不去跑它。
    func testHostWithoutAnyLimitsIsNotProbed() async throws {
        let (source, sftp) = await host(cachedAt: nil) { _ in Self.ran }
        let snapshot = await source.statusLineSnapshot()
        await source.waitForUsageProbe()
        XCTAssertNil(snapshot)
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty)
    }

    /// 跑完了缓存却没更新（这个账号读不出额度）：短时间内再跑也一样，隔很久再试。
    func testProbeThatDoesNotRefreshTheCacheIsNotRepeated() async throws {
        let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-2 * 3600)) { _ in Self.ran }
        _ = await source.statusLineSnapshot()
        await source.waitForUsageProbe()
        let retry = await source.usageProbeRetryInterval
        XCTAssertEqual(retry, ClaudeHistorySource.usageProbeUnavailableRetry)
        _ = await source.statusLineSnapshot()
        await source.waitForUsageProbe()
        let execs = await sftp.execCommands
        XCTAssertEqual(execs.count, 1)
    }

    /// 找不到 `claude`、版本太旧：隔很久再试，不是从此不试（实测撞上过 Claude Code 自己更新的那一分钟，文件不在）。
    func testHostWithoutClaudeOrWithAnOldOneWaitsLongBeforeRetrying() async throws {
        for status in [ClaudeUsageProbe.noClaudeStatus, ClaudeUsageProbe.oldVersionStatus] {
            let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-2 * 3600)) { _ in
                "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) \(status)\n"
            }
            _ = await source.statusLineSnapshot()
            await source.waitForUsageProbe()
            let retry = await source.usageProbeRetryInterval
            XCTAssertEqual(retry, ClaudeHistorySource.usageProbeUnavailableRetry, "\(status)")
            _ = await source.statusLineSnapshot()
            await source.waitForUsageProbe()
            let execs = await sftp.execCommands
            XCTAssertEqual(execs.count, 1)
        }
    }

    /// 没跑完（超时、断线）、主机上刚有别的设备读过：隔一阵再看，不是从此不试。
    func testFailedOrTooSoonProbeWaitsBeforeRetrying() async throws {
        for status in [ClaudeUsageProbe.timedOutStatus, ClaudeUsageProbe.tooSoonStatus] {
            let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-2 * 3600)) { _ in
                "\(ClaudeSearchCommand.beginMarker)\n\(ClaudeSearchCommand.endMarker) \(status)\n"
            }
            _ = await source.statusLineSnapshot()
            await source.waitForUsageProbe()
            _ = await source.statusLineSnapshot()
            await source.waitForUsageProbe()
            let execs = await sftp.execCommands
            XCTAssertEqual(execs.count, 1, "隔 \(Int(ClaudeHistorySource.usageProbeRetry / 60)) 分钟再试")
            let retry = await source.usageProbeRetryInterval
            XCTAssertEqual(retry, ClaudeHistorySource.usageProbeRetry, "\(status)")
        }
    }

    /// 缓存才半小时：不读。取额度的接口限得紧，一小时最多一次。
    func testCacheUnderAnHourOldIsNotProbed() async throws {
        let (source, sftp) = await host(cachedAt: Date().addingTimeInterval(-30 * 60)) { _ in Self.ran }
        _ = await source.statusLineSnapshot()
        await source.waitForUsageProbe()
        let execs = await sftp.execCommands
        XCTAssertTrue(execs.isEmpty)
        XCTAssertGreaterThanOrEqual(ClaudeHistorySource.usageProbeAfter, 3600)
        XCTAssertGreaterThanOrEqual(ClaudeUsageProbe.minimumIntervalMinutes, 45)
    }
}
