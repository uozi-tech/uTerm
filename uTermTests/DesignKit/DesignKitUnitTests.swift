import XCTest
@testable import UDesignKit
@testable import uTerm

final class UDEqualPaddingLayoutTests: XCTestCase {
    func testChatMessageUserBubbleUsesEqualEdgePadding() {
        XCTAssertEqual(UDChatMessageLayout.userBubblePadding, UD.Space.lg)
    }

    func testTransferRowCardUsesEqualEdgePadding() {
        XCTAssertEqual(UDTransferRowLayout.cardPadding, UD.Space.lg)
    }
}

@MainActor
final class UDSplashTests: XCTestCase {
    /// 星点表直接搬运自设计稿 `splash.jsx` 的 `SPLASH_STARS`：26 颗、坐标百分比、
    /// 透明度合法——确定性坐标保证开屏画面稳定可截图。
    func test_star_field_matches_design_and_stays_in_bounds() {
        let stars = UDNebulaField.stars
        XCTAssertEqual(stars.count, 26)
        for s in stars {
            XCTAssertTrue((0...100).contains(s.x), "x 超出百分比范围: \(s)")
            XCTAssertTrue((0...100).contains(s.y), "y 超出百分比范围: \(s)")
            XCTAssertGreaterThan(s.r, 0)
            XCTAssertTrue((0...1).contains(s.o), "不透明度非法: \(s)")
        }
    }

    /// 「星空之上」（v2 定稿，唯一保留方向）的尺寸档对齐设计稿：
    /// compact（iPhone）/ big（iPad）。
    func test_size_ladder_matches_design() {
        XCTAssertEqual(UDSplash(big: false).logoSize, 104)
        XCTAssertEqual(UDSplash(big: false).wordSize, 46)
        XCTAssertEqual(UDSplash(big: true).logoSize, 132)
        XCTAssertEqual(UDSplash(big: true).wordSize, 58)
    }
}

final class UDTabCloseButtonLayoutTests: XCTestCase {
    func testCloseButtonUsesLargeHitTargetInsideCompactTabs() {
        XCTAssertGreaterThanOrEqual(UDTabCloseButtonLayout.hitWidth, 28)
        XCTAssertGreaterThanOrEqual(UDTabCloseButtonLayout.hitHeight, 28)
    }

    func testCloseButtonVisibleChromeStaysCompact() {
        XCTAssertLessThan(UDTabCloseButtonLayout.visibleSize, UDTabCloseButtonLayout.hitWidth)
        XCTAssertLessThan(UDTabCloseButtonLayout.visibleSize, UDTabCloseButtonLayout.hitHeight)
    }

    func testCloseButtonVisibleChromeSitsNearTabTitle() {
        XCTAssertEqual(UDTabCloseButtonLayout.visibleLeadingInset, 0)
        XCTAssertGreaterThan(UDTabCloseButtonLayout.visibleTrailingInset, 0)
        XCTAssertLessThanOrEqual(UDTabLayout.closeButtonSpacing, 4)
        XCTAssertLessThan(
            UDTabLayout.closeButtonSpacing + (UDTabCloseButtonLayout.visibleSize / 2),
            UDTabLayout.contentSpacing + (UDTabCloseButtonLayout.hitWidth / 2)
        )
    }

    func testTabTrailingPaddingIsTighterThanLeadingPadding() {
        XCTAssertLessThan(UDTabLayout.trailingPadding, UDTabLayout.leadingPadding)
    }
}
