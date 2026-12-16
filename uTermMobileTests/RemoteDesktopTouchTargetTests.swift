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
        let left = RemoteDesktopAssistPanel.settled(CGPoint(x: 120, y: 400), in: size)
        XCTAssertEqual(left.x, 0)
        XCTAssertEqual(left.y, 0.5, accuracy: 0.01)
        XCTAssertEqual(RemoteDesktopAssistPanel.settled(CGPoint(x: 260, y: 400), in: size).x, 1)
        let thrown = RemoteDesktopAssistPanel.settled(CGPoint(x: 900, y: -300), in: size)
        XCTAssertEqual(thrown.x, 1)
        XCTAssertEqual(thrown.y, 0)
    }

    func testPanelIsWiderWhenThePictureIsLandscape() {
        XCTAssertEqual(RemoteDesktopAssistPanel.columns(in: CGSize(width: 400, height: 800), count: 10), 3)
        XCTAssertEqual(RemoteDesktopAssistPanel.columns(in: CGSize(width: 800, height: 400), count: 10), 5)
        XCTAssertEqual(RemoteDesktopAssistPanel.columns(in: CGSize(width: 800, height: 400), count: 2), 2)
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

    /// 给人看的图：竖握、横握各画一次收着与展开。
    func testRenderAssistPanel() async throws {
        let actions = [("house", "主屏幕"), ("square.on.square", "App 切换器"), ("switch.2", "控制中心"), ("bell", "通知中心"),
                       ("lock", "锁定"), ("rotate.left", "向左旋转"), ("rotate.right", "向右旋转"),
                       ("speaker.wave.3", "调高音量"), ("speaker.wave.1", "调低音量")]
            .map { RemoteDesktopExternalAction(id: $0.1, symbol: $0.0, title: $0.1) }
        for (name, size) in [("portrait", CGSize(width: 402, height: 780)), ("landscape", CGSize(width: 874, height: 402))] {
            for open in [false, true] {
                let view = RemoteDesktopAssistPanel(actions: actions, keyboardShown: false, open: open,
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
