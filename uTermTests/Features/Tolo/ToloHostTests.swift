import AppKit
import UserNotifications
import XCTest
@testable import uTerm

/// 内嵌的 Tolo 在 App 里的这一半。真的起停后台程序见 `scripts/tolo-detached-check.sh`。
@MainActor
final class ToloHostTests: XCTestCase {
    // MARK: 快捷键

    func testShortcutsBelongToTheWindowFirst() {
        XCTAssertEqual(ToloShortcut.owner("w", .command), .uTerm, "⌘W 关窗口，不是关 Tolo 的标签")
        XCTAssertEqual(ToloShortcut.owner(",", .command), .uTerm)
        XCTAssertEqual(ToloShortcut.owner("K", [.command, .option]), .uTerm)
        XCTAssertEqual(ToloShortcut.owner("d", .command), .tolo, "向右分屏只对终端窗口起作用")
        XCTAssertEqual(ToloShortcut.owner("D", [.command, .shift]), .tolo)
        for key in ["k", "b", "c", "v", "z", "f"] { XCTAssertEqual(ToloShortcut.owner(key, .command), .either, key) }
        XCTAssertEqual(ToloShortcut.owner("w", [.command, .capsLock]), .uTerm, "大写锁定不算")
        XCTAssertEqual(ToloShortcut.owner("w", [.command, .shift]), .either)
    }

    // MARK: 通知

    private func tasks(_ rows: [(String, String)], reset: Bool = false, removed: [String] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["reset": reset, "removed": removed,
                                                    "tasks": rows.map { ["sessionId": $0.0, "title": $0.0, "status": $0.1, "messageId": 1] }])
    }

    func testAttentionIsReportedOnceAndSurvivesAGap() throws {
        var events: [String] = []
        let login = ToloLogin { throw CancellationError() }
        let feed = ToloAttentionFeed(login: login, reconnect: { .giveUp }) { events.append("\($0.session) \($0.kind)") }
        func send(_ data: Data) -> [String] { events = []; feed.apply(data); return events }

        XCTAssertEqual(send(try tasks([("a", "completed"), ("b", "approval"), ("c", "running")], reset: true)), ["b approval"], "刚打开时只报还等着的")
        XCTAssertEqual(send(try tasks([("c", "running"), ("b", "approval")])), [], "没变不再报")
        XCTAssertEqual(send(try tasks([("c", "completed")])), ["c finished"])
        XCTAssertEqual(send(try tasks([("b", "running")])), [])
        XCTAssertEqual(send(try tasks([("b", "approval")])), ["b approval"], "又问一次")
        XCTAssertEqual(send(try tasks([("a", "completed"), ("b", "failed"), ("c", "completed"), ("d", "approval")], reset: true)), ["b failed", "d approval"], "断开的那会儿也不漏")
        XCTAssertEqual(send(try tasks([], removed: ["d"])), [])
    }

    // MARK: 起不来

    func testFailureIsShownAndRetried() async throws {
        var calls = 0
        let host = ToloHost(environment: .init(connect: { calls += 1; throw ToloFailure(what: "端口被占") }, presence: { .absent }, leave: {}, stopBeforeQuit: { XCTFail("没用过它就不用停") },
                                               deliver: { _ in }))
        host.windowOpened()
        try await wait("说明原因") { if case .failed(let text) = host.phase { text == "端口被占" } else { false } }
        XCTAssertEqual(calls, 1, "不自己反复试")
        host.retry()
        try await wait("再试一次") { calls == 2 }
        host.stopBeforeQuit()
    }

    /// 真的登录一遍要有后端；这里只看起了又退、退了又起时会停下来。
    func testItStopsStartingWhenItKeepsQuitting() async throws {
        var calls = 0
        let host = ToloHost(environment: .init(connect: {
            calls += 1
            // 每次都是新的一份（密钥不同），但连不上。
            return ToloLogin.Server(origin: URL(string: "http://127.0.0.1:1")!, key: "\(calls)")
        }, presence: { .absent }, leave: {}, stopBeforeQuit: {}, deliver: { _ in }))
        for _ in 0..<ToloHost.startLimit + 2 {
            let done = calls
            if done == 0 { host.windowOpened() } else { _ = await host.interface.signIn() } // 界面说登录失效了
            try await wait("有结果") { if case .failed = host.phase { calls > done || calls == ToloHost.startLimit } else { false } }
        }
        try await wait("不再起") { if case .failed(let text) = host.phase { text.contains(String(localized: "Tolo 反复退出")) } else { false } }
        XCTAssertEqual(calls, ToloHost.startLimit)
        host.retry()
        try await wait("用户点了重试才再起") { calls == ToloHost.startLimit + 1 }
    }

    /// 界面不等后台，先起；后台换了一份才叫开着的界面马上接上。
    func testTheInterfaceStartsFirstAndHearsAboutANewServer() async throws {
        let server = try FakeToloServer()
        defer { server.stop() }
        var steps: [String] = [], key = "1"
        var environment = ToloHost.Environment(connect: { steps.append("connect"); return .init(origin: server.origin, key: key) }, presence: { .running }, leave: {}, stopBeforeQuit: {}, deliver: { _ in })
        (environment.prepare, environment.show, environment.ready) = ({ _ in steps.append("prepare") }, { _, _ in steps.append("show") }, { steps.append($1 ? "new server" : "same server") })
        let host = ToloHost(environment: environment)
        host.windowOpened()
        try await wait("打开") { host.phase == .ready }
        XCTAssertEqual(steps, ["prepare", "connect", "new server", "show"])

        // 后台还是那一份：不打扰界面。
        (steps, key) = ([], "1")
        host.windowClosed()
        host.windowOpened()
        try await wait("再打开") { steps.last == "show" }
        XCTAssertEqual(steps, ["prepare", "connect", "same server", "show"], "也要说一声：界面在等")

        // 窗口关着时后台闲置退出，再打开是新的一份。
        (steps, key) = ([], "2")
        host.windowClosed()
        host.windowOpened()
        try await wait("又打开") { steps.last == "show" }
        XCTAssertEqual(steps, ["prepare", "connect", "new server", "show"])
        host.windowClosed()
        host.willStop()
    }

    /// uTerm 启动后先准备好：起后台、放出界面，再让后台自己闲置退出；没用过、停过、窗口已经开着的都不动。
    func testTheInterfaceIsReadyBeforeTheWindowOpens() async throws {
        let server = try FakeToloServer()
        defer { server.stop() }
        var steps: [String] = [], isWanted = false
        var environment = ToloHost.Environment(connect: { steps.append("connect"); return .init(origin: server.origin, key: "1") }, presence: { .running }, leave: { steps.append("leave") }, stopBeforeQuit: {}, deliver: { _ in })
        (environment.prepare, environment.show, environment.ready) = ({ _ in }, { _, _ in steps.append("show") }, { _, _ in })
        environment.warmsUp = { isWanted }
        let host = ToloHost(environment: environment)
        await host.warmUp()
        XCTAssertEqual(steps, [])
        isWanted = true
        await host.warmUp()
        XCTAssertEqual(steps, ["connect", "show", "leave"])
        XCTAssertEqual(host.phase, .ready, "窗口一开就是界面，不转圈")
        XCTAssertFalse(host.interface.isOpen)
        host.windowOpened()
        XCTAssertTrue(host.interface.isOpen)
        try await wait("打开") { steps.count == 5 }
        await host.warmUp()
        XCTAssertEqual(steps, ["connect", "show", "leave", "connect", "show"], "开着就不用准备")
        host.windowClosed()
        XCTAssertFalse(host.interface.isOpen)
        host.willStop()
        isWanted = true
        await host.warmUp()
        XCTAssertEqual(steps.count, 6, "停过的不起")
    }

    /// 准备时起不来，不耽误之后正常打开。
    func testAFailedWarmUpIsForgotten() async throws {
        let server = try FakeToloServer()
        defer { server.stop() }
        var works = false
        var environment = ToloHost.Environment(connect: { if works { return .init(origin: server.origin, key: "1") } else { throw ToloFailure(what: "端口被占") } }, presence: { .absent }, leave: {}, stopBeforeQuit: {}, deliver: { _ in })
        (environment.prepare, environment.show, environment.ready, environment.warmsUp) = ({ _ in }, { _, _ in }, { _, _ in }, { true })
        let host = ToloHost(environment: environment)
        await host.warmUp()
        works = true
        host.windowOpened()
        try await wait("打开") { host.phase == .ready }
        host.windowClosed()
        host.willStop()
    }

    func testClosingTheWindowLetsItEndByItself() {
        var left = 0
        let host = ToloHost(environment: .init(connect: { throw CancellationError() }, presence: { .absent }, leave: { left += 1 }, stopBeforeQuit: {}, deliver: { _ in }))
        host.windowOpened()
        XCTAssertEqual(left, 0)
        host.windowClosed()
        XCTAssertEqual(left, 1)
    }

    /// 界面自己接不回来：写着原因，点了重新加载才再试；用户停掉的不改。
    func testAnInterfaceThatCannotComeBackSaysWhy() async throws {
        let host = ToloHost(environment: .init(connect: { throw CancellationError() }, presence: { .absent }, leave: {}, stopBeforeQuit: {}, deliver: { _ in }))
        host.interface.onGiveUp("反复退出")
        XCTAssertEqual(host.phase, .interfaceLost("反复退出"))
        host.retry()
        XCTAssertEqual(host.phase, .opening)
        host.willStop()
        host.interface.onGiveUp("反复退出")
        XCTAssertEqual(host.phase, .stopped)
    }

    /// 界面只能点名做哪一件；它给的字不会变成命令。
    func testTheInterfaceCannotChooseTheCommand() {
        XCTAssertEqual(ToloAppCall.command(for: "signIn:codex"), "codex login")
        for bad in ["", "signIn", "signIn:codex; rm -rf /", "codex login", "update:codex && x"] { XCTAssertNil(ToloAppCall.command(for: bad), bad) }
        var shells = 0
        ToloAppCall.openShell = { shells += 1; return nil }
        defer { ToloAppCall.openShell = nil }
        for (name, data) in [("openTerminal", #"{"action":"rm -rf /"}"#), ("openTerminal", "null"), ("openLog", #"{"name":"../../x"}"#), ("runCommand", #"{"command":"ls"}"#)] {
            XCTAssertFalse(ToloAppCall.perform(name, Data(data.utf8)), name)
        }
        XCTAssertEqual(shells, 0)
    }

    private func wait(_ what: String, seconds: Double = 10, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
