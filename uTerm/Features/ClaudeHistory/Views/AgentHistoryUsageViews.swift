import AppKit
import SwiftUI
import UDesignKit

extension AgentUsageLevel {
    var nsColor: NSColor {
        switch self {
        case .normal: UDNSColor.accentInk
        case .warning: UDNSColor.warning
        case .critical: UDNSColor.danger
        }
    }
}

/// 用了几成的小圆环（标题旁的上下文、侧栏底部那一行）。底环中性，进度弧的颜色按程度。
final class AgentUsageRingView: NSView {
    private var fraction = 0.0, level = AgentUsageLevel.normal
    private let lineWidth: CGFloat

    init(side: CGFloat, lineWidth: CGFloat) {
        self.lineWidth = lineWidth
        super.init(frame: .zero)
        _ = pinned(width: side, height: side)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ fraction: Double, _ level: AgentUsageLevel) {
        self.fraction = fraction
        self.level = level
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = lineWidth
        NSColor(UD.fillSoft).setStroke()
        track.stroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: bounds.midX, y: bounds.midY), radius: rect.width / 2, startAngle: 90, endAngle: 90 - 360 * min(1, max(0, fraction)), clockwise: true)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        level.nsColor.setStroke()
        if fraction > 0 { arc.stroke() }
    }
}

/// 额度用了几成的一根细条。
private final class AgentUsageBarView: NSView {
    private let fraction: Double
    private let level: AgentUsageLevel

    init(_ fraction: Double, _ level: AgentUsageLevel) {
        self.fraction = min(1, max(0, fraction))
        self.level = level
        super.init(frame: .zero)
        _ = pinned(height: 4)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(UD.fillSoft).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
        let width = bounds.width * fraction
        level.nsColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: userInterfaceLayoutDirection == .rightToLeft ? bounds.width - width : 0, y: 0, width: width, height: bounds.height), xRadius: 2, yRadius: 2).fill()
    }
}

/// 点开的用量明细：会话的（标题旁）和账号的（侧栏底部）。打开时现建，写的是那一刻的读数。
@MainActor
enum AgentUsageDetails {
    static let width: CGFloat = 260

    /// 模型、上下文、最后一次输出；记录里有账号额度的（Codex）再列各个时间窗。
    static func session(_ usage: AgentTurnUsage, at: Date?) -> NSView {
        var pairs = [(AgentHistoryText.usageContext, AgentHistoryText.usageContextValue(usage)), (AgentHistoryText.usageOutput, AgentHistoryText.tokenCount(usage.outputTokens))]
        if let model = usage.model { pairs.insert((AgentHistoryText.usageModel, model), at: 0) }
        let grid = NSGridView(views: pairs.map { name, value in
            let label = UDLabel(value, style: .note, yieldsWidth: true)
            label.isSelectable = true
            return [UDLabel(name, style: .note, color: UDNSColor.text3, lines: 1), label]
        })
        grid.columnSpacing = 12
        grid.rowSpacing = 4
        grid.column(at: 0).xPlacement = .leading
        var rows: [NSView] = [title(AgentHistoryText.usageTitle), grid]
        if usage.contextWindow == nil { rows.append(note(AgentHistoryText.usageNoWindow)) }
        if let limits = usage.rateLimits {
            rows += [FillView.hairline(), UDLabel(AgentHistoryText.usageRateLimits, style: UDTextStyle(size: 12, line: 17, weight: .medium), color: UDNSColor.text2)]
            rows += limits.windows.map { window($0) }
            if let plan = limits.plan { rows.append(note(AgentHistoryText.rateLimitPlan(plan))) }
        }
        if let at { rows.append(note(AgentHistoryText.usageAsOf(at))) }
        return padded(rows)
    }

    /// 全部工具、全部时间窗。
    static func accounts(_ limits: [AgentAccountLimits]) -> NSView {
        UDDialogStack.group(limits.map { row in
            var rows: [NSView] = [title(AgentHistoryText.accountLimitsTitle(row.tool))]
            rows += row.windows.map { window($0, readAt: row.staleReadingTime(of: $0)) }
            if let plan = row.limits.plan { rows.append(note(AgentHistoryText.rateLimitPlan(plan))) }
            if let at = row.at { rows.append(note(AgentHistoryText.usageAsOf(at))) }
            return padded(rows)
        }, spacing: 0)
    }

    private static func title(_ text: String) -> NSView {
        let label = UDLabel(text, style: .emphasis, yieldsWidth: true)
        label.markAsHeading()
        return label
    }

    private static func note(_ text: String) -> UDLabel { UDLabel(text, style: .label, color: UDNSColor.text3, yieldsWidth: true) }

    private static func padded(_ rows: [NSView]) -> NSView {
        let box = NSView()
        box.fill(with: UDDialogStack.group(rows, spacing: 8), insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        return box
    }

    /// 额度的一个时间窗：名字、用了几成（一根条）、还有多久重置。
    private static func window(_ window: AgentRateLimits.Window, readAt: Date? = nil) -> NSView {
        let level = AgentUsageLevel.of(window)
        let name = UDLabel(AgentHistoryText.rateLimitWindow(window), style: .note, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
        let used = UDLabel(AgentHistoryText.rateLimitUsed(window.usedPercent), style: .note, color: level == .normal ? UDNSColor.text : level.nsColor, lines: 1)
        var rows: [NSView] = [UDDialogStack.row([name, UDDialogStack.spacer(), used], spacing: 8), AgentUsageBarView(window.usedPercent / 100, level)]
        if window.didReset {
            rows.append(note(AgentHistoryText.rateLimitDidReset))
        } else if let resets = window.resetsAt {
            rows.append(note(AgentHistoryText.rateLimitResets(resets)))
        }
        if let readAt { rows.append(note(AgentHistoryText.rateLimitReadAt(readAt))) }
        return UDDialogStack.group(rows, spacing: 3)
    }
}

/// 侧栏最底下一条：账号额度 + 正在看的会话的上下文。只放一个额度：正在看的会话那种工具的，它没有额度时放用得最多的那个
/// 时间窗；悬停看得到全部，点开是明细。放不下就先去掉名字。露着时按 `AgentUsageRefresh` 重读。
final class AgentHistoryAccountLimitsView: SettingsSectionView {
    private let history: AgentHistoryModel
    private let button = HoverRow("")
    private let limitItem = Item(), contextItem = Item()
    private let badge = NSImageView()
    private var refresh: Task<Void, Never>?
    private var rows: [AgentAccountLimits] = []

    init(history: AgentHistoryModel) {
        self.history = history
        super.init()
        let detail = UDDropdownPanel(width: AgentUsageDetails.width) { [weak self] _ in AgentUsageDetails.accounts(self?.rows ?? []) }
        button.onPress = { [weak self] in if let self, !rows.isEmpty { detail.toggle(from: button) } }
        button.setAccessibilityElement(true)
        let limit = UDDialogStack.row([badge, limitItem], spacing: 5)
        button.fill(with: UDDialogStack.row([limit, contextItem, UDDialogStack.spacer()], spacing: 12), insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        fill(with: FillView(UDNSColor.card))
        fill(with: button.pinned(height: 26), insets: NSEdgeInsets(top: 5, left: 4, bottom: 5, right: 4))
        clipsToBounds = true
        observe { [weak self] in self?.show() }
    }

    override func layout() {
        super.layout()
        showLabels()
    }

    private func show() {
        rows = history.accountLimits()
        // 标题旁那个标记滚不到、或者右边露着终端时也看得到上下文。
        let context = history.currentContextUsage, headline = AgentAccountLimits.headline(of: rows, preferring: history.currentSessionTool)
        isHidden = rows.isEmpty && context == nil
        limitItem.superview?.isHidden = headline == nil
        contextItem.isHidden = context == nil
        badge.isHidden = rows.count < 2
        if let headline {
            badge.image = AgentHistoryToolMark.image(headline.row.tool, size: 12)
            limitItem.show(label: AgentHistoryText.rateLimitShortName(headline.window), value: "\(Int(headline.window.usedPercent.rounded()))%",
                           fraction: headline.window.usedPercent / 100, level: AgentUsageLevel.of(headline.window))
        }
        if let context {
            contextItem.show(label: AgentHistoryText.usageContext, value: context.contextFraction.map { "\(Int(($0 * 100).rounded()))%" } ?? AgentHistoryText.tokenCount(context.contextTokens),
                             fraction: context.contextFraction, level: context.contextFraction.map { AgentUsageLevel.of(percent: $0 * 100) } ?? .normal)
        }
        let summary = AgentHistoryText.accountLimitsSummary(rows, context: context)
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
        showLabels()
    }

    private func showLabels() {
        let needed = [limitItem.superview?.isHidden == false ? limitItem.fullWidth + (badge.isHidden ? 0 : 17) : 0, contextItem.isHidden ? 0 : contextItem.fullWidth + 12].reduce(0, +)
        let fits = bounds.width == 0 || needed <= bounds.width - 20
        for item in [limitItem, contextItem] { item.showsLabel = fits }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh?.cancel()
        refresh = nil
        guard window != nil else { return }
        refresh = Task { [weak history] in
            while !Task.isCancelled {
                try? await Task.sleep(for: AgentUsageRefresh.delay(contextMissing: history?.contextUsageMissing ?? false))
                guard !Task.isCancelled, let history else { return }
                await history.refreshUsage()
            }
        }
    }

    /// 一项：小圆环、名字、数字。圆环按程度上色，字不上色。
    private final class Item: NSStackView {
        private let ring = AgentUsageRingView(side: 13, lineWidth: 2)
        private let label = UDLabel(style: .label, color: UDNSColor.text3, lines: 1), value = UDLabel(style: .label, color: UDNSColor.text2, lines: 1)

        init() {
            super.init(frame: .zero)
            spacing = 5
            for view in [ring, label, value] as [NSView] { addArrangedSubview(view) }
            setHuggingPriority(.required, for: .horizontal)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        var showsLabel: Bool {
            get { !label.isHidden }
            set { if label.isHidden == newValue { label.isHidden = !newValue } }
        }

        var fullWidth: CGFloat { (ring.isHidden ? 0 : 18) + label.intrinsicContentSize.width + 5 + value.intrinsicContentSize.width }

        func show(label: String, value: String, fraction: Double?, level: AgentUsageLevel) {
            self.label.text = label
            self.value.text = value
            ring.isHidden = fraction == nil
            if let fraction { ring.show(fraction, level) }
        }
    }
}
