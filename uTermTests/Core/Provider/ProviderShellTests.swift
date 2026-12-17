import Foundation
import XCTest
@testable import uTerm

/// 一个目标的终端、文件、命令共用一个会话（`ProviderShell`）：什么时候开会话、续、结束。
final class ProviderShellTests: XCTestCase {

    /// 假的会话与链路：开通道交给一个假 opener，记下续的开关与结束。
    private final class FakeRoute: ProviderShell.Route, @unchecked Sendable {
        let opener: ProviderChannelFakeOpener
        private let lock = NSLock()
        private var keepAlive: [Bool] = []
        private var ended = false
        let endedSignal = ProviderTestMailbox<Void>()

        init(opener: ProviderChannelFakeOpener) { self.opener = opener }

        var keepAliveLog: [Bool] { lock.withLock { keepAlive } }
        var isEnded: Bool { lock.withLock { ended } }

        func open(_ kind: ProviderChannelKind) async throws -> any ProviderSocket { try await opener.open(kind) }
        func renewCredential() async throws { try await opener.renewCredential() }
        func currentRoute() async -> ProviderRoute? { .gateway }
        /// 设了之后，`setKeepingAlive(false)` 先放一个信号、等测试放行才记下（模拟它比并发的 `true` 晚到）。
        var holdsStop: ProviderTestMailbox<Void>?
        let stopStarted = ProviderTestMailbox<Void>()

        func setKeepingAlive(_ active: Bool) async {
            if !active, let holdsStop {
                stopStarted.put(())
                await holdsStop.take()
            }
            lock.withLock { keepAlive.append(active) }
        }
        func end() async {
            lock.withLock { ended = true }
            endedSignal.put(())
        }
    }

    /// 测试控制的「等一阵」：空闲计时开始时放一个信号进来，测试 `release()` 了才到点。
    private final class ManualSleep: @unchecked Sendable {
        let started = ProviderTestMailbox<Void>()
        private let gate = ProviderTestMailbox<Void>()
        func release() { gate.put(()) }
        var sleep: @Sendable (TimeInterval) async throws -> Void {
            { [started, gate] _ in
                started.put(())
                await gate.take()
                try Task.checkCancellation()
            }
        }
    }

    private final class Routes: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [(FakeRoute, [ProviderChannelKind])] = []
        private let sockets: () -> [ProviderChannelFakeOpener.Step]

        init(sockets: @escaping () -> [ProviderChannelFakeOpener.Step]) { self.sockets = sockets }

        func make(_ channels: [ProviderChannelKind]) -> FakeRoute {
            let route = FakeRoute(opener: ProviderChannelFakeOpener(sockets()))
            lock.withLock { made.append((route, channels)) }
            return route
        }

        var all: [FakeRoute] { lock.withLock { made.map(\.0) } }
        var channels: [[ProviderChannelKind]] { lock.withLock { made.map(\.1) } }
    }

    private func target(_ features: [String]) -> ProviderTarget {
        ProviderTarget(id: "box-1", kind: "host", name: "box", group: nil, detail: nil, privilege: "control",
                       features: features, availability: .ready)
    }

    private func shell(_ features: [String] = ["terminal", "files", "exec"], routes: Routes,
                       sleep: ManualSleep) -> ProviderShell {
        ProviderShell(target: target(features), idleTimeout: 180, sleep: sleep.sleep) { _, channels in
            routes.make(channels)
        }
    }

    func testChannelsFollowFeatures() {
        XCTAssertEqual(ProviderShell.channels(for: target(["screen", "pointer", "exec", "terminal"])), [.terminal, .exec])
        XCTAssertEqual(ProviderShell.channels(for: target(["screen"])), [])
        let routes = Routes { [] }
        XCTAssertNil(shell(["terminal", "files"], routes: routes, sleep: ManualSleep()).exec)
        XCTAssertNotNil(shell(["exec"], routes: routes, sleep: ManualSleep()).exec)
    }

    func testChannelsShareOneSessionAndKeepItAliveWhileOpen() async throws {
        let routes = Routes { [.socket(ProviderChannelFakeSocket()), .socket(ProviderChannelFakeSocket())] }
        let sleep = ManualSleep()
        let shell = shell(routes: routes, sleep: sleep)
        let terminal = try await shell.open(.terminal)
        let files = try await shell.open(.files)
        XCTAssertEqual(routes.all.count, 1, "同一个目标的通道共用一个会话")
        XCTAssertEqual(routes.channels, [[.terminal, .files, .exec]])
        XCTAssertEqual(routes.all[0].keepAliveLog, [true])

        terminal.close()
        files.close()
        await sleep.started.take()
        XCTAssertEqual(routes.all[0].keepAliveLog, [true, false], "全关了就停续")
        XCTAssertFalse(routes.all[0].isEnded)
        sleep.release()
        await routes.all[0].endedSignal.take()
    }

    func testReusedWithinIdleTimeAndReopenedAfterwards() async throws {
        let routes = Routes { [.socket(ProviderChannelFakeSocket()), .socket(ProviderChannelFakeSocket())] }
        let sleep = ManualSleep()
        let shell = shell(routes: routes, sleep: sleep)
        try await shell.open(.exec).close()
        await sleep.started.take()
        // 空闲期间又用：同一个会话，不结束。
        let again = try await shell.open(.exec)
        sleep.release()
        XCTAssertEqual(routes.all.count, 1)
        XCTAssertEqual(routes.all[0].keepAliveLog, [true, false, true])
        again.close()
        await sleep.started.take()
        sleep.release()
        await routes.all[0].endedSignal.take()

        // 会话结束之后再开：重开一个。
        _ = try await shell.open(.terminal)
        XCTAssertEqual(routes.all.count, 2)
    }

    func testFailedOpenStillEndsTheIdleSession() async throws {
        let routes = Routes { [.refuse(503)] }
        let sleep = ManualSleep()
        let shell = shell(routes: routes, sleep: sleep)
        do {
            _ = try await shell.open(.terminal)
            XCTFail("应当失败")
        } catch {}
        // 一条都没开成：同样按「全关了」计时，到点结束会话，不让会话和链路一直挂着。
        await sleep.started.take()
        sleep.release()
        await routes.all[0].endedSignal.take()
        XCTAssertTrue(routes.all[0].isEnded)
    }

    func testKeepAliveRestoredWhenOpenRacesARelease() async throws {
        let routes = Routes { [.socket(ProviderChannelFakeSocket()), .socket(ProviderChannelFakeSocket())] }
        let sleep = ManualSleep()
        let shell = shell(routes: routes, sleep: sleep)
        let first = try await shell.open(.files)
        let route = routes.all[0]
        let gate = ProviderTestMailbox<Void>()
        route.holdsStop = gate
        first.close()
        await route.stopStarted.take()
        // 停续还在路上时又开了一条：它的「续」先到，晚到的「停」不能把它盖掉。
        let second = try await shell.open(.files)
        gate.put(())
        try await within(5) { while route.keepAliveLog.count < 4 { await Task.yield() } }
        XCTAssertEqual(route.keepAliveLog.last, true, "\(route.keepAliveLog)")
        XCTAssertTrue(sleep.started.snapshot.isEmpty, "还有通道开着，不该开始空闲计时")
        second.close()
    }

    func testChannelEndingOnItsOwnCountsAsReleased() async throws {
        let socket = ProviderChannelFakeSocket()
        let routes = Routes { [.socket(socket)] }
        let sleep = ManualSleep()
        let shell = shell(routes: routes, sleep: sleep)
        let opened = try await shell.open(.terminal)
        socket.finish(code: 1000)
        _ = try? await opened.receive()
        await sleep.started.take()
        XCTAssertEqual(routes.all[0].keepAliveLog, [true, false])
    }

    func testCloseEndsSessionAndRefusesNewChannels() async throws {
        let routes = Routes { [.socket(ProviderChannelFakeSocket())] }
        let shell = shell(routes: routes, sleep: ManualSleep())
        _ = try await shell.open(.files)
        await shell.close()
        XCTAssertTrue(routes.all[0].isEnded)
        do {
            _ = try await shell.open(.files)
            XCTFail("关了之后不能再开")
        } catch {
            XCTAssertEqual(error as? ProviderError, .canceled)
        }
    }

    func testTerminalBackendOpensThroughTheShell() async throws {
        let socket = ProviderChannelFakeSocket()
        let routes = Routes { [.socket(socket)] }
        let shell = shell(routes: routes, sleep: ManualSleep())
        let backend = shell.terminalBackend()
        async let connecting: Void = backend.connect()
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello", "terminal": "t9", "offset": 0, "end": 0, "detachSeconds": 60])
        try await connecting
        XCTAssertEqual(backend.terminal, "t9")
        XCTAssertEqual(routes.all[0].keepAliveLog, [true])
        async let closing: Void = backend.close()
        _ = await socket.expect("terminate")
        socket.feed(json: ["t": "exit", "code": 0])
        socket.finish(code: 1000)
        await closing
    }
}
