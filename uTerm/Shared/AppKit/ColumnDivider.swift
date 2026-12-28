import AppKit
import SwiftUI
import UDesignKit

/// 两栏之间可以拖的 1pt 竖线：命中区比线宽，悬停和拖动时浮出一条粗一点的浅强调色。
final class ColumnDivider: NSView {
    private let range: ClosedRange<CGFloat>
    /// 1：线往右拖，那一栏变宽；-1 相反。
    private let sign: CGFloat
    private let width: () -> CGFloat
    private let resize: (CGFloat) -> Void
    /// 松手后调用一次，持久化放这里。
    var onEnded: (() -> Void)?
    /// 悬停和拖动时浮出来的一条：1pt 太细，不像能拖。
    private let highlight = FillView(NSColor(UD.accentDivider))
    private var isHot = false { didSet { highlight.isHidden = !(Self.catalogHot ?? isHot) } }
    /// 画廊、测试用：非 nil 时一律按这个悬停状态画。App 里恒为 nil。
    static var catalogHot: Bool?
    private var isDragging = false

    init(range: ClosedRange<CGFloat>, sign: CGFloat, width: @escaping () -> CGFloat, resize: @escaping (CGFloat) -> Void) {
        self.range = range
        self.sign = sign
        self.width = width
        self.resize = resize
        super.init(frame: .zero)
        _ = pinned(width: 1)
        clipsToBounds = false
        highlight.isHidden = Self.catalogHot != true
        highlight.translatesAutoresizingMaskIntoConstraints = false
        addSubview(highlight)
        NSLayoutConstraint.activate([highlight.centerXAnchor.constraint(equalTo: centerXAnchor), highlight.widthAnchor.constraint(equalToConstant: UDPaneDividerHighlight.thickness),
                                     highlight.topAnchor.constraint(equalTo: topAnchor), highlight.bottomAnchor.constraint(equalTo: bottomAnchor)])
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel(String(localized: "调整列宽"))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var hitArea: NSRect { bounds.insetBy(dx: -(UD.Layout.dividerHitWidth - 1) / 2, dy: 0) }

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && hitArea.contains(convert(point, from: superview)) ? self : nil }
    override func resetCursorRects() { addCursorRect(hitArea, cursor: .columnResize) }
    override func mouseEntered(with event: NSEvent) { isHot = true }
    override func mouseExited(with event: NSEvent) { if !isDragging { isHot = false } }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow.x, base = width()
        let direction = sign * (userInterfaceLayoutDirection == .rightToLeft ? -1 : 1)
        isDragging = true
        isHot = true
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]), next.type == .leftMouseDragged {
            resize(min(range.upperBound, max(range.lowerBound, base + (next.locationInWindow.x - start) * direction)))
            window.layoutIfNeeded()
        }
        isDragging = false
        isHot = false
        onEnded?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setFill()
        bounds.fill()
    }
}

extension NSStackView {
    /// 左右并排的几栏，每一栏都从顶到底；藏起来的不占地方。
    static func columns(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.distribution = .fill
        row.spacing = 0
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: row.topAnchor), view.bottomAnchor.constraint(equalTo: row.bottomAnchor)])
        }
        // 分隔线悬停时比 1pt 宽，要画在两侧的栏上面。只改前后，不改左右。
        row.sortSubviews({ first, second, _ in first is ColumnDivider ? .orderedDescending : second is ColumnDivider ? .orderedAscending : .orderedSame }, context: nil)
        return row
    }
}
