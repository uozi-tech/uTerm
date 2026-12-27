import AppKit
import XCTest
@testable import uTerm

/// 远端条目拖到列表上时落在哪一行、收不收：只有文件夹和 `..` 收，文件行和空白处不收。
@MainActor
final class RemoteRowDropTargetingTests: XCTestCase {
    private func entry(_ name: String, directory: Bool) -> RemoteEntry {
        RemoteEntry(name: name, posixPermissions: directory ? 0o040755 : 0o100644, size: directory ? nil : 10, modifiedAt: nil)
    }

    private func list(_ style: FileListView.Style, showsParent: Bool) -> FileListView {
        let list = FileListView(style: style)
        list.show([entry("docs", directory: true), entry("a.txt", directory: false), entry("build", directory: true)], showsParent: showsParent)
        _ = WelcomeFixture.mount(list, size: NSSize(width: 700, height: 400), self)
        return list
    }

    private func point(_ list: FileListView, row: Int) -> NSPoint {
        let table = list.table.documentView as! NSTableView
        return table.convert(NSPoint(x: 80, y: CGFloat(row) * list.style.rowHeight + list.style.rowHeight / 2), to: nil)
    }

    func testOnlyDirectoriesAndTheParentRowAccept() {
        for style in [FileListView.Style.table, .sidebar] {
            let list = list(style, showsParent: true)
            let targets = (0..<5).map { list.directory(atWindowPoint: point(list, row: $0), in: "/home/me") }
            XCTAssertEqual(targets, ["/home", "/home/me/docs", nil, "/home/me/build", nil], "`..`、文件夹、文件、文件夹、最后一行下面")
        }
    }

    func testRootHasNoParentRow() {
        let list = list(.table, showsParent: false)
        XCTAssertEqual(list.directory(atWindowPoint: point(list, row: 0), in: "/"), "/docs")
        XCTAssertNil(list.directory(atWindowPoint: point(list, row: 1), in: "/"))
    }

    /// 滚出视口的行不算：指针在列头上时，底下压着的那一行不能收。
    func testPointOutsideTheVisibleRowsIsNotARow() {
        let list = list(.table, showsParent: true)
        let header = list.convert(NSPoint(x: 80, y: list.bounds.height - 10), to: nil)
        XCTAssertNil(list.directory(atWindowPoint: header, in: "/home/me"))
    }
}
