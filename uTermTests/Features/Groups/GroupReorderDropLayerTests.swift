import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 分组管理窗口里拖动分组排序：落点是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`（松手后要多等约 300ms
/// 才结束拖动，被拖的那一行停在原地）。套路见 `DropLayerTesting`。
@MainActor
final class GroupReorderDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    private func groups(in session: UICatalogStage.Session, _ names: [String]) throws -> [ServerGroup] {
        let groups = names.enumerated().map { index, name in
            ServerGroup(name: name, colorHex: ServerGroup.palette[index % ServerGroup.palette.count], sortOrder: index)
        }
        groups.forEach(session.context.insert)
        try session.context.save()
        return groups
    }

    func testGroupsManagerHasNoSwiftUIDropTargets() throws {
        let session = try UICatalogStage().session(hosts: false)
        _ = try groups(in: session, ["alpha", "beta", "gamma"])
        let (window, host) = T.host(session.wrap(GroupsManagerView()), size: NSSize(width: 760, height: 520))
        defer { T.close(window) }
        T.assertNoSwiftUIDropTargets(in: host)
    }

    /// 拖着一行经过别的行：进入就挪过去，不能当落点的（「未分组」）不动，松手后不再认。
    func testDraggingARowMovesItAsSoonAsItEntersAnother() throws {
        final class Cell: NSView {}
        var order = ["alpha", "beta", "gamma", "未分组"], moves: [String] = []
        let table = ListTable<String, Cell>(rowHeight: 30, make: { Cell() }, configure: { _, _ in })
        table.onReorder = { from, to in
            moves.append("\(order[from])→\(to)")
            order.insert(order.remove(at: from), at: to)
            table.show(order)
        }
        table.canReorderTo = { $0 < 3 }
        table.show(order)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = table
        defer { window.close() }
        table.layoutSubtreeIfNeeded()

        table.draggingRowForTests = 0
        for (row, expected) in [(0, []), (1, ["alpha→1"]), (2, ["alpha→1", "alpha→2"]), (3, ["alpha→1", "alpha→2"])] {
            table.dragForTests(overRow: row)
            XCTAssertEqual(moves, expected, "经过第 \(row) 行")
        }
        XCTAssertEqual(order, ["beta", "gamma", "alpha", "未分组"])
        table.draggingRowForTests = nil
        table.dragForTests(overRow: 0)
        XCTAssertEqual(moves.count, 2)
    }
}
