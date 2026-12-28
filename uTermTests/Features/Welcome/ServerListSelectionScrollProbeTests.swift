import AppKit
import XCTest
@testable import uTerm

/// 键盘换选中行：选中的那一行滚进可视区，两千台也一样快。
@MainActor
final class ServerListSelectionScrollProbeTests: XCTestCase {
    private func visibleRows(_ list: ServerList) throws -> NSRange {
        let table = try XCTUnwrap(list.table.documentView as? NSTableView)
        return table.rows(in: table.visibleRect)
    }

    func testSelectedRowScrollsIntoView() throws {
        let model = try WelcomeFixture.model(hosts: 2000, groups: 60)
        let list = ServerList(model: model)
        let window = WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self)
        let hosts = model.visibleHosts
        for target in [hosts.count - 1, 0, 700, 701, 1300] {
            model.selectedID = hosts[target].id
            WelcomeFixture.settle(window)
            XCTAssertTrue(try visibleRows(list).contains(target), "第 \(target) 行要在可视区里")
            XCTAssertEqual(WelcomeFixture.views(ServerRow.self, in: list).filter { $0.isAccessibilitySelected() }.count, 1, "只有一行是选中的")
        }
    }

    /// 已经看得见的不滚：点一下可视区里的行，列表不能跳。
    func testVisibleRowDoesNotScroll() throws {
        let model = try WelcomeFixture.model(hosts: 200)
        let list = ServerList(model: model)
        let window = WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self)
        let before = list.table.contentView.bounds.origin
        model.selectedID = model.visibleHosts[3].id
        WelcomeFixture.settle(window)
        XCTAssertEqual(list.table.contentView.bounds.origin, before)
    }

    /// 数量级护栏：按住 ↓ 不放，一步不能到 100ms。
    func testSteppingThroughTwoThousandHostsStaysResponsive() throws {
        let model = try WelcomeFixture.model(hosts: 2000, groups: 60)
        let list = ServerList(model: model)
        let window = WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self)
        let hosts = model.visibleHosts
        var steps: [Double] = []
        for index in 0..<60 {
            let start = CFAbsoluteTimeGetCurrent()
            model.selectedID = hosts[index * 7].id
            RunLoop.current.run(mode: .default, before: Date())
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            steps.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        let p50 = ProbeMetrics.percentile(steps, 0.5)
        print(String(format: "[server-list] step p50=%.2fms max=%.2fms", p50, steps.max() ?? 0))
        XCTAssertLessThan(p50, 100)
    }
}
