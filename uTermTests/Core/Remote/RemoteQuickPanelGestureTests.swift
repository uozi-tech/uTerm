import CoreGraphics
import XCTest
@testable import uTerm

/// 快捷面板（按住浮动胶囊呼出）上的功能怎么排、怎么选。
final class RemoteQuickPanelGestureTests: XCTestCase {
    private let landscape = CGRect(x: 8, y: 16, width: 884, height: 380)

    /// 胶囊在右下角：八项整列往上挪，全在屏幕里，互不重叠。
    func test_column_stays_on_screen_near_a_corner() {
        for bounds in [CGRect(x: 8, y: 60, width: 386, height: 760), landscape] {
            for direction in [CGFloat(-1), 1] {
                let origin = CGPoint(x: direction < 0 ? bounds.maxX - 30 : bounds.minX + 30, y: bounds.maxY - 30)
                let layout = RemoteQuickPanelLayout(origin: origin, direction: direction, count: 8, in: bounds)
                for index in 0..<8 {
                    XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(layout.frame(index)), "\(index)：\(layout.frame(index)) 不在 \(bounds)")
                    if index > 0 { XCTAssertGreaterThanOrEqual(layout.frame(index).minY, layout.frame(index - 1).maxY) }
                }
            }
        }
    }

    /// 横握弹着键盘只剩一百多点高：能放几项算得准，放进去不出界。
    func test_capacity_matches_what_fits() {
        for height in stride(from: CGFloat(60), through: 400, by: 17) {
            let bounds = CGRect(x: 0, y: 0, width: 900, height: height), count = RemoteQuickPanelLayout.capacity(height: height)
            let layout = RemoteQuickPanelLayout(origin: CGPoint(x: 870, y: height), direction: -1, count: count, in: bounds)
            XCTAssertGreaterThanOrEqual(layout.frame(0).minY, -0.01)
            XCTAssertLessThanOrEqual(layout.frame(count - 1).maxY, height + 0.01)
        }
    }

    func test_selection_follows_the_finger_and_cancels_back_home() {
        let origin = CGPoint(x: 46, y: 200)
        let layout = RemoteQuickPanelLayout(origin: origin, direction: 1, count: 4, in: landscape)
        XCTAssertNil(layout.selection(at: origin), "刚打开不选任何一项")
        XCTAssertNil(layout.selection(at: CGPoint(x: 60, y: 205)))
        for index in 0..<4 {
            XCTAssertEqual(layout.selection(at: layout.anchors[index]), index)
            XCTAssertEqual(layout.selection(at: CGPoint(x: layout.frame(index).midX, y: layout.frame(index).midY)), index)
        }
        XCTAssertEqual(layout.selection(at: CGPoint(x: 50, y: 90)), 0, "只往上滑也选得到最上面那项")
        XCTAssertNil(layout.selection(at: CGPoint(x: 5, y: 200)), "往屏幕边上滑是取消")
    }
}
