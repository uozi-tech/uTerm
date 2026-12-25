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

    /// 展开始终是一列（2026-12-25 user：「尽量不要做成两栏」）：底边不动（「…」的位置换成收起键），放不下时整体往下，
    /// 再不够先把图标排紧，最后才滚动。
    func testToolColumnGrowsUpFromTheCapsule() {
        let portrait = CGSize(width: 402, height: 780), landscape = CGSize(width: 874, height: 370)
        let capsule = CGRect(x: 352, y: 600, width: 44, height: 88)
        let column = RemoteDesktopFloatingControls.placement(collapsed: capsule, count: 8, in: portrait, sideInsets: (0, 0))
        XCTAssertEqual(column.frame, CGRect(x: 352, y: 688 - 352, width: 44, height: 352))
        XCTAssertEqual(column.rowHeight, 44)

        let high = RemoteDesktopFloatingControls.placement(collapsed: capsule.offsetBy(dx: 0, dy: -590), count: 8,
                                                           in: portrait, sideInsets: (0, 0))
        XCTAssertEqual(high.frame.minY, 6, "胶囊拖到顶上时往下长")

        let beside = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 824, y: 270, width: 44, height: 88), count: 8, in: landscape, sideInsets: (62, 62))
        XCTAssertEqual(beside.frame.maxX, 874 - 62, "横握时让开侧边的灵动岛")
        XCTAssertEqual(beside.rowHeight, 44)
        XCTAssertTrue(CGRect(origin: .zero, size: landscape).contains(beside.frame))

        // 展开的 Duo 横握弹着键盘：差一点放不下，排紧就够。
        let duo = CGSize(width: 951, height: 316)
        let tight = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 901, y: 222, width: 44, height: 88), count: 8, in: duo, sideInsets: (0, 0))
        XCTAssertEqual(tight.frame.width, 44)
        XCTAssertEqual(tight.rowHeight, 38)
        XCTAssertFalse(tight.scrolls)
        XCTAssertTrue(CGRect(origin: .zero, size: duo).contains(tight.frame))

        let short = CGSize(width: 874, height: 150)
        let scrolled = RemoteDesktopFloatingControls.placement(
            collapsed: CGRect(x: 6, y: 50, width: 44, height: 88), count: 8, in: short, sideInsets: (62, 62))
        XCTAssertTrue(scrolled.scrolls)
        XCTAssertEqual(scrolled.rowHeight, 36)
        XCTAssertEqual(scrolled.frame, CGRect(x: 62, y: 6, width: 44, height: 138))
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
        XCTAssertEqual(Intro.steps(touchMode: false, brief: false), [.pointer, .hold, .twoFingers, .shortcuts, .tools])
        XCTAssertEqual(Intro.steps(touchMode: true, brief: false).first, .touch)
        XCTAssertEqual(Intro.steps(touchMode: true, brief: true), [.touch, .hold])
        XCTAssertEqual(Intro.steps(touchMode: false, brief: true), [.pointer, .hold])
    }

    /// 给人看的图：每一步竖握、横握各一张，横握的矮屏上也要放得下。
    func testRenderGestureIntro() async throws {
        let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.temporaryDirectory
        for (name, size) in [("portrait", CGSize(width: 402, height: 780)), ("landscape", CGSize(width: 750, height: 380))] {
            for index in 0..<5 {
                let view = RemoteDesktopGestureIntro(touchMode: false, wholeScreen: true, brief: false, startAt: index) {}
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
