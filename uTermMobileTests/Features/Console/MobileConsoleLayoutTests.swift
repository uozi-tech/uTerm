import XCTest
@testable import uTermMobile

/// 控制台输入框离屏幕底边的位置（2026-11-29 用户报：横屏时输入框太靠上）。和 iOS 26 浮在底部的标签栏一样压进
/// Home 指示条那一截：底边离屏幕底 `max(安全区 − 13, 8)`。
final class MobileConsoleLayoutTests: XCTestCase {
    private func distanceFromScreenBottom(safeArea: CGFloat) -> CGFloat {
        safeArea + MobileConsoleView.composerBottomPadding(safeArea: safeArea)
    }

    func testComposerSitsLikeTheSystemFloatingBars() {
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 34), 21, "竖屏 iPhone：同标签栏")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 38), 25, "横屏 Duo（原来是 46）")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 21), 8, "横屏 iPhone：离底边至少 8")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 0), 8, "没有 Home 指示条：照旧 8")
        XCTAssertEqual(distanceFromScreenBottom(safeArea: 5), 8)
    }
}
