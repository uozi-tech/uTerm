import SwiftUI
import XCTest
@testable import uTermMobile

/// 目标本身是触摸屏（外部画面源里的手机）时，这台设备上要让开的事。
///
/// 2026-12-14 user：「感觉有时候点击目标里面的视图没反应，要多点一下」「防止目标远程的时候上滑把 uTerm 退出了」。
/// 2026-12-16 user：「可以不用留白了，改成类似 辅助控制的 HUD 提供快捷操作」「还是没有跟随设备旋转 guest」。
@MainActor
final class RemoteDesktopTouchTargetTests: XCTestCase {
    override func tearDown() {
        MobileProbeWindow.closeAll()
        super.tearDown()
    }

    /// 划完马上点：本机不替触摸屏目标算惯性，也就没有「这一下是停住惯性的，不算点击」。
    func testNoLocalCoastingAfterAFlickOnATouchScreenTarget() {
        let flick = CGPoint(x: 0, y: -1800)
        XCTAssertFalse(RemoteDesktopCanvasView.coasts(after: flick, targetIsTouchScreen: true))
        XCTAssertTrue(RemoteDesktopCanvasView.coasts(after: flick, targetIsTouchScreen: false), "Mac 照旧：滚动带惯性")
        XCTAssertFalse(RemoteDesktopCanvasView.coasts(after: CGPoint(x: 0, y: -60), targetIsTouchScreen: false),
                       "慢慢停下的滚动本来就没有惯性")
    }

    /// 圆钮松手后靠到近的一侧，高度留在松手的地方；甩出画面也收回来。
    func testAssistButtonSettlesOnTheNearerSide() {
        let size = CGSize(width: 400, height: 800)
        let left = RemoteDesktopFloatingControls.settled(CGPoint(x: 120, y: 400), in: size)
        XCTAssertEqual(left.x, 0)
        XCTAssertEqual(left.y, 0.5, accuracy: 0.01)
        XCTAssertEqual(RemoteDesktopFloatingControls.settled(CGPoint(x: 260, y: 400), in: size).x, 1)
        let thrown = RemoteDesktopFloatingControls.settled(CGPoint(x: 900, y: -300), in: size)
        XCTAssertEqual(thrown.x, 1)
        XCTAssertEqual(thrown.y, 0)
    }

    /// 2026-12-26 user：「外屏点击展开右侧菜单栏，为什么菜单栏会往左边移」。Duo 外屏那条侧边安全区宽 84pt，摄像头只占一小块
    ///（真机读数见 `MChromeDuoReadingsTests`），原先照安全区让，一展开整列往里跳 78pt。
    func testOpeningTheToolColumnNeverMovesItSideways() throws {
        let cases: [(name: String, size: CGSize, hole: CGRect?)] = [
            ("外屏竖握", CGSize(width: 466, height: 678), CGRect(x: 399, y: 29, width: 37, height: 37)),
            ("外屏横握", CGSize(width: 678, height: 466), CGRect(x: 29, y: 29, width: 37, height: 37)),
            ("外屏反着横握", CGSize(width: 678, height: 466), CGRect(x: 612, y: 400, width: 37, height: 37)),
            ("内屏横握", CGSize(width: 951, height: 669), CGRect(x: 658, y: 22, width: 61, height: 39)),
            ("iPhone 横握", CGSize(width: 874, height: 402), CGRect(x: 826, y: 138, width: 37, height: 126)),
        ]
        for (name, size, hole) in cases {
            for x in [0.0, 1.0] {
                for y in stride(from: 0.0, through: 1.0, by: 0.1) {
                    let control = CGSize(width: 44, height: 88)
                    let collapsed = CGRect(origin: RemoteDesktopHUDPosition(x: x, y: y).origin(hud: control, container: size), size: control)
                    let place = { (expanded: Bool) in
                        RemoteDesktopFloatingControls.placement(collapsed: collapsed, count: 8, expanded: expanded, in: size,
                                                                cutouts: [hole].compactMap { $0 }).frame
                    }
                    let closed = place(false), opened = place(true)
                    XCTAssertEqual(closed.minX, opened.minX, "\(name) \(x),\(y)：展开时横向不能动")
                    if let hole {
                        XCTAssertFalse(closed.intersects(hole), "\(name) \(x),\(y)：收着压住了摄像头")
                        XCTAssertFalse(opened.intersects(hole), "\(name) \(x),\(y)：展开压住了摄像头")
                    }
                    XCTAssertTrue(CGRect(origin: .zero, size: size).contains(opened), "\(name) \(x),\(y)")
                }
            }
        }
        // 默认位置（右侧靠下）在外屏竖握时就贴着边。
        let size = CGSize(width: 466, height: 678), control = CGSize(width: 44, height: 88)
        let start = CGRect(origin: RemoteDesktopFloatingControls.defaultPosition.origin(hud: control, container: size), size: control)
        XCTAssertEqual(RemoteDesktopFloatingControls.placement(collapsed: start, count: 8, in: size, cutouts: [cases[0].hole!]).frame.maxX, 460)
    }

    func testCutoutsAreTheCameraNotTheStatusBar() {
        let screen = CGRect(x: 0, y: 0, width: 466, height: 678), camera = CGRect(x: 399, y: 29, width: 37, height: 37)
        XCTAssertEqual(RemoteDesktopTopInsets.cutouts(among: [camera, CGRect(x: 382, y: 0, width: 84, height: 174)], screen: screen), [camera])
    }

    /// Duo 外屏的摄像头在角上：那一列贴着边挪到它下面、排紧些就放得下，不往画面中间让。
    func testTheColumnStaysAtTheEdgeBesideACornerCamera() {
        let control = CGSize(width: 44, height: 88)
        // 去掉上下 16pt 边距后的控件区域；最后一种是竖握弹着键盘。
        let cases = [(CGSize(width: 466, height: 646), CGRect(x: 399.7, y: 13.3, width: 37, height: 37), 1.0),
                     (CGSize(width: 678, height: 434), CGRect(x: 29.3, y: 13.3, width: 37, height: 37), 0.0),
                     (CGSize(width: 678, height: 434), CGRect(x: 611.7, y: 383.7, width: 37, height: 37), 1.0),
                     (CGSize(width: 466, height: 323), CGRect(x: 399.7, y: 13.3, width: 37, height: 37), 1.0)]
        for (size, camera, x) in cases {
            for y in stride(from: 0.0, through: 1.0, by: 0.05) {
                let collapsed = CGRect(origin: RemoteDesktopHUDPosition(x: x, y: y).origin(hud: control, container: size), size: control)
                let place = { RemoteDesktopFloatingControls.placement(collapsed: collapsed, count: 7, expanded: $0, in: size, cutouts: [camera]) }
                let opened = place(true)
                XCTAssertEqual(opened.frame.minX, collapsed.minX, "\(size) \(y)")
                XCTAssertEqual(place(false).frame.minX, collapsed.minX, "\(size) \(y)")
                XCTAssertFalse(opened.frame.intersects(camera), "\(size) \(y)")
                XCTAssertFalse(opened.scrolls)
                XCTAssertGreaterThanOrEqual(opened.rowHeight, RemoteDesktopFloatingControls.minRowHeight)
                XCTAssertEqual(opened.frame.height, opened.rowHeight * 7, accuracy: 0.01)
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(opened.frame), "\(size) \(y)")
            }
        }
    }

    /// 普通 iPhone 横握，系统报的灵动岛贴着屏幕边（2026-12-29 iPhone 18 Pro 模拟器读数）：不能当成状态栏丢掉，
    /// 不然展开的那一列正好压在岛上。
    func testTheIslandReportedAtTheScreenEdgeStillCounts() {
        let screen = CGRect(x: 0, y: 0, width: 874, height: 402)
        let right = RemoteDesktopTopInsets.cutouts(among: [CGRect(x: 812, y: 142, width: 62, height: 118)], screen: screen)
        XCTAssertEqual(right, [CGRect(x: 826, y: 142, width: 48, height: 118)])
        XCTAssertEqual(RemoteDesktopTopInsets.cutouts(among: [CGRect(x: 0, y: 100, width: 96, height: 200)], screen: screen),
                       [CGRect(x: 0, y: 100, width: 48, height: 200)], "岛上有活动时不多让")
        XCTAssertEqual(RemoteDesktopTopInsets.cutouts(among: [CGRect(x: 0, y: 0, width: 874, height: 24)], screen: screen), [], "整条状态栏")
        let column = RemoteDesktopFloatingControls.placement(collapsed: CGRect(x: 824, y: 270, width: 44, height: 88), count: 7,
                                                             in: screen.size, cutouts: right).frame
        XCTAssertLessThanOrEqual(column.maxX, 826)
    }

    /// 展开始终是一列（2026-12-25 user：「尽量不要做成两栏」）：底边不动（「…」的位置换成收起键），放不下时整体往下，
    /// 再不够先把图标排紧，最后才滚动。
    func testToolColumnGrowsUpFromTheCapsule() {
        let portrait = CGSize(width: 402, height: 780), landscape = CGSize(width: 874, height: 370)
        let capsule = CGRect(x: 352, y: 600, width: 44, height: 88)
        let column = RemoteDesktopFloatingControls.placement(collapsed: capsule, count: 8, in: portrait, cutouts: [])
        XCTAssertEqual(column.frame, CGRect(x: 352, y: 688 - 352, width: 44, height: 352))
        XCTAssertEqual(column.rowHeight, 44)

        let high = RemoteDesktopFloatingControls.placement(collapsed: capsule.offsetBy(dx: 0, dy: -590), count: 8,
                                                           in: portrait, cutouts: [])
        XCTAssertEqual(high.frame.minY, 6, "胶囊拖到顶上时往下长")

        // 普通 iPhone 横握，灵动岛在右侧正中。
        let island = CGRect(x: 826, y: 122, width: 37, height: 126)
        let beside = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 824, y: 270, width: 44, height: 88), count: 8, in: landscape, cutouts: [island])
        XCTAssertLessThanOrEqual(beside.frame.maxX, island.minX, "让开侧边的灵动岛")
        XCTAssertGreaterThan(beside.frame.maxX, island.minX - 10, "只让开它本身")
        XCTAssertEqual(beside.rowHeight, 44)
        XCTAssertTrue(CGRect(origin: .zero, size: landscape).contains(beside.frame))

        // 展开的 Duo 横握弹着键盘：差一点放不下，排紧就够。
        let duo = CGSize(width: 951, height: 316)
        let tight = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 901, y: 222, width: 44, height: 88), count: 8, in: duo, cutouts: [])
        XCTAssertEqual(tight.frame.width, 44)
        XCTAssertEqual(tight.rowHeight, 38)
        XCTAssertFalse(tight.scrolls)
        XCTAssertTrue(CGRect(origin: .zero, size: duo).contains(tight.frame))

        let short = CGSize(width: 874, height: 150)
        let scrolled = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 6, y: 50, width: 44, height: 88), count: 8, in: short,
            cutouts: [CGRect(x: 11, y: 12, width: 37, height: 126)])
        XCTAssertTrue(scrolled.scrolls)
        XCTAssertEqual(scrolled.rowHeight, 36)
        XCTAssertEqual(scrolled.frame, CGRect(x: 52, y: 6, width: 44, height: 138))
    }

    func testPanelIsWiderWhenThePictureIsLandscape() {
        XCTAssertEqual(RemoteDesktopFloatingControls.columns(in: CGSize(width: 400, height: 800), count: 10), 3)
        XCTAssertEqual(RemoteDesktopFloatingControls.columns(in: CGSize(width: 800, height: 400), count: 10), 5)
        XCTAssertEqual(RemoteDesktopFloatingControls.columns(in: CGSize(width: 800, height: 400), count: 2), 2)
    }

    /// 长宽对调才是转向；展开折叠屏、分屏改大小都不是。
    func testOnlyATurnOfTheDeviceCountsAsATurn() {
        let portrait = CGSize(width: 402, height: 874), landscape = CGSize(width: 874, height: 402)
        XCTAssertEqual(RemoteDesktopDeviceTurn.landscape(from: portrait, to: landscape), true)
        XCTAssertEqual(RemoteDesktopDeviceTurn.landscape(from: landscape, to: portrait), false)
        let unfolded = CGSize(width: 740, height: 820)
        XCTAssertNil(RemoteDesktopDeviceTurn.landscape(from: portrait, to: unfolded), "展开折叠屏不是转向")
        XCTAssertEqual(RemoteDesktopDeviceTurn.landscape(from: unfolded, to: CGSize(width: 820, height: 740)), true,
                       "展开着转照样跟")
    }

    func testOpeningFollowsALongScreenButNotASquarishOne() {
        XCTAssertEqual(RemoteDesktopDeviceTurn.landscape(from: nil, to: CGSize(width: 874, height: 402)), true)
        XCTAssertEqual(RemoteDesktopDeviceTurn.landscape(from: nil, to: CGSize(width: 402, height: 874)), false)
        XCTAssertNil(RemoteDesktopDeviceTurn.landscape(from: nil, to: CGSize(width: 820, height: 740)))
        XCTAssertNil(RemoteDesktopDeviceTurn.landscape(from: nil, to: .zero))
    }

    /// 第一次引导讲全；另一种操作方式看过了，只讲不一样的两步。两种都要讲按住怎么拖窗口。
    func testGestureIntroStepsDependOnWhatWasSeen() {
        typealias Intro = RemoteDesktopGestureIntro
        XCTAssertEqual(Intro.steps(touchMode: false, seen: .init()), [.pointer, .hold, .twoFingers, .shortcuts, .panel, .tools])
        XCTAssertEqual(Intro.steps(touchMode: true, seen: .init()).first, .touch)
        XCTAssertEqual(Intro.steps(touchMode: true, seen: .init(other: true, panel: true)), [.touch, .hold])
        XCTAssertEqual(Intro.steps(touchMode: false, seen: .init(own: true)), [.panel], "看过老引导的，只补新加的这一步")
        XCTAssertEqual(Intro.steps(touchMode: false, seen: .init(own: true, panel: true)), [])
    }

    /// 快捷面板：滑到哪项抬手做哪项；选过又滑回来是取消；没滑就松手则留着点选。
    func testQuickPanelLiftPerformsCancelsOrStays() {
        func panel() -> RemoteDesktopQuickPanelState {
            let layout = RemoteQuickPanelLayout(origin: CGPoint(x: 860, y: 200), direction: -1, count: 4,
                                                in: CGRect(x: 0, y: 20, width: 900, height: 360))
            return RemoteDesktopQuickPanelState(layout: layout, items: (0..<4).map {
                RemoteDesktopQuickItem(id: "\($0)", symbol: "circle", title: "测试") {}
            })
        }
        var picked = panel()
        XCTAssertTrue(picked.move(to: CGPoint(x: 840, y: 110)))
        XCTAssertFalse(picked.move(to: CGPoint(x: 838, y: 112)), "还是那一项，不再震")
        guard case .perform(let item) = picked.lift() else { return XCTFail("没有执行") }
        XCTAssertEqual(item.id, "0")

        var cancelled = panel()
        _ = cancelled.move(to: CGPoint(x: 820, y: 300))
        _ = cancelled.move(to: CGPoint(x: 860, y: 200))
        guard case .close = cancelled.lift() else { return XCTFail("选过又滑回来是取消") }

        var untouched = panel()
        guard case .keep = untouched.lift() else { return XCTFail("没滑过就留着") }
        XCTAssertTrue(untouched.pinned)
    }

    /// 给人看的图：每一步竖握、横握各一张，横握的矮屏上也要放得下。
    func testRenderGestureIntro() async throws {
        let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.temporaryDirectory
        for (name, size) in [("portrait", CGSize(width: 402, height: 780)), ("landscape", CGSize(width: 750, height: 380))] {
            for index in 0..<6 {
                let view = RemoteDesktopGestureIntro(touchMode: false, wholeScreen: true, startAt: index) {}
                    .environment(\.colorScheme, .dark)
                let (window, host) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, rootView: view)
                host.view.backgroundColor = .darkGray
                try await Task.sleep(for: .milliseconds(350))
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                MobileProbeWindow.close(window)
                let data = try XCTUnwrap(image.pngData())
                XCTAssertGreaterThan(data.count, 20_000, "\(name) 第 \(index) 步画出来几乎是空的")
                try data.write(to: dir.appendingPathComponent("intro-\(name)-\(index).png"))
            }
        }
    }

    /// 给人看的图：手势说明页，两种操作方式各一张。
    func testRenderGestureGuide() async throws {
        for touchMode in [false, true] {
            let view = RemoteDesktopGestureGuide(touchMode: touchMode, wholeScreen: true, fourFingers: true)
                .environment(\.colorScheme, .dark)
            let (window, host) = MobileProbeWindow.make(size: CGSize(width: 402, height: 860), placement: .visibleOnScreen, rootView: view)
            try await Task.sleep(for: .milliseconds(500))
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            MobileProbeWindow.close(window)
            let data = try XCTUnwrap(image.pngData())
            XCTAssertGreaterThan(data.count, 20_000)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("gestures-\(touchMode ? "touch" : "trackpad").png")
            try data.write(to: url)
            print("ASSIST_SHOT=\(url.path)")
        }
    }

    /// 给人看的图：竖握、横握各画一次收着与展开。
    func testRenderAssistPanel() async throws {
        let actions = [("house", "主屏幕"), ("square.on.square", "App 切换器"), ("switch.2", "控制中心"), ("bell", "通知中心"),
                       ("lock", "锁定"), ("rotate.left", "向左旋转"), ("rotate.right", "向右旋转"),
                       ("speaker.wave.3", "调高音量"), ("speaker.wave.1", "调低音量")]
            .map { RemoteDesktopExternalAction(id: $0.1, symbol: $0.0, title: $0.1) }
        for (name, size) in [("portrait", CGSize(width: 402, height: 780)), ("landscape", CGSize(width: 874, height: 402))] {
            for open in [false, true] {
                let view = RemoteDesktopFloatingControls(actions: actions, keyboardShown: false, open: open,
                                                    perform: { _ in }, toggleKeyboard: {})
                    .background(LinearGradient(colors: [.blue, .purple], startPoint: .top, endPoint: .bottom))
                    .environment(\.colorScheme, .dark)
                let (window, host) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, rootView: view)
                host.view.backgroundColor = .black
                for _ in 0..<5 {
                    host.view.setNeedsLayout()
                    host.view.layoutIfNeeded()
                    try await Task.sleep(for: .milliseconds(80))
                }
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                MobileProbeWindow.close(window)
                let data = try XCTUnwrap(image.pngData())
                XCTAssertGreaterThan(data.count, 20_000, "\(name) 画出来几乎是空的")
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("assist-\(name)-\(open ? "open" : "closed").png")
                try data.write(to: url)
                print("ASSIST_SHOT=\(url.path)")
            }
        }
    }
}
