import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// AppKit 界面的自适应检查：摆到几种宽度，看有没有被压没的控件、顶出去的内容、同一行里高矮不一的控件。
@MainActor
enum LayoutProbe {
    static func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    static func isShown(_ view: NSView, in root: NSView) -> Bool {
        var current: NSView? = view
        while let node = current, node !== root {
            if node.isHidden { return false }
            current = node.superview
        }
        return true
    }

    /// 会自己换行、改高度的内容要布局几趟才定。
    static func layout(_ view: NSView, _ size: NSSize) {
        view.frame = NSRect(origin: .zero, size: size)
        for _ in 0..<4 {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }
    }

    /// 按钮、开关保持自己的宽度，并且都在可见宽度之内。
    static func assertControlsIntact(in root: NSView, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        for view in descendants(of: root) where isShown(view, in: root) {
            guard view is UDButtonView || view is UDToggleView || view is UDIconButtonView || view is UDMoreButtonView else { continue }
            let frame = view.convert(view.bounds, to: root), name = view.accessibilityLabel() ?? "\(type(of: view))"
            XCTAssertGreaterThanOrEqual(frame.width, view.intrinsicContentSize.width - 0.5, "\(context)：「\(name)」被压窄", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, root.bounds.maxX + 0.5, "\(context)：「\(name)」顶出右边", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(context)：「\(name)」顶出左边", file: file, line: line)
        }
    }

    /// 同一横排里的输入框、按钮、下拉、分段等高（开关和小图标不算）。
    static func assertEvenControls(in root: NSView, _ context: String, tolerance: CGFloat = 2.5, file: StaticString = #filePath, line: UInt = #line) {
        for case let row as NSStackView in descendants(of: root) where row.orientation == .horizontal && isShown(row, in: root) {
            let controls = row.arrangedSubviews.filter { !$0.isHidden && ($0 is UDButtonView || $0 is UDTextFieldView || $0 is UDNumberFieldView) }
            guard let low = controls.map(\.frame.height).min(), let high = controls.map(\.frame.height).max() else { continue }
            XCTAssertLessThanOrEqual(high - low, tolerance, "\(context)：同一行控件高 \(low) 和 \(high)", file: file, line: line)
        }
    }
}
