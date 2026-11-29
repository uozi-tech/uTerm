import XCTest
@testable import uTermMobile

/// Code 标签页列表与详情的位置。用户报（2026-11-29 Duo 录屏）：并排时收起 / 展开侧栏会闪——收起时列表当场没了、详情过几帧
/// 才铺满；展开时详情先往右挪出一片空白，列表最后一帧才出现。根因是收起的列表被扔到 -100_000，平移动画里一帧都看不见，
/// 列表宽度还跟着收起变成整屏宽。
@MainActor
final class CodeBrowserLayoutTests: XCTestCase {
    private let size = CGSize(width: 951, height: 600)

    private func layout(width: CGFloat? = nil, collapsed: Bool, detail: Bool = true) -> CodeBrowserLayout {
        CodeBrowserLayout(size: CGSize(width: width ?? size.width, height: size.height), listWidth: 300,
                          sideBySideMinWidth: 700, listCollapsed: collapsed, detailActive: detail)
    }

    func testCollapsedListWaitsJustOffTheLeftEdge() {
        let open = layout(collapsed: false)
        let closed = layout(collapsed: true)
        XCTAssertEqual(open.listX, 0)
        XCTAssertEqual(closed.listX, -301, "紧挨着屏幕左边，动画里看得见它滑出去 / 滑进来")
        XCTAssertEqual(open.listWidth, closed.listWidth, "收起时列表不变宽")
        XCTAssertEqual(open.listWidth, 300)
        // 列表右沿始终贴着详情左沿：两边一起平移，中间不露缝。
        XCTAssertEqual(open.listX + open.listWidth + 1, open.detailX)
        XCTAssertEqual(closed.listX + closed.listWidth + 1, closed.detailX)
        XCTAssertEqual(closed.dividerX, -1)
        XCTAssertEqual(closed.detailWidth, size.width)
        XCTAssertEqual(open.detailWidth, size.width - 301)
    }

    func testNarrowScreenStillHidesTheOtherLayerFarAway() {
        let detail = layout(width: 400, collapsed: false)
        XCTAssertFalse(detail.wide)
        XCTAssertEqual(detail.listX, CodeBrowserLayout.offscreen)
        XCTAssertEqual(detail.listWidth, 400)
        XCTAssertEqual(detail.detailX, 0)
        let list = layout(width: 400, collapsed: false, detail: false)
        XCTAssertEqual(list.listX, 0)
        XCTAssertEqual(list.detailX, CodeBrowserLayout.offscreen)
    }

    func testNothingToCollapseWithoutADetail() {
        let frames = layout(collapsed: true, detail: false)
        XCTAssertFalse(frames.collapsed, "没在看详情时不收起")
        XCTAssertEqual(frames.listX, 0)
        XCTAssertEqual(frames.listWidth, 300)
    }
}
