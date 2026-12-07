import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 键盘条两端的键不进屏幕圆角（实机反馈：Duo 内屏横握、竖握，外屏也是，键盘条往下伸进 Home 条那一截之后，
/// 最左的面板键、最右的键盘键有一截画到了屏幕圆角外面）。
///
/// 修之前 Duo 模拟器展开横握的读数：屏幕 951×669、圆角 55，两端的键离侧边 10、离底边 10，键帽外角离圆弧
/// 还差十几点（在圆弧外面）。
@MainActor
final class MKeyBarCornerTests: XCTestCase {
    private final class Probe {
        var leading: CGRect = .zero
        var trailing: CGRect = .zero
    }

    private struct Harness: View {
        let probe: Probe

        var body: some View {
            VStack(spacing: 0) {
                Color.blue
                MKeyBar(panel: .constant(Int?.none), softKeyboardUp: .constant(false)) {
                    Color.red.frame(width: MKeyCapMetrics.minWidth, height: MKeyCapMetrics.height)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.leading = $0 }
                } row: {
                    Color.green.frame(width: 40, height: MKeyCapMetrics.height)
                } trailing: {
                    Color.red.frame(width: MKeyCapMetrics.minWidth, height: MKeyCapMetrics.height)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.trailing = $0 }
                } content: { _ in
                    EmptyView()
                }
            }
        }
    }

    // MARK: - 算法

    func testSideInsetMath() {
        let r = MRadius.sm
        // 键帽离底边 15（键盘条收回 Home 条之后的位置）、圆角 55：离侧边至少 47 − √(37² − 32²) ≈ 28.4。
        XCTAssertEqual(MKeyBarCornerClearance.sideInset(cornerRadius: 55, capBottomGap: 15, capRadius: r, margin: 10),
                       47 - (37.0 * 37 - 32 * 32).squareRoot(), accuracy: 0.01)
        XCTAssertEqual(MKeyBarCornerClearance.sideInset(cornerRadius: 55, capBottomGap: 50, capRadius: r, margin: 10), 0,
                       "键帽高过圆弧：不用让")
        XCTAssertEqual(MKeyBarCornerClearance.sideInset(cornerRadius: 0, capBottomGap: 0, capRadius: r, margin: 10), 0,
                       "没有圆角（读不到）：不让")
        XCTAssertEqual(MKeyBarCornerClearance.sideInset(cornerRadius: 55, capBottomGap: 6, capRadius: r, margin: 10), 47,
                       "离底边比要留的还近：整个挪出圆角那一段")
    }

    /// 藏着的标签页把整格挪到屏外：不按它算圆角，否则边距越算越大，整排键盘条把工作区撑破
    /// （TF 1657 实机：Duo 横握打开配对 Mac 的 Code 标签页，行在 x ≈ −99 699，左边距算成 99 710，下一轮 198 991；
    /// Code 标签页只剩顶上 55pt，键盘条压进右侧状态栏那一列）。
    func testRowOutsideTheWindowKeepsTheBasePadding() {
        let corners = MWindowCorners(size: CGSize(width: 951, height: 669), bottomLeft: 55, bottomRight: 55)
        for row in [CGRect(x: -99_699, y: 587, width: 566, height: 48),
                    CGRect(x: -198_962.5, y: 611, width: 199_093, height: 48),
                    CGRect(x: 960, y: 611, width: 400, height: 48)] {
            XCTAssertEqual(MKeyBarCornerClearance.padding(base: 10, row: row, corners: corners, edge: .left), 10, "\(row)")
            XCTAssertEqual(MKeyBarCornerClearance.padding(base: 10, row: row, corners: corners, edge: .right), 10, "\(row)")
        }
    }

    /// 无论坐标怎么来，让出的最多一个圆角半径。
    func testPaddingNeverExceedsTheCornerRadius() {
        let corners = MWindowCorners(size: CGSize(width: 951, height: 669), bottomLeft: 55, bottomRight: 55)
        for x in stride(from: 0.0, through: 900, by: 50) {
            let row = CGRect(x: x, y: 669 - 15 - 38 - 5, width: 951 - x, height: 48)
            for edge in [MKeyBarCornerClearance.HorizontalEdgeSide.left, .right] {
                XCTAssertLessThanOrEqual(MKeyBarCornerClearance.padding(base: 10, row: row, corners: corners, edge: edge), 65)
            }
        }
    }

    func testPaddingCountsFromTheRowEdge() {
        let corners = MWindowCorners(size: CGSize(width: 951, height: 669), bottomLeft: 55, bottomRight: 55)
        // 行从屏幕左边起、右边让出 84 的侧列；键帽底离屏幕底 15。
        let row = CGRect(x: 0, y: 669 - 15 - 38 - 5, width: 867, height: 48)
        let left = MKeyBarCornerClearance.padding(base: 10, row: row, corners: corners, edge: .left)
        let right = MKeyBarCornerClearance.padding(base: 10, row: row, corners: corners, edge: .right)
        XCTAssertEqual(left, 29, "左边贴着屏幕角")
        XCTAssertEqual(right, 10, "右边离屏幕边已有 84，平时的边距就够")
        XCTAssertEqual(MKeyBarCornerClearance.padding(base: 10, row: row, corners: MWindowCorners(), edge: .left), 10,
                       "还没读到窗口：照平时")
    }

    /// `capBottomGap(forSideInset:)` 是 `sideInset` 反过来：键帽下沿抬到它给的高度，`sideInset` 就不超过给的侧边距。
    func testCapBottomGapInvertsSideInset() {
        let r = MRadius.sm
        for radius: CGFloat in [18, 40, 55, 62] {
            for side: CGFloat in [10, 14, 20, 30] {
                let gap = MKeyBarCornerClearance.capBottomGap(forSideInset: side, cornerRadius: radius, capRadius: r,
                                                              margin: 10)
                let inset = MKeyBarCornerClearance.sideInset(cornerRadius: radius, capBottomGap: gap, capRadius: r,
                                                             margin: 10)
                XCTAssertLessThanOrEqual(inset, side + 0.01, "R=\(radius) side=\(side) gap=\(gap)")
                if gap > 0.5 {
                    let lower = MKeyBarCornerClearance.sideInset(cornerRadius: radius, capBottomGap: gap - 0.5,
                                                                 capRadius: r, margin: 10)
                    XCTAssertGreaterThan(lower, side, "R=\(radius) side=\(side)：再低半点就要多让，说明给的是最低的那个高度")
                }
            }
        }
        XCTAssertEqual(MKeyBarCornerClearance.capBottomGap(forSideInset: 10, cornerRadius: 62, capRadius: r, margin: 10),
                       62 - r, "侧边只留平时的边距：键帽的圆角整个落在屏幕圆角开始弯之上")
        XCTAssertEqual(MKeyBarCornerClearance.capBottomGap(forSideInset: 10, cornerRadius: 0, capRadius: r, margin: 10), 0,
                       "没有圆角")
        XCTAssertEqual(MKeyBarCornerClearance.capBottomGap(forSideInset: 80, cornerRadius: 62, capRadius: r, margin: 10), 0,
                       "离侧边已经超出整段圆角")
    }

    /// 窄的键盘条往下伸多少：以两端不用额外让圆角为限。
    func testReclaimStopsWhereTheCornersWouldPushTheEndKeysIn() {
        func reclaimed(safe: CGFloat, container: CGFloat? = nil, radius: CGFloat) -> CGFloat {
            MKeyBarBottomInset.reclaimed(safeAreaBottom: safe, containerBottom: container ?? safe, cornerRadius: radius,
                                         barWidth: 402)
        }
        let kept = MKeyBarBottomInset.kept
        // 没有圆角 / 圆角还没读到：同原来的规则（只留 kept）。
        XCTAssertEqual(reclaimed(safe: 34, radius: 0), 34 - kept)
        XCTAssertEqual(reclaimed(safe: 21, radius: 0), 21 - kept)
        // iPhone 18 Pro：屏幕圆角 62、底部安全区 34。键帽要抬到离底边 53 才不用让，安全区不够高：一点也不伸。
        XCTAssertEqual(reclaimed(safe: 34, radius: 62), 0)
        // iPad Pro 11：圆角 18、安全区 20。键帽离底边 9 就够，照原来的规则收回。
        XCTAssertEqual(reclaimed(safe: 20, radius: 18), 20 - kept)
        // 圆角居中：伸到键帽下沿离底边 R − r 为止。
        let radius: CGFloat = 40
        let rowGap = radius - MRadius.sm - MKeyCapMetrics.verticalHitInset
        XCTAssertEqual(reclaimed(safe: 34, radius: radius), 34 - rowGap)
        XCTAssertEqual(MKeyBarCornerClearance.sideInset(cornerRadius: radius,
                                                        capBottomGap: rowGap + MKeyCapMetrics.verticalHitInset,
                                                        capRadius: MRadius.sm, margin: 10), 0, "伸到那里两端不用让")
        // 安全区为 0 / 比要留的还小 / 下面是键盘：不伸。
        XCTAssertEqual(reclaimed(safe: 0, radius: 62), 0)
        XCTAssertEqual(reclaimed(safe: 6, radius: 18), 0)
        XCTAssertEqual(reclaimed(safe: 336, container: 34, radius: 0), 0, "软键盘弹着：不往键盘里伸")
    }

    /// 宽的键盘条照旧伸到底（两端往里让圆角）：横屏、Duo 展开高度紧，宽度不差两端那一截。
    /// 用户实测：Duo 展开横屏键盘条不伸，键下面空着 40 多点。
    func testWideBarsReclaimAllTheWayDown() {
        func reclaimed(safe: CGFloat, radius: CGFloat, width: CGFloat) -> CGFloat {
            MKeyBarBottomInset.reclaimed(safeAreaBottom: safe, containerBottom: safe, cornerRadius: radius, barWidth: width)
        }
        let kept = MKeyBarBottomInset.kept
        let threshold = MKeyBarBottomInset.liftBelowBarWidth
        // Duo 展开横屏（扣掉侧列约 867pt）、iPhone 横屏：圆角再大也伸到底。
        XCTAssertEqual(reclaimed(safe: 21, radius: 62, width: 867), 21 - kept)
        XCTAssertEqual(reclaimed(safe: 34, radius: 62, width: threshold), 34 - kept)
        // 还没量到宽度：同没读到圆角，照旧伸到底。
        XCTAssertEqual(reclaimed(safe: 34, radius: 62, width: 0), 34 - kept)
        // 窄的（iPhone 竖握、Duo 外屏、分屏后的一格）：为两端不让圆角少伸。
        XCTAssertEqual(reclaimed(safe: 34, radius: 62, width: threshold - 1), 0)
        XCTAssertEqual(reclaimed(safe: 34, radius: 62, width: 382), 0)
        // 下面是键盘：多宽都不伸。
        XCTAssertEqual(MKeyBarBottomInset.reclaimed(safeAreaBottom: 336, containerBottom: 21, cornerRadius: 62,
                                                    barWidth: 867), 0)
    }

    // MARK: - 实际排版

    /// 全屏铺开、键盘条贴底：往下伸多少按这台的安全区与屏幕圆角算（`MKeyBarBottomInset.reclaimed(…cornerRadius:)`）。
    func testKeyBarReclaimsOnlyAsFarAsTheCornersAllow() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("iOS 26 才读得到窗口圆角") }
        defer { MobileProbeWindow.closeAll() }
        let probe = Probe()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, rootView: Harness(probe: probe))
        host.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(800))
        let concentric = UIView(frame: window.bounds)
        concentric.cornerConfiguration = .corners(radius: .containerConcentric())
        window.addSubview(concentric)
        defer { concentric.removeFromSuperview() }
        window.layoutIfNeeded()
        let radius = max(concentric.effectiveRadius(corner: .bottomLeft), concentric.effectiveRadius(corner: .bottomRight))
        let safe = window.safeAreaInsets.bottom
        let expected = safe - MKeyBarBottomInset.reclaimed(safeAreaBottom: safe, containerBottom: safe, cornerRadius: radius,
                                                           barWidth: window.bounds.width)
        // 这个夹具里两端的「键」就是整行高（没有上下撑开的命中区），它的下沿就是这一行的下沿。
        let rowGap = window.bounds.height - probe.leading.maxY
        print("KEYBAR-RECLAIM screen=\(window.bounds.size) radius=\(radius) safe=\(safe) rowGap=\(rowGap) "
              + "expected=\(expected) leading=\(probe.leading) trailing=\(probe.trailing)")
        XCTAssertGreaterThan(probe.leading.width, 0, "没量到键")
        XCTAssertEqual(rowGap, expected, accuracy: 0.5)
    }

    /// 全屏铺开、键盘条贴底：两端键帽的外角都在屏幕圆弧里面，且离圆弧不少于 10pt。
    func testEndKeysStayInsideTheScreenCorners() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("iOS 26 才读得到窗口圆角") }
        defer { MobileProbeWindow.closeAll() }
        let probe = Probe()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, rootView: Harness(probe: probe))
        host.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(800))

        let concentric = UIView(frame: window.bounds)
        concentric.cornerConfiguration = .corners(radius: .containerConcentric())
        window.addSubview(concentric)
        defer { concentric.removeFromSuperview() }
        window.layoutIfNeeded()
        let size = window.bounds.size
        let radii = (left: concentric.effectiveRadius(corner: .bottomLeft),
                     right: concentric.effectiveRadius(corner: .bottomRight))
        print("KEYBAR-CORNER screen=\(size) radius=\(radii) safe=\(window.safeAreaInsets) "
              + "leading=\(probe.leading) trailing=\(probe.trailing)")
        guard radii.left > 0 || radii.right > 0 else { throw XCTSkip("这台没有屏幕圆角") }
        XCTAssertGreaterThan(probe.leading.width, 0, "没量到键")

        let r = MRadius.sm
        func clearance(_ key: CGRect, radius R: CGFloat, left: Bool) -> CGFloat? {
            // 键帽外下角那段圆的圆心，与屏幕圆弧的圆心。
            let corner = CGPoint(x: left ? key.minX + r : key.maxX - r, y: key.maxY - r)
            let arc = CGPoint(x: left ? R : size.width - R, y: size.height - R)
            let inQuadrant = (left ? corner.x < arc.x : corner.x > arc.x) && corner.y > arc.y
            guard inQuadrant else { return nil }
            return R - r - hypot(corner.x - arc.x, corner.y - arc.y)
        }
        if let gap = clearance(probe.leading, radius: radii.left, left: true) {
            XCTAssertGreaterThanOrEqual(gap, 10 - 0.5, "最左的键离屏幕圆角只有 \(gap)pt（负数 = 画到圆角外面）")
        }
        if let gap = clearance(probe.trailing, radius: radii.right, left: false) {
            XCTAssertGreaterThanOrEqual(gap, 10 - 0.5, "最右的键离屏幕圆角只有 \(gap)pt（负数 = 画到圆角外面）")
        }
    }
}
