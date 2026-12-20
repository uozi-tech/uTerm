import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 「无法预览」页里「打开 / 打开方式 / 下载…」三个按钮并排：下拉按钮必须与 `UDButton`
/// 同高（系统 `Menu` 的按钮样式按 AppKit 控件尺寸画，会矮一截）。
@MainActor
final class OpenWithMenuButtonLayoutTests: XCTestCase {
    private func fittingHeight<V: View>(_ view: V) -> CGFloat {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    func testMenuButtonMatchesUDButtonHeight() {
        let udButton = fittingHeight(
            UDButton(title: RemoteFileAction.download.title, style: .secondary,
                     systemImage: RemoteFileAction.download.systemImage) {})
        let menuButton = fittingHeight(OpenWithMenuButton(path: "/srv/cert.db") { _ in })

        XCTAssertEqual(udButton, 32, accuracy: 0.5)
        XCTAssertEqual(menuButton, udButton, accuracy: 0.5)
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
