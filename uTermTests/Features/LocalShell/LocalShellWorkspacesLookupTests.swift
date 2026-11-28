import XCTest
@testable import uTerm

/// 标签条「＋」菜单的目录列表：查目录在不在要碰文件系统（睡着的网络卷上会卡），
/// 凑够上限就不再往后查，界面用的那份在主线程外查。
@MainActor
final class LocalShellWorkspacesLookupTests: XCTestCase {
    private let suite = "uTerm.tests.local-shell-workspaces-lookup"

    override func setUp() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func test_existence_checks_stop_once_the_list_is_full() {
        let recent = (0..<20).map { "/dir\($0)" }
        var checked: [String] = []
        let entries = LocalShellWorkspaces.entries(open: [], recent: recent, home: "/home/me") { path in
            checked.append(path)
            return true
        }
        XCTAssertEqual(entries.count, LocalShellWorkspaces.listLimit)
        XCTAssertEqual(checked.count, LocalShellWorkspaces.listLimit, "凑够了就不再查后面的目录")
    }

    func test_off_main_lookup_matches_the_synchronous_list() async throws {
        let store = LocalShellWorkspaces(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        store.note("/usr/bin")
        store.note("/no/such/directory")
        store.note("/etc/hosts")   // 文件不是目录。
        let offMain = await store.listOffMain(open: ["/usr/lib"])
        XCTAssertEqual(offMain, store.list(open: ["/usr/lib"]))
        XCTAssertEqual(offMain, ["/usr/lib", "/usr/bin"])
    }
}
