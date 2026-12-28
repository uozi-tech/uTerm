import SwiftUI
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
        ToloHost(environment: .init(connect: { try connect() }, presence: { presence() }, leave: leave, stopBeforeQuit: {}, deliver: { _ in }))
    }

    func testAStoppedOneStaysStoppedUntilAsked() async throws {
        var connects = 0
        let host = makeHost(connect: { connects += 1; throw ToloFailure(what: "x") }, presence: { .wanted })
        host.willStop()
        await host.resume()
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

    /// 守护程序单独被强制结束，界面还能用：窗口开着就再起一次；还在跑、用户停过的不动。
    func testAKilledSupervisorIsStartedAgain() async throws {
        let server = try FakeToloServer()
        defer { server.stop() }
        var presence = ToloHost.Presence.running, connects = 0
        let host = ToloHost(environment: .init(connect: { connects += 1; presence = .running; return .init(origin: server.origin, key: "\(connects)") }, presence: { presence }, leave: {},
                                               stopBeforeQuit: {}, deliver: { _ in }, checkInterval: .milliseconds(50), show: { _, _ in }))
        host.windowOpened()
        try await wait("登录") { host.phase == .ready }
        let before = connects
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(connects, before, "还在跑就不动")
        presence = .absent
        try await wait("再起一次") { connects == before + 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(connects, before + 1, "只起一次")
        host.willStop()
        presence = .absent
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(connects, before + 1, "用户停的不拉起来")
        host.windowClosed()
    }

    // MARK: 原生界面

    /// 测试里没有扩展：窗口里说明原因，不空着；点重试再找一次。
    func testAMissingInterfaceIsExplainedAndRetried() async throws {
        let server = try FakeToloServer()
        defer { server.stop() }
        let host = ToloHost(environment: .init(connect: { .init(origin: server.origin, key: "k") }, presence: { .running }, leave: {}, stopBeforeQuit: {}, deliver: { _ in }))
        let isExplained = { if case .interfaceLost(let text) = host.phase { !text.isEmpty } else { false } }
        host.windowOpened()
        try await wait("说明原因", seconds: 20, until: isExplained)
        host.retry()
        XCTAssertEqual(host.phase, .opening)
        try await wait("还是没有，再说明一次", seconds: 20, until: isExplained)
        host.windowClosed()
    }

    /// 包里带着扩展就一定看得到：这里判断错过一次，第一个原生试验包因此切不过去。
    func testABundledExtensionIsFound() throws {
        let app = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/测试（空格 和括号）.app"), contents = app.appending(path: "Contents")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: contents.appending(path: "Resources"), withIntermediateDirectories: true)
        XCTAssertFalse(ToloNativeView.isBundled(in: app))
        try FileManager.default.createDirectory(at: contents.appending(path: "Extensions/ToloUI.appex/Contents"), withIntermediateDirectories: true)
        try Data().write(to: contents.appending(path: "Extensions/ToloUI.appex/Contents/Info.plist"))
        XCTAssertTrue(ToloNativeView.isBundled(in: app))

        XCTAssertTrue(ToloNativeView.isInside(contents.path + "/Extensions/ToloUI.appex", app))
        XCTAssertFalse(ToloNativeView.isInside("/别处/测试（空格 和括号）.app/Contents/Extensions/ToloUI.appex", app))
    }

    /// 扩展说的话从 XPC 的线程来；归了主线程的话，第一次请求登录就崩溃。
    func testTheExtensionCanAskFromAnotherThread() async throws {
        let view = ToloNativeView()
        view.signIn = { "tolo_session=x" }
        let listener = NSXPCListener.anonymous(), delegate = Accepting(owner: ToloNativeView.Owner(view: view))
        listener.delegate = delegate
        listener.resume()
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: ToloUIOwner.self)
        connection.resume()
        defer { connection.invalidate(); listener.invalidate() }
        let cookie = await withCheckedContinuation { continuation in
            let owner = connection.remoteObjectProxyWithErrorHandler { _ in continuation.resume(returning: String?.none) } as? ToloUIOwner
            owner?.pressed("w", modifiers: 0, keyCode: 13)
            owner?.signIn { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(cookie, "tolo_session=x")
        withExtendedLifetime((view, delegate)) {}
    }

    private nonisolated final class Accepting: NSObject, NSXPCListenerDelegate {
        private let owner: ToloNativeView.Owner
        init(owner: ToloNativeView.Owner) { self.owner = owner }
        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: ToloUIOwner.self)
            connection.exportedObject = owner
            connection.resume()
            return true
        }
    }

    /// 扩展的画面上面盖着一层，鼠标就进不去：第一个能用的原生试验包因此点什么都没反应。
    func testNothingCoversTheExtension() async throws {
        final class Page: WindowPage {
            init(_ content: NSView) {
                super.init()
                layOut(titleBar: Self.titleBar("Tolo"), content: content, hostsExtension: true)
                wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor)])
                bindTitle { "Tolo" }
            }
        }
        func covering(_ cover: NSView? = nil) async throws -> Int {
            let view = NSView()
            view.wantsLayer = true
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AppWindowRoot(window: AppWindowState(), lock: nil) {
                AppKitHost {
                    let content = NSView()
                    content.fill(with: view)
                    if let cover { content.fill(with: cover) }
                    return Page(content)
                }.windowPageFrame(minWidth: 760, minHeight: 460)
            })
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertGreaterThan(view.bounds.width, 100)
            return ToloNativeView.layersCovering(view).count
        }
        let tolo = try await covering()
        XCTAssertEqual(tolo, 0)
        let cover = NSView()
        cover.wantsLayer = true
        let covered = try await covering(cover)
        XCTAssertGreaterThan(covered, 0, "上面盖着一层，检查得出来")
    }

    func testTheExtensionIsOnlyThisAppsOwn() {
        XCTAssertEqual(ToloNativeView.point, (Bundle.main.bundleIdentifier ?? "") + ".tolo-ui")
    }

    private func wait(_ what: String, seconds: Double = 10, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
