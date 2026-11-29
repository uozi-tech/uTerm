import XCTest
@testable import uTerm

/// 终端窗口「＋」菜单里主机的排法：少的平铺，多了按分组收进子菜单。
final class TerminalNewTabMenuLayoutTests: XCTestCase {
    private typealias Host = TerminalNewTabMenuLayout.Host

    private func host(_ name: String, group: String? = nil, pinned: Bool = false, sftpOnly: Bool = false) -> Host {
        Host(id: UUID(), name: name, group: group, isPinned: pinned, sftpOnly: sftpOnly)
    }

    func testFewHostsAreListedFlatWithPinnedFirst() {
        let a = host("b-host"), b = host("a-host", group: "prod"), c = host("z-host", pinned: true)
        let sftp = host("files", sftpOnly: true)
        let layout = TerminalNewTabMenuLayout(hosts: [a, b, c, sftp])
        XCTAssertEqual(layout.topLevel, [c.id, b.id, a.id], "置顶在前，其余按名称；仅 SFTP 的不列")
        XCTAssertTrue(layout.groups.isEmpty)
    }

    func testManyHostsAreGroupedIntoSubmenus() {
        let pinned = host("rainyun-sz", group: "cn", pinned: true)
        let prod = (1...4).map { host("prod-\($0)", group: "prod") }
        let cn = [host("uozi-sz", group: "cn"), host("uozi-hk", group: " cn ")]
        let loose = (1...5).map { host("mac-0\($0)") }
        let layout = TerminalNewTabMenuLayout(hosts: loose + prod + cn + [pinned])
        XCTAssertEqual(layout.topLevel, [pinned.id], "置顶的留在第一层")
        XCTAssertEqual(layout.groups.map(\.name), ["cn", "prod", nil], "分组按名称，未分组在最后；名字两端的空白不算")
        XCTAssertEqual(layout.groups[0].hostIDs, [cn[1].id, cn[0].id])
        XCTAssertEqual(layout.groups[1].hostIDs, prod.map(\.id))
        XCTAssertEqual(layout.groups[2].hostIDs, loose.map(\.id))
    }

    func testManyUngroupedHostsGoIntoOneSubmenu() {
        let loose = (1...12).map { host(String(format: "host-%02d", $0)) }
        let layout = TerminalNewTabMenuLayout(hosts: loose.reversed())
        XCTAssertTrue(layout.topLevel.isEmpty)
        XCTAssertEqual(layout.groups, [.init(name: nil, hostIDs: loose.map(\.id))])
    }
}
