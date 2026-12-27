import Network
import WebKit
import XCTest
@testable import uTerm

/// 设置里看内嵌 Tolo 的状态、停下它。
@MainActor
final class ToloDaemonTests: XCTestCase {
    private final class Calls {
        var report = ToloReport(pid: 9, isDetached: true, address: "http://127.0.0.1:1", key: "k", isInstalled: true)
        var work: ToloDaemon.Work? = .init()
        var log: [String] = []
        var problem: String?
    }

    private let calls = Calls()

    private func make() -> ToloDaemon {
        let calls = calls
        return ToloDaemon(environment: .init(status: { calls.report }, work: { _ in
            guard let work = calls.work else { throw URLError(.timedOut) }
            return work
        }, willStop: { calls.log.append("will") }, stop: { uninstalls in
            calls.log.append(uninstalls ? "remove" : "stop")
            if let problem = calls.problem { throw LocalShellError.stopFailed(problem) }
            calls.report = ToloReport(isInstalled: true)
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

        calls.report = ToloReport(isInstalled: true)
        asks = await daemon.needsConfirmation()
        XCTAssertFalse(asks, "已经没在跑")
    }

    func testStopping() async {
        let daemon = make()
        calls.problem = "还剩一个"
        await daemon.stop()
        XCTAssertEqual(daemon.failure, "还剩一个")
        XCTAssertTrue(daemon.isRunning)

        calls.problem = nil
        await daemon.stop()
        XCTAssertNil(daemon.failure)
        XCTAssertFalse(daemon.isRunning)
        XCTAssertNil(daemon.work)
        await daemon.stop(uninstalls: true)
        XCTAssertEqual(calls.log, ["will", "stop", "will", "stop", "will", "remove"], "先告诉窗口，免得它又拉起来")
    }

    func testDetailNamesWhatMatters() async {
        let daemon = make()
        await daemon.refresh()
        let idle = daemon.detail
        calls.report.isOutdated = true
        calls.report.isDetached = false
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

    private func makeHost(connect: @escaping @MainActor () throws -> ToloLogin.Server, presence: @escaping @MainActor () -> ToloHost.Presence, leave: @escaping @MainActor () -> Void = {}) -> ToloHost {
        ToloHost(environment: .init(connect: { try connect() }, presence: { presence() }, leave: leave, stopBeforeQuit: {}, deliver: { _ in }, store: .nonPersistent()))
    }

    func testAStoppedOneStaysStoppedUntilAsked() async throws {
        var connects = 0
        let host = makeHost(connect: { connects += 1; throw ToloFailure(what: "x") }, presence: { .wanted })
        host.willStop()
        await host.resume()
        host.page.setShown(true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(connects, 0, "谁都不再把它拉起来")
        XCTAssertEqual(host.phase, .stopped)
        host.retry()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(connects, 1)
    }

    func testLookingAtLaunchDoesNotStartOrKeepIt() async {
        var connects = 0, left = 0, presence = ToloHost.Presence.absent
        let host = makeHost(connect: { connects += 1; return .init(origin: URL(string: "http://127.0.0.1:1")!, key: "k") }, presence: { presence }, leave: { left += 1 })
        await host.resume()
        XCTAssertEqual([connects, left], [0, 0], "没在跑不去起")
        presence = .running
        await host.resume()
        XCTAssertEqual([connects, left], [1, 1], "在跑就接着听，但不让它因此留下")
        presence = .wanted
        await host.resume()
        XCTAssertEqual([connects, left], [2, 2], "有定时任务就拉起来")
    }

    func testWhenItIsStartedForAutomations() {
        XCTAssertEqual(ToloHost.Presence(.init(pid: 1), startsByItself: false), .running)
        XCTAssertEqual(ToloHost.Presence(.init(startsByItself: true), startsByItself: true), .wanted)
        XCTAssertEqual(ToloHost.Presence(.init(startsByItself: true), startsByItself: false), .absent, "设置里关掉了")
        XCTAssertEqual(ToloHost.Presence(.init(), startsByItself: true), .absent, "没有定时任务，或者用户停过它")
        XCTAssertEqual(ToloHost.Presence(nil, startsByItself: true), .absent)
    }

    /// 后台换新之后，开着的旧网页也换，但不打断正在用它的人。
    func testThePageFollowsTheServersVersion() async throws {
        let server = try FakeToloServer(page: "<script>window.toloPage = { release: async () => ({ ready: true }), save: async () => true }</script>")
        defer { server.stop() }
        var version = "1", isInUse = true
        let store = WKWebsiteDataStore.nonPersistent()
        let host = ToloHost(environment: .init(connect: { .init(origin: server.origin, key: version, version: version) }, presence: { .running }, leave: {}, stopBeforeQuit: {},
                                               deliver: { _ in }, store: store, isInUse: { _ in isInUse }, refreshDelay: .milliseconds(50)))
        host.windowOpened()
        host.page.setShown(true)
        try await wait("加载") { host.phase == .ready && host.page.web?.isLoading == false && server.loads == 1 }
        let old = host.page.web
        version = "2"
        host.retry()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(host.page.web === old, "正用着就等他离开")
        isInUse = false
        try await wait("换成新的网页") { server.loads == 2 && host.page.web !== old && host.page.web != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.loads, 2, "只换一次")
    }

    private func wait(_ what: String, seconds: Double = 10, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// 只会登录和给一个网页的假后端。
@MainActor
private final class FakeToloServer {
    let origin: URL
    private(set) var loads = 0
    private let listener: NWListener

    init(page: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        nonisolated(unsafe) weak var owner: FakeToloServer?
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).prefix { $0 != "\r" && $0 != "\r\n" }
                var head = "200 OK\r\nContent-Type: text/html", body = ""
                if line.contains("/api/auth/local/ticket") { body = #"{"ticket":"t"}"# }
                else if line.contains("/api/auth/local") { head = "303 See Other\r\nLocation: /workspace\r\nSet-Cookie: tolo_session=x; Path=/" }
                else if line.contains("/workspace") { body = page; Task { @MainActor in owner?.loads += 1 } }
                else { head = "404 Not Found" }
                connection.send(content: Data("HTTP/1.1 \(head)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        ready.wait()
        origin = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
        owner = self
    }

    func stop() { listener.cancel() }
}
