import XCTest
@testable import uTerm

final class WelcomeSidebarLayoutTests: XCTestCase {
    func testGroupBuiltInRowsStartWithAllHosts() {
        let rows = WelcomeSidebarLayout.groupBuiltInRows(ungroupedCount: 0)

        XCTAssertEqual(rows.map(\.section), [.allHosts])
        XCTAssertEqual(rows.map(\.title), ["全部"])
    }

    func testUngroupedRowStaysAfterAllHosts() {
        let rows = WelcomeSidebarLayout.groupBuiltInRows(ungroupedCount: 2)

        XCTAssertEqual(rows.map(\.section), [.allHosts, .ungrouped])
        XCTAssertEqual(rows.map(\.title), ["全部", "未分组"])
    }

    func testProfileDropTargetsOnlyIncludeGroupsAndUngrouped() throws {
        let group = try XCTUnwrap(WelcomeSidebarProfileDropTarget(section: .group("prod")))
        XCTAssertEqual(group.groupName, "prod")

        let ungrouped = try XCTUnwrap(WelcomeSidebarProfileDropTarget(section: .ungrouped))
        XCTAssertNil(ungrouped.groupName)

        XCTAssertNil(WelcomeSidebarProfileDropTarget(section: .allHosts))
        XCTAssertNil(WelcomeSidebarProfileDropTarget(section: .pinned))
        XCTAssertNil(WelcomeSidebarProfileDropTarget(section: .recent))
    }

    /// 行的顺序就是 ⌘1…⌘9 的顺序，小标题写在每组第一行前面。
    @MainActor
    func testItemsFollowTheNavigationOrder() throws {
        let model = try WelcomeFixture.model(hosts: 20, groups: 2)
        let items = WelcomeSidebar.items(model, providers: nil)
        let rows = items.compactMap { if case .row(let row) = $0 { row } else { nil } }
        XCTAssertEqual(rows.map(\.target), model.navTargets())
        XCTAssertEqual(rows.prefix(9).map(\.hint), (1...min(9, rows.count)).map { "⌘\($0)" })
        XCTAssertEqual(rows.filter(\.isSelected).map(\.target), [.section(.allHosts)])
        let titles = items.compactMap { if case .header(let title, _) = $0 { title } else { nil } }
        XCTAssertEqual(titles, ["视图", "分组", "动作", "远程控制"], "没有 VPN 时不出「网络」")

        model.pane = .vpns
        guard case .row(let last)? = WelcomeSidebar.items(model, providers: nil).last else { return XCTFail("最后一项应是 VPN") }
        XCTAssertEqual(last.target, .vpns)
    }

    /// 搜索时没命中的分组变淡、点不动，「全部」一直能点。
    @MainActor
    func testGroupsWithoutHitsAreDimmed() throws {
        let model = try WelcomeFixture.model(hosts: 4, groups: 2)
        model.filter.query = "host-1-"
        let rows = WelcomeSidebar.items(model, providers: nil).compactMap { if case .row(let row) = $0 { row } else { nil } }
        XCTAssertEqual(rows.first { $0.target == .section(.group("group-0")) }?.isDimmed, true)
        XCTAssertEqual(rows.first { $0.target == .section(.group("group-1")) }?.isDimmed, false)
        XCTAssertEqual(rows.first { $0.target == .section(.allHosts) }?.isDimmed, false)
    }
}
