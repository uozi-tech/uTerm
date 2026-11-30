import XCTest
@testable import uTerm

/// 远程桌面弹出键盘：画布变矮，画面仍按键盘收着时的大小排（不缩小），底边贴着键盘条、上面那截藏着；
/// 光标往上顶到可见区上沿时画面往下挪，把藏着的那截露出来，光标往下走再挪回去。
///
/// 2026-11-30 user：「不要变小，改为画面上移」，接着「上移了之后，鼠标向上顶的时候，画面可向下移」。
final class RemoteDesktopViewportKeyboardTests: XCTestCase {
    /// Duo 横屏的画布大概这么大；显示器按画布比例建（铺满）。
    private let full = CGSize(width: 951, height: 615)
    private let lifted = CGSize(width: 951, height: 289)

    private func viewport() -> RemoteDesktopViewport {
        RemoteDesktopViewport(contentSize: CGSize(width: 1512, height: 978), viewSize: full)
    }

    private func liftedViewport() -> RemoteDesktopViewport {
        var v = viewport()
        v.resize(to: lifted, fitting: full)
        return v
    }

    func testPictureKeepsItsSizeAndSitsOnTheKeyBar() {
        let before = viewport().contentFrame
        let v = liftedViewport()
        XCTAssertEqual(v.contentFrame.width, before.width, accuracy: 0.5, "画面不缩小")
        XCTAssertEqual(v.contentFrame.height, before.height, accuracy: 0.5, "画面不缩小")
        XCTAssertEqual(v.contentFrame.maxY, lifted.height, accuracy: 0.5, "底边贴着可见区下沿（键盘条上沿）")
        XCTAssertLessThan(v.contentFrame.minY, -300, "上面那截藏在可见区外")
    }

    func testPointerPushingTheTopEdgeMovesThePictureDown() {
        var v = liftedViewport()
        let hidden = -v.contentFrame.minY
        // 光标从下面往上走，一路顶到显示器顶边。
        var pointer = CGPoint(x: 0.5, y: 0.9)
        while pointer.y > 0 {
            pointer.y = max(0, pointer.y - 0.02)
            v.ensureVisible(pointer, margin: 24)
        }
        XCTAssertEqual(v.contentFrame.minY, 0, accuracy: 0.5, "顶到显示器顶边时画面整截挪下来（原来藏着 \(hidden)）")
        XCTAssertEqual(v.contentFrame.height, viewport().contentFrame.height, accuracy: 0.5, "挪的时候大小不变")

        // 再往下走到底：画面挪回去，底边又贴着键盘条。
        while pointer.y < 1 {
            pointer.y = min(1, pointer.y + 0.02)
            v.ensureVisible(pointer, margin: 24)
        }
        XCTAssertEqual(v.contentFrame.maxY, lifted.height, accuracy: 0.5)
    }

    /// 光标在可见区里走动，画面不动（只在顶到边上时跟着挪）。
    func testPointerInsideTheVisibleAreaDoesNotMoveThePicture() {
        var v = liftedViewport()
        let frame = v.contentFrame
        v.ensureVisible(v.normalized(viewPoint: CGPoint(x: 400, y: 150)), margin: 24)
        XCTAssertEqual(v.contentFrame, frame)
    }

    func testKeyboardGoingAwayRestoresTheFit() {
        var v = liftedViewport()
        v.ensureVisible(CGPoint(x: 0.5, y: 0), margin: 24)
        v.resize(to: full, fitting: nil)
        XCTAssertEqual(v.contentFrame, viewport().contentFrame, "收起键盘回到原来的样子")
    }

    /// 放大着看某一块时弹出键盘：可见区底边对着的那一点不动（同不放大时画面底边贴着键盘条）。
    func testZoomedInKeepsWhatWasAtTheBottomAboveTheKeyBar() {
        var v = viewport()
        v.zoom(by: 2, anchor: CGPoint(x: 475, y: 300))
        let bottom = v.normalized(viewPoint: CGPoint(x: 475, y: full.height)).y
        v.resize(to: lifted, fitting: full)
        XCTAssertEqual(v.normalized(viewPoint: CGPoint(x: 475, y: lifted.height)).y, bottom, accuracy: 0.001)
    }

    /// 一进来键盘条就开着（第一次排版就是矮的）、或者点了「回到适配屏幕」：画面底边也贴着键盘条，不是居中露出中间。
    func testFirstLayoutAndResetAlsoSitOnTheKeyBar() {
        var v = RemoteDesktopViewport(contentSize: CGSize(width: 1512, height: 978), viewSize: .zero)
        v.resize(to: lifted, fitting: full)
        XCTAssertEqual(v.contentFrame.maxY, lifted.height, accuracy: 0.5, "第一次排版")

        v.zoom(by: 2, anchor: CGPoint(x: 100, y: 100))
        v.reset()
        XCTAssertEqual(v.contentFrame.height, viewport().contentFrame.height, accuracy: 0.5)
        XCTAssertEqual(v.contentFrame.maxY, lifted.height, accuracy: 0.5, "回到适配屏幕")
    }

    /// 转屏（宽度变了）不当成键盘：照常重新适配。
    func testRotationIsNotTreatedAsKeyboard() {
        var v = viewport()
        let portrait = CGSize(width: 615, height: 951)
        v.resize(to: portrait, fitting: nil)
        var fresh = RemoteDesktopViewport(contentSize: CGSize(width: 1512, height: 978), viewSize: portrait)
        fresh.clamp()
        XCTAssertEqual(v.contentFrame, fresh.contentFrame)
    }
}
