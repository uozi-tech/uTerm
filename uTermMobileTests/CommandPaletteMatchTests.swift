import XCTest
@testable import uTermMobile

/// 命令面板的筛选按 `localizedStandardContains`：忽略大小写与变音（改前是 `lowercased().contains`，「cafe」搜不到「Café」）。
@MainActor
final class CommandPaletteMatchTests: XCTestCase {
    private func host(_ name: String) -> ServerProfile {
        let host = ServerProfile()
        host.name = name
        host.host = "10.0.0.1"
        return host
    }

    private func hosts(matching query: String, in hosts: [ServerProfile]) -> [String] {
        PaletteMemo().results(query: query, hosts: hosts, commands: [], keys: [], groups: []).hosts.map(\.name)
    }

    func testIgnoresDiacriticsAndCase() {
        let all = [host("Café Prod"), host("staging")]
        XCTAssertEqual(hosts(matching: "cafe", in: all), ["Café Prod"])
        XCTAssertEqual(hosts(matching: "CAFÉ", in: all), ["Café Prod"])
        XCTAssertEqual(hosts(matching: "STAG", in: all), ["staging"])
    }

    func testEmptyQueryKeepsEverything() {
        let all = [host("a"), host("b")]
        XCTAssertEqual(hosts(matching: "", in: all), ["a", "b"])
    }

    func testNoMatch() {
        XCTAssertEqual(hosts(matching: "zzz", in: [host("prod")]), [])
    }
}
