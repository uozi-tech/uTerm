import XCTest
@testable import uTerm

/// 窗口模式选择器的分组与搜索（三处选择器共用的那份逻辑）。
final class RemoteDesktopWindowGroupsTests: XCTestCase {
    private func window(_ id: UInt32, _ app: String, _ title: String = "") -> RemoteDesktopWindowSummary {
        RemoteDesktopWindowSummary(id: id, app: app, title: title, width: 800, height: 600)
    }

    func test_groups_follow_the_frontmost_window_of_each_app() {
        let groups = RemoteDesktopWindowGrouping.groups([
            window(1, "Xcode", "main.swift"),
            window(2, "邮件", "收件箱"),
            window(3, "Xcode", "Package.swift"),
            window(4, "Safari", "GitHub"),
            window(5, "邮件"),
        ])
        XCTAssertEqual(groups.map(\.app), ["Xcode", "邮件", "Safari"], "App 按各自最前面的窗口排")
        XCTAssertEqual(groups.map { $0.windows.map(\.id) }, [[1, 3], [2, 5], [4]], "组内保持 Mac 给的前后顺序")
    }

    func test_query_matches_app_name_or_title_ignoring_case_and_width() {
        let windows = [
            window(1, "Xcode", "main.swift"),
            window(2, "Safari", "Apple Developer"),
            window(3, "Safari", "GitHub"),
            window(4, "终端", "ｘｃｏｄｅ-select"),
        ]
        XCTAssertEqual(RemoteDesktopWindowGrouping.groups(windows, matching: "safari").flatMap(\.windows).map(\.id), [2, 3])
        XCTAssertEqual(RemoteDesktopWindowGrouping.groups(windows, matching: "XCODE").flatMap(\.windows).map(\.id), [1, 4],
                       "App 名和标题都搜，不分大小写与全半角")
        XCTAssertEqual(RemoteDesktopWindowGrouping.groups(windows, matching: "  ").flatMap(\.windows).count, 4, "空白不过滤")
        XCTAssertTrue(RemoteDesktopWindowGrouping.groups(windows, matching: "没有这个").isEmpty)
    }

    func test_search_appears_only_for_long_lists() {
        let eight = (1...8).map { window(UInt32($0), "App") }
        XCTAssertFalse(RemoteDesktopWindowGrouping.needsSearch(eight))
        XCTAssertTrue(RemoteDesktopWindowGrouping.needsSearch(eight + [window(9, "App")]))
    }

    func test_row_shows_size_without_repeating_the_app() {
        XCTAssertEqual(window(1, "Xcode", "main.swift").sizeText, "800×600")
    }
}

/// 连不上时给用户看的原因（离线页、改走别的线路的提示）。
final class RemoteMacOfflineCopyTests: XCTestCase {
    func test_offline_reason_mentions_relay_only_when_configured() {
        XCTAssertTrue(RemoteMacOfflineCopy.reason(hasRelay: true).contains("中继上"))
        XCTAssertTrue(RemoteMacOfflineCopy.reason(hasRelay: false).contains("未配置中继"))
        XCTAssertTrue(RemoteMacOfflineCopy.checklist(hasRelay: true).contains("公网接入"))
        XCTAssertFalse(RemoteMacOfflineCopy.checklist(hasRelay: false).contains("公网接入"))
    }

    func test_fallback_note_names_the_cause_and_the_route_in_use() {
        let note = RemoteMacRouteCopy.fellBack(from: "Mac 未允许此设备经自定义地址连接", to: "中继")
        XCTAssertTrue(note.contains("Mac 未允许此设备经自定义地址连接"))
        XCTAssertTrue(note.contains("中继"))
    }
}
