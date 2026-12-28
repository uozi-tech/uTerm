import AppKit
import SwiftUI
import UDesignKit

/// 转发列表里的一行：类型、名称、「源 → 目标」、状态和开关。单台主机的窗口和全局窗口共用。
///
/// 双击或右键编辑；悬停时行尾出现编辑（单台主机的窗口还有删除）。
final class ForwardRow: NSView {
    static let height: CGFloat = 52
    /// 出错时下面多一条原因和恢复按钮。
    static let errorHeight: CGFloat = 88

    /// 在圆角框里排第几个，决定画哪几条边。
    struct Position: Equatable {
        var isFirst: Bool
        var isLast: Bool
    }

    struct Content {
        let rule: ForwardingRule
        let status: TunnelStatus
        /// 隧道还连着，但最近有单个连接没打通的原因。
        var issue: String?
        var position: Position
        /// 全局窗口里开关是「保持连接」，并显示连接状态和流量；单台主机的窗口里开关就是起停。
        var isGlobal = false
        var traffic: GFTrafficStat?

        var error: ForwardingError? { if case .error(let error) = status { error } else { nil } }
        var showsReason: Bool { error != nil && !isGlobal }
    }

    struct Actions {
        let onToggle: (ForwardingRule, Bool) -> Void
        let onRetry: (ForwardingRule) -> Void
        let onEdit: (ForwardingRule) -> Void
        var onDelete: ((ForwardingRule) -> Void)?
    }

    private let actions: Actions
    private var content: Content?
    private var isHovering = false { didSet { if isHovering != oldValue { hoverChanged() } } }

    private let badge = SlotView()
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let bolt = UDSymbolView("bolt.fill", size: 8, color: UDNSColor.text3)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let flow = UDLabel(style: UDTextStyle(size: 12, line: 17, isMonospaced: true), lines: 1, yieldsWidth: true)
    private let edit = UDIconButtonView(systemImage: "pencil", side: 26, accessibilityName: String(localized: "编辑"))
    private let remove = UDIconButtonView(systemImage: "trash", side: 26, style: .danger, accessibilityName: String(localized: "删除"))
    private let traffic = UDLabel(style: .metric, color: UDNSColor.text3, lines: 2)
    private let warning = UDSymbolView("exclamationmark.triangle.fill", size: 11, color: UDNSColor.warning)
    private let state = SlotView()
    private let toggle = UDToggleView()
    private let reason = UDLabel(style: .note, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
    private let recover = UDButtonView("", style: .secondary, height: 24)
    private let reasonRow: NSView

    init(actions: Actions) {
        self.actions = actions
        reasonRow = UDDialogStack.row([UDSymbolView("exclamationmark.circle", size: 11, color: UDNSColor.danger), reason, recover], spacing: 9)
        super.init(frame: .zero)
        edit.toolTip = edit.accessibilityName
        remove.toolTip = remove.accessibilityName
        edit.onPress = { [weak self] in self?.act { $0.onEdit($1) } }
        remove.onPress = { [weak self] in self?.act { $0.onDelete?($1) } }
        toggle.onChange = { [weak self] isOn in
            guard let self, let content else { return }
            actions.onToggle(content.rule, isOn)
            // 拨完先按真实状态摆，连上了再亮。
            toggle.isOn = Self.isOn(content)
        }
        recover.onPress = { [weak self] in
            let isConflict = self?.content?.error?.kind == .conflict
            self?.act { isConflict ? $0.onEdit($1) : $0.onRetry($1) }
        }
        for slot in [badge, state] { slot.setHuggingPriority(.required, for: .horizontal) }
        traffic.alignment = .right
        let names = UDDialogStack.group([UDDialogStack.row([name, bolt], spacing: 5), detail], spacing: 1)
        // 名称列等宽，各行的「源 → 目标」对齐；窄的时候先让名称。
        let nameWidth = names.widthAnchor.constraint(equalToConstant: 150)
        nameWidth.priority = .init(490)
        NSLayoutConstraint.activate([nameWidth, names.widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
                                     flow.widthAnchor.constraint(greaterThanOrEqualToConstant: 110)])
        let main = UDDialogStack.row([badge, names, flow, edit, remove, traffic, warning, state, toggle], spacing: 10)
        main.setCustomSpacing(2, after: edit)
        for (view, top, height) in [(main, 0, Self.height), (reasonRow, Self.height - 6, 32)] as [(NSView, CGFloat, CGFloat)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
                view.topAnchor.constraint(equalTo: topAnchor, constant: top), view.heightAnchor.constraint(equalToConstant: height),
            ])
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        hoverChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func act(_ run: (Actions, ForwardingRule) -> Void) { if let content { run(actions, content.rule) } }

    private static func isOn(_ content: Content) -> Bool { content.isGlobal ? content.rule.launchAtAppStart : content.status == .active }

    func show(_ content: Content) {
        self.content = content
        let rule = content.rule, isActive = content.status == .active, isError = content.error != nil
        badge.show(TypeBadge(kind: rule.kind, isDimmed: !isActive))
        name.text = rule.name
        name.color = isActive ? UDNSColor.text : UDNSColor.text2
        name.toolTip = rule.name
        bolt.isHidden = content.isGlobal || !rule.autostart
        bolt.toolTip = String(localized: "连接时自动启动")
        detail.text = rule.destLabel ?? ""
        detail.isHidden = detail.text.isEmpty
        showFlow(rule, isError: isError)
        flow.alphaValue = isActive ? 1 : 0.5

        traffic.isHidden = !content.isGlobal
        let stat = isActive && rule.kind != .remote ? content.traffic : nil
        func bytes(_ count: UInt64) -> String { UFormat.bytes(Int64(clamping: count)) }
        traffic.text = stat.map { "↑ \(bytes($0.upRate))/s\n↓ \(bytes($0.downRate))/s" } ?? ""
        traffic.toolTip = stat.map { String(localized: "累计  ↑ \(bytes($0.up)) · ↓ \(bytes($0.down))", comment: "端口转发累计流量：上行 / 下行字节数") }

        let issue = isActive ? content.issue.map { String(localized: "最近连接失败：\($0)") } : nil
        warning.isHidden = issue == nil
        warning.toolTip = issue
        warning.setAccessibilityLabel(issue)
        if content.isGlobal {
            state.show(Self.statusView(content.status, hasIssue: issue != nil) { [weak self] in self?.act { $0.onRetry($1) } })
            state.toolTip = content.error?.message ?? issue
        } else {
            state.show(isError ? UDBadgeView(chip: String(localized: "异常"), tint: UDNSColor.danger) : nil)
        }
        toggle.isHidden = isError && !content.isGlobal
        toggle.isOn = Self.isOn(content)
        if content.isGlobal {
            toggle.toolTip = String(localized: "保持连接 · 随 uTerm 启动自动建立")
            toggle.setAccessibilityLabel(rule.launchAtAppStart ? String(localized: "停止并取消保持「\(rule.name)」") : String(localized: "保持连接「\(rule.name)」"))
        } else {
            toggle.setAccessibilityLabel(isActive ? String(localized: "停止隧道「\(rule.name)」") : String(localized: "启动隧道「\(rule.name)」"))
        }

        reasonRow.isHidden = !content.showsReason
        if let error = content.error {
            // 规则名加粗开头，免得和原因里提到的别的服务混淆。
            reason.text = "\(rule.name) — \(error.message)"
            reason.toolTip = error.message
            let isConflict = error.kind == .conflict
            recover.title = isConflict ? String(localized: "改端口") : String(localized: "重试")
            recover.systemImage = isConflict ? nil : "arrow.clockwise"
        }
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "编辑")) { [weak self] in
            self?.act { $0.onEdit($1) }
            return true
        }] + (actions.onDelete == nil ? [] : [NSAccessibilityCustomAction(name: String(localized: "删除")) { [weak self] in
            self?.act { $0.onDelete?($1) }
            return true
        }]))
        hoverChanged()
        needsDisplay = true
    }

    private func showFlow(_ rule: ForwardingRule, isError: Bool) {
        // U+200E 开头：整串常常没有字母，从右到左的界面语言下系统会把它排成「目标 → 源」、箭头反指。
        let source = "\u{200E}\(rule.listenHost):\(String(rule.listenPort))"
        guard rule.kind != .dynamic else {
            flow.text = "\(source) · SOCKS5"
            flow.toolTip = flow.text
            return
        }
        let arrow = rule.kind.reverse ? "←" : "→"
        flow.text = "\(source)  \(arrow)  \(rule.destHost ?? "")\(rule.destPort > 0 ? ":\(String(rule.destPort))" : "")"
        flow.tint(arrow, isError ? UDNSColor.danger : rule.kind.tint)
        flow.toolTip = flow.text
    }

    /// 全局窗口：未连接 / 连接中 / 已连接 / 失败（点一下重试）。
    private static func statusView(_ status: TunnelStatus, hasIssue: Bool, onRetry: @escaping () -> Void) -> NSView {
        func dot(_ text: String, _ color: NSColor, _ ink: NSColor) -> NSView {
            UDDialogStack.row([UDStatusDotView(color: color, diameter: 6), UDLabel(text, style: .label, color: ink, lines: 1)], spacing: 5)
        }
        return switch status {
        case .inactive: dot(String(localized: "未连接"), UDNSColor.text4, UDNSColor.text3)
        case .starting: dot(String(localized: "连接中"), UDNSColor.accentInk, UDNSColor.accentInk)
        case .active: dot(String(localized: "已连接"), hasIssue ? UDNSColor.warning : UDNSColor.success, hasIssue ? UDNSColor.warning : UDNSColor.success)
        case .error: UDButtonView(String(localized: "失败"), style: .danger, systemImage: "arrow.clockwise", height: 24, onPress: onRetry)
        }
    }

    // MARK: 鼠标

    override var isFlipped: Bool { true }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if isHovering, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { isHovering = false }
    }

    /// 占着位置只是看不见：鼠标进出时别的内容不跳。
    private func hoverChanged() {
        for button in [edit, remove] { button.alphaValue = isHovering ? 1 : 0 }
        remove.isHidden = actions.onDelete == nil
        needsDisplay = true
    }

    /// 按钮和开关自己接，其余地方双击编辑。
    override func mouseDown(with event: NSEvent) { if event.clickCount == 2 { act { $0.onEdit($1) } } }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let content else { return nil }
        let menu = NSMenu()
        menu.addItem(.run(String(localized: "编辑"), symbol: "pencil") { [actions] in actions.onEdit(content.rule) })
        if let onDelete = actions.onDelete { menu.addItem(.run(String(localized: "删除"), symbol: "trash") { onDelete(content.rule) }) }
        return menu
    }

    // MARK: 底色与边框

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsDisplay = true
    }

    /// 每行画自己那一段圆角框，合起来是一整张。
    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let radius: CGFloat = 9, position = content.position
        var frame = bounds.insetBy(dx: 0.5, dy: 0)
        frame.origin.y += position.isFirst ? 0.5 : -radius
        frame.size.height = bounds.height - frame.origin.y + (position.isLast ? -0.5 : radius)
        let outline = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        bounds.clip()
        if content.error != nil {
            UDNSColor.danger.withAlphaComponent(0.05).setFill()
            outline.fill()
        } else if isHovering {
            UDNSColor.rowHover.setFill()
            outline.fill()
        }
        UDNSColor.border.setStroke()
        outline.stroke()
        if !position.isLast {
            UDNSColor.border.setFill()
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// 类型：短名加命令行的那个参数，隧道没连着时是中性的。
final class TypeBadge: NSView {
    init(kind: ForwardKind, isDimmed: Bool) {
        super.init(frame: .zero)
        let ink = isDimmed ? UDNSColor.text3 : kind.tint
        let row = UDDialogStack.row([UDLabel(kind.shortLabel, style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: ink, lines: 1),
                                     UDLabel(kind.flag, style: .metric, color: ink.withAlphaComponent(0.7), lines: 1)], spacing: 4)
        fill(with: TintBox(row, isDimmed ? .clear : kind.tint.withAlphaComponent(0.14), radius: 5, insets: NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
