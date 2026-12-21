import AppKit
import XCTest
@testable import uTerm

/// 被控端的提示从屏幕顶部的浮动胶囊改成了菜单栏图标（雷电拼屏协同时胶囊整天压在标题栏上）。
/// 这里核：有人看 / 控制、有程序操作时图标在，菜单里说清是谁、能做什么，「断开」「停止」点了真的生效；都走了图标就拿掉。
@MainActor
final class RemoteDesktopIndicatorMenuTests: XCTestCase {

    private func viewer(controlling: Bool = true, audio: Bool = false) -> RemoteHostServer.DesktopViewer {
        RemoteHostServer.DesktopViewer(connection: UUID(), channel: 1, deviceName: "工作室 Mac Studio",
                                       canControl: true, isControlling: controlling, hasAudio: audio)
    }

    private func agent(_ name: String = "claude", channel: UInt32 = 7) -> RemoteHostServer.AgentViewer {
        RemoteHostServer.AgentViewer(connection: UUID(), channel: channel, deviceName: "工作室 Mac Studio",
                                     agentName: name, canControl: true)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func test_controlling_viewer_menu_says_who_and_disconnect_works() {
        let viewer = viewer(audio: true)
        var disconnected = 0
        let menu = RemoteDesktopIndicator.makeMenu(.init(viewer: viewer, agents: []),
                                                   onDisconnect: { disconnected += 1 }, onStopAgent: { _ in })
        XCTAssertEqual(menu.items.map(\.title), [
            String(localized: "\(viewer.deviceName) 正在控制这台 Mac"),
            String(localized: "正在传输这台 Mac 的声音"),
            String(localized: "断开"),
        ])
        XCTAssertEqual(menu.items[0].subtitle, String(localized: "可移动鼠标、点按和输入"))
        XCTAssertEqual(menu.items.map(\.isEnabled), [false, false, true], "状态行不可点，只有「断开」能点")
        XCTAssertNotNil(menu.items[0].image)

        menu.performActionForItem(at: 2)
        XCTAssertEqual(disconnected, 1, "菜单项的动作要活着：target 是弱引用，得有人持有")
    }

    func test_viewing_only_viewer_shows_view_wording_and_eye_icon() {
        let viewer = RemoteHostServer.DesktopViewer(connection: UUID(), channel: 1, deviceName: "iPhone",
                                                    canControl: false)
        let shown = RemoteDesktopIndicator.Shown(viewer: viewer, agents: [])
        let menu = RemoteDesktopIndicator.makeMenu(shown, onDisconnect: {}, onStopAgent: { _ in })
        XCTAssertEqual(menu.items.first?.title, String(localized: "\(viewer.deviceName) 正在查看这台 Mac 的屏幕"))
        XCTAssertEqual(menu.items.first?.subtitle, String(localized: "仅可查看，不能操作"))
        XCTAssertEqual(menu.items.count, 2, "没传声音就没有声音那一行")
        XCTAssertEqual(RemoteDesktopIndicator.symbol(shown), "eye.fill")
    }

    func test_agents_get_one_group_each_and_stop_targets_that_agent() {
        let first = agent("claude", channel: 7)
        let second = agent("codex", channel: 9)
        var stopped: [UInt32] = []
        let shown = RemoteDesktopIndicator.Shown(viewer: nil, agents: [first, second])
        let menu = RemoteDesktopIndicator.makeMenu(shown, onDisconnect: { XCTFail("没有人的会话") },
                                                   onStopAgent: { stopped.append($0.channel) })
        XCTAssertEqual(menu.items.map(\.isSeparatorItem), [false, false, true, false, false],
                       "开头不空一条分隔线，两组之间才有")
        XCTAssertEqual(menu.items[0].title, String(localized: "「\(first.deviceName)」上的 \(first.agentName) 正在操作这台 Mac"))
        XCTAssertEqual(menu.items[4].title, String(localized: "停止"))
        menu.performActionForItem(at: 4)
        menu.performActionForItem(at: 1)
        XCTAssertEqual(stopped, [9, 7])
        XCTAssertEqual(RemoteDesktopIndicator.symbol(shown), RemoteDesktopIndicator.agentSymbol)
    }

    func test_person_and_agent_together_icon_follows_the_person_and_tooltip_lists_both() {
        let viewer = viewer()
        let agent = agent()
        let shown = RemoteDesktopIndicator.Shown(viewer: viewer, agents: [agent])
        let menu = RemoteDesktopIndicator.makeMenu(shown, onDisconnect: {}, onStopAgent: { _ in })
        XCTAssertEqual(menu.items.map(\.isSeparatorItem), [false, false, true, false, false])
        XCTAssertEqual(RemoteDesktopIndicator.symbol(shown), "hand.point.up.left.fill")
        XCTAssertEqual(RemoteDesktopIndicator.summary(shown), [RemoteDesktopIndicator.title(viewer),
                                                               RemoteDesktopIndicator.agentTitle(agent)]
            .joined(separator: "\n"))
    }

    /// 真挂到系统菜单栏上：来人出现、走了消失；从查看变成控制时图标跟着换。
    func test_status_item_follows_the_server_state() async throws {
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        let indicator = RemoteDesktopIndicator(server: server)
        XCTAssertNil(indicator.statusItem, "没人在看就不占菜单栏")

        let viewing = viewer(controlling: false)
        server.desktopViewer = viewing
        let appeared = await waitUntil { indicator.statusItem != nil }
        XCTAssertTrue(appeared)
        let title = String(localized: "\(viewing.deviceName) 正在查看这台 Mac 的屏幕")
        XCTAssertEqual(indicator.statusItem?.button?.toolTip, title)
        XCTAssertEqual(indicator.statusItem?.menu?.items.first?.title, title)

        server.desktopViewer?.isControlling = true
        let switched = await waitUntil {
            indicator.statusItem?.button?.toolTip == String(localized: "\(viewing.deviceName) 正在控制这台 Mac")
        }
        XCTAssertTrue(switched, "从查看变成控制，提示跟着改")

        server.desktopViewer = nil
        let gone = await waitUntil { indicator.statusItem == nil }
        XCTAssertTrue(gone, "人走了图标要拿掉")
    }
}
