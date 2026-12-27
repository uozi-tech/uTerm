import AppKit
import SwiftUI
import UDesignKit

/// 详情栏底部的动作按钮，铺满所在列。主操作实心加白字、40 高；次操作和页面同底、细边框、38 高。
final class DetailButton: HoverRow {
    /// 主操作的底色；nil 是次操作。
    var fill: NSColor? { didSet { colorChanged() } }
    var isRunning = false { didSet { if isRunning != oldValue { spinner.isHidden = !isRunning; isRunning ? spinner.startAnimation(nil) : spinner.stopAnimation(nil); isEnabled = !isRunning } } }
    private let icon = SlotView()
    private let label: UDLabel
    private let hint: UDLabel
    private let keycap: TintBox
    private let spinner = NSProgressIndicator()

    /// - Parameter hint: 键位提示（「↵」「⌘↵」），只显示；按键由窗口接，或设 `keyEquivalent`。
    init(_ title: String, symbol: String? = nil, hint: String? = nil, fill: NSColor? = nil, onPress: @escaping () -> Void) {
        self.fill = fill
        label = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        self.hint = UDLabel(hint ?? "", style: .metric, lines: 1)
        keycap = TintBox(self.hint, .clear, radius: 4, insets: NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 5))
        super.init(title, onPress: onPress)
        radius = 9
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true
        for view in [label, self.hint] { view.setAccessibilityElement(false) }
        keycap.isHidden = hint == nil
        let row = UDDialogStack.row([spinner, icon, label, keycap], spacing: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: fill == nil ? 38 : 40),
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
        icon.show(symbol.map { UDSymbolView($0, size: 12, weight: .medium, color: fill == nil ? UDNSColor.text2 : .white) })
        label.color = ink
        hint.color = fill == nil ? UDNSColor.text2 : .white
        keycap.color = fill == nil ? NSColor(UD.fillSoft) : .white.withAlphaComponent(0.18)
        needsDisplay = true
    }

    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : isRunning ? 0.7 : 0.45 } }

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
        super.draw(dirtyRect)
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }
}

/// 并排的几枚次操作：每枚的文字都放得进等分的一格时并排，否则上下叠，不截字。
final class DetailButtonPair: NSView {
    private let buttons: [DetailButton]
    private var height: NSLayoutConstraint!

    init(_ buttons: [DetailButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        buttons.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = true
            $0.frame = NSRect(x: 0, y: 0, width: 160, height: Self.rowHeight)
            addSubview($0)
        }
        height = heightAnchor.constraint(equalToConstant: Self.rowHeight)
        height.isActive = true
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let rowHeight: CGFloat = 38, columnGap: CGFloat = 8, rowGap: CGFloat = 9

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        guard bounds.width > 60 else { return }
        let count = CGFloat(buttons.count), column = (bounds.width - Self.columnGap * (count - 1)) / count
        let sideBySide = buttons.allSatisfy { $0.naturalWidth <= column }
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        for (index, button) in buttons.enumerated() {
            let slot = CGFloat(rightToLeft && sideBySide ? buttons.count - 1 - index : index)
            button.frame = sideBySide
                ? NSRect(x: (column + Self.columnGap) * slot, y: 0, width: column, height: Self.rowHeight)
                : NSRect(x: 0, y: (Self.rowHeight + Self.rowGap) * slot, width: bounds.width, height: Self.rowHeight)
        }
        let total = sideBySide ? Self.rowHeight : Self.rowHeight * count + Self.rowGap * (count - 1)
        if height.constant != total { height.constant = total }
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
