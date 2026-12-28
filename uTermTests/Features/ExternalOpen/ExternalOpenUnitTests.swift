import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// 「打开方式」菜单：候选展开时才列，「其他…」总在最后、和应用隔开。
@MainActor
final class OpenWithMenuTests: XCTestCase {
    func testChoicesAreListedWhenOpenedAndOtherComesLast() throws {
        var chosen: [ExternalOpenCoordinator.Route] = []
        let choices = FileMenus.OpenWithMenu(path: "/srv/readme.txt") { chosen.append($0) }
        let menu = choices.menu
        XCTAssertTrue(menu.items.isEmpty)
        choices.menuNeedsUpdate(menu)
        choices.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.filter { $0.title == "其他…" }.count, 1, "重新打开不会越攒越多")
        let last = try XCTUnwrap(menu.items.last)
        XCTAssertEqual(last.title, "其他…")
        XCTAssertTrue(menu.items.dropLast().last?.isSeparatorItem == true)
        _ = last.target?.perform(try XCTUnwrap(last.action))
        XCTAssertEqual(chosen, [.chooseApplication])
    }
}

final class SQLiteFileDetectorTests: XCTestCase {
    func testCandidateByExtensionIgnoresCase() {
        for path in ["/root/cert.db", "/a/b.SQLite", "/x.sqlite3", "/x.db3", "/x.s3db", "/x.sl3"] {
            XCTAssertTrue(SQLiteFileDetector.isCandidate(path: path), path)
        }
        for path in ["/etc/nginx.conf", "/x.db-wal", "/x.db.bak", "/dbfile", "/x.mdb"] {
            XCTAssertFalse(SQLiteFileDetector.isCandidate(path: path), path)
        }
    }

    func testHeaderMatchesSQLite3Only() {
        var sqlite = Data("SQLite format 3\u{0}".utf8)
        XCTAssertTrue(SQLiteFileDetector.hasSQLiteHeader(sqlite))
        sqlite.append(contentsOf: [0x10, 0x00, 0x01, 0x01])
        XCTAssertTrue(SQLiteFileDetector.hasSQLiteHeader(sqlite), "文件头之后还有字节也算")

        XCTAssertFalse(SQLiteFileDetector.hasSQLiteHeader(Data("SQLite format 3".utf8)), "少了结尾的 \\0")
        XCTAssertFalse(SQLiteFileDetector.hasSQLiteHeader(Data()))
        // BerkeleyDB hash 魔数，常见的 `.db` 冒名者。
        XCTAssertFalse(SQLiteFileDetector.hasSQLiteHeader(Data([0, 0, 0, 0, 0x61, 0x15, 0x06, 0,
                                                              0, 0, 0, 0, 0, 0, 0, 0])))
    }

    func testCompanionPathsAreWALAndRollbackJournal() {
        XCTAssertEqual(SQLiteFileDetector.companionPaths(for: "/srv/cert.db"),
                       ["/srv/cert.db-wal", "/srv/cert.db-journal"])
    }
}

/// 交接 URL 的格式另一半在 uTable 的 `UTermSQLiteOpenRequest`，两边的测试钉的是同一个形状。
final class UTableHandoffTests: XCTestCase {
    private let hostID = UUID(uuidString: "0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0")!

    func testURLCarriesOnlyHostIDAndPath() throws {
        let url = UTableHandoff.url(hostID: hostID, remotePath: "/root/projects/cdn_cert/cert.db")
        XCTAssertEqual(url.scheme, "utable")
        XCTAssertEqual(url.host, "open-sqlite")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.map(\.name), ["host", "path"])
        XCTAssertEqual(items.first { $0.name == "host" }?.value, hostID.uuidString)
        XCTAssertEqual(items.first { $0.name == "path" }?.value, "/root/projects/cdn_cert/cert.db")
    }

    func testPathWithReservedCharactersRoundTrips() throws {
        let path = "/data/我的 库/a&b=c?#.sqlite"
        let url = UTableHandoff.url(hostID: hostID, remotePath: path)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "path" }?.value, path)
    }
}
