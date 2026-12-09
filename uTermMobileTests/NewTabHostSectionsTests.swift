import XCTest
@testable import uTermMobile

/// 工作区「+」弹出的新建终端 / 浏览文件选择框：主机按分组列出，组序、组名、计数同主机页。
@MainActor
final class NewTabHostSectionsTests: XCTestCase {
    private func host(_ name: String, group: String?, sftpOnly: Bool = false) -> ServerProfile {
        let host = ServerProfile()
        host.name = name
        host.host = "10.0.0.1"
        host.group = group
        host.sftpOnly = sftpOnly
        return host
    }

    private func titles(_ sections: [(name: String, hosts: [ServerProfile])]) -> [String] {
        sections.map { ServerGrouping.sectionTitle($0.name, count: $0.hosts.count) }
    }

    func testGroupsInFirstAppearanceOrderWithCounts() {
        let all = [
            host("uozi", group: "阿里"),
            host("rainyun-sz", group: "VPS"),
            host("uozi-sztu", group: "阿里"),
            host("home", group: nil),
            host("cubecloud-hk", group: "VPS"),
            host("nas", group: ""),
        ]
        let sections = WorkspaceScreen.newTabSections(all, kind: .terminal)
        XCTAssertEqual(titles(sections), ["阿里 · 2", "VPS · 2", "\(ServerGrouping.ungroupedLabel) · 2"])
        XCTAssertEqual(sections.map { $0.hosts.map(\.name) },
                       [["uozi", "uozi-sztu"], ["rainyun-sz", "cubecloud-hk"], ["home", "nas"]])
    }

    /// 和主机页同一份分组：段名、段序、段内顺序逐一相同（终端选择框只少了只开文件的主机）。
    func testMatchesHostsScreenGrouping() {
        let all = [host("a", group: "x"), host("b", group: nil), host("c", group: "y"), host("d", group: "x")]
        let picker = WorkspaceScreen.newTabSections(all, kind: .sftp)
        let screen = ServerGrouping.grouped(all.uniquedByID())
        XCTAssertEqual(picker.map(\.name), screen.map(\.name))
        XCTAssertEqual(picker.map { $0.hosts.map(\.id) }, screen.map { $0.hosts.map(\.id) })
    }

    func testTerminalSkipsFileOnlyHostsAndDropsEmptiedGroups() {
        let all = [host("web", group: "生产"), host("files", group: "存储", sftpOnly: true)]
        XCTAssertEqual(titles(WorkspaceScreen.newTabSections(all, kind: .terminal)), ["生产 · 1"])
        XCTAssertEqual(titles(WorkspaceScreen.newTabSections(all, kind: .sftp)), ["生产 · 1", "存储 · 1"])
    }

    func testDuplicateIDsListedOnce() {
        let original = host("db", group: "生产")
        let copy = host("db", group: "生产")
        copy.id = original.id
        let sections = WorkspaceScreen.newTabSections([original, copy], kind: .terminal)
        XCTAssertEqual(titles(sections), ["生产 · 1"])
    }

    func testNoHostsNoSections() {
        XCTAssertTrue(WorkspaceScreen.newTabSections([], kind: .terminal).isEmpty)
    }
}
