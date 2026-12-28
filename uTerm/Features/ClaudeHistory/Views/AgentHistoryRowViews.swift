import AppKit
import SwiftUI
import UDesignKit

/// 列表一行的样子（同 Claude Code Desktop 的侧栏）：只有一行名字；组里不止一种工具时前面一个小工具标记，
/// 跑着的会话在右端标状态（运行中一个灰色的呼吸灯，等人处理一个黄点，出错一个警示图标）。
///
/// 自己画：上千行里只有看得见的几十行有视图，滚进来的行重用旧的，画好的内容留在图层里，滚动时不重画。
final class AgentHistoryRowView: NSView, NSTextFieldDelegate {
    struct Content: Equatable {
        var title: String
        var tool: AgentHistoryTool?
        var isSelected = false
        var indicator = AgentHistoryRunIndicator.none
        /// 原地改名时名字换成输入框。
        var editor: AgentHistoryTitleEditor?
    }

    static let titleStyle = UDTextStyle(size: 13, line: 18)
    static let radius: CGFloat = 6
    private static let padding: CGFloat = 10, gap: CGFloat = 8, badgeSide: CGFloat = 14, markSide: CGFloat = 13

    /// 这一行在拍平列表里的 ID。
    var id = ""
    var observation: UDObservation?
    private(set) var content = Content(title: "")
    /// 读屏要念的时间、大小、分支、目录：念的时候才算，总是新的。
    var detail: () -> String? = { nil }
    var onPress: () -> Void = {}
    var onMouseDown: (NSEvent) -> Void = { _ in }
    /// 返回 true = 已经起拖，这一下不算点击。
    var onMouseDragged: (NSEvent) -> Bool = { _ in false }
    var onMouseUp: () -> Void = {}
    var makeMenu: () -> NSMenu? = { nil }

    private var pressedAt: NSPoint?
    /// 只有正在运行的那几行才有。
    private var light: BreathingDotView?
    private var field: NSTextField?
    private var more: AgentHistoryRowMoreButton?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func show(_ next: Content) {
        guard next != content else { return }
        let editor = content.editor
        content = next
        if next.indicator == .working, light == nil {
            let light = BreathingDotView(color: UDNSColor.text3, diameter: 7)
            addSubview(light, positioned: .below, relativeTo: more)
            self.light = light
        } else if next.indicator != .working {
            light?.removeFromSuperview()
            light = nil
        }
        needsDisplay = true
        needsLayout = true
        more?.isSelected = next.isSelected
        if next.editor?.id != editor?.id { editorChanged() }
    }

    override func layout() {
        super.layout()
        let mark = markRect
        light?.frame = mark.insetBy(dx: (mark.width - 7) / 2, dy: (mark.height - 7) / 2)
        field?.frame = titleRect
        more?.frame = NSRect(x: isRTL ? 0 : bounds.width - 32, y: 0, width: 32, height: bounds.height)
    }

    // MARK: - 画

    private var isRTL: Bool { userInterfaceLayoutDirection == .rightToLeft }

    private func mirrored(_ rect: NSRect) -> NSRect {
        isRTL ? NSRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }

    private var markRect: NSRect {
        mirrored(NSRect(x: bounds.width - Self.padding - Self.markSide, y: (bounds.height - Self.markSide) / 2, width: Self.markSide, height: Self.markSide))
    }

    private var titleRect: NSRect {
        let start = Self.padding + (content.tool == nil ? 0 : Self.badgeSide + Self.gap)
        let end = bounds.width - Self.padding - (content.indicator == .none ? 0 : Self.markSide + Self.gap)
        return mirrored(NSRect(x: start, y: (bounds.height - Self.titleStyle.line) / 2, width: max(0, end - start), height: Self.titleStyle.line))
    }

    override func draw(_ dirtyRect: NSRect) {
        if content.isSelected {
            NSColor(UD.fillSoft).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Self.radius, yRadius: Self.radius).fill()
        }
        if let tool = content.tool {
            let side = Self.badgeSide
            AgentHistoryToolMark.image(tool, size: side)?
                .draw(in: mirrored(NSRect(x: Self.padding, y: (bounds.height - side) / 2, width: side, height: side)), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if field == nil { Self.drawLine(content.title, Self.titleStyle, UDNSColor.text, in: titleRect) }
        switch content.indicator {
        case .none, .working: break
        case .needsInput:
            UDNSColor.warning.setFill()
            NSBezierPath(ovalIn: markRect.insetBy(dx: 3, dy: 3)).fill()
        case .error: Self.drawSymbol("exclamationmark.triangle", size: 12, weight: .regular, UDNSColor.text3, in: markRect)
        }
    }

    static func drawLine(_ text: String, _ style: UDTextStyle, _ color: NSColor, in rect: NSRect, truncation: NSLineBreakMode = .byTruncatingTail) {
        var attributes = style.attributes(color: color)
        let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        paragraph.lineBreakMode = truncation
        attributes[.paragraphStyle] = paragraph
        NSAttributedString(string: text, attributes: attributes).draw(in: rect)
    }

    static func drawSymbol(_ name: String, size: CGFloat, weight: NSFont.Weight, _ color: NSColor, in rect: NSRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return }
        image.draw(in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - 悬停时右端的「⋯」

    /// 盖在行上、不占位置：出现消失这一行的字不挪。
    var showsMore = false {
        didSet {
            guard showsMore != oldValue else { return }
            more?.removeFromSuperview()
            more = nil
            guard showsMore else { return }
            let button = AgentHistoryRowMoreButton { [weak self] in self?.makeMenu() }
            button.isSelected = content.isSelected
            addSubview(button)
            more = button
            needsLayout = true
        }
    }

    // MARK: - 鼠标

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === light ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard content.editor == nil else { return }
        pressedAt = event.locationInWindow
        onMouseDown(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if onMouseDragged(event) { pressedAt = nil }
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp()
        guard pressedAt != nil else { return }
        pressedAt = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }

    // MARK: - 原地改名

    private func editorChanged() {
        field?.delegate = nil
        field?.removeFromSuperview()
        field = nil
        guard let editor = content.editor else { return }
        let field = NSTextField(string: editor.initial)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: Self.titleStyle.size)
        field.textColor = UDNSColor.text
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.setAccessibilityLabel(AgentHistoryText.renameTitle)
        addSubview(field)
        self.field = field
        needsLayout = true
        // 等右键菜单收起再要焦点：它收起时还会把焦点交回原处。
        Task { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
    }

    /// 点到别处（失去焦点）也写回，同访达里改文件名。
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field, let editor = content.editor else { return }
        field.delegate = nil
        editor.commit(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), let editor = content.editor else { return false }
        field?.delegate = nil
        editor.cancel()
        return true
    }

    // MARK: - 读屏

    override func accessibilityLabel() -> String? { content.title }
    override func accessibilityValue() -> Any? { [content.indicator.label, detail()].compactMap { $0 }.joined(separator: " · ") }
    override func isAccessibilitySelected() -> Bool { content.isSelected }
    override func accessibilityChildren() -> [Any]? { field.map { [$0] } ?? [] }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = makeMenu() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.maxY), in: self)
        return true
    }
}

/// 行右端的「⋯」：点了弹这一行的菜单。后面垫一条整行高、颜色同这一行的底，盖住名字的行尾；悬在按钮上时那一块再深一点。
final class AgentHistoryRowMoreButton: NSView {
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    private let menuForRow: () -> NSMenu?
    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }

    init(menu: @escaping () -> NSMenu?) {
        menuForRow = menu
        super.init(frame: .zero)
        toolTip = String(localized: "更多操作")
        setAccessibilityElement(true)
        setAccessibilityRole(.menuButton)
        setAccessibilityLabel(String(localized: "更多操作"))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func mouseDown(with event: NSEvent) { popUp() }

    override func accessibilityPerformPress() -> Bool {
        popUp()
        return true
    }

    private func popUp() { menuForRow()?.popUp(positioning: nil, at: NSPoint(x: button.minX, y: button.maxY + 4), in: self) }

    private var button: NSRect { NSRect(x: (bounds.width - 22) / 2, y: (bounds.height - 22) / 2, width: 22, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        // 只有外侧两个角跟这一行选中底色的圆角。
        let radius = AgentHistoryRowView.radius
        let isRTL = userInterfaceLayoutDirection == .rightToLeft
        NSGraphicsContext.saveGraphicsState()
        bounds.clip()
        let strip = NSBezierPath(roundedRect: NSRect(x: isRTL ? 0 : -radius, y: 0, width: bounds.width + radius, height: bounds.height), xRadius: radius, yRadius: radius)
        UDNSColor.card.setFill()
        strip.fill()
        if isSelected {
            NSColor(UD.fillSoft).setFill()
            strip.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        if isHovering {
            UDNSColor.panelHover.setFill()
            NSBezierPath(roundedRect: button, xRadius: 5, yRadius: 5).fill()
        }
        AgentHistoryRowView.drawSymbol("ellipsis", size: 11, weight: .semibold, isHovering ? UDNSColor.text : UDNSColor.text2, in: button)
    }
}

/// 组标题：折叠箭头、标题、会话数。点一下折起 / 展开；收起时组里有会话等着处理，会话数前面一个黄点。
final class AgentHistoryGroupHeaderView: NSView {
    struct Content: Equatable {
        var title: String
        var count: Int
        var isCollapsed: Bool
        var help: String?
        var waiting: Bool
        var accessibility: String
    }

    /// 上面留的空（算在行高里）。
    static let topInset: CGFloat = 4
    var id = ""
    var observation: UDObservation?
    var onToggle: () -> Void = {}
    private(set) var content: Content?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func show(_ next: Content) {
        guard next != content else { return }
        content = next
        toolTip = next.help
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onToggle() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let isRTL = userInterfaceLayoutDirection == .rightToLeft
        let top = Self.topInset, height = bounds.height - top
        func place(_ x: CGFloat, _ width: CGFloat, _ lineHeight: CGFloat) -> NSRect {
            NSRect(x: isRTL ? bounds.width - x - width : x, y: top + (height - lineHeight) / 2, width: width, height: lineHeight)
        }
        AgentHistoryRowView.drawSymbol(content.isCollapsed ? "chevron.forward" : "chevron.down", size: 9, weight: .semibold, UDNSColor.text4, in: place(8, 11, 11))
        let countStyle = UDTextStyle.metric
        let count = String(content.count)
        let countWidth = ceil(NSAttributedString(string: count, attributes: countStyle.attributes(color: UDNSColor.text4)).size().width)
        AgentHistoryRowView.drawLine(count, countStyle, UDNSColor.text4, in: place(bounds.width - 8 - countWidth, countWidth + 1, 15), truncation: .byClipping)
        var end = bounds.width - 8 - countWidth - 6
        if content.waiting {
            UDNSColor.warning.setFill()
            NSBezierPath(ovalIn: place(end - 10, 7, 7)).fill()
            end -= 19
        }
        AgentHistoryRowView.drawLine(content.title, UDTextStyle(size: 12, line: 16, weight: .semibold), UDNSColor.text2, in: place(25, max(0, end - 4 - 25), 16), truncation: .byTruncatingMiddle)
    }

    override func accessibilityLabel() -> String? { content?.accessibility }
    override func accessibilityHelp() -> String? { content?.help }
    override func accessibilityPerformPress() -> Bool {
        onToggle()
        return true
    }
}

/// 一明一暗的状态点；「减弱动态效果」打开时常亮。
final class BreathingDotView: NSView {
    private let color: NSColor
    private let dot = CALayer()

    init(color: NSColor, diameter: CGFloat) {
        self.color = color
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        dot.cornerRadius = diameter / 2
        layer?.addSublayer(dot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = bounds
        effectiveAppearance.performAsCurrentDrawingAppearance { dot.backgroundColor = color.cgColor }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dot.removeAnimation(forKey: "breathe")
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1
        animation.toValue = 0.25
        animation.duration = 1.1
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.add(animation, forKey: "breathe")
    }
}
