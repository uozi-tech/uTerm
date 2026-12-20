import Darwin
import XCTest
@testable import uTerm

/// `HolderProbe.exchangeHello` 的兜底：holder 不回话时 3 秒后放弃（不能把清点挂住），对端关了马上放弃。
final class HolderProbeTimeoutTests: XCTestCase {
    private var peerFDs: [Int32] = []

    override func tearDown() {
        peerFDs.forEach { Darwin.close($0) }
        peerFDs = []
        super.tearDown()
    }

    private func makeConnection() throws -> (HolderConnection, peer: Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        peerFDs.append(fds[1])
        return (HolderConnection(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)), fds[1])
    }

    func testSilentHolderTimesOutAfterThreeSeconds() async throws {
        let (connection, _) = try makeConnection()
        let started = ContinuousClock.now
        let reply = await HolderProbe.exchangeHello(connection)
        let elapsed = ContinuousClock.now - started
        connection.close()
        XCTAssertNil(reply)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(2_900))
        XCTAssertLessThan(elapsed, .seconds(6))
    }

    func testClosedPeerGivesUpImmediately() async throws {
        let (connection, peer) = try makeConnection()
        Darwin.close(peer)
        peerFDs.removeAll { $0 == peer }
        let started = ContinuousClock.now
        let reply = await HolderProbe.exchangeHello(connection)
        let elapsed = ContinuousClock.now - started
        connection.close()
        XCTAssertNil(reply)
        XCTAssertLessThan(elapsed, .seconds(2))
    }
}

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
