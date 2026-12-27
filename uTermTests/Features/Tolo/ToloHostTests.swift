import AppKit
import UserNotifications
import WebKit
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
        let login = ToloLogin(cookies: WKWebsiteDataStore.nonPersistent().httpCookieStore) { throw CancellationError() }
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
                                               deliver: { _ in }, store: .nonPersistent()))
        host.page.setShown(true)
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
        }, presence: { .absent }, leave: {}, stopBeforeQuit: {}, deliver: { _ in }, store: .nonPersistent()))
        for _ in 0..<ToloHost.startLimit + 2 {
            let done = calls
            host.page.reload()
            try await wait("有结果") { if case .failed = host.phase { calls > done || calls == ToloHost.startLimit } else { false } }
        }
        try await wait("不再起") { if case .failed(let text) = host.phase { text.contains(String(localized: "Tolo 反复退出")) } else { false } }
        XCTAssertEqual(calls, ToloHost.startLimit)
        host.retry()
        try await wait("用户点了重试才再起") { calls == ToloHost.startLimit + 1 }
    }

    func testClosingTheWindowLetsItEndByItself() {
        var left = 0
        let host = ToloHost(environment: .init(connect: { throw CancellationError() }, presence: { .absent }, leave: { left += 1 }, stopBeforeQuit: {}, deliver: { _ in }, store: .nonPersistent()))
        host.windowOpened()
        XCTAssertEqual(left, 0)
        host.windowClosed()
        XCTAssertEqual(left, 1)
    }

    // MARK: 释放网页

    private func makePage(_ answer: String, loads: @escaping () -> Void = {}) -> ToloPage {
        let page = ToloPage(make: { WKWebView() }) { web in
            loads()
            web.loadHTMLString("<script>window.opened = []; window.toloPage = { openSession: id => window.opened.push(id), release: async () => (\(answer)), save: async () => true }</script>", baseURL: nil)
            while web.isLoading { try? await Task.sleep(for: .milliseconds(10)) }
        }
        page.releaseDelay = .milliseconds(200)
        page.retryDelay = .milliseconds(100)
        return page
    }

    func testHiddenPageIsReleasedAndComesBack() async throws {
        var loads = 0
        let page = makePage("{ ready: true }") { loads += 1 }
        page.setShown(true)
        try await wait("加载") { page.web?.isLoading == false && loads == 1 }
        page.setShown(false)
        page.setShown(true)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(page.web, "马上切回来不释放")
        page.setShown(false)
        try await wait("释放") { page.web == nil }
        XCTAssertEqual(page.subviews.count, 1, "盖着它最后的样子")
        page.setShown(true)
        try await wait("重新加载") { page.web != nil && loads == 2 }
    }

    /// 点了通知：网页开着就直接去，释放了的加载好再去，只去一次。
    func testANotificationOpensItsSession() async throws {
        let page = makePage("{ ready: true }")
        func opened() async -> String { (try? await page.web?.evaluateJavaScript("window.opened.join()") as? String) ?? "" }
        page.open(session: "s1")
        page.setShown(true)
        try await wait("加载好之后打开") { page.isSettled }
        var now = await opened()
        XCTAssertEqual(now, "s1")
        page.open(session: "s2")
        try await Task.sleep(for: .milliseconds(200))
        now = await opened()
        XCTAssertEqual(now, "s1,s2")
        page.setShown(false)
        try await wait("释放") { page.web == nil }
        page.setShown(true)
        try await wait("重新加载") { page.isSettled }
        now = await opened()
        XCTAssertEqual(now, "")
    }

    func testPageWithUnsavedContentStays() async throws {
        let page = makePage("{ ready: false, reason: 'composing' }")
        page.setShown(true)
        try await wait("加载") { page.web?.isLoading == false }
        try await Task.sleep(for: .milliseconds(100))
        page.setShown(false)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNotNil(page.web)
        let result = await page.release()
        XCTAssertEqual(result, .kept("composing"))
    }

    private func wait(_ what: String, seconds: Double = 10, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
