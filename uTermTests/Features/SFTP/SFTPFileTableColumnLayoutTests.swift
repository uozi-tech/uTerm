import XCTest
import UDesignKit
@testable import uTerm

@MainActor
final class SFTPFileTableColumnLayoutTests: XCTestCase {
    func testWideTableCapsNameColumnSoMetadataDoesNotDriftToFarEdge() {
        let widths = SFTPFileTableColumnWidths(containerWidth: 1_640)
        let name = widths.name
        let owner = widths.owner
        let permissions = widths.permissions
        let modified = widths.modified
        let size = widths.size
        let occupiedContentWidth = widths.occupiedContentWidth
        let availableContentWidth = 1_640 - SFTPFileTableColumnWidths.horizontalPadding * 2

        XCTAssertEqual(name, 720)
        XCTAssertEqual(owner, 112)
        XCTAssertEqual(permissions, 72)
        XCTAssertEqual(modified, 156)
        XCTAssertEqual(size, 84)
        XCTAssertLessThan(occupiedContentWidth, availableContentWidth)
    }

    func testRegularTableKeepsModifiedAndSizeColumnsReadable() {
        let widths = SFTPFileTableColumnWidths(containerWidth: 1_000)
        let owner = widths.owner
        let permissions = widths.permissions
        let modified = widths.modified
        let size = widths.size
        let name = widths.name

        XCTAssertEqual(owner, 112)
        XCTAssertEqual(permissions, 72)
        XCTAssertEqual(modified, 156)
        XCTAssertEqual(size, 84)
        XCTAssertGreaterThanOrEqual(name, 240)
    }

    func testNarrowTableCompressesMetadataBeforeDroppingBelowMinimumNameWidth() {
        let widths = SFTPFileTableColumnWidths(containerWidth: 720)
        let name = widths.name
        let owner = widths.owner
        let modified = widths.modified
        let occupiedContentWidth = widths.occupiedContentWidth
        let availableContentWidth = 720 - SFTPFileTableColumnWidths.horizontalPadding * 2

        XCTAssertGreaterThanOrEqual(name, 240)
        XCTAssertLessThan(owner, 112)
        XCTAssertLessThan(modified, 156)
        XCTAssertLessThanOrEqual(occupiedContentWidth, availableContentWidth)
    }

    /// 窗口最小 900、检视器最宽 460 时表格只剩约 420pt；列宽之和超出的话，行底色会画到检视器那一栏上。
    func testColumnsNeverExceedTableWidth() {
        for hasOwners in [true, false] {
            for container in stride(from: CGFloat(420), through: 1_700, by: 1) {
                let widths = SFTPFileTableColumnWidths(containerWidth: container, hasOwners: hasOwners)
                let available = container - SFTPFileTableColumnWidths.horizontalPadding * 2
                XCTAssertLessThanOrEqual(widths.occupiedContentWidth, available + 0.01,
                                         "表宽 \(container)，有所有者 \(hasOwners)")
                XCTAssertGreaterThanOrEqual(widths.name, 110, "表宽 \(container)")
            }
        }
    }

    /// 900 宽的窗口配默认检视器：先让出权限列，所有者留着。
    func testMinimumWindowDropsPermissionsBeforeOwner() {
        let widths = SFTPFileTableColumnWidths(containerWidth: 583)
        XCTAssertFalse(widths.showsPermissions)
        XCTAssertTrue(widths.showsOwner)
    }

    /// 服务器不给属主（SFTPGo 的对象存储等）：不占一列，宽度让给文件名。
    func testOwnerColumnHiddenWhenServerReportsNone() {
        let widths = SFTPFileTableColumnWidths(containerWidth: 583, hasOwners: false)
        XCTAssertFalse(widths.showsOwner)
        XCTAssertTrue(widths.showsPermissions)
        XCTAssertGreaterThan(widths.name, 200)
    }

    func testUnknownOwnerShowsPlaceholder() {
        let unknown = RemoteEntry(name: "a", posixPermissions: 0o100644, size: 1, modifiedAt: nil)
        XCTAssertFalse(unknown.hasOwnerInfo)
        XCTAssertEqual(unknown.ownerDisplayText, UFormat.placeholder)

        let numeric = RemoteEntry(name: "a", posixPermissions: 0o100644, size: 1, modifiedAt: nil, uid: 0, gid: 20)
        XCTAssertTrue(numeric.hasOwnerInfo)
        XCTAssertEqual(numeric.ownerDisplayText, "0 · 20")
    }

    /// 列表得到焦点时不画系统的焦点环：选中行的底色已经说明了位置。
    func testListDrawsNoFocusRing() {
        func tables(in view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        let page = SFTPBrowserPage(model: FileBrowserModel(), externalOpen: nil, openWorkspace: nil, openTerminal: nil)
        let found = tables(in: page)
        XCTAssertFalse(found.isEmpty)
        for table in found { XCTAssertEqual(table.focusRingType, .none) }
    }
}
