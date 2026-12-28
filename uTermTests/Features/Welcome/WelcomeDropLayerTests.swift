import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 欢迎窗口的拖放：主机列表拖动排序、把主机拖进分组、分组排序、拖 SSH 配置进来导入。
/// 整个窗口不能有 SwiftUI 的 `.onDrop`（收下之后要再过约 300ms 才结束拖动）。套路见 `DropLayerTesting`。
@MainActor
final class WelcomeDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    // MARK: 主机列表

    func testDraggingOverAnotherRowReordersOnlyInsideAGroup() throws {
        let hosts = WelcomeServerListCostTests.makeProfiles(count: 4, groups: 1)
        let model = try WelcomeFixture.model(hosts: hosts, groups: ["group-0"])
        let list = ServerList(model: model)
        let window = WelcomeFixture.mount(list, size: NSSize(width: 800, height: 500), self)
        list.table.draggingRowForTests = 0
        list.table.dragForTests(overRow: 2)
        XCTAssertEqual(model.visibleHosts.map(\.id), hosts.map(\.id), "看「全部」时不能排序")

        model.select(.section(.group("group-0")))
        WelcomeFixture.settle(window)
        list.table.draggingRowForTests = 0
        list.table.dragForTests(overRow: 2)
        XCTAssertEqual(model.visibleHosts.map(\.name), [hosts[1], hosts[2], hosts[0], hosts[3]].map(\.name), "经过哪行就换到哪行")
        XCTAssertEqual(model.selectedID, hosts[0].id)
        list.table.dragForTests(overRow: 3)
        XCTAssertEqual(model.visibleHosts.last?.id, hosts[0].id, "接着往下拖，拖的还是同一台")

        model.filter.query = "host"
        XCTAssertFalse(model.canReorderHosts, "搜索时不能排序")
    }

    // MARK: 侧栏

    private func sidebar() throws -> (model: WelcomeModel, sidebar: WelcomeSidebar, window: NSWindow, hosts: [ServerProfile]) {
        let hosts = WelcomeServerListCostTests.makeProfiles(count: 3, groups: 0)
        hosts[0].group = "alpha"
        hosts[1].group = "beta"
        let model = try WelcomeFixture.model(hosts: hosts, groups: ["alpha", "beta"])
        let sidebar = WelcomeSidebar(model: model, providers: nil)
        return (model, sidebar, WelcomeFixture.mount(sidebar, size: NSSize(width: 224, height: 620), self), hosts)
    }

    private func row(_ section: NavSection, in sidebar: WelcomeSidebar) throws -> WelcomeSidebar.RowView {
        try XCTUnwrap(WelcomeFixture.views(WelcomeSidebar.RowView.self, in: sidebar).first { $0.row?.target == .section(section) })
    }

    func testDroppingAHostMovesItIntoTheGroup() throws {
        let (model, sidebar, window, hosts) = try sidebar()
        model.select(.section(.allHosts))
        let payload = T.pasteboard(self, items: [WelcomeDragPayload.hostItem(hosts[2].id)])
        let beta = try row(.group("beta"), in: sidebar)
        XCTAssertEqual(T.drop(in: window, at: T.point(in: beta), pasteboard: payload, expecting: beta), .init(operation: .move, accepted: true))
        XCTAssertEqual(hosts[2].group, "beta")
        XCTAssertEqual(model.currentTarget, .section(.allHosts), "拖完还看着原来那一组")

        WelcomeFixture.settle(window)
        let back = T.pasteboard(self, items: [WelcomeDragPayload.hostItem(hosts[0].id)])
        // 三台都进了分组，「未分组」那一行就没有了；先放一台出来。
        model.moveHost(hosts[1].id, toGroup: nil)
        WelcomeFixture.settle(window)
        let ungrouped = try row(.ungrouped, in: sidebar)
        XCTAssertEqual(T.drop(in: window, at: T.point(in: ungrouped), pasteboard: back, expecting: ungrouped)?.accepted, true)
        XCTAssertNil(hosts[0].group, "拖到「未分组」= 移出分组")
    }

    func testOnlyHostsAndGroupsOfThisSidebarAreAccepted() throws {
        let (model, sidebar, window, _) = try sidebar()
        let alpha = try row(.group("alpha"), in: sidebar), beta = try row(.group("beta"), in: sidebar)
        let group = T.pasteboard(self, items: [WelcomeDragPayload.groupItem()])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: alpha), pasteboard: group, expecting: alpha), .init(operation: [], accepted: false),
                       "没有在拖的分组：不是这个侧栏起的")

        sidebar.draggingGroupForTests = model.sortedGroups[0].persistentModelID
        XCTAssertEqual(T.drop(in: window, at: T.point(in: beta), pasteboard: group, expecting: beta), .init(operation: .move, accepted: true))
        XCTAssertEqual(model.sortedGroups.map(\.name), ["beta", "alpha"], "经过另一组就换位")
        WelcomeFixture.settle(window)
        XCTAssertEqual(beta.row?.target, .section(.group("alpha")), "行不重建，只换内容")

        let text = T.pasteboard(self, objects: ["一段文字" as NSString])
        XCTAssertNil(T.drop(in: window, at: T.point(in: alpha), pasteboard: text, expecting: alpha), "别的 App 拖来的文字不接")
    }

    // MARK: 整个窗口

    func testWelcomeWindowHasNoSwiftUIDropTargetsAndTakesSSHConfigFiles() throws {
        let session = try UICatalogStage().session()
        let welcome = session.wrap(WelcomeView(startupBehaviorGate: StartupBehaviorGate()))
        let (window, host) = T.host(welcome, size: NSSize(width: 1120, height: 720))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let config = try XCTUnwrap(T.layers(accepting: [.fileURL], in: host).first, "整个窗口一个收文件的落点")
        XCTAssertEqual(config.convert(config.bounds, to: nil).size, host.bounds.size, "落点铺满整个窗口")

        // 拖进一份 SSH 配置：落在没有别的落点的地方（侧栏底部）由它接。配置里不写 Host，
        // 收下之后解析不出主机、不打开导入向导（测试宿主里不开窗口），只看落点接没接。
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config")
        try Data("# 没有主机\n".utf8).write(to: file)
        let pasteboard = T.pasteboard(self, objects: [file as NSURL])
        let corner = config.convert(NSPoint(x: 20, y: config.bounds.height - 12), to: nil)
        XCTAssertTrue(AppKitDropProbe.destination(in: window, at: corner, pasteboard: pasteboard) === config)
        XCTAssertEqual(T.drop(in: window, at: corner, pasteboard: pasteboard),
                       .init(operation: .copy, accepted: true), "和 `.onDrop(of:isTargeted:perform:)` 一样：.copy、收下")
    }
}
