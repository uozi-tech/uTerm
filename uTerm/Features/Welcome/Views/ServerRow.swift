import AppKit
import SwiftUI
import UDesignKit

enum ServerRowLayout {
    /// 行内容到选中底色边界的四周内边距。
    nonisolated static let contentPadding: CGFloat = UD.Space.xl
    /// 名称 18 + 间隔 2 + 端点 15，加上下内边距。
    nonisolated static let height: CGFloat = 35 + contentPadding * 2
    /// 分组标签最宽占多少：组名再长也在这里截断，不去挤名称。
    nonisolated static let groupChipMaxWidth: CGFloat = 120
}

/// 行尾放哪些东西，按列表列的宽度分档。
///
/// 行尾的「上次连接」和分组标签都不让压缩（压了就是「2…」和竖排的标签），列窄的时候整项拿掉，
/// 把宽度留给名称和地址：先拿掉分组标签（头像的底色已经是分组色），再拿掉时间。拿掉的两项在右边的详情栏里都有。
nonisolated enum ServerRowDensity: Equatable, Sendable {
    /// 名称 + 上次连接 + 分组标签。
    case full
    /// 名称 + 上次连接。
    case noGroup
    /// 只有名称和地址。
    case nameOnly

    /// 行内固定开销（两侧内距 32 + 头像 30 + 间距）之外给名称留 120pt 左右时，两档各要的列宽。
    static let fullMinWidth: CGFloat = 330
    static let noGroupMinWidth: CGFloat = 260

    static func fitting(listWidth: CGFloat) -> ServerRowDensity {
        if listWidth >= fullMinWidth { return .full }
        if listWidth >= noGroupMinWidth { return .noGroup }
        return .nameOnly
    }

    var showsLastConnected: Bool { self != .nameOnly }
    var showsGroup: Bool { self == .full }
}

/// 主机列表的一行：头像（分组色，角标是在线状态）、名称与端点，行尾是上次连接和分组标签。
///
/// 第一下按下就选中，第二下打开，不等系统的双击间隔；按住拖开就是拖这台主机。
final class ServerRow: NSView {
    struct Content: Equatable {
        let profile: ServerProfile
        let info: ServerRowInfo
        let query: String
        let isSelected: Bool
        let tint: NSColor?

        init(profile: ServerProfile, query: String = "", isSelected: Bool = false, tint: NSColor? = nil) {
            self.profile = profile
            info = ServerRowInfo(profile)
            self.query = query
            self.isSelected = isSelected
            self.tint = tint
        }
    }

    var onSelect: ((ServerProfile) -> Void)?
    var onOpen: ((ServerProfile) -> Void)?
    var onDrag: ((ServerRow, ServerProfile, NSEvent) -> Void)?
    var menuProvider: ((ServerProfile) -> NSMenu?)?

    private let avatar = HostAvatarView()
    private let name = NSTextField(labelWithString: "")
    private let star = UDSymbolView("star.fill", size: 9, color: UDNSColor.warning)
    private let endpoint = NSTextField(labelWithString: "")
    private let time = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let group = SlotView()
    private var content: Content?
    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private var pressed: NSEvent?

    init() {
        super.init(frame: .zero)
        for (label, truncation) in [(name, NSLineBreakMode.byTruncatingTail), (endpoint, .byTruncatingMiddle)] {
            label.lineBreakMode = truncation
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.allowsExpansionToolTips = true
        }
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        group.setHuggingPriority(.required, for: .horizontal)
        group.widthAnchor.constraint(lessThanOrEqualToConstant: ServerRowLayout.groupChipMaxWidth).isActive = true
        let texts = UDDialogStack.group([UDDialogStack.row([name, star, UDDialogStack.spacer()], spacing: 4), endpoint], spacing: 2)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        time.setContentHuggingPriority(.required, for: .horizontal)
        let row = UDDialogStack.row([avatar, texts, time, group], spacing: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ServerRowLayout.contentPadding),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ServerRowLayout.contentPadding),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: Content) {
        time.text = UTermFormat.relative(content.info.lastConnectedAt)
        guard content != self.content else { return }
        self.content = content
        let info = content.info
        avatar.show(monogram: info.monogram, tint: content.tint, key: info.reachabilityKey)
        name.attributedStringValue = .highlighting(info.name, content.query, UDTextStyle(size: 13, line: 18, weight: .medium), UDNSColor.text, .byTruncatingTail)
        endpoint.attributedStringValue = .highlighting(info.displayEndpoint, content.query, UDTextStyle(size: 12, line: 15, isMonospaced: true),
                                                          UDNSColor.text3, .byTruncatingMiddle)
        star.isHidden = !info.isPinned
        group.show(UDBadgeView(chip: info.groupLabel, tint: content.tint))
        showDensity()
        setAccessibilityLabel(String(localized: "\(info.name)，\(info.displayEndpoint)"))
        setAccessibilitySelected(content.isSelected)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "打开")) { [weak self] in
            guard let self, let profile = self.content?.profile else { return false }
            onOpen?(profile)
            return true
        }])
        needsDisplay = true
    }

    // MARK: - 列窄时少放几项

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        showDensity()
    }

    private func showDensity() {
        let density = ServerRowDensity.fitting(listWidth: bounds.width)
        if time.isHidden == density.showsLastConnected { time.isHidden = !density.showsLastConnected }
        if group.isHidden == density.showsGroup { group.isHidden = !density.showsGroup }
    }

    // MARK: - 鼠标

    override var mouseDownCanMoveWindow: Bool { false }
    /// 窗口在后面时点一行，既把窗口带到前面也选中它（同访达）。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    /// 列表滚动把这一行从指针下挪走时收不到 exited。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if isHovering, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { isHovering = false }
    }

    override func mouseDown(with event: NSEvent) {
        guard let profile = content?.profile else { return }
        pressed = event.clickCount == 1 ? event : nil
        if event.clickCount == 2 { onOpen?(profile) } else { onSelect?(profile) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressed, let profile = content?.profile,
              hypot(event.locationInWindow.x - start.locationInWindow.x, event.locationInWindow.y - start.locationInWindow.y) > 4 else { return }
        pressed = nil
        onDrag?(self, profile, start)
    }

    override func mouseUp(with event: NSEvent) { pressed = nil }

    override func menu(for event: NSEvent) -> NSMenu? { content.flatMap { menuProvider?($0.profile) } }

    override func accessibilityPerformPress() -> Bool {
        guard let profile = content?.profile else { return false }
        onSelect?(profile)
        return true
    }

    // MARK: - 底色

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovering = false }
    }

    /// 铺满整行的中性灰，四周不留白。
    override func draw(_ dirtyRect: NSRect) {
        guard content?.isSelected == true || isHovering else { return }
        (content?.isSelected == true ? HoverRow.neutralFill : UDNSColor.rowHover).setFill()
        bounds.fill()
    }
}

/// 一行要画的字段，从 `ServerProfile` 抄一份值：iCloud 合并数据时每台主机都会报一遍变化，抄下来比一比，没变的行不重排。
struct ServerRowInfo: Equatable {
    let id: UUID
    let name: String
    let displayEndpoint: String
    let monogram: String
    let groupLabel: String
    let isPinned: Bool
    let lastConnectedAt: Date?
    /// 在线探测的端点；走跳板机 / 没填地址时为 nil，不探也不画角标。
    let reachabilityKey: HostEndpointKey?

    init(_ profile: ServerProfile) {
        id = profile.id
        name = profile.name
        displayEndpoint = profile.displayEndpoint
        monogram = profile.monogram
        groupLabel = profile.groupLabel
        isPinned = profile.isPinned
        lastConnectedAt = profile.lastConnectedAt
        reachabilityKey = HostEndpointKey(profile)
    }
}
