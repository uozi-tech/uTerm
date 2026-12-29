import XCTest
@testable import uTerm

/// 手机上只看一个窗口：窗口在屏幕长边两端让开圆角和摄像头开孔，横握时上下也让一小截，空出来的地方用窗口边缘的颜色补满
/// （2026-12-28 user：先定「只收长边」，Duo 上看过之后「上下也得补」）。
final class RemoteDesktopWindowRoomTests: XCTestCase {
    private let phone = CGSize(width: 402, height: 874)
    private let phoneLandscape = CGSize(width: 874, height: 402)
    private let duo = CGSize(width: 951, height: 669)
    private let island = CGRect(x: 127, y: 0, width: 148, height: 62)

    // MARK: 让多少

    func testPortraitPhoneGivesUpTopAndBottomOnly() {
        let cutouts = RemoteDesktopWindowRoom.cutouts(screen: phone, holes: [island], safe: .zero)
        XCTAssertEqual(RemoteDesktopWindowRoom.insets(screen: phone, corners: .init(all: 62), cutouts: cutouts),
                       RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49))
    }

    /// 岛在哪头，哪头多让；另一头只让圆角。
    func testLandscapePhoneGivesUpTheIslandSideMore() {
        let left = CGRect(x: 0, y: 127, width: 62, height: 148), right = CGRect(x: 812, y: 127, width: 62, height: 148)
        func insets(_ hole: CGRect) -> RemoteDesktopEdgeInsets {
            RemoteDesktopWindowRoom.insets(screen: phoneLandscape, corners: .init(all: 62),
                                           cutouts: RemoteDesktopWindowRoom.cutouts(screen: phoneLandscape, holes: [hole], safe: .zero))
        }
        XCTAssertEqual(insets(left), RemoteDesktopEdgeInsets(left: 62, top: 14, right: 49, bottom: 14))
        XCTAssertEqual(insets(right), RemoteDesktopEdgeInsets(left: 49, top: 14, right: 62, bottom: 14))
        XCTAssertEqual(RemoteDesktopWindowRoom.room(phoneLandscape, insets: insets(left)),
                       RemoteDesktopWindowRoom.room(phoneLandscape, insets: insets(right)), "转 180° 窗口不用重调")
    }

    func testDuoInnerDisplayGivesUpAllFourSides() {
        XCTAssertEqual(RemoteDesktopWindowRoom.insets(screen: duo, corners: .init(all: 55)),
                       RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14))
    }

    /// Duo 外屏：一侧两个角几乎是直的，另一侧 59pt；摄像头在一个角上，系统还报一块放状态图标的方框。
    func testDuoCoverClearsItsCameraInBothOrientations() {
        let upright = CGSize(width: 466, height: 678), side = CGSize(width: 678, height: 466)
        let uprightInsets = RemoteDesktopWindowRoom.insets(
            screen: upright, corners: .init(topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59),
            cutouts: RemoteDesktopWindowRoom.cutouts(screen: upright, holes: [CGRect(x: 399.7, y: 29.3, width: 37, height: 37),
                                                                             CGRect(x: 382, y: 0, width: 84, height: 82)], safe: .zero))
        XCTAssertEqual(uprightInsets, RemoteDesktopEdgeInsets(left: 0, top: 68, right: 0, bottom: 45))
        let sideInsets = RemoteDesktopWindowRoom.insets(
            screen: side, corners: .init(topLeft: 59, topRight: 59, bottomLeft: 8, bottomRight: 8),
            cutouts: RemoteDesktopWindowRoom.cutouts(screen: side, holes: [CGRect(x: 29.3, y: 29.3, width: 37, height: 37)], safe: .zero))
        XCTAssertEqual(sideInsets, RemoteDesktopEdgeInsets(left: 67, top: 14, right: 45, bottom: 14))
    }

    /// 直角屏（iPhone SE）、iPad 的小圆角：切不到窗口里的东西，照旧铺满。
    func testSquareAndSmallCornersKeepTheWholeScreen() {
        XCTAssertEqual(RemoteDesktopWindowRoom.insets(screen: CGSize(width: 375, height: 667), corners: .square), .zero)
        XCTAssertEqual(RemoteDesktopWindowRoom.insets(screen: CGSize(width: 1376, height: 1032), corners: .init(all: 30)), .zero)
    }

    /// 岛上有活动时系统报的区域变大：让的距离不变，不然每来一个活动就请 Mac 重调一次窗口。
    func testLiveActivityDoesNotChangeTheRoom() {
        let busy = CGRect(x: 60, y: 0, width: 282, height: 96)
        XCTAssertEqual(RemoteDesktopWindowRoom.cutouts(screen: phone, holes: [busy], safe: .zero),
                       RemoteDesktopWindowRoom.cutouts(screen: phone, holes: [island], safe: .zero))
        XCTAssertEqual(RemoteDesktopWindowRoom.cutouts(screen: phone, holes: [], safe: .init(left: 0, top: 96, right: 0, bottom: 0)).top, 62)
    }

    /// 系统不报开孔（iOS 27.1 之前）：横握时两边安全区一样宽，两头都让。
    func testWithoutReportedHolesBothLandscapeEndsAreCleared() {
        XCTAssertEqual(RemoteDesktopWindowRoom.cutouts(screen: phoneLandscape, holes: [], safe: .init(left: 62, top: 0, right: 62, bottom: 0)),
                       RemoteDesktopEdgeInsets(left: 62, top: 0, right: 62, bottom: 0))
    }

    /// 分屏成很扁的一条时不收：能用的地方会少掉一小半。
    func testVeryShortCanvasIsLeftAlone() {
        XCTAssertEqual(RemoteDesktopWindowRoom.insets(screen: CGSize(width: 300, height: 320), corners: .init(all: 62)), .zero)
    }

    // MARK: 画面放在哪儿

    /// 「最清晰」下请 Mac 把窗口调成收短后的大小，画面照旧一比一，四个角都在屏幕圆角以内。
    private func window(on screen: CGSize, radius: CGFloat, insets: RemoteDesktopEdgeInsets) throws -> RemoteDesktopViewport {
        let room = RemoteDesktopWindowRoom.room(screen, insets: insets)
        let size = try XCTUnwrap(RemoteDesktopWindowFit.size(canvas: room, textScale: RemoteDesktopWindowFit.sharpest, displayScale: 3))
        var v = RemoteDesktopViewport(contentSize: size, viewSize: screen, corners: .init(all: radius), bleedsIntoCorners: true)
        v.windowInsets = insets
        v.pixelsPerPoint = 3
        v.nativeSize = CGSize(width: size.width * 2 / 3, height: size.height * 2 / 3)
        v.clamp()
        return v
    }

    func testFittedWindowIsOneToOneAndClearOfTheCorners() throws {
        for (screen, radius, insets) in [(phone, 62, RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49)),
                                         (phoneLandscape, 62, RemoteDesktopEdgeInsets(left: 62, top: 14, right: 49, bottom: 14)),
                                         (duo, 55, RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14))] as [(CGSize, CGFloat, RemoteDesktopEdgeInsets)] {
            let v = try window(on: screen, radius: radius, insets: insets)
            let frame = v.contentFrame
            XCTAssertNotNil(v.snappedSize, "不经缩放，字不糊")
            XCTAssertEqual(frame.minX, insets.left, accuracy: 0.7)
            XCTAssertEqual(frame.minY, insets.top, accuracy: 0.7)
            XCTAssertEqual(screen.width - frame.maxX, insets.right, accuracy: 0.7)
            XCTAssertEqual(screen.height - frame.maxY, insets.bottom, accuracy: 0.7)
            // 三颗按钮的第一颗（离窗口左、上各 26 点）整个看得见。
            let button = v.displayedPoint(of: CGPoint(x: 26 / v.contentSize.width, y: 26 / v.contentSize.height))
            XCTAssertTrue(isInside(button, screen: screen, radius: radius, margin: 6), "\(screen) 关闭按钮 \(button)")
            XCTAssertTrue(v.cornerCuts.isEmpty)
        }
    }

    private func isInside(_ p: CGPoint, screen: CGSize, radius: CGFloat, margin: CGFloat) -> Bool {
        let dx = radius - min(p.x, screen.width - p.x), dy = radius - min(p.y, screen.height - p.y)
        return dx <= 0 || dy <= 0 || hypot(dx, dy) <= radius - margin
    }

    /// 看整块屏时一切照旧。
    func testWholeScreenIsUntouched() {
        let v = RemoteDesktopViewport(contentSize: CGSize(width: 1311, height: 603), viewSize: phoneLandscape,
                                      corners: .init(all: 62), bleedsIntoCorners: true)
        XCTAssertEqual(v.contentFrame.width, 874, accuracy: 0.5)
        XCTAssertNil(v.windowEdgeFill)
        XCTAssertFalse(v.needsWindowEdgeFill)
    }

    /// 窗口调不成要的比例（横窗口在竖屏上）：整个画面居中，空出来的一大片照旧是黑的，不拿边缘颜色去糊。
    func testWindowThatDoesNotFillTheRoomStaysCentredOnBlack() {
        var v = RemoteDesktopViewport(contentSize: CGSize(width: 1200, height: 800), viewSize: phone, corners: .init(all: 62), bleedsIntoCorners: true)
        v.windowInsets = RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49)
        XCTAssertEqual(v.contentFrame.midY, phone.height / 2, accuracy: 0.5)
        XCTAssertEqual(v.contentFrame.width, phone.width, accuracy: 0.5)
        XCTAssertNil(v.windowEdgeFill)
    }

    /// 键盘弹着：画面不缩小、底边贴着键盘条；光标顶到窗口最上面时窗口上沿能拖到圆角和灵动岛下面。
    func testKeyboardKeepsTheSizeAndTheTitleBarCanBePulledClear() throws {
        let insets = RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49)
        let rest = try window(on: phone, radius: 62, insets: insets)
        var v = rest
        v.resize(to: CGSize(width: 402, height: 480), fitting: phone)
        XCTAssertEqual(v.contentFrame.height, rest.contentFrame.height, accuracy: 0.5)
        XCTAssertEqual(v.contentFrame.maxY, 480, accuracy: 0.5, "底边不是屏幕底边，不留空")
        v.ensureVisible(.zero, margin: 62)
        XCTAssertEqual(v.contentFrame.minY, 62, accuracy: 0.5)
        v.resize(to: phone, fitting: nil)
        XCTAssertEqual(v.contentFrame, rest.contentFrame, "收起键盘回到原来的样子")
    }

    /// 只露着键盘条、画面还放得下：往上挪到贴着键盘条，下面不留空。
    func testKeyBarAloneOnlyClosesTheBottomGap() throws {
        var v = try window(on: phone, radius: 62, insets: RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49))
        v.resize(to: CGSize(width: 402, height: 820), fitting: phone)
        XCTAssertEqual(v.contentFrame.maxY, 820, accuracy: 0.7)
        XCTAssertEqual(v.windowEdgeFill?.edges[3], RemoteDesktopWindowEdgeFill.Piece.none)
    }

    /// 捏合放大一路连续，不会在画面刚好盖满屏幕的那一刻跳一下；放大后角上的东西能拖出圆角。
    func testZoomingIsContinuousAndCornersStayReachable() throws {
        var v = try window(on: duo, radius: 55, insets: RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14))
        var last = v.contentFrame
        for _ in 0..<120 {
            v.zoom(by: 1.005, anchor: CGPoint(x: duo.width / 2, y: duo.height / 2))
            let frame = v.contentFrame
            XCTAssertLessThan(abs(frame.minX - last.minX), 5, "缩放 \(v.zoom)")
            XCTAssertLessThan(abs(frame.minY - last.minY), 5)
            last = frame
        }
        v.pan(by: CGSize(width: 2000, height: 2000))
        XCTAssertEqual(v.contentFrame.minX, 41, accuracy: 0.5)
        XCTAssertEqual(v.contentFrame.minY, 14, accuracy: 0.5)
    }

    // MARK: 补边

    /// 露出来的那块对应画面上的哪儿（Mac 的点）。
    private func sampled(_ piece: RemoteDesktopWindowEdgeFill.Piece, _ content: CGSize) -> CGRect {
        let kx = content.width / piece.picture.width, ky = content.height / piece.picture.height
        return CGRect(x: (piece.clip.minX - piece.picture.minX) * kx, y: (piece.clip.minY - piece.picture.minY) * ky,
                      width: piece.clip.width * kx, height: piece.clip.height * ky)
    }

    /// 每一段露出来的正好是画面最边上那一小截，几段合起来把空处盖满，也不取窗口圆角外面的黑色。
    func testEdgeFillCoversEveryGapWithTheWindowsOwnEdge() throws {
        for (screen, insets) in [(phone, RemoteDesktopEdgeInsets(left: 0, top: 62, right: 0, bottom: 49)),
                                 (phoneLandscape, RemoteDesktopEdgeInsets(left: 62, top: 14, right: 49, bottom: 14)),
                                 (duo, RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14))] {
            let v = try window(on: screen, radius: 55, insets: insets)
            let fill = try XCTUnwrap(v.windowEdgeFill), frame = v.contentFrame, content = v.contentSize
            XCTAssertEqual(fill.cornerRadius, 30 * frame.width / content.width, accuracy: 0.01)
            XCTAssertEqual(fill.edges.map { !$0.clip.isEmpty }, [insets.left > 0, true, insets.right > 0, true])

            // 离窗口左上角、右上角……这么近的地方在画面里是黑的，哪一段都不能取到（圆角外面：横竖都不到 16 点，且不在 3…7 点外）。
            let inner = CGRect(origin: .zero, size: content)
            for piece in (fill.edges + fill.corners) where !piece.clip.isEmpty {
                let area = sampled(piece, content)
                XCTAssertTrue(inner.insetBy(dx: 2.9, dy: 2.9).contains(area), "\(screen) 取到了画面外或描边上：\(area)")
                let nearX = min(area.minX, content.width - area.maxX), nearY = min(area.minY, content.height - area.maxY)
                XCTAssertGreaterThanOrEqual(max(nearX, nearY), 16 - 0.05, "角上是黑的：\(area)")
            }
            // 边上那几段沿着边不拉伸：侧栏的分隔线、标题栏的下沿接得上。
            let left = sampled(fill.edges[0], content), top = sampled(fill.edges[1], content)
            if insets.left > 0 {
                XCTAssertEqual(left.minY, 16, accuracy: 0.05)
                XCTAssertEqual(left.height, content.height - 32, accuracy: 0.05)
            }
            XCTAssertEqual(top.minX, 16, accuracy: 0.05)
            XCTAssertEqual(top.width, content.width - 32, accuracy: 0.05)

            // 画面（切成圆角，角上按方块算）以外的每一处都有东西盖着。
            let covers = (fill.edges + fill.corners).filter { !$0.clip.isEmpty }.map { $0.clip.insetBy(dx: -0.4, dy: -0.4) }
            let r = fill.cornerRadius * 0.29
            for i in 0..<120 {
                for j in 0..<120 {
                    // 取格子正中：正好落在边线上的点不算在矩形里。
                    let p = CGPoint(x: screen.width * (CGFloat(i) + 0.5) / 120, y: screen.height * (CGFloat(j) + 0.5) / 120)
                    let corner = min(p.x - frame.minX, frame.maxX - p.x) < r && min(p.y - frame.minY, frame.maxY - p.y) < r
                    guard corner || !frame.contains(p) else { continue }
                    XCTAssertTrue(covers.contains { $0.contains(p) }, "\(screen) \(p) 没盖住")
                }
            }
        }
    }

    /// Mac 的屏幕放不下要的那么高：窗口矮一截，多空出来的上下也补上，不留黑边。
    func testShorterWindowIsFilledAboveAndBelow() throws {
        let insets = RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14)
        var v = RemoteDesktopViewport(contentSize: CGSize(width: 1303, height: 920), viewSize: duo, corners: .init(all: 55), bleedsIntoCorners: true)
        v.windowInsets = insets
        let fill = try XCTUnwrap(v.windowEdgeFill), frame = v.contentFrame
        XCTAssertEqual(frame.minX, 41, accuracy: 0.5)
        XCTAssertGreaterThan(frame.minY, 20)
        XCTAssertEqual(fill.edges[1].clip.minY, 0)
        XCTAssertGreaterThan(fill.edges[1].clip.maxY, frame.minY)
        XCTAssertEqual(fill.edges[3].clip.maxY, duo.height, accuracy: 0.01)
    }
}
