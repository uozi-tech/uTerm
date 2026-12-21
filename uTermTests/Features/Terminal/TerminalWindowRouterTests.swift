import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import uTerm

/// 「在终端中打开」与命令行 `terminal open` 的路由：有终端窗口就送进最近活跃的那个，没有才开窗口；窗口还在打开时
/// 再来的等它，不另开一扇。
@MainActor
final class TerminalWindowRouterTests: XCTestCase {
    private var router = TerminalWindowRouter()
    private var opened: [TerminalWindowID] = []

    override func setUp() async throws {
        try await super.setUp()
        router = TerminalWindowRouter()
        opened = []
    }

    /// 登记一个不带 NSWindow 的窗口，返回它的 id 与收到的标签的读取器。
    private func registerWindow(_ id: UUID = UUID()) -> (id: UUID, received: () -> [TerminalWindowRouter.Request]) {
        var received: [TerminalWindowRouter.Request] = []
        router.register(windowID: id, window: nil) { received.append($0) }
        return (id, { received })
    }

    private func open(_ serverID: UUID) -> UUID {
        router.openTab(serverID: serverID) { opened.append($0) }
    }

    func testNoWindowOpensOneWithThatHostAndSession() {
        let server = UUID()
        let paneID = open(server)
        XCTAssertEqual(opened.map(\.serverID), [server])
        XCTAssertEqual(opened.map(\.firstPaneID), [paneID])
    }

    func testOpensTabInMostRecentlyActiveWindow() {
        let first = registerWindow()
        let second = registerWindow()
        let server = UUID()

        // 新登记的窗口就是最近活跃的。
        let pane = open(server)
        XCTAssertEqual(second.received(), [.init(serverID: server, paneID: pane)])
        XCTAssertEqual(first.received(), [])

        // 前一个窗口重新成为 key 后，落点跟着换。
        router.markActive(windowID: first.id)
        let other = UUID()
        let otherPane = open(other)
        XCTAssertEqual(first.received(), [.init(serverID: other, paneID: otherPane)])
        XCTAssertEqual(second.received().count, 1)
        XCTAssertTrue(opened.isEmpty, "有窗口就不开新的")
    }

    func testUnregisteredWindowIsNoLongerATarget() {
        let first = registerWindow()
        let second = registerWindow()
        router.unregister(windowID: second.id)

        let server = UUID()
        _ = open(server)
        XCTAssertEqual(first.received().map(\.serverID), [server])
        XCTAssertEqual(second.received(), [])
    }

    func testMarkActiveIgnoresUnknownWindow() {
        let known = registerWindow()
        router.markActive(windowID: UUID())

        let server = UUID()
        _ = open(server)
        XCTAssertEqual(known.received().map(\.serverID), [server])
    }

    /// 命令行同时给几台主机开终端：只开一扇窗口，其余的等它登记了再送进去。
    func testRequestsWhileWindowIsOpeningWaitForIt() throws {
        let servers = [UUID(), UUID(), UUID()]
        let panes = servers.map(open)
        XCTAssertEqual(opened.count, 1)

        let window = registerWindow(try XCTUnwrap(opened.first).id)
        XCTAssertEqual(window.received(), [.init(serverID: servers[1], paneID: panes[1]),
                                           .init(serverID: servers[2], paneID: panes[2])])
        // 之后重复登记（视图更新）不再送一遍。
        router.register(windowID: window.id, window: nil) { _ in XCTFail("不该再送") }
    }

    /// 窗口一直没开出来：过了时限另开一扇，不会永远等下去。
    func testOpensAnotherWindowWhenTheFirstNeverAppears() {
        router = TerminalWindowRouter(openingTimeout: .zero)
        _ = open(UUID())
        _ = open(UUID())
        XCTAssertEqual(opened.count, 2)
    }

    /// 整扇窗口走一遍：连着开三台主机，一扇窗口、三个标签，会话 id 就是返回的那几个。窗口自己那台主机晚一点才查得到
    ///（数据库还在载入），别的先送进来也不能顶掉它。
    func testRealWindowOpensEveryRequestedHostOnce() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Schema(ModelRegistry.types), configurations: config)
        let profiles = (1...4).map { index in
            let profile = ServerProfile()
            profile.name = "host-\(index)"
            profile.host = "127.0.0.1"
            profile.port = 1
            profile.username = "nobody"
            return profile
        }
        let servers = profiles.map(\.id)
        profiles.dropFirst().forEach(container.mainContext.insert)
        try container.mainContext.save()
        let router = TerminalWindowRouter.shared
        var windows: [NSWindow] = []
        func open(_ serverID: UUID) -> UUID {
            router.openTab(serverID: serverID) { id in
                opened.append(id)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: TerminalWindowView(windowID: id)
                    .terminalWindowTestEnvironment(container: container))
                window.orderFront(nil)
                windows.append(window)
            }
        }
        defer {
            for window in windows {
                window.contentView = nil
                window.close()
            }
        }

        var panes = servers.prefix(3).map(open)
        let windowID = try XCTUnwrap(opened.first).id
        func tabs() -> [UUID] {
            TerminalTabHub.shared.model(forWindow: windowID)?.ssh.terminalTabs.panes.map(\.payload.id) ?? []
        }
        // 窗口已经登记，第一台还查不到：别的先等着。
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(tabs(), [])
        container.mainContext.insert(profiles[0])
        try container.mainContext.save()
        for _ in 0..<100 where tabs().count < 3 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(tabs(), panes)

        // 窗口已经好了：直接进来。
        panes.append(open(servers[3]))
        XCTAssertEqual(tabs(), panes)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(windows.count, 1)
    }

    /// `utermctl terminal open` 单独开出的临时 CLI 窗口（`isStandaloneCLI: true`）不登记进共享 `TerminalWindowRouter`，
    /// 后续「在终端中打开」不会把无关标签塞进这扇临时窗。
    func testStandaloneCLIWindowDoesNotRegisterAsSharedTabTarget() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Schema(ModelRegistry.types), configurations: config)
        let profile = ServerProfile()
        profile.name = "cli-host"
        profile.host = "127.0.0.1"
        profile.port = 1
        profile.username = "nobody"
        container.mainContext.insert(profile)
        try container.mainContext.save()

        let cliWindowID = TerminalWindowID(id: UUID(), serverID: profile.id, firstPaneID: UUID(), isStandaloneCLI: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalWindowView(windowID: cliWindowID)
            .terminalWindowTestEnvironment(container: container))
        window.orderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(TerminalWindowRouter.shared.windowIDsByRecency.contains(cliWindowID.id))
        var newlyOpened: [TerminalWindowID] = []
        _ = TerminalWindowRouter.shared.openTab(serverID: profile.id) { newlyOpened.append($0) }
        XCTAssertEqual(newlyOpened.count, 1, "共享路由不应把标签送进 CLI 独立临时窗")
    }
}
