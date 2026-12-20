import Darwin
import Foundation
import XCTest
@testable import uTerm
@testable import USSHKit

/// 命令行连接池里的 Provider 通道：命令通道套成 `ControlExecChannel`（超时按协议的 `signal` 终止）、建连失败的归类、
/// 文件通道按协议的路数收敛、撞上路数上限时并行传输少开几条继续。
final class ControlProviderChannelsTests: XCTestCase {

    /// 假的会话：开通道交给假 opener。
    private final class FakeRoute: ProviderShell.Route, @unchecked Sendable {
        let opener: ProviderChannelFakeOpener
        init(opener: ProviderChannelFakeOpener) { self.opener = opener }
        func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket { try await opener.open(kind) }
        func renewCredential() async throws { try await opener.renewCredential() }
        func currentRoute() async -> ProviderRoute? { .gateway }
        func setKeepingAlive(_ active: Bool) async {}
        func end() async {}
    }

    private static let target = ProviderTarget(id: "shell", kind: "host", name: "shell", privilege: "control",
                                               features: ["terminal", "files", "exec"], availability: .ready)

    private func shell(_ opener: ProviderChannelFakeOpener) -> ProviderShell {
        ProviderShell(target: Self.target) { _, _ in FakeRoute(opener: opener) }
    }

    private func route(_ shell: ProviderShell) -> ProviderHostRoute {
        ProviderHostRoute(shell: { shell })
    }

    private func spec(_ route: ProviderHostRoute) -> HostConnectionSpec {
        HostConnectionSpec(id: ProviderHostID.make(base: "https://p.example.com", targetID: "shell"), name: "shell",
                           provider: route)
    }

    private func executor(_ channel: ProviderExecChannel) async throws -> SSHCommandExecutor {
        let pool = ControlConnectionPool(connector: .init(
            makeExec: { _ in channel },
            makeSFTP: { _ in throw ControlConnectError.connectFailed("unused") },
            trustHostKey: { _, _ in }))
        return try await pool.executor(for: providerSpec(), maxLines: 200, maxBytes: 16_000)
    }

    // MARK: - 超时终止

    func testStalledCommandIsStoppedWithTermSignal() async throws {
        let socket = ProviderChannelFakeSocket()
        let channel = ProviderExecChannel(route: route(shell(ProviderChannelFakeOpener([.socket(socket)]))))
        let executor = try await executor(channel)
        let limits = SupervisedExec.Limits(idle: .milliseconds(300), maxDuration: .seconds(30), maxLines: 200, maxBytes: 16_000)
        async let outcome = SupervisedExec.run("sleep 100", on: executor, limits: limits, tick: .milliseconds(50))

        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(Data([1]) + Data("\(SSHCommandExecutor.pidMarker):4242\nworking\n".utf8))
        let term = await socket.expect("signal")
        XCTAssertEqual(term["name"] as? String, "TERM", "静默超时后按协议发 TERM，不另开一条命令跑 kill")
        socket.feed(json: ["t": "exit", "signal": "TERM"])
        socket.finish(code: 1000)

        guard case .stalled(let stalled) = await outcome else { return XCTFail("应当判定卡住") }
        XCTAssertEqual(stalled.reason, .idle)
        XCTAssertEqual(stalled.kill, .signalled)
        XCTAssertEqual(stalled.partial.output, "working")
    }

    func testCommandThatIgnoresTermIsKilledAfterTheGrace() async throws {
        let socket = ProviderChannelFakeSocket()
        let channel = ProviderExecChannel(route: route(shell(ProviderChannelFakeOpener([.socket(socket)]))))
        let executor = try await executor(channel)
        let limits = SupervisedExec.Limits(idle: .milliseconds(300), maxDuration: .seconds(30), maxLines: 200, maxBytes: 16_000)
        async let outcome = SupervisedExec.run("trap '' TERM; sleep 100", on: executor, limits: limits, tick: .milliseconds(50))

        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(Data([1]) + Data("\(SSHCommandExecutor.pidMarker):4242\n".utf8))
        let term = await socket.expect("signal")
        XCTAssertEqual(term["name"] as? String, "TERM")
        let kill = await socket.expect("signal")
        XCTAssertEqual(kill["name"] as? String, "KILL", "宽限期过了还没结束就 KILL")
        await socket.waitClosed()
        guard case .stalled(let stalled) = await outcome else { return XCTFail("应当判定卡住") }
        XCTAssertEqual(stalled.kill, .signalled)
    }

    func testStreamingCommandReportsExitCodeAndForgetsThePID() async throws {
        let socket = ProviderChannelFakeSocket()
        let channel = ProviderExecChannel(route: route(shell(ProviderChannelFakeOpener([.socket(socket)]))))
        let executor = try await executor(channel)
        let limits = SupervisedExec.Limits(idle: .seconds(10), maxDuration: .seconds(30), maxLines: 200, maxBytes: 16_000)
        async let outcome = SupervisedExec.run("echo hi", on: executor, limits: limits)
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(Data([1]) + Data("\(SSHCommandExecutor.pidMarker):99\nhi\n\n\(SSHCommandExecutor.sentinel):3\n".utf8))
        socket.feed(json: ["t": "exit", "code": 0])
        socket.finish(code: 1000)
        guard case .completed(let result) = await outcome else { return XCTFail("应当跑完") }
        XCTAssertEqual(result.output, "hi")
        XCTAssertEqual(result.exitCode, 3)
        // 跑完之后按这个 pid 叫停立刻返回：它已经不在表里，不会去发信号、等宽限期。
        let started = ContinuousClock.now
        await channel.terminate(99)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(SupervisedExec.killGraceSeconds))
        XCTAssertTrue(socket.sent.snapshot.isEmpty, "start 之后没再发过东西")
    }

    // MARK: - 取消

    func testCancellingAStreamingCommandStopsItOnTheTarget() async throws {
        let socket = ProviderChannelFakeSocket()
        let channel = ProviderExecChannel(route: route(shell(ProviderChannelFakeOpener([.socket(socket)]))))
        let running = Task { try await channel.execStreaming("sleep 100", stdin: Data("in".utf8)) { _ in } }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(Data([1]) + Data("tick\n".utf8))
        running.cancel()
        let signal = await socket.expect("signal")
        XCTAssertEqual(signal["name"] as? String, "TERM", "取消时叫目标上的命令停下")
        await socket.waitClosed()
        do {
            try await running.value
            XCTFail("应当抛取消")
        } catch is CancellationError {
        }
    }

    func testCancellingAOneShotCommandDoesNotHang() async throws {
        let socket = ProviderChannelFakeSocket()
        let channel = ProviderExecChannel(route: route(shell(ProviderChannelFakeOpener([.socket(socket)]))))
        let running = Task { try await channel.exec("sleep 100") }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        running.cancel()
        _ = await socket.expect("signal")
        do {
            _ = try await running.value
            XCTFail("应当抛取消")
        } catch is CancellationError {
        }
    }

    // MARK: - 建连失败的归类

    func testProviderFailuresMapToCommandLineConnectErrors() {
        func code(_ error: any Error) -> ControlErrorCode? { (ControlConnectError.fromProvider(error) as? ControlConnectError)?.code }
        XCTAssertEqual(code(ProviderChannelError.stopped(.needsAuthorization, detail: nil)), .auth_failed)
        XCTAssertEqual(code(ProviderError.needsAuthorization), .auth_failed)
        XCTAssertEqual(code(ProviderError.deviceLocked), .device_locked, "锁屏不是授权没了")
        XCTAssertEqual(code(ProviderChannelError.from(.deviceLocked)), .device_locked)
        XCTAssertEqual(code(ProviderChannelError.stopped(.busy, detail: nil)), .server_busy)
        XCTAssertEqual(code(ProviderError.rejected(status: 429, code: "SESSION_LIMIT_REACHED", message: "", retryAfter: nil)),
                       .server_busy)
        XCTAssertEqual(code(ProviderChannelError.stopped(.targetGone, detail: nil)), .connect_failed)
        XCTAssertEqual(code(ProviderChannelError.disconnected), .connect_failed)
        XCTAssertEqual(code(ProviderError.canceled), .server_busy, "会话被关掉了：换一个再来")
        XCTAssertTrue(ControlConnectError.fromProvider(CancellationError()) is CancellationError)
        guard case .connectFailed = ControlConnectError.fromProvider(ProviderError.unreachable("x")) as? ControlConnectError else {
            return XCTFail("网络一时不通是可重试的")
        }
        guard case .connectRejected = ControlConnectError.fromProvider(ProviderChannelError.startFailed(.exec, detail: nil))
            as? ControlConnectError else { return XCTFail("命令没能起来，重试也不会好") }
    }

    func testEagerConnectSurfacesAChannelLimit() async throws {
        let opener = ProviderChannelFakeOpener([.refuse(429)])
        do {
            _ = try await ProviderExecChannel.connect(route(shell(opener)))
            XCTFail("应当失败")
        } catch let error as ControlConnectError {
            guard case .channelLimit = error else { return XCTFail("\(error)") }
        }
    }

    /// 这台 Mac 锁着屏：单独一个错误码，文案说的是解锁、不是重新授权；要人来解锁，所以不自动重试，
    /// 也不把已经在传的通道停下。
    func testEagerConnectSaysThisMacIsLocked() async throws {
        let opener = ProviderChannelFakeOpener([.fail(.deviceLocked)])
        do {
            _ = try await ProviderExecChannel.connect(route(shell(opener)))
            XCTFail("应当失败")
        } catch let error as ControlConnectError {
            XCTAssertEqual(error.code, .device_locked)
            XCTAssertTrue(error.message(host: "shell").contains("shell"))
            XCTAssertNotEqual(error.message(host: "shell"), ControlConnectError.authFailed("").message(host: "shell"))
            XCTAssertFalse(error.isRetryableBorrowFailure)
            XCTAssertFalse(ParallelTransfer.stopsAllWorkers(error))
        }
        XCTAssertEqual(opener.openCount, 1)
    }

    func testPIDSnifferReadsTheFirstLineAcrossChunks() {
        var sniffer = PIDSniffer()
        XCTAssertNil(sniffer.feed(Data("\(SSHCommandExecutor.pidMarker):12".utf8)))
        XCTAssertEqual(sniffer.feed(Data("34\nrest".utf8)), 1234)
        XCTAssertNil(sniffer.feed(Data("\(SSHCommandExecutor.pidMarker):5\n".utf8)), "只认第一行")
        var other = PIDSniffer()
        XCTAssertNil(other.feed(Data("hello\n".utf8)))
    }

    // MARK: - 文件通道的路数

    private func providerSpec() -> HostConnectionSpec {
        spec(ProviderHostRoute(shell: { throw ControlConnectError.connectFailed("unused") }))
    }

    func testPoolCapsProviderFileChannelsAtTheProtocolMinimum() async throws {
        let pool = ControlConnectionPool(connector: .init(
            makeExec: { _ in throw ControlConnectError.connectFailed("unused") },
            makeSFTP: { _ in MockSFTP() },
            trustHostKey: { _, _ in }), sftpWaitTimeout: .milliseconds(200))
        let host = providerSpec()
        var borrowed: [any SFTPProviding] = []
        for _ in 0..<ProviderHostRoute.maxSFTPChannels { borrowed.append(try await pool.borrowSFTP(for: host)) }
        do {
            _ = try await pool.borrowSFTP(for: host)
            XCTFail("第 5 条要排队")
        } catch let busy as SFTPChannelsBusyError {
            XCTAssertEqual(busy.limit, ProviderHostRoute.maxSFTPChannels)
        }
        for session in borrowed { await pool.returnSFTP(session, for: host.id) }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }

    func testTransferKeepsGoingWithFewerChannelsWhenTheProviderIsFull() async throws {
        // 段数比工作者多得多：前两个借到会话的还没把活分完，后面的才会去借、撞上上限。
        let payload = Data((0..<(16 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let opened = Counter()
        let pool = ControlConnectionPool(connector: .init(
            makeExec: { _ in throw ControlConnectError.connectFailed("unused") },
            makeSFTP: { _ in
                // 界面上已经开着两条：再开就是 429。
                guard opened.next() <= 2 else { throw ControlConnectError.channelLimit("4429") }
                let session = MockSFTP()
                await session.setFile("/data.bin", data: payload, mtime: Date())
                return session
            },
            trustHostKey: { _, _ in }))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("provider-transfer-\(UUID().uuidString)")
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd); try? FileManager.default.removeItem(at: url) }
        var tuning = ParallelTransfer.Tuning.download.with(channels: 4)
        tuning.segmentBytes = 1 << 20
        let size = try await ParallelTransfer.download(host: providerSpec(), pool: pool, remotePath: "/data.bin", fd: fd,
                                                       ranges: nil, tuning: tuning, onSegment: { _ in })
        XCTAssertEqual(size, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: url), payload)
        XCTAssertGreaterThan(opened.count, 2, "后面的工作者试过、撞上上限就放手，不让整次传输失败")

        // 一条都开不出来：整体回「稍后再来」。
        let none = ControlConnectionPool(connector: .init(
            makeExec: { _ in throw ControlConnectError.connectFailed("unused") },
            makeSFTP: { _ in throw ControlConnectError.channelLimit("4429") },
            trustHostKey: { _, _ in }))
        do {
            _ = try await ParallelTransfer.download(host: providerSpec(), pool: none, remotePath: "/data.bin", fd: fd,
                                                    ranges: nil, tuning: tuning, onSegment: { _ in })
            XCTFail("应当失败")
        } catch let error as ControlConnectError {
            XCTAssertEqual(error.code, .server_busy)
        }
    }
}
