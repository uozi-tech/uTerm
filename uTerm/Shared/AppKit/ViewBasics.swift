import AppKit
import UDesignKit

// 被控进程（uTermRemoteHost）也编这个文件：只放不依赖别处的小件。

/// 一块纯色（分隔线、底色），跟着深浅色和强调色变。
final class FillView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }

    init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 横或竖的 1pt 分隔线。
    static func hairline(vertical: Bool = false) -> FillView {
        let line = FillView(UDNSColor.border)
        (vertical ? line.widthAnchor : line.heightAnchor).constraint(equalToConstant: 1).isActive = true
        return line
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = color.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

extension NSView {
    /// 直接摆位置时用：没变就不写。按钮这类控件给同样的 `frame` 也会整块重画，拉伸窗口时每一帧都白画一遍。
    func place(_ rect: NSRect) {
        if frame != rect { frame = rect }
    }

    /// `child` 四边贴着自己，可留边。
    func fill(with child: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        // 一行摆进更高的格子时，让这一行自己被拉高；不然它会和里面的文字抢，把两行字撑开。
        if let row = child as? NSStackView, row.orientation == .horizontal { row.setHuggingPriority(.init(1), for: .vertical) }
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            child.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
    }

    func pinned(width: CGFloat? = nil, height: CGFloat? = nil) -> Self {
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let height { heightAnchor.constraint(equalToConstant: height).isActive = true }
        return self
    }
}

extension NSTextField {
    /// 读屏按标题跳转时能停在这里。文字控件的无障碍元素是它的 cell，设在视图上不算。
    func markAsHeading() { cell?.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading")) }
}

extension NSLayoutConstraint {
    func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
