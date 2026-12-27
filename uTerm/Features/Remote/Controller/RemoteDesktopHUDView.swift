import AppKit
import UDesignKit

/// 远程桌面的性能 HUD（Mac）：浮在画面一角，点一下在简单（一行）与完整（曲线加明细）之间换；可以拖到画面上任何
/// 地方，位置记在本机。没拖过时在右上角（从右到左的界面在左上角），顶边多让一截，不盖住对面的菜单栏。
///
/// 自己不接鼠标，只有那块面板接：别处照样点得到下面的画面。
final class RemoteDesktopHUDView: SettingsSectionView {
    private let panel = RemoteDesktopHUDPanel()
    private let saved: Preference<String>
    private let insets: NSEdgeInsets
    /// 正在拖的位置，松手才写进偏好。
    private var dragged: RemoteDesktopHUDPosition?

    /// - Parameter content: 读 `@Observable` 里的读数，没在放画面时为 nil。
    init(content: @escaping () -> RemoteDesktopHUDContent?, store: UserDefaults, insets: NSEdgeInsets = NSEdgeInsets(top: 34, left: 12, bottom: 12, right: 12),
         mode: @escaping () -> RemoteDesktopHUDMode, setMode: @escaping (RemoteDesktopHUDMode) -> Void) {
        self.insets = insets
        saved = Preference(DefaultsKey.remoteDesktopHUDPosition, default: "", store: store)
        super.init()
        addSubview(panel)
        panel.onClick = { setMode(mode() == .full ? .simple : .full) }
        panel.onDrag = { [weak self] in self?.drag(to: $0, isFinal: $1) }
        panel.menuItems = { RemoteDesktopHUDMode.allCases.map { option in .run(option.title, isOn: mode() == option) { setMode(option) } } }
        // 每秒变的读数只在这里读：外壳读了它就会整个每秒重算。
        observe { [weak self, saved] in
            guard let self else { return }
            _ = saved.value
            let content = mode() == .off ? nil : content()
            isHidden = content == nil
            guard let content else { return }
            panel.show(content, isFull: mode() == .full)
            needsLayout = true
        }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    private var position: RemoteDesktopHUDPosition? { dragged ?? RemoteDesktopHUDPosition(rawValue: saved.value) }

    override func layout() {
        super.layout()
        let margin = RemoteDesktopHUDPosition.margin, position = position
        let room = bounds.height - (position == nil ? insets.top + insets.bottom : margin * 2)
        let size = panel.fit(height: room)
        let isRTL = userInterfaceLayoutDirection == .rightToLeft
        let origin = position?.origin(hud: size, container: bounds.size) ?? CGPoint(x: isRTL ? insets.left : bounds.width - insets.right - size.width, y: insets.top)
        panel.frame = NSRect(origin: origin, size: size)
    }

    private func drag(to origin: CGPoint, isFinal: Bool) {
        dragged = RemoteDesktopHUDPosition(origin: origin, hud: panel.frame.size, container: bounds.size)
        if isFinal, let dragged {
            saved.value = dragged.rawValue
            self.dragged = nil
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }
}

/// 那块面板。底色固定是黑的，不跟 App 的浅色 / 深色走（盖在别人的画面上）。
///
/// 完整版：链路与画面规格、三条 60 秒曲线、明细，用细线分开；窗口矮放不下时先去掉曲线，再不够就退回一行。
final class RemoteDesktopHUDPanel: NSView {
    private enum Detail { case simple, rows, charts }

    var onClick: (() -> Void)?
    /// 左上角挪到哪里；松手时第二个参数是 true。
    var onDrag: ((CGPoint, Bool) -> Void)?
    var menuItems: (() -> [NSMenuItem])?
    private var content: RemoteDesktopHUDContent?
    private var isFull = false
    private var detail = Detail.simple

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: RemoteDesktopHUDContent, isFull: Bool) {
        self.content = content
        self.isFull = isFull
        let hint = isFull ? String(localized: "点按收起为一行") : String(localized: "点按显示曲线与明细")
        if toolTip != hint { toolTip = hint }
        setAccessibilityHelp(hint)
        setAccessibilityLabel(content.spokenText)
        needsDisplay = true
    }

    /// 不带窗口直接看某一种（截图用例）。
    static func sample(_ content: RemoteDesktopHUDContent, isFull: Bool) -> NSView {
        let panel = RemoteDesktopHUDPanel()
        panel.show(content, isFull: isFull)
        let size = panel.fit(height: .greatestFiniteMagnitude)
        return panel.pinned(width: size.width, height: size.height)
    }

    // MARK: - 尺寸

    private static let fullWidth: CGFloat = 248, chartHeight: CGFloat = 24, line: CGFloat = 14, padding: CGFloat = 12

    fileprivate func fit(height: CGFloat) -> CGSize {
        detail = !isFull ? .simple : [Detail.charts, .rows].first { fullHeight($0) <= height } ?? .simple
        guard detail == .simple else { return CGSize(width: Self.fullWidth, height: fullHeight(detail)) }
        let widths = summary.map(\.width)
        return CGSize(width: ceil(widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * 12) + 20, height: 26)
    }

    private func fullHeight(_ detail: Detail) -> CGFloat {
        guard let content else { return 0 }
        let header = Self.line * (content.route == nil ? 1 : 2) + (content.route == nil ? 0 : 2)
        let perChart = Self.line + (detail == .charts ? 3 + Self.chartHeight : 0), chartGap: CGFloat = detail == .charts ? 8 : 4
        let charts = CGFloat(content.charts.count) * perChart + CGFloat(max(0, content.charts.count - 1)) * chartGap
        let rows = CGFloat(content.rows.count) * Self.line + CGFloat(max(0, content.rows.count - 1)) * 4
        return Self.padding * 2 + header + charts + rows + 32
    }

    // MARK: - 鼠标

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    private var pressed: (location: CGPoint, origin: CGPoint)?
    private var isDragging = false

    override func mouseDown(with event: NSEvent) {
        pressed = (event.locationInWindow, frame.origin)
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressed else { return }
        let moved = CGPoint(x: event.locationInWindow.x - pressed.location.x, y: pressed.location.y - event.locationInWindow.y)
        if !isDragging, hypot(moved.x, moved.y) < 4 { return }
        isDragging = true
        onDrag?(CGPoint(x: pressed.origin.x + moved.x, y: pressed.origin.y + moved.y), false)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard isDragging, let pressed else { return onClick?() ?? () }
        onDrag?(CGPoint(x: pressed.origin.x + event.locationInWindow.x - pressed.location.x, y: pressed.origin.y + pressed.location.y - event.locationInWindow.y), true)
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.items = menuItems?() ?? []
        return menu
    }

    // MARK: - 画

    override var isFlipped: Bool { true }

    private static let primary = NSColor.white.withAlphaComponent(0.95), secondary = NSColor.white.withAlphaComponent(0.6)

    /// 延迟、帧率、码率各有一个固定颜色，用在名称（简单版是单位）和曲线上；数值留白，黄和红只表示变慢。
    /// 这三个颜色按黑底校验过对比度与色盲可辨，也和黄、红分得开；换颜色要重新校验。
    private static func tint(_ kind: RemoteDesktopStat.Kind) -> NSColor {
        switch kind {
        case .latency, .network: NSColor(srgbRed: 0x3A / 255, green: 0x9F / 255, blue: 0xF0 / 255, alpha: 1)
        case .frameRate: NSColor(srgbRed: 0x2F / 255, green: 0xB5 / 255, blue: 0x8A / 255, alpha: 1)
        case .bitrate: NSColor(srgbRed: 0xD6 / 255, green: 0x6F / 255, blue: 0xD0 / 255, alpha: 1)
        case .rdma, .decode, .audio: secondary
        }
    }

    private static func color(_ level: RemoteDesktopStat.Level) -> NSColor {
        switch level {
        case .normal: primary
        case .warning: UDNSColor.warning
        case .poor: UDNSColor.danger
        }
    }

    private static func text(_ string: String, size: CGFloat = 11, weight: NSFont.Weight = .regular, color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: string, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph])
    }

    private struct Summary {
        let value: NSAttributedString
        let unit: NSAttributedString
        /// 数值占的宽。
        let room: CGFloat
        var width: CGFloat { room + 3 + unit.size().width }
    }

    /// 一行：数值加单位，单位已经说明了是什么，不写标题。
    private var summary: [Summary] {
        (content?.summary ?? []).enumerated().map { index, stat in
            let value = Self.text(stat.value, weight: .medium, color: Self.color(stat.level))
            // 留出常见的位数，9 变 10 时后面的不跟着挪。第一项不留，不然左边空一块。
            let reserved = index == 0 ? 0 : Self.text(stat.kind == .bitrate ? "00.0" : "00", weight: .medium, color: .white).size().width
            return Summary(value: value, unit: Self.text(stat.unit, color: Self.tint(stat.kind)), room: max(value.size().width, reserved))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        NSColor.black.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.85).setFill()
        shape.fill()
        // 对面画面也是黑的时候，靠这条细线看得出边界。
        NSColor.white.withAlphaComponent(0.12).setStroke()
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 8, yRadius: 8)
        outline.lineWidth = 0.5
        outline.stroke()
        detail == .simple ? drawSummary() : drawFull(content)
    }

    private func drawSummary() {
        var x: CGFloat = 10
        for item in summary {
            let y = (bounds.height - item.value.size().height) / 2
            item.value.draw(at: NSPoint(x: x + item.room - item.value.size().width, y: y))
            item.unit.draw(at: NSPoint(x: x + item.room + 3, y: y))
            x += item.width + 12
        }
    }

    private func drawFull(_ content: RemoteDesktopHUDContent) {
        let left = Self.padding, width = bounds.width - left * 2, isRTL = userInterfaceLayoutDirection == .rightToLeft
        var y = Self.padding
        func leading(_ text: NSAttributedString, y: CGFloat, width: CGFloat) {
            let used = min(ceil(text.size().width), width)
            text.draw(with: NSRect(x: isRTL ? left + width - used : left, y: y, width: used, height: Self.line), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        func divider() {
            y += 8
            NSColor.white.withAlphaComponent(0.12).setFill()
            NSRect(x: left, y: y, width: width, height: 0.5).fill()
            y += 8
        }
        /// 左边名称，右边数值，中间的补充紧挨着数值。
        func row(_ label: String, _ value: String, _ detail: String?, _ level: RemoteDesktopStat.Level, _ color: NSColor) {
            let value = Self.text(value, weight: .medium, color: Self.color(level)), valueWidth = ceil(value.size().width)
            value.draw(at: NSPoint(x: isRTL ? left : left + width - valueWidth, y: y))
            var room = width - valueWidth - 8
            if let detail {
                let text = Self.text(detail, size: 10, color: Self.secondary), used = min(ceil(text.size().width), room)
                text.draw(with: NSRect(x: isRTL ? left + valueWidth + 8 : left + room - used, y: y + 1, width: used, height: Self.line),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                room -= used + 8
            }
            let name = Self.text(label, color: color), used = min(ceil(name.size().width), max(room, 0))
            name.draw(with: NSRect(x: isRTL ? left + width - used : left, y: y, width: used, height: Self.line), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            y += Self.line
        }

        if let route = content.route {
            leading(Self.text(route, weight: .semibold, color: Self.primary), y: y, width: width)
            y += Self.line + 2
        }
        leading(Self.text(content.format, size: 10, color: Self.secondary), y: y, width: width)
        y += Self.line
        divider()
        for (index, chart) in content.charts.enumerated() {
            if index > 0 { y += detail == .charts ? 8 : 4 }
            row(chart.stat.label, "\(chart.stat.value) \(chart.stat.unit)", chart.stat.detail, chart.stat.level, Self.tint(chart.stat.kind))
            guard detail == .charts else { continue }
            y += 3
            drawChart(chart, in: NSRect(x: left, y: y, width: width, height: Self.chartHeight))
            y += Self.chartHeight
        }
        divider()
        for (index, item) in content.rows.enumerated() {
            if index > 0 { y += 4 }
            row(item.label, item.value, item.detail, item.level, Self.secondary)
        }
    }

    /// 60 秒曲线：底边是 0，右边是现在，时间从左往右，不随界面方向翻转。颜色和这一项的名称相同。
    private func drawChart(_ chart: RemoteDesktopHUDContent.Chart, in rect: NSRect) {
        func line(_ values: [Double]) -> NSBezierPath {
            let path = NSBezierPath()
            guard values.count > 1, chart.ceiling > 0 else { return path }
            for (index, value) in values.enumerated() {
                let fraction = CGFloat(min(1, max(0, value / chart.ceiling)))
                let point = NSPoint(x: rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1), y: rect.maxY - 0.5 - fraction * (rect.height - 1))
                index == 0 ? path.move(to: point) : path.line(to: point)
            }
            return path
        }
        let tint = Self.tint(chart.stat.kind)
        if let secondary = chart.secondary {
            tint.withAlphaComponent(0.5).setStroke()
            line(secondary).stroke()
        }
        let main = line(chart.series)
        guard !main.isEmpty else { return }
        let area = main.copy() as! NSBezierPath
        area.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
        area.line(to: NSPoint(x: rect.minX, y: rect.maxY))
        area.close()
        tint.withAlphaComponent(0.22).setFill()
        area.fill()
        main.lineWidth = 1.5
        main.lineJoinStyle = .round
        tint.setStroke()
        main.stroke()
    }
}
