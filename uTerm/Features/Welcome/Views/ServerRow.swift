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
    private var group: UDBadgeView?
    private var content: Content?
    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private var pressed: NSEvent?

    init() {
        super.init(frame: .zero)
        for (label, truncation) in [(name, NSLineBreakMode.byTruncatingTail), (endpoint, .byTruncatingMiddle)] {
            label.lineBreakMode = truncation
            label.maximumNumberOfLines = 1
            label.allowsExpansionToolTips = true
        }
        for view in [avatar, name, star, endpoint, time] as [NSView] { addSubview(view) }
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
        group?.removeFromSuperview()
        let badge = UDBadgeView(chip: info.groupLabel, tint: content.tint)
        group = badge
        addSubview(badge)
        needsLayout = true
        setAccessibilityLabel(String(localized: "\(info.name)，\(info.displayEndpoint)"))
        setAccessibilitySelected(content.isSelected)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "打开")) { [weak self] in
            guard let self, let profile = self.content?.profile else { return false }
            onOpen?(profile)
            return true
        }])
        needsDisplay = true
    }

    // MARK: - 排版

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsLayout = true
    }

    /// 从两头往中间摆：行尾的时间和分组标签不压缩，剩下的宽给名称和地址。列表里一屏十几行，直接摆比建约束快得多。
    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        let density = ServerRowDensity.fitting(listWidth: bounds.width), isRightToLeft = userInterfaceLayoutDirection == .rightToLeft
        let gap: CGFloat = 12
        func put(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ size: NSSize) {
            // 文字标签的 frame 左右各宽 2pt，按对齐矩形摆才不会被截断。
            view.place(view.frame(forAlignmentRect: NSRect(x: isRightToLeft ? bounds.width - x - size.width : x, y: y, width: size.width, height: size.height)))
        }
        func centered(_ height: CGFloat) -> CGFloat { ((bounds.height - height) / 2).rounded() }

        var end = bounds.width - ServerRowLayout.contentPadding
        time.isHidden = !density.showsLastConnected
        group?.isHidden = !density.showsGroup
        if let group, density.showsGroup {
            var size = group.intrinsicContentSize
            size.width = min(size.width, ServerRowLayout.groupChipMaxWidth)
            end -= size.width
            put(group, end, centered(size.height), size)
            end -= gap
        }
        if density.showsLastConnected {
            let natural = time.intrinsicContentSize, size = NSSize(width: ceil(natural.width), height: natural.height)
            end -= size.width
            put(time, end, centered(size.height), size)
            end -= gap
        }
        let side = avatar.intrinsicContentSize, start = ServerRowLayout.contentPadding + side.width + gap, width = max(0, end - start)
        put(avatar, ServerRowLayout.contentPadding, centered(side.height), side)

        // 坐标从下往上：地址在下，名称在上。
        let nameSize = name.intrinsicContentSize, addressHeight = endpoint.intrinsicContentSize.height
        let bottom = centered(nameSize.height + 2 + addressHeight), top = bottom + addressHeight + 2
        let starSize = star.isHidden ? .zero : star.intrinsicContentSize
        let nameWidth = min(ceil(nameSize.width), max(0, width - (star.isHidden ? 0 : starSize.width + 4)))
        put(endpoint, start, bottom, NSSize(width: width, height: addressHeight))
        put(name, start, top, NSSize(width: nameWidth, height: nameSize.height))
        if !star.isHidden { put(star, start + nameWidth + 4, (top + (nameSize.height - starSize.height) / 2).rounded(), starSize) }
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
