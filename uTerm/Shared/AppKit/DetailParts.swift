import AppKit
import SwiftUI
import UDesignKit

/// 详情栏底部的动作按钮，铺满所在列。主操作实心加白字，四周一圈同色柔光；次操作和页面同底、细边框。都一样高。
/// 几枚叠在一起用 `stack(_:)`，间距统一。图标一组里要么都有，要么都没有。
final class DetailButton: HoverRow {
    /// 主操作的底色；nil 是次操作。
    var fill: NSColor? { didSet { colorChanged() } }
    var isRunning = false { didSet { if isRunning != oldValue { spinner.isHidden = !isRunning; isRunning ? spinner.startAnimation(nil) : spinner.stopAnimation(nil); isEnabled = !isRunning } } }
    private let icon = SlotView()
    private let label: UDLabel
    private let hint: UDLabel
    private let keycap: TintBox
    private let spinner = NSProgressIndicator()

    static let height: CGFloat = 38, spacing: CGFloat = 8

    static func stack(_ rows: [NSView]) -> NSView { UDDialogStack.group(rows, spacing: spacing) }

    /// - Parameter hint: 键位提示（「↵」「⌘↵」），只显示；按键由窗口接，或设 `keyEquivalent`。
    init(_ title: String, symbol: String? = nil, hint: String? = nil, fill: NSColor? = nil, onPress: @escaping () -> Void) {
        self.fill = fill
        label = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        self.hint = UDLabel(hint ?? "", style: .metric, lines: 1)
        keycap = TintBox(self.hint, .clear, radius: 4, insets: NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 5))
        super.init(title, onPress: onPress)
        radius = 9
        wantsLayer = true
        clipsToBounds = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true
        for view in [label, self.hint] { view.setAccessibilityElement(false) }
        keycap.isHidden = hint == nil
        let row = UDDialogStack.row([spinner, icon, label, keycap], spacing: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            row.centerXAnchor.constraint(equalTo: centerXAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -Self.sideInset * 2),
        ])
        show(symbol: symbol)
    }

    fileprivate static let sideInset: CGFloat = 6
    private var symbol: String?

    func show(title: String? = nil, symbol: String?, hint: String? = nil) {
        if let title {
            label.text = title
            self.title = title
            setAccessibilityLabel(title)
        }
        if let hint {
            self.hint.text = hint
            keycap.isHidden = hint.isEmpty
        }
        self.symbol = symbol
        colorChanged()
    }

    private func colorChanged() {
        let ink = fill == nil ? UDNSColor.text : .white
        glowChanged()
        icon.show(symbol.map { UDSymbolView($0, size: 12, weight: .medium, color: fill == nil ? UDNSColor.text2 : .white) })
        label.color = ink
        hint.color = fill == nil ? UDNSColor.text2 : .white
        keycap.color = fill == nil ? NSColor(UD.fillSoft) : .white.withAlphaComponent(0.18)
        needsDisplay = true
    }

    override var isEnabled: Bool { didSet {
        alphaValue = isEnabled ? 1 : isRunning ? 0.7 : 0.45
        glowChanged()
    } }

    /// 主操作的柔光，不可用时没有。
    private func glowChanged() {
        guard let fill, isEnabled else { return shadow = nil }
        let glow = NSShadow()
        effectiveAppearance.performAsCurrentDrawingAppearance { glow.shadowColor = NSColor(cgColor: fill.cgColor)?.withAlphaComponent(0.45) }
        glow.shadowBlurRadius = 10
        // 光往下落。偏移按视图自己的坐标算，按钮是翻转的（y 向下），正数才是往下。
        glow.shadowOffset = NSSize(width: 0, height: isFlipped ? 5 : -5)
        shadow = glow
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        glowChanged()
    }

    override func layout() {
        super.layout()
        // 形状固定，直接给出轮廓，不用系统按画面去算。
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// 文字全放下要多宽。
    fileprivate var naturalWidth: CGFloat { (subviews.first?.fittingSize.width ?? 0) + Self.sideInset * 2 }

    override func draw(_ dirtyRect: NSRect) {
        if let fill {
            (isHighlighted ? fill.blended(withFraction: 0.12, of: .black) ?? fill : fill).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            if isHovering {
                NSColor.white.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            }
            return
        }
        // 铺上页面的底，主操作的柔光才不会透进来。
        UDNSColor.panel.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        super.draw(dirtyRect)
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }
}

/// 并排的几枚次操作：每枚的文字都放得进等分的一格时并排，否则上下叠，不截字。
final class DetailButtonPair: NSView {
    private let buttons: [DetailButton]
    private var total: NSLayoutConstraint!

    init(_ buttons: [DetailButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        buttons.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = true
            $0.frame = NSRect(x: 0, y: 0, width: 160, height: DetailButton.height)
            addSubview($0)
        }
        total = heightAnchor.constraint(equalToConstant: DetailButton.height)
        total.isActive = true
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard bounds.width > 60 else { return }
        let height = DetailButton.height, gap = DetailButton.spacing, count = CGFloat(buttons.count), column = (bounds.width - gap * (count - 1)) / count
        let sideBySide = buttons.allSatisfy { $0.naturalWidth <= column }
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        for (index, button) in buttons.enumerated() {
            let slot = CGFloat(rightToLeft && sideBySide ? buttons.count - 1 - index : index)
            button.frame = sideBySide
                ? NSRect(x: (column + gap) * slot, y: 0, width: column, height: height)
                : NSRect(x: 0, y: (height + gap) * slot, width: bounds.width, height: height)
        }
        let needed = sideBySide ? height : height * count + gap * (count - 1)
        if total.constant != needed { total.constant = needed }
    }
}

/// 详情栏里的一格元信息：小号标签加一行值，太长时截断，完整内容在悬停提示里。
final class DetailMeta: NSView {
    private let caption: String
    private let label: UDLabel

    init(_ caption: String, isMonospaced: Bool = false) {
        self.caption = caption
        label = UDLabel(style: UDTextStyle(size: 13, line: 18, isMonospaced: isMonospaced), lines: 1, yieldsWidth: true)
        super.init(frame: .zero)
        fill(with: UDDialogStack.group([UDLabel(caption, style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true), label], spacing: 3))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ value: String, color: NSColor = UDNSColor.text) {
        label.text = value
        label.color = color
        label.toolTip = value
        setAccessibilityLabel("\(caption)：\(value)")
    }

    /// 两列等宽。
    static func grid(_ cells: [NSView], spacing: CGFloat = 16) -> NSView {
        UDDialogStack.group(stride(from: 0, to: cells.count, by: 2).map { index in
            let pair = NSStackView(views: Array(cells[index..<min(index + 2, cells.count)]))
            pair.distribution = .fillEqually
            pair.spacing = 12
            return pair
        }, spacing: spacing)
    }
}
