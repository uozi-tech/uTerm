import XCTest
@testable import uTerm

final class ProviderCanvasGeometryTests: XCTestCase {
    func testPictureIsFittedAndCentred() throws {
        // 竖着的手机画面放进横着的窗口：上下顶满，左右留黑边。
        let tall = try XCTUnwrap(ProviderCanvasGeometry.fit(CGSize(width: 644, height: 1398), in: CGRect(x: 0, y: 0, width: 1000, height: 699)))
        XCTAssertEqual(tall.height, 699, accuracy: 0.001)
        XCTAssertEqual(tall.width, 322, accuracy: 0.001)
        XCTAssertEqual(tall.midX, 500, accuracy: 0.001)
        // 横着的桌面放进竖着的窗口：左右顶满。
        let wide = try XCTUnwrap(ProviderCanvasGeometry.fit(CGSize(width: 1600, height: 1000), in: CGRect(x: 0, y: 0, width: 800, height: 900)))
        XCTAssertEqual(wide, CGRect(x: 0, y: 200, width: 800, height: 500))
        XCTAssertNil(ProviderCanvasGeometry.fit(.zero, in: CGRect(x: 0, y: 0, width: 10, height: 10)))
        XCTAssertNil(ProviderCanvasGeometry.fit(CGSize(width: 10, height: 10), in: .zero))
    }

    func testPointsAreRelativeToThePictureNotTheView() {
        let picture = CGRect(x: 100, y: 50, width: 400, height: 200)
        XCTAssertEqual(ProviderCanvasGeometry.normalized(CGPoint(x: 100, y: 50), in: picture, clamped: false), CGPoint(x: 0, y: 0))
        XCTAssertEqual(ProviderCanvasGeometry.normalized(CGPoint(x: 300, y: 150), in: picture, clamped: false), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(ProviderCanvasGeometry.normalized(CGPoint(x: 500, y: 250), in: picture, clamped: false), CGPoint(x: 1, y: 1))
        // 黑边上：没按着时不算；按着拖出去时钳到边上，否则抬起会丢。
        XCTAssertNil(ProviderCanvasGeometry.normalized(CGPoint(x: 50, y: 150), in: picture, clamped: false))
        XCTAssertEqual(ProviderCanvasGeometry.normalized(CGPoint(x: 50, y: 400), in: picture, clamped: true), CGPoint(x: 0, y: 1))
    }

    func testWheelUsesTheBrowserSignAndScalesLineSteps() {
        // AppKit 的 scrollingDeltaY 为正是内容往下走（往上翻）；协议里正的 dy 是往下翻。
        let precise = ProviderCanvasGeometry.wheel(dx: 3, dy: -12, precise: true)
        XCTAssertEqual(precise.dx, -3)
        XCTAssertEqual(precise.dy, 12)
        let line = ProviderCanvasGeometry.wheel(dx: 0, dy: 1, precise: false)
        XCTAssertEqual(line.dy, -ProviderCanvasGeometry.lineScrollPixels)
    }

    func testWindowTakesThePictureAspectAndStaysOnScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 画布 900×600、标题栏 40；画面是竖着的手机：高度不动，宽度按比例收窄，但不窄过顶栏要的宽度。
        let phone = ProviderCanvasGeometry.fittedWindowFrame(window: CGRect(x: 200, y: 100, width: 900, height: 640),
                                                             canvas: CGSize(width: 900, height: 600),
                                                             content: CGSize(width: 644, height: 1398), visible: visible)
        XCTAssertEqual(phone.height, 640)
        XCTAssertEqual(phone.width, ProviderCanvasGeometry.minWindowWidth)
        XCTAssertEqual(phone.maxY, 740, "上沿不动")
        // 超宽的画面：放不下就按可见区缩小，并挪回屏幕里。
        let wide = ProviderCanvasGeometry.fittedWindowFrame(window: CGRect(x: 900, y: 100, width: 900, height: 640),
                                                            canvas: CGSize(width: 900, height: 600),
                                                            content: CGSize(width: 5120, height: 1440), visible: visible)
        XCTAssertLessThanOrEqual(wide.width, visible.width)
        XCTAssertLessThanOrEqual(wide.maxX, visible.maxX)
        XCTAssertEqual((wide.width) / (wide.height - 40), 5120.0 / 1440.0, accuracy: 0.01)
    }
}
