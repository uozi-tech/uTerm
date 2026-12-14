import XCTest
@testable import uTermMobile

/// 目标本身是触摸屏（外部画面源里的手机）时，这台设备上要让开的两件事。
///
/// 2026-12-14 user：「感觉有时候点击 vphone 里面的视图没反应，要多点一下」「防止 vphone 远程的时候上滑把 uTerm 退出了」。
@MainActor
final class RemoteDesktopTouchTargetTests: XCTestCase {
    /// 划完马上点：本机不替触摸屏目标算惯性，也就没有「这一下是停住惯性的，不算点击」。
    func testNoLocalCoastingAfterAFlickOnATouchScreenTarget() {
        let flick = CGPoint(x: 0, y: -1800)
        XCTAssertFalse(RemoteDesktopCanvasView.coasts(after: flick, targetIsTouchScreen: true))
        XCTAssertTrue(RemoteDesktopCanvasView.coasts(after: flick, targetIsTouchScreen: false), "Mac 照旧：滚动带惯性")
        XCTAssertFalse(RemoteDesktopCanvasView.coasts(after: CGPoint(x: 0, y: -60), targetIsTouchScreen: false),
                       "慢慢停下的滚动本来就没有惯性")
    }

    /// 画面底边让出 Home 条那一截：竖握 34pt，横握 21pt。
    func testPictureKeepsClearOfTheHomeIndicatorOnATouchScreenTarget() {
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: true, keyboardUp: false, safeBottom: 34), 34)
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: true, keyboardUp: false, safeBottom: 21), 21)
    }

    func testNothingIsReservedWhereThereIsNoHomeGestureToCollideWith() {
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: false, keyboardUp: false, safeBottom: 34), 0,
                       "看 Mac 时画面照旧铺到底")
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: true, keyboardUp: false, safeBottom: 0), 0,
                       "有主屏幕按钮的设备没有底边上滑")
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: true, keyboardUp: true, safeBottom: 34), 0,
                       "键盘条开着时画面底边已经不在屏幕底边")
    }

    /// 软键盘顶起来时底部安全区是键盘的高度，不能照着让出几百点。
    func testAKeyboardSizedSafeAreaIsNotMistakenForTheHomeIndicator() {
        XCTAssertEqual(RemoteDesktopBottomGuard.height(directTouch: true, keyboardUp: false, safeBottom: 336),
                       RemoteDesktopBottomGuard.limit)
    }
}
