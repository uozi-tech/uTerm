import AppKit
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
        // 2026-12-15 user 定：多于 6 个窗口就给搜索框（原来是 8）。
        let six = (1...6).map { window(UInt32($0), "App") }
        XCTAssertFalse(RemoteDesktopWindowGrouping.needsSearch(six))
        XCTAssertTrue(RemoteDesktopWindowGrouping.needsSearch(six + [window(7, "App")]))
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

/// 窗口列表里的 App 图标（2026-12 用户反馈：窗口模式最好能有应用的图标）。
@MainActor
final class RemoteDesktopWindowIconTests: XCTestCase {
    /// 老 Mac 的回复里没有 `icons`：照常解码，图标集是空的，选择器只显示名字。
    func test_list_from_an_older_mac_decodes_without_icons() throws {
        let json = #"{"requestID":"7B0B6F0C-8B55-4E55-9C7B-0E5C1D0A9B11","windows":[{"id":1,"app":"Xcode","title":"a","width":800,"height":600}]}"#
        let list = try RemoteJSON.decode(RemoteDesktopWindowList.self, from: Data(json.utf8))
        XCTAssertNil(list.icons)
        XCTAssertTrue(RemoteDesktopWindowIcons(list).isEmpty)
        XCTAssertNil(RemoteDesktopWindowIcons(list)["Xcode"])
    }

    func test_icons_round_trip_and_decode_by_app_name() throws {
        let image = NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let png = try XCTUnwrap(RemoteDesktopWindows.png(of: image, pixels: RemoteDesktopWindows.iconPixels))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(rep.pixelsWide, 64)
        XCTAssertEqual(rep.pixelsHigh, 64)
        XCTAssertLessThan(png.count, 32 * 1024, "一个图标几 KB，几十个 App 也放得进一帧")

        let list = RemoteDesktopWindowList(requestID: UUID(), windows: [], message: nil, icons: ["Xcode": png, "坏的": Data([1, 2, 3])])
        let decoded = try RemoteJSON.decode(RemoteDesktopWindowList.self, from: RemoteJSON.encode(list))
        XCTAssertEqual(decoded.icons?["Xcode"], png)
        let icons = RemoteDesktopWindowIcons(decoded)
        XCTAssertNotNil(icons["Xcode"])
        XCTAssertNil(icons["坏的"], "解不开的图标当没有")
    }

    /// 只给能单独看的窗口取图标：菜单栏项、太小的窗口所属的 App 不取；这个进程自己有图标。
    func test_icons_cover_only_listable_windows() {
        let pid = ProcessInfo.processInfo.processIdentifier
        func entry(_ id: UInt32, _ app: String, layer: Int = 0, size: CGSize = CGSize(width: 800, height: 600)) -> RemoteDesktopWindows.Entry {
            RemoteDesktopWindows.Entry(id: id, pid: pid, app: app, title: "", bounds: CGRect(origin: .zero, size: size),
                                       layer: layer, alpha: 1)
        }
        let icons = RemoteDesktopWindows.appIcons(for: RemoteDesktopWindows.listable([
            entry(1, "测试宿主"),
            entry(2, "测试宿主"),
            entry(3, "状态栏", layer: 25),
            entry(4, "小面板", size: CGSize(width: 100, height: 40)),
        ]))
        XCTAssertEqual(Set(icons.keys), ["测试宿主"])
    }
}
