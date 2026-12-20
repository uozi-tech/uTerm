import CoreGraphics
import XCTest
@testable import uTerm

/// App 自己做的全屏（`RemoteDesktopWindows.OwnFullScreen`）。
///
/// 2026-12-19 user：「Gemini 进入全屏模式之后，找不到 Gemini 这个窗口了，窗口模式里面的视图也卡死了」。
/// 窗口表照当时这台 Mac（两块屏）上 Gemini 1.159 的实录：主窗口 36363 藏起来，37873（底，层级 2）铺满主屏，
/// 37872（对话，3）、37850 与 37874（侧栏、输入栏，4）叠在上面。
final class RemoteOwnFullScreenTests: XCTestCase {
    private typealias Entry = RemoteDesktopWindows.Entry
    private let gemini: pid_t = 50354
    private let screens = [CGRect(x: 0, y: 0, width: 2304, height: 1296), CGRect(x: 2304, y: -1080, width: 1920, height: 1080)]

    private func entry(_ id: UInt32, pid: pid_t? = nil, app: String = "Gemini", title: String = "",
                       _ bounds: CGRect, layer: Int, alpha: Double = 1) -> Entry {
        Entry(id: id, pid: pid ?? gemini, app: app, title: title, bounds: bounds, layer: layer, alpha: alpha)
    }

    private var bottomBar: Entry { entry(37874, CGRect(x: 8, y: 1085, width: 2288, height: 104), layer: 4) }
    private var sidebar: Entry { entry(37850, CGRect(x: 1888, y: 46, width: 400, height: 680), layer: 4) }
    private var conversation: Entry { entry(37872, CGRect(x: 300, y: 88, width: 1704, height: 980), layer: 3) }
    private var backdrop: Entry { entry(37873, CGRect(x: 0, y: 0, width: 2304, height: 1296), layer: 2) }
    private var main: Entry { entry(36363, title: "Gemini", CGRect(x: 878, y: 30, width: 1426, height: 1003), layer: 0) }
    private var xcode: Entry { entry(9, pid: 7, app: "Xcode", title: "uTerm", CGRect(x: 100, y: 60, width: 1200, height: 800), layer: 0) }
    /// 铺满时屏幕上的窗口，最上面的在前。
    private var fullScreen: [Entry] { [sidebar, bottomBar, conversation, backdrop] }
    /// 藏着的：主窗口，和一堆菜单栏替身、小窗口。
    private var hidden: [Entry] {
        [entry(37087, CGRect(x: 0, y: 0, width: 2304, height: 30), layer: 0), entry(36364, CGRect(x: 0, y: 796, width: 64, height: 64), layer: 0), main]
    }

    private func list(_ entries: [Entry], hidden: [Entry]? = nil, regular: Bool = true) -> [RemoteDesktopWindowSummary] {
        RemoteDesktopWindows.listable(entries, screens: screens, hiddenWindows: { _ in hidden ?? self.hidden },
                                      isRegularApp: { _ in regular }, bundleIDForPID: { _ in nil })
    }

    // MARK: - 列表

    func test_app_filling_the_screen_is_listed_as_its_hidden_main_window() throws {
        let listed = list(fullScreen + [xcode])
        XCTAssertEqual(listed.map(\.id), [36363, 9], "还是原来那个窗口号，排在它此刻的位置上；四扇拼图不各列一条")
        let window = try XCTUnwrap(listed.first)
        XCTAssertEqual(window.title, "Gemini")
        XCTAssertEqual([window.width, window.height], [2304, 1296], "大小按铺满的算")
    }

    func test_ordinary_window_on_screen_keeps_the_list_unchanged() {
        XCTAssertEqual(list([sidebar, main, xcode]).map(\.id), [36363, 9], "没进全屏：照旧只列主窗口")
        XCTAssertEqual(list(fullScreen + [main]).map(\.id), [36363], "主窗口也在屏幕上：不另补一条")
    }

    func test_picker_appends_addressable_windows_across_displays_and_spaces() {
        let external = entry(10, screens[1], layer: 0)
        let other = entry(11, pid: xcode.pid, app: xcode.app, CGRect(x: 150, y: 100, width: 600, height: 400), layer: 0)
        let another = entry(12, pid: 30, app: "Safari", title: "Web", screens[1], layer: 0)
        let listed = RemoteDesktopWindows.listable(
            [xcode, external], otherSpaces: [other, another, other, external, sidebar] + hidden, screens: screens,
            lookup: { id in [other, another].first { $0.id == id } }, bundleIDForPID: { _ in nil })
        XCTAssertEqual(listed.map(\.id), [9, 10, 11, 12], "保留前后顺序，同一个 App 在别的桌面上重叠的无标题窗口也要列出")
        XCTAssertEqual(listed.last?.app, "Safari")
    }

    func test_other_spaces_do_not_replace_the_current_full_screen_or_duplicate_its_main_window() {
        let listed = RemoteDesktopWindows.listable(
            fullScreen, otherSpaces: [main, xcode], screens: screens, hiddenWindows: { _ in self.hidden },
            lookup: { id in [self.main, self.xcode].first { $0.id == id } },
            isRegularApp: { _ in true }, bundleIDForPID: { _ in nil })
        XCTAssertEqual(listed.map(\.id), [main.id, xcode.id])
        XCTAssertEqual(listed.first?.width, backdrop.bounds.width)
    }

    func test_animating_pieces_do_not_count_yet() {
        // 进、出的动画里那几扇是缩着、几乎透明的（实录 2258×1270、透明度 0.0016）。
        let shrunk = entry(37873, CGRect(x: 23, y: 13, width: 2258, height: 1270), layer: 2, alpha: 0.0016)
        XCTAssertEqual(list([shrunk, xcode]).map(\.id), [9])
        XCTAssertNil(RemoteDesktopWindows.ownFullScreen(replacing: 36363, in: [shrunk], screens: screens))
    }

    func test_without_a_hidden_main_window_the_backdrop_stands_for_it() {
        XCTAssertEqual(list(fullScreen, hidden: []).map(\.id), [37873])
        XCTAssertNotNil(RemoteDesktopWindows.ownFullScreen(replacing: 37873, in: fullScreen, screens: screens))
    }

    func test_tools_and_menus_covering_the_screen_are_not_windows() {
        XCTAssertEqual(list(fullScreen, regular: false).map(\.id), [], "没有程序坞图标的工具铺的透明浮层")
        let shield = entry(5, screens[0], layer: Int(CGWindowLevelForKey(.screenSaverWindow)))
        let menu = entry(6, screens[0], layer: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        XCTAssertEqual(list([shield, menu]).map(\.id), [])
    }

    // MARK: - 正在看的那一路

    func test_stream_follows_the_app_into_its_full_screen_and_back() {
        func full(_ windows: [Entry]) -> CGRect? {
            RemoteDesktopWindows.ownFullScreen(replacing: 36363, in: windows, screens: screens)?.backdrop.bounds
        }
        XCTAssertNil(full([sidebar, main]), "平时采窗口自己")
        XCTAssertEqual(full(fullScreen), screens[0], "主窗口藏起来、别的窗口铺满了：采那一整屏")
        XCTAssertNil(full([sidebar]), "只剩一扇小浮层：不是全屏（主窗口最小化了之类）")
        XCTAssertNil(full([main]), "主窗口回来了")
        XCTAssertNil(full([]), "一扇都不在屏幕上")
    }

    func test_full_screen_on_the_second_display() {
        let onSecond = entry(37873, screens[1], layer: 2)
        XCTAssertEqual(RemoteDesktopWindows.ownFullScreen(replacing: 36363, in: [onSecond], screens: screens)?.backdrop.bounds, screens[1])
    }

    // MARK: - 输入

    func test_input_goes_to_whichever_piece_is_under_the_pointer() {
        func hit(_ x: CGFloat, _ y: CGFloat) -> UInt32? {
            RemoteWindowInputTarget.resolve(point: CGPoint(x: x, y: y), main: 36363, in: fullScreen, screens: screens)?.id
        }
        XCTAssertEqual(hit(1000, 500), 37872, "对话")
        XCTAssertEqual(hit(2000, 300), 37850, "侧栏")
        XCTAssertEqual(hit(1000, 1120), 37874, "输入栏")
        XCTAssertEqual(hit(100, 1250), 37873, "空白处是底")
    }

    func test_input_is_not_redirected_outside_full_screen() {
        let point = CGPoint(x: 2000, y: 300)
        XCTAssertNil(RemoteWindowInputTarget.resolve(point: point, main: 36363, in: [sidebar], screens: screens),
                     "主窗口只是最小化了、别的桌面：不能投给碰巧在那儿的浮层")
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 36363, in: [sidebar, main], screens: screens)?.id, 37850,
                       "主窗口在：浮层照旧算它的附属")
    }
}
