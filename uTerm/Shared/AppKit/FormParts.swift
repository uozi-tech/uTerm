import AppKit
import UDesignKit

/// 表单的几段：分组小标题加横线、字段标题加浅色提示、整页的外边距。
@MainActor
enum FormParts {
    static let pageTitle = UDTextStyle(size: 15, line: 20, weight: .semibold)
    static let fieldTitle = UDTextStyle(size: 12, line: 16, weight: .medium)
    static let sectionTitle = UDTextStyle(size: 11, line: 15, weight: .medium)

    static func header(_ title: String, _ subtitle: String) -> NSView {
        UDDialogStack.group([UDLabel(title, style: pageTitle), UDLabel(subtitle, style: .note, color: UDNSColor.text3)], spacing: 4)
    }

    /// 「测试连接」旁边的进度与结果，占住中间的空位；说明太长时截断，完整内容在悬停提示里。
    final class TestStatus: NSView {
        private let bar = UDIndeterminateBarView().pinned(width: 60)
        private let label = UDLabel(style: .label, lines: 1, yieldsWidth: true)

        init() {
            super.init(frame: .zero)
            fill(with: UDDialogStack.row([bar, label], spacing: 6))
            setContentHuggingPriority(.init(1), for: .horizontal)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// - Parameter idle: 没在测、也没测过时写什么（还缺哪一项）。
        func show(inFlight: Bool, result: (ok: Bool, message: String)?, idle: String? = nil) {
            bar.isHidden = !inFlight
            let shown = inFlight ? nil : result
            label.text = shown.map { ($0.ok ? "✓ " : "✕ ") + $0.message } ?? (inFlight ? "" : idle ?? "")
            label.color = shown.map { $0.ok ? UDNSColor.success : UDNSColor.danger } ?? UDNSColor.text3
            label.toolTip = shown?.message
        }
    }

    /// 弹窗顶上一条：标题居中，右边关闭。
    static func sheetTitle(_ title: String, onClose: @escaping () -> Void) -> NSView {
        let bar = NSView().pinned(height: 44)
        let label = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        let close = UDIconButtonView(systemImage: "xmark", accessibilityName: String(localized: "关闭"), onPress: onClose)
        close.toolTip = String(localized: "关闭")
        for view in [label, close] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
            view.centerYAnchor.constraint(equalTo: bar.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: bar.leadingAnchor, constant: 48),
            close.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
        ])
        return bar
    }

    static func section(_ title: String, _ rows: [NSView], trailing: NSView? = nil) -> NSView {
        UDDialogStack.group([sectionHeader(title, trailing: trailing)] + rows, spacing: 12)
    }

    static func sectionHeader(_ title: String, trailing: NSView? = nil) -> NSView {
        let label = UDLabel(title.uppercased(), style: sectionTitle, color: UDNSColor.text3, lines: 1)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return UDDialogStack.row([label, FillView.hairline()] + (trailing.map { [$0] } ?? []), spacing: 10)
    }

    static func field(_ title: String, hint: String? = nil, _ content: NSView) -> NSView {
        let label = UDLabel(title, style: fieldTitle, color: UDNSColor.text2, lines: 1)
        label.setContentHuggingPriority(.required, for: .horizontal)
        var line: [NSView] = [label]
        line.append(hint.map { UDLabel($0, style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true) } ?? UDDialogStack.spacer())
        if content.accessibilityLabel()?.isEmpty != false { content.setAccessibilityLabel(title) }
        // 不拉宽的控件（分段、下拉）靠左，其余占满。
        let fits = content.contentHuggingPriority(for: .horizontal) >= .defaultHigh
        return UDDialogStack.group([UDDialogStack.row(line, spacing: 8),
                                    fits ? UDDialogStack.row([content, UDDialogStack.spacer()], spacing: 0) : content], spacing: 6)
    }

    /// 校验或执行失败的说明，没有时不占位。
    static func problem() -> UDLabel {
        let label = UDLabel(style: .note, color: UDNSColor.danger, yieldsWidth: true)
        label.isSelectable = true
        label.isHidden = true
        return label
    }

    static func show(_ text: String?, in label: UDLabel) {
        label.text = text ?? ""
        label.isHidden = text == nil
    }

    /// 右侧详情区里的一页：四周留白，高了自己滚。
    static func page(_ rows: [NSView], spacing: CGFloat = 22) -> NSView {
        ScrollColumn(UDDialogStack.group(rows, spacing: spacing), insets: NSEdgeInsets(top: 24, left: 28, bottom: 24, right: 28))
    }
}

/// 可以把文件拖进来的一块；拖到上面时描一圈强调色。
final class FileDropView: NSView {
    var onDrop: (([URL]) -> Void)? { get { layerView.onDrop } set { layerView.onDrop = newValue } }
    private let layerView = DropLayer()

    init(_ content: NSView) {
        super.init(frame: .zero)
        fill(with: content)
        fill(with: layerView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 里面的文本框自己也收拖放，文件拖上去会把路径写进去；不让它收，都由盖在上面的这一层接。
    override func layout() {
        super.layout()
        func unregister(_ view: NSView) {
            if view is NSTextView { view.unregisterDraggedTypes() }
            view.subviews.forEach(unregister)
        }
        unregister(self)
    }

    /// 不接鼠标，点击照常落到内容上。
    private final class DropLayer: NSView {
        var onDrop: (([URL]) -> Void)?
        private var isTargeted = false { didSet { if isTargeted != oldValue { needsDisplay = true } } }

        init() {
            super.init(frame: .zero)
            registerForDraggedTypes([.fileURL])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private static func urls(_ info: any NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            isTargeted = !Self.urls(sender).isEmpty
            return isTargeted ? .copy : []
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { isTargeted ? .copy : [] }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { isTargeted = false }
        override func draggingEnded(_ sender: any NSDraggingInfo) { isTargeted = false }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            let urls = Self.urls(sender)
            guard !urls.isEmpty else { return false }
            onDrop?(urls)
            return true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard isTargeted else { return }
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
            path.lineWidth = 2
            UDNSColor.accentLine.setStroke()
            path.stroke()
        }
    }
}

/// 可点的小标签（选分组）：选中时淡强调底。
final class ChipButton: HoverRow {
    private let label: UDLabel

    init(_ title: String, onPress: @escaping () -> Void) {
        label = UDLabel(title, style: .note, color: UDNSColor.text2, lines: 1)
        super.init(title, onPress: onPress)
        radius = 5
        label.setAccessibilityElement(false)
        fill(with: label, insets: NSEdgeInsets(top: 3, left: 9, bottom: 3, right: 9))
    }

    override func stateChanged() {
        super.stateChanged()
        label.color = isSelected ? UDNSColor.accentInk : UDNSColor.text2
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !isSelected else { return }
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4.5, yRadius: 4.5).stroke()
    }
}

/// 从左到右排、排不下换行的一组小块（标签）。
final class FlowView: NSView {
    private let spacing: CGFloat
    private var height: NSLayoutConstraint!

    init(_ items: [NSView], spacing: CGFloat = 6) {
        self.spacing = spacing
        super.init(frame: .zero)
        height = heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        show(items)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ items: [NSView]) {
        subviews.forEach { $0.removeFromSuperview() }
        items.forEach(addSubview)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            var size = view.fittingSize
            size.width = min(size.width, bounds.width)
            if x > 0, x + size.width > bounds.width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.frame = NSRect(origin: NSPoint(x: rightToLeft ? bounds.width - x - size.width : x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        if height.constant != y + rowHeight { height.constant = y + rowHeight }
    }
}

/// 表单里点开下拉的选择框：图标、名称、浅色补充，右边一个箭头；整宽，和输入框等高。
final class SelectField: HoverRow {
    private let iconSlot = SlotView()
    private let name = UDLabel(lines: 1, yieldsWidth: true)
    private let detail = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private var toggle: (() -> Void)?
    private var isOpen = false { didSet { needsDisplay = true } }

    /// 固定的几项。
    convenience init(_ title: String, items: @escaping () -> [UDMenuItem]) {
        self.init(title)
        let menu = UDDropdownMenu(items: items)
        menu.onOpenChange = { [weak self] in self?.isOpen = $0 }
        toggle = { [weak self] in
            guard let self else { return }
            menu.width = max(bounds.width, 200)
            menu.toggle(from: self)
        }
    }

    /// 自己画下拉里的内容；`close` 收起。
    convenience init(_ title: String, panel: @escaping (_ close: @escaping () -> Void) -> NSView) {
        self.init(title)
        let dropdown = UDDropdownPanel(width: 320) { host in panel { host.close() } }
        dropdown.onOpenChange = { [weak self] in self?.isOpen = $0 }
        toggle = { [weak self] in if let self { dropdown.toggle(from: self) } }
    }

    private init(_ title: String) {
        super.init(title)
        onPress = { [weak self] in self?.toggle?() }
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let arrow = UDSymbolView("chevron.up.chevron.down", size: 9, weight: .semibold, color: UDNSColor.text3)
        fill(with: UDDialogStack.row([iconSlot, name, detail, arrow], spacing: 8), insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10))
        _ = pinned(height: 34)
    }

    func show(_ title: String, detail: String = "", symbol: String? = nil, tint: NSColor = UDNSColor.accentInk, color: NSColor = UDNSColor.text) {
        iconSlot.show(symbol.map { UDSymbolView($0, size: 12, color: tint) })
        name.text = title
        name.color = color
        self.detail.text = detail
        setAccessibilityValue(detail.isEmpty ? title : "\(title) \(detail)")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        (isOpen ? UDNSColor.accentLine : UDNSColor.border).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }
}
