import CoreGraphics
import XCTest
@testable import uTerm

/// 手机上贴边铺满时，Mac 菜单栏那一条单独收窄，苹果菜单和时钟不被屏幕圆角切掉（2026-12-25）。
final class RemoteDesktopMenuBarFitTests: XCTestCase {
    /// Duo 内屏横握，画布铺满整屏。
    private static let duo = CGSize(width: 951, height: 669)
    private static let duoCorners = RemoteDesktopCornerRadii(all: 55)
    /// 没接显示器的 Mac 按它的比例建的虚拟屏。
    private static let matched = CGSize(width: 1280, height: 900)

    private func viewport(_ content: CGSize = matched, view: CGSize = duo, corners: RemoteDesktopCornerRadii = duoCorners,
                          menuBar: CGFloat = 30, bleeds: Bool = true) -> RemoteDesktopViewport {
        var v = RemoteDesktopViewport(contentSize: content, viewSize: view, corners: corners, bleedsIntoCorners: bleeds)
        v.menuBarHeight = menuBar
        return v
    }

    private func settled(_ viewport: RemoteDesktopViewport) -> RemoteDesktopViewport {
        var v = viewport
        for _ in 0..<200 where v.stepMenuBar(duration: 1.0 / 60) {}
        return v
    }

    // MARK: 什么时候收

    func test_matched_display_clears_both_corners() throws {
        let v = settled(viewport())
        let fit = try XCTUnwrap(v.menuBarFit)
        XCTAssertEqual(fit.height, 30 / 900, accuracy: 0.0001)
        XCTAssertEqual(fit.left, fit.right, accuracy: 0.0001)
        // 苹果图标的左上角、时钟的右上角画出来都在圆弧外。
        let y = 30 * RemoteDesktopMenuBarFit.glyphTop / 900
        for x in [RemoteDesktopMenuBarFit.builtInMargin / 1280, 1 - RemoteDesktopMenuBarFit.builtInMargin / 1280] {
            let p = v.displayedPoint(of: CGPoint(x: x, y: y))
            let edge = min(p.x, Self.duo.width - p.x)
            XCTAssertGreaterThanOrEqual(edge, RemoteDesktopMenuBarFit.cut(radius: 55, y: p.y) + 1)
        }
        XCTAssertLessThan(fit.left + fit.right, 0.07, "字瘦不了多少")
    }

    func test_landscape_iphone_needs_more() throws {
        let duo = try XCTUnwrap(viewport().menuBarRestFit)
        let phone = try XCTUnwrap(viewport(CGSize(width: 1740, height: 800), view: CGSize(width: 874, height: 402),
                                           corners: RemoteDesktopCornerRadii(all: 62)).menuBarRestFit)
        XCTAssertGreaterThan(phone.left, duo.left)
        XCTAssertLessThan(phone.left + phone.right, 0.1)
    }

    /// 真显示器比例不同，上下有黑边，画面的角已经挪到圆弧外。
    func test_letterboxed_displays_are_left_alone() {
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 1920, height: 1080), CGSize(width: 1512, height: 982)] {
            XCTAssertNil(viewport(size).menuBarRestFit, "\(size)")
        }
    }

    func test_not_needed_without_top_corners_or_menu_bar() {
        XCTAssertNil(viewport(corners: RemoteDesktopCornerRadii(bottomLeft: 55, bottomRight: 55)).menuBarRestFit, "上面有顶栏")
        XCTAssertNil(viewport(corners: .square).menuBarRestFit)
        XCTAssertNil(viewport(menuBar: 0).menuBarRestFit, "只看一个窗口、App 全屏、老 Mac")
        XCTAssertNil(viewport(bleeds: false).menuBarRestFit, "Mac 窗口里不这么做")
        XCTAssertNil(viewport(menuBar: 5000).menuBarRestFit)
    }

    /// 只有一个角在圆弧里就只收那一头。
    func test_only_the_cut_side_moves() throws {
        let fit = try XCTUnwrap(viewport(corners: RemoteDesktopCornerRadii(topLeft: 55)).menuBarRestFit)
        XCTAssertGreaterThan(fit.left, 0)
        XCTAssertEqual(fit.right, 0)
    }

    // MARK: 指针

    func test_pointer_maps_back_to_where_it_is_drawn() {
        let v = settled(viewport())
        for x in stride(from: 0.0, through: 1, by: 0.05) {
            for y in [0.0, 0.01, 0.03, 0.04, 0.5, 1] {
                let p = CGPoint(x: x, y: y)
                let back = v.source(at: v.displayedPoint(of: p))
                XCTAssertEqual(back.x, x, accuracy: 0.0001)
                XCTAssertEqual(back.y, y, accuracy: 0.0001)
            }
        }
        // 菜单栏下面原样。
        XCTAssertEqual(v.displayedPoint(of: CGPoint(x: 0.1, y: 0.5)), v.viewPoint(normalized: CGPoint(x: 0.1, y: 0.5)))
        // 落在两端补出来的地方算菜单栏的头和尾。
        XCTAssertEqual(v.source(at: CGPoint(x: 5, y: 10)).x, 0)
        XCTAssertEqual(v.source(at: CGPoint(x: Self.duo.width - 5, y: 10)).x, 1)
    }

    /// 指针在菜单栏上不用再缩画面；程序坞那头照旧让开。
    func test_pointer_on_the_menu_bar_does_not_shrink_the_picture() {
        let logo = CGPoint(x: 20 / 1280, y: 15 / 900)
        XCTAssertNotEqual(viewport(menuBar: 0).cornerPeek(for: logo), .zero)
        XCTAssertEqual(viewport().cornerPeek(for: logo), .zero)
        XCTAssertNotEqual(viewport().cornerPeek(for: CGPoint(x: 0.01, y: 0.99)), .zero)
    }

    // MARK: 动画与放大

    func test_zooming_in_restores_the_bar_and_fitting_narrows_it_again() {
        var v = settled(viewport())
        XCTAssertEqual(v.menuBarAmount, 1)
        v.setZoom(2)
        XCTAssertEqual(v.menuBarTarget, 0)
        XCTAssertTrue(v.stepMenuBar(duration: 1.0 / 60), "慢慢放回去，不是一下跳开")
        XCTAssertGreaterThan(v.menuBarAmount, 0)
        v = settled(v)
        XCTAssertNil(v.menuBarFit)
        v.reset()
        XCTAssertNotNil(settled(v).menuBarFit)
    }

    func test_vanished_menu_bar_drops_at_once() {
        var v = settled(viewport())
        v.menuBarHeight = 0
        XCTAssertNil(v.menuBarFit)
        XCTAssertFalse(v.stepMenuBar(duration: 1.0 / 60))
        XCTAssertEqual(v.menuBarAmount, 0)
    }

    /// 弹键盘画布变矮、画面不缩，菜单栏收多少也不变。
    func test_keyboard_does_not_change_the_fit() throws {
        var v = settled(viewport())
        let before = try XCTUnwrap(v.menuBarRestFit)
        v.resize(to: CGSize(width: Self.duo.width, height: 380), fitting: Self.duo)
        v.corners = RemoteDesktopCornerRadii(topLeft: 55, topRight: 55)
        let after = try XCTUnwrap(v.menuBarRestFit)
        XCTAssertEqual(after.left, before.left, accuracy: 0.0001)
        XCTAssertEqual(after.right, before.right, accuracy: 0.0001)
        XCTAssertEqual(after.height, before.height, accuracy: 0.0001)
    }

    // MARK: 图层摆放

    func test_pieces_cover_the_whole_bar_without_gaps() throws {
        let fit = try XCTUnwrap(viewport().menuBarRestFit)
        let pieces = fit.pieces(in: Self.duo)
        let bar = fit.height * Self.duo.height
        XCTAssertEqual(pieces.count, 3)
        XCTAssertTrue(pieces.allSatisfy { abs($0.clip.height - bar) < 0.001 && $0.clip.minY == 0 })
        XCTAssertEqual(pieces[0].clip.minX, 0)
        XCTAssertGreaterThan(pieces[0].clip.maxX, pieces[1].clip.minX)
        XCTAssertLessThan(pieces[2].clip.minX, pieces[1].clip.maxX)
        XCTAssertEqual(pieces[2].clip.maxX, Self.duo.width, accuracy: 0.001)
        // 中间那段正好是整条菜单栏。
        XCTAssertEqual(pieces[1].picture.minX, pieces[1].clip.minX, accuracy: 0.001)
        XCTAssertEqual(pieces[1].picture.width, pieces[1].clip.width, accuracy: 0.001)
        // 两端只露出画面最边上 4 点，里面没有图标。
        XCTAssertEqual(pieces[0].clip.width / pieces[0].picture.width * 1280, RemoteDesktopMenuBarFit.edgeSamplePoints, accuracy: 0.001)
        XCTAssertEqual(pieces[2].picture.maxX, Self.duo.width, accuracy: 0.001)
    }
}
