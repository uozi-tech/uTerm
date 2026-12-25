import AppKit
import XCTest
@testable import uTerm

@MainActor
final class RemoteRowSelectionTests: XCTestCase {
    private func entry(_ name: String) -> RemoteEntry {
        RemoteEntry(name: name, posixPermissions: 0o100644, size: 1, modifiedAt: nil)
    }

    func testCommandClickAddsAndRemoves() {
        var selection = RemoteRowSelection()
        XCTAssertTrue(selection.press("a", modifiers: []))
        XCTAssertFalse(selection.press("b", modifiers: .command))
        XCTAssertEqual(selection.ids, ["a", "b"])
        XCTAssertNil(selection.single)
        XCTAssertFalse(selection.press("a", modifiers: .command))
        XCTAssertEqual(selection.single, "b")
        XCTAssertTrue(selection.press("c", modifiers: []))
        XCTAssertEqual(selection.ids, ["c"])
    }

    /// `..` 不能混进多选，否则会跟着被删除 / 下载。
    func testParentRowNeverJoinsMultipleSelection() {
        var selection = RemoteRowSelection()
        selection.select(RemoteRowSelection.parentRowID)
        selection.toggle("a")
        XCTAssertEqual(selection.ids, ["a"])
    }

    func testDeselectDropsDeletedEntries() {
        var selection = RemoteRowSelection()
        selection.select("a")
        selection.toggle("b")
        selection.deselect([entry("a")])
        XCTAssertEqual(selection.ids, ["b"])
    }

    func testMenuTargets() {
        let entries = ["a", "b", "c"].map(entry)
        var selection = RemoteRowSelection()
        selection.select("c")
        selection.toggle("a")
        XCTAssertEqual(selection.targets(for: entries[2], in: entries).map(\.name), ["a", "c"], "按列表顺序")
        XCTAssertEqual(selection.targets(for: entries[1], in: entries).map(\.name), ["b"], "没选中的行只作用于自己")
    }
}
