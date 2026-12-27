import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import XCTest
@testable import uTerm

/// 「单击即选中、双击即打开」三处列表的行为闸门：第一下按下就选中，不等系统的双击间隔；第二下打开。
/// 早先用两个 SwiftUI 手势互相消歧，点一行要 390~510ms 才高亮（用户报的就是这个）。
@MainActor
final class ClickSelectActivateTests: XCTestCase {

    // MARK: - 落点换算（纯算术）

    func testUniformRowHitMapsYToRowIndex() {
        // 10 行 × 20pt。
        XCTAssertEqual(UniformRowHit.index(atY: 0, containerHeight: 200, rowCount: 10), 0)
        XCTAssertEqual(UniformRowHit.index(atY: 19.9, containerHeight: 200, rowCount: 10), 0)
        XCTAssertEqual(UniformRowHit.index(atY: 20, containerHeight: 200, rowCount: 10), 1)
        XCTAssertEqual(UniformRowHit.index(atY: 199.9, containerHeight: 200, rowCount: 10), 9)
        // 容器外 / 退化输入一律 nil，绝不越界。
        XCTAssertNil(UniformRowHit.index(atY: -1, containerHeight: 200, rowCount: 10))
        XCTAssertNil(UniformRowHit.index(atY: 200, containerHeight: 200, rowCount: 10))
        XCTAssertNil(UniformRowHit.index(atY: 10, containerHeight: 200, rowCount: 0))
        XCTAssertNil(UniformRowHit.index(atY: 10, containerHeight: 0, rowCount: 10))
    }

    // MARK: - ① 欢迎页服务器列表

    private func serverList() throws -> (model: WelcomeModel, rows: [ServerRow], opened: () -> [String]) {
        final class Log { var opened: [String] = [] }
        let log = Log(), model = try WelcomeFixture.model(hosts: 40, groups: 2)
        let list = ServerList(model: model) { action, host in if action == .connect { log.opened.append(host.name) } }
        _ = WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self)
        return (model, WelcomeFixture.rows(in: list), { log.opened })
    }

    private func press(_ row: ServerRow, clickCount: Int) throws {
        NSApp.sendEvent(try WelcomeFixture.mouse(.leftMouseDown, row, clickCount: clickCount))
        NSApp.sendEvent(try WelcomeFixture.mouse(.leftMouseUp, row, clickCount: clickCount))
    }

    /// 按下即选中：`sendEvent` 一返回就已经是那一行，不等系统的双击间隔。
    func testWelcomeRowSelectsSynchronouslyOnMouseDown() throws {
        let (model, rows, opened) = try serverList()
        let hosts = model.visibleHosts
        XCTAssertNotEqual(model.selectedID, hosts[3].id)
        NSApp.sendEvent(try WelcomeFixture.mouse(.leftMouseDown, rows[3]))
        XCTAssertEqual(model.selectedID, hosts[3].id)
        XCTAssertEqual(opened(), [], "单击不能连接")
    }

    /// 第二下才连接，且只连一次；三连击不再重复（对齐 Finder）。
    func testWelcomeRowDoubleClickConnectsExactlyOnce() throws {
        let (model, rows, opened) = try serverList()
        let host = model.visibleHosts[5]
        for count in 1...3 {
            try press(rows[5], clickCount: count)
            XCTAssertEqual(opened(), count == 1 ? [] : [host.name])
        }
        XCTAssertEqual(model.selectedID, host.id)
    }

    // MARK: - ② 文件列表

    private final class FileLog {
        var activated: [String] = []
        var previewed: [String] = []
        var wentUp = 0
    }

    private func fileList(_ style: FileListView.Style, count: Int = 60, showsParent: Bool = true) -> (list: FileListView, log: FileLog) {
        let list = FileListView(style: style), log = FileLog()
        list.onActivate = { log.activated.append($0.name) }
        list.onPreview = { log.previewed.append($0.name) }
        list.onUp = { log.wentUp += 1 }
        list.show(FileBrowserProbeFixture.entries(count), showsParent: showsParent)
        _ = WelcomeFixture.mount(list, size: NSSize(width: 1000, height: 780), self)
        return (list, log)
    }

    private func press(_ list: FileListView, _ id: RemoteEntry.ID, clickCount: Int = 1, _ modifiers: NSEvent.ModifierFlags = []) throws {
        let row = try XCTUnwrap(WelcomeFixture.views(FileRowView.self, in: list).first { $0.row?.id == id })
        let point = DropLayerTesting.point(in: row)
        // 直接交给这一行：⌃ 点按走 `NSApp` 会真的弹出右键菜单，卡在菜单的事件循环里。
        row.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: modifiers, timestamp: 0,
                                                             windowNumber: row.window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                                                             clickCount: clickCount, pressure: 1)))
    }

    func testFileTableSelectsOnFirstClickAndActivatesOnSecond() throws {
        let (list, log) = fileList(.table)
        let entries = FileBrowserProbeFixture.entries(60)
        try press(list, entries[2].id)
        XCTAssertEqual(list.selection.single, entries[2].id, "第一下按下就选中")
        XCTAssertEqual(log.activated, [], "单击不能打开")
        try press(list, entries[2].id, clickCount: 2)
        XCTAssertEqual(log.activated, [entries[2].name])
        // `..` 在表格里点一下就上一级，第二下不再重复，也不打开别的。
        try press(list, RemoteRowSelection.parentRowID)
        try press(list, RemoteRowSelection.parentRowID, clickCount: 2)
        XCTAssertEqual(log.wentUp, 1)
        XCTAssertEqual(log.activated, [entries[2].name])
    }

    /// ⌘ 点按加选 / 取消，连点不当双击；⌃ 点按保住多选；再普通单击收回成一行。
    func testCommandClickTogglesRows() throws {
        let (list, log) = fileList(.table)
        let entries = FileBrowserProbeFixture.entries(60)
        try press(list, entries[1].id)
        try press(list, entries[4].id, .command)
        XCTAssertEqual(list.selection.ids, [entries[1].id, entries[4].id])
        try press(list, entries[4].id, clickCount: 2, .command)
        XCTAssertEqual(list.selection.ids, [entries[1].id], "⌘ 连点同一行 = 再取消")
        XCTAssertEqual(log.activated, [])
        try press(list, entries[3].id, .command)
        try press(list, entries[3].id, .control)
        XCTAssertEqual(list.selection.ids.count, 2, "⌃ 点按出右键菜单，不能拆散多选")
        try press(list, entries[3].id)
        XCTAssertEqual(list.selection.ids, [entries[3].id])
    }

    /// 第一下就换了目录时，第二下落在新列表的另一行上：不能顺手把它打开。
    func testSecondClickIgnoresARowTheFirstClickNeverSelected() throws {
        for style in [FileListView.Style.table, .sidebar] {
            let (list, log) = fileList(style, showsParent: false)
            try press(list, FileBrowserProbeFixture.entries(1)[0].id, clickCount: 2)
            XCTAssertEqual(log.activated, [])
            XCTAssertNil(list.selection.single)
        }
    }

    /// 侧栏：单击文件先预览、双击正式打开；文件夹单击只选中；`..` 双击才上一级。
    func testSidebarPreviewsOnFirstClickAndOpensOnSecond() throws {
        let (list, log) = fileList(.sidebar, count: 20)
        let entries = FileBrowserProbeFixture.entries(20)
        let file = try XCTUnwrap(entries.first { !$0.isDirectory }), folder = try XCTUnwrap(entries.first(where: \.isDirectory))
        try press(list, file.id)
        XCTAssertEqual(log.previewed, [file.name])
        try press(list, file.id, .command)
        try press(list, file.id, .command)
        XCTAssertEqual(log.previewed, [file.name], "⌘ 点按只改选中")
        try press(list, file.id, clickCount: 2)
        XCTAssertEqual(log.activated, [file.name])
        try press(list, folder.id)
        XCTAssertEqual(log.previewed, [file.name], "文件夹单击只选中")
        try press(list, RemoteRowSelection.parentRowID)
        XCTAssertEqual(log.wentUp, 0)
        try press(list, RemoteRowSelection.parentRowID, clickCount: 2)
        XCTAssertEqual(log.wentUp, 1)
    }

    func testReturnAndArrowKeys() throws {
        let (list, log) = fileList(.sidebar, count: 5)
        let entries = FileBrowserProbeFixture.entries(5)
        list.keyDown(with: try WelcomeFixture.key(125))
        XCTAssertEqual(list.selection.single, entries[0].id, "没有选中时 ↓ 选第一项")
        list.keyDown(with: try WelcomeFixture.key(126))
        XCTAssertEqual(list.selection.single, entries[0].id, "到头不回绕，也不落到 `..`")
        list.keyDown(with: try WelcomeFixture.key(36))
        XCTAssertEqual(log.activated, [entries[0].name])
    }

    /// 「这里只有隐藏文件」的提示盖在列表上，不能挡住 `..` 行。
    func testEmptyHintDoesNotBlockTheParentRow() async throws {
        let sftp = MockSFTP(tree: ["/srv": [RemoteEntry(name: ".env", posixPermissions: 0o100644, size: 1, modifiedAt: nil)]])
        let model = FileBrowserModel(testProvider: sftp, startPath: "/srv", sortOptions: RemoteEntrySortOptions(showHidden: false), resolvesOwnerNames: false)
        await model.refresh()
        let page = SFTPBrowserPage(model: model, externalOpen: nil, openWorkspace: nil, openTerminal: nil)
        let window = WelcomeFixture.mount(page, size: NSSize(width: 1000, height: 640), self)
        XCTAssertEqual(page.emptyReason, .onlyHidden)
        let parent = try XCTUnwrap(WelcomeFixture.views(FileRowView.self, in: page).first)
        let hit = window.contentView?.hitTest(DropLayerTesting.point(in: parent))
        XCTAssertTrue(hit === parent)
    }
}
