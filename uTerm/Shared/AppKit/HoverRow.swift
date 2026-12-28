import AppKit
import SwiftUI
import UDesignKit

/// 可点的一行（侧栏、选择列表）：内容由子类或调用方放进来，底色随选中与悬停变。
///
/// 是真的按钮：键盘可达、读屏能按下，焦点环沿圆角画。里面的视图不接鼠标。
class HoverRow: NSButton {
    var isSelected = false { didSet { if isSelected != oldValue { stateChanged() } } }
    private(set) var isHovering = false { didSet {
        guard isHovering != oldValue else { return }
        needsDisplay = true
        onHoverChange?(isHovering)
    } }
    var onPress: (() -> Void)?
    /// 按住拖出几个点时调用（拖行排序）；设了它，按下后没拖开、松手才算点按。
    var onDrag: ((NSEvent) -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    var radius: CGFloat = 7
    var selectedFill: () -> NSColor = { NSColor(UD.accentSoft) }
    /// 通栏列表（主机、快捷命令）选中的中性灰，四周不留白。
    static let neutralFill = NSColor(Color.primary.opacity(0.06))

    init(_ name: String, onPress: (() -> Void)? = nil) {
        self.onPress = onPress
        super.init(frame: .zero)
        title = name
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(pressed)
        // `NSButton` 默认由 cell 代表自己，在视图上设的名字、选中态读屏读不到；改由视图自己当元素。
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name)
        setContentHuggingPriority(.init(1), for: .horizontal)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 选中变了：子类换文字颜色、图标。
    func stateChanged() {
        setAccessibilitySelected(isSelected)
        needsDisplay = true
    }

    @objc private func pressed() { onPress?() }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        pressed()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard let onDrag, let window else { return super.mouseDown(with: event) }
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { performClick(nil) }
                return
            }
            let start = event.locationInWindow, now = next.locationInWindow
            if hypot(now.x - start.x, now.y - start.y) > 4 { return onDrag(event) }
        }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    /// 列表滚动把这一行从指针下挪走时收不到 exited。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if isHovering, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { isHovering = false }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovering = false }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var shape: NSBezierPath { NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius) }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected || isHovering else { return }
        (isSelected ? selectedFill() : UDNSColor.rowHover).setFill()
        shape.fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { shape.fill() }
}

/// 和页面同底、细边框圈出来的一格；选中时边框换强调色。
class BorderedRow: HoverRow {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        (isSelected ? UDNSColor.accentLine : UDNSColor.border).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }
}

/// 虚线描边的「添加」按钮，列表尾部通栏。
final class DashedAddButton: HoverRow {
    private let icon: UDSymbolView
    private let label: UDLabel

    init(_ title: String, onPress: @escaping () -> Void) {
        icon = UDSymbolView("plus", size: 10, weight: .semibold, color: UDNSColor.text2)
        label = UDLabel(title, style: .note, color: UDNSColor.text2, lines: 1)
        super.init(title, onPress: onPress)
        radius = UD.Radius.md
        label.setAccessibilityElement(false)
        let content = UDDialogStack.row([icon, label], spacing: 6)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            content.centerXAnchor.constraint(equalTo: centerXAnchor), content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = isHovering ? UDNSColor.text : UDNSColor.text2
        icon.color = color
        label.color = color
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        path.setLineDash([4, 3], count: 2, phase: 0)
        (isHovering ? UDNSColor.text3 : UDNSColor.borderHi).setStroke()
        path.stroke()
    }
}

extension NSAttributedString {
    /// 一行文字，`query` 命中的字换颜色、垫底色；默认琥珀色。
    static func highlighting(_ text: String, _ query: String, _ style: UDTextStyle, _ color: NSColor, _ truncation: NSLineBreakMode,
                             ink: NSColor = UDNSColor.warning, fill: NSColor = UDNSColor.warning.withAlphaComponent(0.35)) -> NSAttributedString {
        var attributes = style.attributes(color: color)
        let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        attributes[.paragraphStyle] = paragraph
        let result = NSMutableAttributedString(string: text, attributes: attributes)
        for range in HighlightedText.ranges(of: query, in: text) {
            result.addAttributes([.foregroundColor: ink, .backgroundColor: fill], range: NSRange(range, in: text))
        }
        return result
    }
}
