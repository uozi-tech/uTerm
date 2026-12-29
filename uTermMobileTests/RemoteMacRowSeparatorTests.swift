import SwiftUI
import XCTest
@testable import uTermMobile

/// Mac 面板「Mac 上的终端」空着时，下面还有「断开全部终端」：两行之间的分隔线要从行首画起。
@MainActor
final class RemoteMacRowSeparatorTests: XCTestCase {
    func testEmptyRowSeparatorStartsAtTheRowEdge() async throws {
        let fixed = try await separatorInset { MacNoTerminalsRow() }
        XCTAssertLessThan(fixed, 24, "分隔线从中间才开始")
        // 对照：字居中又不管分隔线，系统就从字的左边画起。没有这条差别，上面那条说明不了什么。
        let centered = try await separatorInset { Text("Mac 上没有已连接的终端").frame(maxWidth: .infinity, minHeight: 50) }
        XCTAssertGreaterThan(centered, 60)
    }

    /// 第一行下面那条分隔线离这一行左边多远。
    private func separatorInset<Row: View>(@ViewBuilder row: () -> Row) async throws -> CGFloat {
        defer { MobileProbeWindow.closeAll() }
        let first = row()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 402, height: 400), placement: .visibleOnScreen, rootView: List {
            Section {
                first.listRowInsets(EdgeInsets())
                Text("断开全部终端").listRowInsets(EdgeInsets())
            }
        })
        try await Task.sleep(for: .milliseconds(500))
        // 系统把分隔线和格子并排放在列表里，不在格子里面。
        var cells: [CGRect] = [], separators: [CGRect] = []
        func walk(_ view: UIView) {
            let frame = view.convert(view.bounds, to: window)
            if view is UICollectionViewCell { cells.append(frame) }
            if String(describing: type(of: view)).contains("ListSeparator"), !view.isHidden { separators.append(frame) }
            view.subviews.forEach(walk)
        }
        walk(window)
        let top = try XCTUnwrap(cells.min { $0.minY < $1.minY })
        let line = try XCTUnwrap(separators.first { abs($0.maxY - top.maxY) < 2 }, "第一行下面没有分隔线")
        return line.minX - top.minX
    }
}
