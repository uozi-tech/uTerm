import AppKit
import SwiftData
import UDesignKit
import XCTest
@testable import uTerm

/// 端口转发两扇窗口的行为：行画得对、开关跟着状态、计数对、滚到底不丢规则、编辑和删除。
///
/// **网络安全**：只关掉已经「保持连接」的规则（纯本地），绝不打开——打开会去真连 10.x 的假主机。
@MainActor
final class ForwardingListContractTests: XCTestCase {
    private typealias Seed = (container: ModelContainer, coordinator: ForwardingCoordinator, profiles: [ServerProfile], rules: [ForwardingRule], traffic: [UUID: TunnelBytes])
    private var containers: [ModelContainer] = []

    private func global(hosts: Int, rulesPerHost: Int) throws -> (page: GlobalForwardingPage, window: NSWindow, seed: Seed) {
        let seed = try ForwardingProbeFixture.seed(hosts: hosts, rulesPerHost: rulesPerHost)
        containers.append(seed.container)
        let page = GlobalForwardingPage(context: seed.container.mainContext, coordinator: seed.coordinator, relay: HostKeyChallengeRelay(), model: GlobalForwardingModel())
        return (page, WelcomeFixture.mount(page, size: NSSize(width: 900, height: 700), self), seed)
    }

    private func single(rules count: Int) throws -> (page: PortForwardPage, window: NSWindow, seed: Seed) {
        let seed = try ForwardingProbeFixture.seed(hosts: 1, rulesPerHost: count)
        containers.append(seed.container)
        let page = PortForwardPage(server: seed.profiles[0], context: seed.container.mainContext, coordinator: seed.coordinator, relay: HostKeyChallengeRelay())
        return (page, WelcomeFixture.mount(page, size: NSSize(width: 820, height: 640), self), seed)
    }

    private func texts(_ view: NSView) -> [String] {
        WelcomeFixture.views(NSTextField.self, in: view).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    private func toggle(_ label: String, in view: NSView) -> UDToggleView? {
        WelcomeFixture.views(UDToggleView.self, in: view).first { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == label }
    }

    private func scrollToBottom(_ view: NSView, _ window: NSWindow) throws {
        let table = try XCTUnwrap(WelcomeFixture.views(NSTableView.self, in: view).first)
        XCTAssertGreaterThan(table.frame.height, table.visibleRect.height, "要超过一屏")
        table.scrollRowToVisible(table.numberOfRows - 1)
        WelcomeFixture.settle(window)
    }

    // MARK: - 全局

    func testGlobalRowsHeadersAndToggles() throws {
        let (page, window, seed) = try global(hosts: 4, rulesPerHost: 3)
        XCTAssertTrue(texts(page).contains(seed.rules[0].name))
        let rules = seed.rules.filter { $0.serverID == seed.profiles[0].id }
        let active = rules.filter { seed.coordinator.status($0.id) == .active }.count
        XCTAssertTrue(texts(page).contains("\(active)/\(rules.count) 活跃"), "组头的活跃数")

        let kept = try XCTUnwrap(seed.rules.first { $0.launchAtAppStart && seed.coordinator.status($0.id) == .active })
        let toggle = try XCTUnwrap(toggle("停止并取消保持「\(kept.name)」", in: page))
        XCTAssertTrue(toggle.isOn)
        XCTAssertTrue(toggle.accessibilityPerformPress())
        WelcomeFixture.settle(window)
        XCTAssertFalse(kept.launchAtAppStart)
        XCTAssertNotEqual(seed.coordinator.status(kept.id), .active, "关掉「保持连接」就断开")
        XCTAssertNotNil(self.toggle("保持连接「\(kept.name)」", in: page), "文案跟着变")
    }

    func testGlobalListReachesTheLastHost() throws {
        let (page, window, seed) = try global(hosts: 50, rulesPerHost: 20)
        try scrollToBottom(page, window)
        XCTAssertTrue(texts(page).contains(try XCTUnwrap(seed.rules.last).name))
    }

    // MARK: - 单台主机

    func testSingleHostCountsMatchTheRules() throws {
        let (page, _, seed) = try single(rules: 24)
        let filter = try XCTUnwrap(WelcomeFixture.views(UDSegmentedView<ForwardKind?>.self, in: page).first)
        XCTAssertEqual(filter.options.map(\.label), ["全部 24"] + [(ForwardKind.local, "本地"), (.remote, "远程"), (.dynamic, "动态")].map { kind, title in
            "\(title) \(seed.rules.filter { $0.kind == kind }.count)"
        })
        let failed = seed.rules.filter { if case .error = seed.coordinator.status($0.id) { true } else { false } }.count
        XCTAssertGreaterThan(failed, 0)
        XCTAssertTrue(texts(page).contains("\(failed) 异常"))
        XCTAssertTrue(texts(page).contains("\(seed.rules.filter { seed.coordinator.status($0.id) == .active }.count) 活跃"))
    }

    func testSingleHostToggleTracksStatus() throws {
        let (page, window, seed) = try single(rules: 12)
        let rule = try XCTUnwrap(seed.rules.first { seed.coordinator.status($0.id) == .active })
        XCTAssertEqual(toggle("停止隧道「\(rule.name)」", in: page)?.isOn, true)
        seed.coordinator.setStatusForTesting(.inactive, for: rule.id)
        WelcomeFixture.settle(window)
        XCTAssertEqual(toggle("启动隧道「\(rule.name)」", in: page)?.isOn, false)
    }

    /// 出错的行变高，写出原因、给恢复按钮；恢复正常后收回去。
    func testFailedRowShowsItsReason() throws {
        let (page, window, seed) = try single(rules: 3)
        let rule = seed.rules[1]
        seed.coordinator.setStatusForTesting(.error(ForwardingError(kind: .conflict, message: "端口被占用")), for: rule.id)
        WelcomeFixture.settle(window)
        let row = try XCTUnwrap(WelcomeFixture.views(ForwardRow.self, in: page).first { texts($0).contains(rule.name) })
        XCTAssertEqual(row.frame.height, ForwardRow.errorHeight)
        XCTAssertTrue(texts(row).contains("\(rule.name) — 端口被占用"))
        XCTAssertTrue(WelcomeFixture.views(UDButtonView.self, in: row).contains { $0.title == "改端口" && !$0.isHiddenOrHasHiddenAncestor })
        seed.coordinator.setStatusForTesting(.inactive, for: rule.id)
        WelcomeFixture.settle(window)
        XCTAssertEqual(row.frame.height, ForwardRow.height)
    }

    func testSingleHostListReachesTheLastRule() throws {
        let (page, window, seed) = try single(rules: 200)
        try scrollToBottom(page, window)
        XCTAssertTrue(texts(page).contains(try XCTUnwrap(seed.rules.last).name))
        XCTAssertLessThan(WelcomeFixture.views(ForwardRow.self, in: page).count, 60, "只建看得见的行")
    }

    /// 各宽度下行里的东西不互相压住、不出界。
    func testRowsFitNarrowAndWideWindows() throws {
        for (width, isGlobal) in [(CGFloat(640), false), (1400, false), (680, true), (1400, true)] {
            let page: NSView
            if isGlobal {
                let global = try global(hosts: 3, rulesPerHost: 4)
                page = global.page
                global.window.setContentSize(NSSize(width: width, height: 560))
                WelcomeFixture.settle(global.window)
            } else {
                let single = try single(rules: 8)
                page = single.page
                single.window.setContentSize(NSSize(width: width, height: 560))
                WelcomeFixture.settle(single.window)
            }
            for row in WelcomeFixture.views(ForwardRow.self, in: page) where !row.isHiddenOrHasHiddenAncestor {
                let toggles = WelcomeFixture.views(UDToggleView.self, in: row).filter { !$0.isHiddenOrHasHiddenAncestor }
                for control in toggles {
                    let frame = control.convert(control.bounds, to: row)
                    XCTAssertTrue(row.bounds.contains(frame), "width=\(width) 开关出界")
                    XCTAssertGreaterThanOrEqual(frame.width, control.intrinsicContentSize.width - 0.5)
                }
                for label in WelcomeFixture.views(UDLabel.self, in: row) where !label.isHiddenOrHasHiddenAncestor && !label.text.isEmpty {
                    let frame = label.convert(label.bounds, to: row)
                    XCTAssertGreaterThanOrEqual(frame.minX, 0)
                    XCTAssertLessThanOrEqual(frame.maxX, row.bounds.width, "width=\(width) \(label.text)")
                }
            }
        }
    }
}
