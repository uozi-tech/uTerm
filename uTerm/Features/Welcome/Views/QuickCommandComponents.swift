import AppKit
import SwiftUI
import UDesignKit

/// 快捷命令几页共用的小件。两端共用的纯逻辑（主机引用 / 目标解析 / 校验与文案）在 `QuickCommandLogic.swift`。

// MARK: - 图标 Shapes（复刻原型自绘 SVG）

/// `>_` 终端提示符字形（chevron + 下划线），14 单位坐标系，描边绘制。
struct PromptChevronShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let s = rect.width / 14
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        path.move(to: p(3, 4)); path.addLine(to: p(5.6, 6.6)); path.addLine(to: p(3, 9.2))
        path.move(to: p(7.4, 9.6)); path.addLine(to: p(11, 9.6))
        return path
    }
}

/// 并行图标：两路右向箭头（14 单位坐标系）。
struct ParallelArrowsShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let s = rect.width / 14
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        // 上行
        path.move(to: p(2, 4.3)); path.addLine(to: p(9.2, 4.3))
        path.move(to: p(7.3, 2.2)); path.addLine(to: p(9.6, 4.3)); path.addLine(to: p(7.3, 6.4))
        // 下行
        path.move(to: p(2, 9.7)); path.addLine(to: p(9.2, 9.7))
        path.move(to: p(7.3, 7.6)); path.addLine(to: p(9.6, 9.7)); path.addLine(to: p(7.3, 11.8))
        return path
    }
}

/// 把上面的描边图形画成一个 `NSView`。
final class StrokeIcon: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    private let path: (CGRect) -> Path
    private let lineWidth: CGFloat

    init(_ shape: some Shape, size: CGFloat, lineWidth: CGFloat, color: NSColor) {
        path = { shape.path(in: $0) }
        self.lineWidth = lineWidth
        self.color = color
        super.init(frame: .zero)
        _ = pinned(width: size, height: size)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func parallel(size: CGFloat = 11) -> StrokeIcon {
        StrokeIcon(ParallelArrowsShape(), size: size, lineWidth: size * 1.2 / 14, color: UDNSColor.success)
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let line = NSBezierPath(cgPath: path(bounds).cgPath)
        line.lineWidth = lineWidth
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        color.setStroke()
        line.stroke()
    }
}

/// 圆角方块里的 `>_`。AI 介入时是固定的紫色，否则跟强调色。
final class PromptGlyph: NSView {
    var isAI = false { didSet { if isAI != oldValue { needsDisplay = true } } }
    private let size: CGFloat
    private let icon: StrokeIcon

    init(size: CGFloat, isAI: Bool = false) {
        self.size = size
        self.isAI = isAI
        icon = StrokeIcon(PromptChevronShape(), size: size * 14 / 30, lineWidth: size * 1.5 / 30, color: UDNSColor.accentInk)
        super.init(frame: .zero)
        _ = pinned(width: size, height: size)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let tint = isAI ? QuickCommandTint.ai : UDNSColor.accentInk
        if icon.color != tint { icon.color = tint }
        tint.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: size * 8 / 30, yRadius: size * 8 / 30).fill()
    }
}

@MainActor
enum QuickCommandTint {
    /// 「AI 介入」固定的紫。
    static let ai = NSColor(UD.aiAccent)

    static func aiBadge() -> NSView { chip(UDSymbolView("sparkles", size: 9, color: ai), String(localized: "AI 介入"), ai) }

    /// 一台写名字，多台写「N 台并行」。
    static func hostsBadge(count: Int, firstName: String?) -> NSView? {
        if count > 1 { return chip(StrokeIcon.parallel(), String(localized: "\(count) 台并行"), UDNSColor.success, text: UDNSColor.text2) }
        return firstName.map { chip(UDStatusDotView(color: UDNSColor.success, diameter: 5), $0, nil, text: UDNSColor.text3) }
    }

    /// - Parameter tint: 底色取它的 13%；nil 画细边框。
    static func chip(_ icon: NSView, _ title: String, _ tint: NSColor?, text: NSColor? = nil) -> NSView {
        let label = UDLabel(title, style: .label, color: text ?? tint ?? UDNSColor.text3, lines: 1)
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 140).isActive = true
        label.setContentHuggingPriority(.required, for: .horizontal)
        let row = UDDialogStack.row([icon, label], spacing: 5)
        let insets = NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 8)
        let view: NSView = tint.map { TintBox(row, $0.withAlphaComponent(0.13), radius: 5, insets: insets) } ?? BorderedBox(row, insets: insets, radius: 5)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    /// 「AI 介入」开关一行：火花、说明、开关，打开时淡紫底，关着时细边框。返回的闭包换样子。
    static func toggleRow(_ content: NSView, toggle: UDToggleView) -> (view: NSView, show: (Bool) -> Void) {
        let icon = UDSymbolView("sparkles", size: 13, color: UDNSColor.text3)
        let box = TintBox(UDDialogStack.row([icon, content, toggle], spacing: 10), .clear, radius: 9, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        return (box, { isOn in
            box.color = isOn ? ai.withAlphaComponent(0.11) : .clear
            icon.color = isOn ? ai : UDNSColor.text3
        })
    }
}
