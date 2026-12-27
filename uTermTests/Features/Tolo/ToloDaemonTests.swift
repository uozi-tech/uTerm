import WebKit
import XCTest
@testable import uTerm

/// 设置里看内嵌 Tolo 的状态、停下它。
@MainActor
final class ToloDaemonTests: XCTestCase {
    private final class Calls {
        var running: ToloDaemon.Status? = .init(pid: 9, isDetached: true, server: .init(origin: URL(string: "http://127.0.0.1:1")!, key: "k"))
        var work: ToloDaemon.Work? = .init()
        var log: [String] = []
        var problem: String?
    }

    private let calls = Calls()

    private func make() -> ToloDaemon {
        let calls = calls
        return ToloDaemon(environment: .init(status: { (calls.running, true) }, work: { _ in
            guard let work = calls.work else { throw URLError(.timedOut) }
            return work
        }, willStop: { calls.log.append("will") }, stop: { uninstalls in
            calls.log.append(uninstalls ? "remove" : "stop")
            if let problem = calls.problem { throw LocalShellError.stopFailed(problem) }
            calls.running = nil
        }))
    }

    func testAskingBeforeStopping() async {
        let daemon = make()
        var asks = await daemon.needsConfirmation()
        XCTAssertFalse(asks, "空闲的直接停")

        calls.work = .init(active: ["修登录"])
        asks = await daemon.needsConfirmation()
        XCTAssertTrue(asks)
        XCTAssertTrue(daemon.warning.contains("修登录"), "写明会中断哪个")

        calls.work = .init(background: .init(schedules: 1))
        asks = await daemon.needsConfirmation()
        XCTAssertTrue(asks, "停了定时任务就不触发了")

        calls.work = nil
        asks = await daemon.needsConfirmation()
        XCTAssertTrue(asks, "问不到就当有")

        calls.running = nil
        asks = await daemon.needsConfirmation()
        XCTAssertFalse(asks, "已经没在跑")
    }

    func testStopping() async {
        let daemon = make()
        calls.problem = "还剩一个"
        await daemon.stop()
        XCTAssertEqual(daemon.failure, "还剩一个")
        XCTAssertNotNil(daemon.status)

        calls.problem = nil
        await daemon.stop()
        XCTAssertNil(daemon.failure)
        XCTAssertNil(daemon.status)
        XCTAssertNil(daemon.work)
        await daemon.stop(uninstalls: true)
        XCTAssertEqual(calls.log, ["will", "stop", "will", "stop", "will", "remove"], "先告诉窗口，免得它又拉起来")
    }

    func testDetailNamesWhatMatters() async {
        let daemon = make()
        await daemon.refresh()
        let idle = daemon.detail
        calls.running?.isOutdated = true
        calls.running?.isDetached = false
        calls.work = .init(active: ["a", "b"], background: .init(channels: 1))
        await daemon.refresh()
        XCTAssertEqual(idle.split(separator: "\n").count, 1)
        XCTAssertEqual(daemon.detail.split(separator: "\n").count, 4, "在做几个、为什么不退出、等着换新、没有独立")
        XCTAssertTrue(daemon.detail.contains("2"))
    }

    func testWorkIsReadFromTheServersAnswer() throws {
        let work = try JSONDecoder().decode(ToloDaemon.Work.self, from: Data(#"{"active":["x"],"background":{"schedules":2,"channels":0}}"#.utf8))
        XCTAssertEqual(work, .init(active: ["x"], background: .init(schedules: 2)))
    }

    // MARK: 窗口这一边

    private func makeHost(connect: @escaping @MainActor () throws -> ToloLogin.Server, isRunning: @escaping @MainActor () -> Bool, leave: @escaping @MainActor () -> Void = {}) -> ToloHost {
        ToloHost(environment: .init(connect: { try connect() }, isRunning: { isRunning() }, leave: leave, stopBeforeQuit: {}, deliver: { _ in }, store: .nonPersistent()))
    }

    func testAStoppedOneStaysStoppedUntilAsked() async throws {
        var connects = 0
        let host = makeHost(connect: { connects += 1; throw ToloFailure(what: "x") }, isRunning: { true })
        host.willStop()
        await host.resumeIfRunning()
        host.page.setShown(true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(connects, 0, "谁都不再把它拉起来")
        XCTAssertEqual(host.phase, .stopped)
        host.retry()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(connects, 1)
    }

    func testLookingAtLaunchDoesNotStartOrKeepIt() async {
        var connects = 0, left = 0, runs = false
        let host = makeHost(connect: { connects += 1; return .init(origin: URL(string: "http://127.0.0.1:1")!, key: "k") }, isRunning: { runs }, leave: { left += 1 })
        await host.resumeIfRunning()
        XCTAssertEqual([connects, left], [0, 0], "没在跑不去起")
        runs = true
        await host.resumeIfRunning()
        XCTAssertEqual([connects, left], [1, 1], "在跑就接着听，但不让它因此留下")
    }
}
