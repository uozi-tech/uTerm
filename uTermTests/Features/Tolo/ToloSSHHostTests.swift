import XCTest
@testable import uTerm

/// SSH 主机上的 Tolo 连接器：什么时候问、装、配对、重连、移除。连接是假的，不连任何主机。
/// 命令本身在真的 shell 里跑一遍见 `scripts/tolo-ssh-check.sh`。
@MainActor
final class ToloSSHHostTests: XCTestCase {
    /// 假主机：记着装没装、配没配对、在不在跑，按命令答。
    private final class FakeHost: MarkedSSHConnection, @unchecked Sendable {
        var system = "ok arm64"
        var version: String?
        var isPaired = false
        var isRunning = false
        var fails: Set<String> = []
        var log: [String] = []
        var written: Data?
        private(set) var channel: AgentdSocket?
        var closes = 0

        func exec(_ command: String) async throws -> String {
            switch command {
            case ToloHostPackage.inspectCommand:
                return "Welcome to web-1!\ntolo-host \(system)\n" + (version.map { "tolo-version tolo-connect \($0)\n" } ?? "")
                    + (isPaired ? "tolo-paired\n" : "") + (isRunning ? "tolo-running\n" : "")
            case ToloHostPackage.startCommand: return act("start", "tolo-running") { isRunning = true }
            case ToloHostPackage.stopCommand: return act("stop", "tolo-stopped") { isRunning = false }
            case ToloHostPackage.removeCommand: return act("remove", "tolo-removed") { (version, isPaired) = (nil, false) }
            default: return ""
            }
        }

        func upload(_ data: Data, command: String) async throws -> String {
            if command == ToloHostPackage.pairCommand { return act("pair", "tolo-paired") { (isPaired, written) = (true, data) } }
            return act("install", "tolo-installed") { version = "v2" }
        }

        private func act(_ name: String, _ word: String, _ change: () -> Void) -> String {
            log.append(name)
            guard !fails.contains(name) else { return "sorry\n" }
            change()
            return "hello\n\(word)\n"
        }

        func attach(_ command: String) async throws -> AgentdSocket { throw AgentdWire.Failure.disconnected }

        func attach(_ command: String, after marker: String) async throws -> AgentdSocket {
            log.append("attach")
            guard !fails.contains("attach") else { throw AgentdWire.Failure.disconnected }
            let (mine, theirs) = ToloSSHHostTests.pair()
            channel = mine
            return theirs
        }

        func close() async { closes += 1 }
    }

    private nonisolated static func pair() -> (AgentdSocket, AgentdSocket) {
        var pair: [Int32] = [-1, -1]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
        return (AgentdSocket(FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)), AgentdSocket(FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)))
    }

    private let host = FakeHost()
    private var consent: Bool? = true
    private var asks = 0
    private var attempts = 0
    private var pairings = 0
    private var revoked = 0
    private var isReachable = true
    /// 本机还认不认主机上那一份配对。
    private var isRegistered = true
    /// 主机密钥变了。
    private var isKeyChanged = false
    /// 本机后端那一头。
    private var server: AgentdSocket?

    private func make(delays: [Duration] = [.milliseconds(10), .milliseconds(10)]) -> ToloSSHHost {
        ToloSSHHost(environment: .init(connect: { [unowned self] in
            attempts += 1
            guard !isKeyChanged else { throw ToloSSHHost.Problem(message: "key") }
            guard isReachable else { throw AgentdWire.Failure.disconnected }
            return host
        }, consent: { [unowned self] in asks += 1; return consent },
            package: { $0 == "arm64" ? .init(version: "v2", size: 3, sha256: "s") : nil }, binary: { _ in Data([1, 2, 3]) },
            isRegistered: { [unowned self] in isRegistered }, pair: { [unowned self] in pairings += 1; isRegistered = true; return .init(token: "secret") }, unpair: { [unowned self] in revoked += 1 },
            openRuntime: { [unowned self] in
                let (mine, theirs) = Self.pair()
                server = mine
                return theirs
            }, retryDelays: delays))
    }

    // MARK: 装和接上

    func testFirstUseInstallsPairsStartsAndJoins() async throws {
        let tolo = make()
        tolo.start()
        try await wait("接上") { tolo.phase == .connected }
        XCTAssertEqual(host.log, ["install", "pair", "start", "attach"])
        XCTAssertEqual([asks, pairings], [1, 1])
        let written = try JSONDecoder().decode(ToloHostPackage.Configuration.self, from: try XCTUnwrap(host.written))
        XCTAssertEqual(written.token, "secret")
        XCTAssertEqual(written.serverSocket, "server.sock")

        // 两边的字节原样到对面，二进制的也是。
        let bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        host.channel?.sendRaw(bytes)
        var received = Data()
        while received.count < bytes.count, let chunk = await server?.read() { received.append(chunk) }
        XCTAssertEqual(received, bytes)
        server?.sendRaw(Data([0, 255, 10]))
        let back = await host.channel?.read()
        XCTAssertEqual(back, Data([0, 255, 10]))
        await tolo.disconnect()
        XCTAssertEqual(tolo.phase, .idle)
        XCTAssertTrue(host.isRunning, "断开不停主机上的会话")
        XCTAssertEqual(revoked, 0)
    }

    func testNothingIsPlacedWithoutAYes() async throws {
        for (answer, phase) in [(false, ToloSSHHost.Phase.declined), (nil, .idle)] {
            consent = answer
            let tolo = make()
            tolo.start()
            try await wait("问过") { self.asks > 0 && tolo.phase == phase && self.host.closes > 0 }
            XCTAssertEqual(host.log, [])
            (asks, host.closes) = (0, 0)
        }
        XCTAssertEqual(pairings, 0)
    }

    func testUnsupportedHostsAreNotAskedAbout() async throws {
        for problem in ["system", "architecture", "libc", "home", "space"] {
            host.system = problem + " arm64"
            let tolo = make()
            tolo.start()
            try await wait(problem) { tolo.phase == .unsupported(ToloHostPackage.Problem(rawValue: problem)!) }
        }
        XCTAssertEqual(asks, 0)
        XCTAssertEqual(host.log, [])
    }

    func testFailuresThatRetryingCannotFixStopAtOnce() async throws {
        for step in ["install", "pair", "start"] {
            (host.version, host.isPaired, host.isRunning, host.fails, host.log) = (nil, false, false, [step], [])
            let tolo = make()
            tolo.start()
            try await wait(step) { if case .failed = tolo.phase { true } else { false } }
            XCTAssertEqual(host.log.last, step, "不接着往下做，也不反复试")
        }
        XCTAssertEqual(revoked, 1, "配置没写到主机上：刚登记的那台撤掉")
    }

    // MARK: 断线

    func testReconnectsWithoutInstallingAgain() async throws {
        let tolo = make()
        tolo.start()
        try await wait("接上") { tolo.phase == .connected }
        host.log = []
        host.channel?.close()
        try await wait("接回来") { self.host.log == ["attach"] && tolo.phase == .connected }
        XCTAssertEqual(pairings, 1)
        await tolo.disconnect()
    }

    func testGivesUpAfterAWhileAndCanBeStartedAgain() async throws {
        isReachable = false
        let tolo = make()
        tolo.start()
        try await wait("说连不上") { if case .failed = tolo.phase { true } else { false } }
        isReachable = true
        try await Task.sleep(for: .milliseconds(20))
        tolo.start()
        try await wait("再点就接上") { tolo.phase == .connected }
        await tolo.disconnect()
    }

    /// 主机密钥变了：马上停下，不反复去连，也不在主机上做任何事。
    func testAChangedHostKeyStopsAtOnce() async throws {
        isKeyChanged = true
        let tolo = make()
        tolo.start()
        try await wait("停下") { tolo.phase == .failed("key") }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(host.log, [])
        // 接着的时候断了，再连时变了，也一样。
        isKeyChanged = false
        tolo.start()
        try await wait("接上") { tolo.phase == .connected }
        isKeyChanged = true
        host.channel?.close()
        try await wait("停下") { tolo.phase == .failed("key") }
        XCTAssertEqual(attempts, 3)
    }

    /// 在 Tolo 里删掉了这台电脑：令牌已经作废，停下主机上的，重新配对。
    func testPairsAgainAfterItWasDeletedInTolo() async throws {
        (host.version, host.isPaired, host.isRunning, isRegistered) = ("v2", true, true, false)
        let tolo = make()
        tolo.start()
        try await wait("接上") { tolo.phase == .connected }
        XCTAssertEqual(host.log, ["stop", "pair", "start", "attach"])
        await tolo.disconnect()
    }

    // MARK: 更新

    func testARunningOlderOneIsNotInterrupted() async throws {
        (host.version, host.isPaired, host.isRunning) = ("v1", true, true)
        let tolo = make()
        tolo.start()
        try await wait("先用旧的") { tolo.phase == .connected }
        XCTAssertTrue(tolo.isUpdateWaiting)
        XCTAssertEqual(host.log, ["attach"])
        try await tolo.updateNow()
        try await wait("换上") { tolo.phase == .connected && self.host.version == "v2" }
        XCTAssertFalse(tolo.isUpdateWaiting)
        XCTAssertEqual(host.log, ["attach", "stop", "install", "start", "attach"], "配对过的不再配对")
        await tolo.disconnect()
    }

    // MARK: 移除

    func testRemovingStopsDeletesAndRevokes() async throws {
        (host.version, host.isPaired, host.isRunning) = ("v2", true, true)
        let tolo = make()
        try await tolo.remove()
        XCTAssertEqual(host.log, ["stop", "remove"])
        XCTAssertEqual(revoked, 1)

        // 停不下来就不删文件、不撤令牌：不然它还跑着，却再也管不到。
        (host.version, host.isPaired, host.isRunning, host.log, host.fails) = ("v2", true, true, [], ["stop"])
        do { try await tolo.remove(); XCTFail("该报错") } catch {}
        XCTAssertEqual(host.log, ["stop"])
        XCTAssertEqual(revoked, 1)

        // 主机没了：只撤令牌。
        isReachable = false
        try await tolo.remove(revokeOnly: true)
        XCTAssertEqual(revoked, 2)
    }

    // MARK: 认输出、令牌

    func testReadsTheHostsAnswer() {
        XCTAssertEqual(ToloHostPackage.parseInspection("Last login: x\ntolo-host ok amd64\ntolo-version tolo-connect v0.5.75\ntolo-paired\n"),
                       .init(architecture: "amd64", version: "v0.5.75", isPaired: true))
        XCTAssertEqual(ToloHostPackage.parseInspection("tolo-host libc arm64\n"), .init(problem: .libc))
        XCTAssertNil(ToloHostPackage.parseInspection("tolo-host new-problem arm64\n"))
        XCTAssertNil(ToloHostPackage.parseInspection("bash: sh: not found\n"))
        XCTAssertFalse(ToloHostPackage.succeeded("not tolo-installed yet\n", "tolo-installed"))
    }

    /// 和 tolo 那边算出来的一样（用 Python 另算的一份）。
    func testTokenMatchesTheServers() {
        XCTAssertEqual(ToloHostPackage.token(setup: "setup", client: "client", device: "device"), "da4effab12c790499131089b0c7fd18e1e43d37f48a38bdaae95f78f9192862d")
    }

    func testCommandsCarryNoSecretsAndSurviveAnyLoginShell() {
        let commands = [ToloHostPackage.inspectCommand, ToloHostPackage.pairCommand, ToloHostPackage.startCommand, ToloHostPackage.channelCommand,
                        ToloHostPackage.stopCommand, ToloHostPackage.removeCommand, ToloHostPackage.installCommand(.init(version: "v1", size: 1, sha256: "s"))]
        for command in commands {
            XCTAssertTrue(command.hasPrefix("sh -c '") && command.hasSuffix("'"))
            XCTAssertFalse(command.dropFirst(7).dropLast().contains { "'!\n".contains($0) }, command)
        }
    }

    func testChannelDataStartsRightAfterTheMarker() {
        var preamble = AgentdPreamble(after: "tolo-channel")
        XCTAssertNil(preamble.append(Data("Welcome\ntolo-cha".utf8)))
        XCTAssertEqual(preamble.append(Data("nnel\n".utf8) + Data([0, 2, 0, 1])), Data([0, 2, 0, 1]))
        XCTAssertEqual(preamble.append(Data([9])), Data([9]))
    }

    private func wait(_ what: String, seconds: Double = 5, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
