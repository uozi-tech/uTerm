import AppKit
import SwiftUI
import UDesignKit

/// 屏幕窗口顶上那条栏：黑底、可拖动窗口。标题居中（和别的窗口一样），按钮靠右，左边让出红绿灯。窗口窄、按钮多（竖着的
/// iOS 虚拟机）时居中的标题会和按钮叠在一起，这时标题改成跟在红绿灯后面，放不下就截断。
final class RemoteDesktopTitleBar: NSView {
    static let height: CGFloat = 38
    private var title: NSView?
    private var trailing: NSView?

    init() {
        super.init(frame: .zero)
        fill(with: WindowDragHandle.DragView(fill: .black))
    }

    convenience init(_ text: String) {
        self.init()
        show(title: UDLabel(text, style: .body, color: .white.withAlphaComponent(0.9), lines: 1, yieldsWidth: true))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(title: NSView, trailing: NSView? = nil) {
        self.title = title
        self.trailing = trailing
        for view in [title, trailing].compactMap(\.self) { addSubview(view) }
    }

    /// 居中的标题至少要有这么宽才居中，不然只剩一两个字。
    nonisolated static func centersTitle(barWidth: CGFloat, sideInset: CGFloat) -> Bool { barWidth - sideInset * 2 >= 140 }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let trailingWidth = trailing.map { min($0.fittingSize.width, bounds.width - 88) } ?? 0
        trailing?.frame = NSRect(x: bounds.width - 10 - trailingWidth, y: 0, width: trailingWidth, height: bounds.height)
        guard let title else { return }
        let natural = title.fittingSize.width
        // 标题居中时两边各让出多少：至少让开红绿灯，按钮比它宽就让开按钮。
        let inset = max(120, trailingWidth + 16), isCentered = Self.centersTitle(barWidth: bounds.width, sideInset: inset)
        let width = min(natural, isCentered ? bounds.width - inset * 2 : max(0, bounds.width - 78 - trailingWidth - 16))
        title.frame = NSRect(x: isCentered ? ((bounds.width - width) / 2).rounded() : 78, y: 0, width: width, height: bounds.height)
    }
}

/// 状态点 + 名字；不是正常可控时在名字后面跟一句状态。
final class RemoteDesktopTitle: SettingsSectionView {
    init(_ page: RemoteDesktopPage) {
        super.init()
        let model = page.model, session = page.session, client = page.client
        let dot = UDStatusDotView(color: .clear, diameter: 7)
        let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .semibold), color: .white.withAlphaComponent(0.9), lines: 1, yieldsWidth: true)
        let status = UDLabel(style: .note, color: .white.withAlphaComponent(0.6), lines: 1)
        let badges = NSStackView()
        badges.spacing = 7
        badges.setHuggingPriority(.required, for: .horizontal)
        fill(with: UDDialogStack.row([dot, name, badges, status], spacing: 7))
        observe { [weak self] in
            dot.color = Self.dotColor(session, client)
            let window = model.isStandaloneWindow ? session.info?.windowTitle.flatMap { $0.isEmpty ? nil : $0 } : nil
            name.text = window.map { "\($0) · \(client.macName)" } ?? client.macName
            let text = Self.statusText(session, client)
            status.text = text ?? ""
            status.isHidden = text == nil || (session.watchOnly && session.state == .streaming)
            self?.superview?.needsLayout = true
        }
        observe({ (session.watchOnly, session.state == .streaming && session.isVirtualDisplay, session.state == .streaming && session.isUsingRDMA, client.rdmaLinkGbps) },
                apply: { [weak self] isWatching, isVirtual, isRDMA, gbps in
            badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
            // 旁观的标记要醒目：只看画面，本机键鼠不发过去。
            if isWatching { badges.addArrangedSubview(Self.badge("eye.fill", String(localized: "旁观中", comment: "远程桌面：只看画面，本机键鼠不发过去"), .white, fill: NSColor(UD.accent))) }
            if isVirtual { badges.addArrangedSubview(Self.badge("rectangle.badge.plus", String(localized: "虚拟扩展屏", comment: "远程桌面：按需创建的独立虚拟扩展屏标记"), UDNSColor.accentInk)) }
            if isRDMA {
                let badge = Self.badge("bolt.horizontal.fill", RemoteDesktopStat.rdmaBadgeLabel + (gbps.flatMap { $0 > 0 ? " · \($0)G" : nil } ?? ""), UDNSColor.success)
                badge.setAccessibilityLabel(RemoteDesktopStat.rdmaBadgeText(linkGbps: gbps))
                badges.addArrangedSubview(badge)
            }
            badges.isHidden = badges.arrangedSubviews.isEmpty
            self?.superview?.needsLayout = true
        })
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func dotColor(_ session: RemoteDesktopSession, _ client: RemoteMacClient) -> NSColor {
        if case .awaitingApproval = client.state { return UDNSColor.warning }
        switch session.state {
        case .streaming: return session.watchOnly ? UDNSColor.accentInk : session.canControl ? UDNSColor.success : UDNSColor.warning
        case .idle, .connecting, .reconnecting: return .white.withAlphaComponent(0.35)
        case .failed, .ended, .unsupported: return UDNSColor.danger
        }
    }

    /// 正常可控时不写字（绿点就够了）。
    private static func statusText(_ session: RemoteDesktopSession, _ client: RemoteMacClient) -> String? {
        switch client.state {
        case .connecting where session.state != .streaming: String(localized: "正在连接…")
        case .awaitingApproval: String(localized: "等待那台 Mac 确认配对")
        default: session.statusText(controlling: nil)
        }
    }

    private static func badge(_ symbol: String, _ text: String, _ tint: NSColor, fill: NSColor? = nil) -> NSView {
        let label = UDLabel(text, style: UDTextStyle(size: 11, line: 14, weight: .medium), color: .white.withAlphaComponent(fill == nil ? 0.85 : 1), lines: 1)
        let box = TintBox(UDDialogStack.row([UDSymbolView(symbol, size: 10, weight: .semibold, color: tint), label], spacing: 4), fill ?? tint.withAlphaComponent(0.16), radius: 10,
                          insets: NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8))
        box.setContentHuggingPriority(.required, for: .horizontal)
        return box
    }
}

/// 顶栏、胶囊里的一枚图标按钮：黑底上白色，开着时垫一块。
final class RemoteDesktopBarButton: NSButton {
    private let isActive: Bool
    private let radius: CGFloat
    private let onPress: @MainActor (RemoteDesktopBarButton) -> Void
    private var isHovering = false { didSet { needsDisplay = true } }

    init(_ symbol: String, isActive: Bool, help: String, size: NSSize = NSSize(width: 28, height: 24), pointSize: CGFloat = 12.5, onPress: @escaping @MainActor (RemoteDesktopBarButton) -> Void) {
        self.isActive = isActive
        self.onPress = onPress
        radius = size.width == size.height ? size.height / 2 : 6
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        title = ""
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?.withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium))
        imagePosition = .imageOnly
        contentTintColor = .white.withAlphaComponent(isActive ? 1 : 0.65)
        toolTip = help
        setAccessibilityLabel(help)
        target = self
        action = #selector(pressed)
        _ = pinned(width: size.width, height: size.height)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { onPress(self) }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = isActive ? 0.18 : isHovering ? 0.10 : 0
        if alpha > 0 {
            NSColor.white.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        super.draw(dirtyRect)
    }

    func popUp(_ items: [NSMenuItem]) {
        let menu = NSMenu()
        menu.items = items
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
    }
}

/// 顶栏右边的一排按钮，按这一路画面支持什么、此刻的状态摆。
final class RemoteDesktopButtons: SettingsSectionView {
    fileprivate struct Item: Equatable {
        enum Action: Equatable {
            case takeOver, nativeWindow, external(Int), displays, windows, shortcuts, audio, textScale, zoom, stats, curtain, fullScreen
        }
        let action: Action
        let symbol: String
        let isActive: Bool
        let help: String
    }

    init(_ page: RemoteDesktopPage) {
        super.init()
        let row = NSStackView()
        row.spacing = 4
        row.setHuggingPriority(.required, for: .horizontal)
        fill(with: row)
        var shown: [Item] = []
        // 没变就不重建：按着的那枚不能换掉。
        observe({ [weak page] in page.map(Self.items) ?? [] }, apply: { [weak self, weak page] items in
            guard items != shown else { return }
            shown = items
            row.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for item in items {
                row.addArrangedSubview(item.action == .takeOver ? Self.takeOverButton { page.map { Self.perform(.takeOver, on: $0, from: nil) } }
                    : RemoteDesktopBarButton(item.symbol, isActive: item.isActive, help: item.help) { button in page.map { Self.perform(item.action, on: $0, from: button) } })
            }
            self?.superview?.needsLayout = true
        })
    }

    /// 旁观时的「接管」：点了才把本机的键鼠发过去（重开一次这一路画面）。
    private static func takeOverButton(_ onPress: @escaping () -> Void) -> NSView {
        let button = UDButtonView(String(localized: "接管", comment: "旁观远程 Mac 时：改为自己控制它"), systemImage: "hand.point.up.left.fill", height: 24, onPress: onPress)
        button.toolTip = String(localized: "改为由你控制这台 Mac。操作期间程序会暂停。")
        return button
    }

    private static func items(_ page: RemoteDesktopPage) -> [Item] {
        let session = page.session, state = page.state
        var items: [Item] = []
        func add(_ action: Item.Action, _ symbol: String, _ isActive: Bool, _ help: String) { items.append(Item(action: action, symbol: symbol, isActive: isActive, help: help)) }
        if session.watchOnly { add(.takeOver, "", false, "") }
        if session.state == .streaming {
            if page.model.isStandaloneWindow, !state.nativeWindowMode, page.onToggleNativeMode != nil {
                add(.nativeWindow, "rectangle.dashed", false, String(localized: "切换为无边框原生窗口"))
            }
            for (index, action) in session.externalActions.enumerated() { add(.external(index), action.symbol, false, action.title) }
            if (session.info?.displays ?? []).count > 1 || (session.supportsVirtualDisplay && !session.watchOnly) {
                add(.displays, "display.2", session.isVirtualDisplay, String(localized: "切换显示器"))
            }
            if session.supportsWindows, !session.watchOnly {
                add(.windows, "macwindow", session.windowID != nil, session.windowID != nil ? String(localized: "窗口模式：点按切换窗口或回到整个屏幕") : String(localized: "窗口模式"))
            }
            if session.canControl {
                let isSent = page.sendsShortcuts.value
                add(.shortcuts, "command", isSent, isSent ? String(localized: "⌘Tab 等系统快捷键发给那台 Mac。点按改为留在本机。") : String(localized: "⌘Tab 等系统快捷键留在本机。点按改为发给那台 Mac。"))
            }
            if session.supportsAudio {
                add(.audio, session.isAudioOn ? "speaker.wave.2.fill" : "speaker.slash", session.isAudioOn, session.isAudioOn ? String(localized: "关闭声音") : String(localized: "打开声音"))
            }
            if !session.isExternal, session.windowID == nil, !session.watchOnly {
                let isScaled = RemoteDesktopTextScale.normalized(page.textScale.value) > 1.01
                add(.textScale, "textformat.size", isScaled || (page.fitsCanvas.value && !state.isAnyFullScreen), String(localized: "文字大小"))
            }
            let isZoomed = state.zoom > 1
            add(.zoom, isZoomed ? "minus.magnifyingglass" : "plus.magnifyingglass", isZoomed,
                isZoomed ? String(localized: "已放大。点按切换倍率，也可双指捏合。") : String(localized: "放大画面，也可双指捏合。"))
            add(.stats, "gauge.with.dots.needle.33percent", state.showsStats, state.showsStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率"))
            if !session.watchOnly, session.screen.canToggleCurtain(supportsUnlock: session.supportsUnlock) {
                let isOn = session.screen.curtained
                add(.curtain, isOn ? "eye.slash.fill" : "eye.slash", isOn, isOn ? String(localized: "关闭帘幕") : String(localized: "帘幕：那台 Mac 的屏幕变黑并暂停其键鼠"))
            }
        }
        let isFull = state.isAnyFullScreen
        add(.fullScreen, isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", isFull,
            isFull ? String(localized: "退出全屏") : String(localized: "独占全屏（隐藏本机顶部菜单栏与程序坞）"))
        return items
    }

    private static func perform(_ action: Item.Action, on page: RemoteDesktopPage, from button: RemoteDesktopBarButton?) {
        let session = page.session
        switch action {
        case .takeOver: Task { [model = page.model] in await model.takeOver() }
        case .nativeWindow: page.onToggleNativeMode?()
        case .external(let index): if session.externalActions.indices.contains(index) { session.perform(session.externalActions[index]) }
        case .displays: button?.popUp(displayItems(page))
        case .windows: page.showWindowWall()
        case .shortcuts:
            page.sendsShortcuts.value.toggle()
            // 按钮开和关只差一点底色，误点了看不出来：说清楚现在发给谁。
            page.show(RemoteDesktopContent.systemShortcutsNote(sent: page.sendsShortcuts.value))
        case .audio: session.toggleAudio()
        case .textScale: button?.popUp(textScaleItems(page))
        case .zoom: page.stepZoom()
        case .stats: page.state.showsStats.toggle()
        case .curtain: session.setCurtain(!session.screen.curtained)
        case .fullScreen: page.toggleFullScreen()
        }
    }

    /// 那台 Mac 接着多块显示器，或支持按需新建虚拟扩展屏时：切换物理显示器或虚拟扩展屏。
    private static func displayItems(_ page: RemoteDesktopPage) -> [NSMenuItem] {
        let session = page.session, displays = session.info?.displays ?? []
        var items = displays.map { display in
            NSMenuItem.run(display.menuTitle, isOn: !session.isVirtualDisplay && session.windowID == nil && display.id == session.info?.displayID) {
                Task { await session.switchDisplay(to: display.id) }
            }
        }
        guard session.supportsVirtualDisplay, !session.watchOnly else { return items }
        if !items.isEmpty { items.append(.separator()) }
        items.append(.run(String(localized: "虚拟扩展屏"), symbol: "rectangle.badge.plus", isOn: session.isVirtualDisplay) { Task { await session.switchToVirtualDisplay() } })
        if page.opensVirtualDisplaySeparately {
            items.append(.run(String(localized: "在新窗口中打开虚拟扩展屏"), symbol: "macwindow.badge.plus") { [weak page] in page?.openVirtualDisplay() })
        }
        return items
    }

    /// 整屏桌面原生 HiDPI 文字缩放（100% / 125% / 150%）与非全屏「适应窗口」菜单。
    private static func textScaleItems(_ page: RemoteDesktopPage) -> [NSMenuItem] {
        let current = RemoteDesktopTextScale.normalized(page.textScale.value)
        return [.run(String(localized: "适应窗口"), isOn: page.fitsCanvas.value) { [weak page] in
            page?.fitsCanvas.value.toggle()
            page?.scheduleDisplayReconfigure(immediately: true)
        }, .separator()] + [
            (RemoteDesktopTextScale.standard, "\(String(localized: "标准", comment: "远程窗口的文字大小")) (100%)"),
            (RemoteDesktopTextScale.large, "\(String(localized: "大", comment: "远程窗口的文字大小")) (125%)"),
            (RemoteDesktopTextScale.extraLarge, "\(String(localized: "特大", comment: "远程窗口的文字大小")) (150%)"),
        ].map { scale, title in
            .run(title, isOn: abs(current - scale) < 0.01) { [weak page] in
                page?.textScale.value = scale
                page?.scheduleDisplayReconfigure(immediately: true)
            }
        }
    }
}

/// 无边框窗口的胶囊里放的东西：名字、RDMA 状态、声音、读数，和切回投屏框、关闭。
final class RemoteDesktopNativePill: SettingsSectionView {
    init(_ page: RemoteDesktopPage) {
        super.init()
        let session = page.session, client = page.client, state = page.state
        let dot = UDStatusDotView(color: .clear, diameter: 6)
        let name = UDLabel(client.macName, style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: .white.withAlphaComponent(0.9), lines: 1)
        let speed = UDLabel(style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: UDNSColor.success, lines: 1)
        let link = UDDialogStack.row([UDSymbolView("bolt.horizontal.fill", size: 9, weight: .semibold, color: UDNSColor.success), speed], spacing: 3)
        let buttons = NSStackView()
        buttons.spacing = 6
        fill(with: UDDialogStack.row([dot, name, link, RemoteDesktopPage.separator(height: 12), buttons], spacing: 6))
        observe { [weak self] in
            dot.color = RemoteDesktopTitle.dotColor(session, client)
            link.isHidden = !(session.state == .streaming && session.isUsingRDMA)
            speed.text = client.rdmaLinkGbps.map { "\($0)G" } ?? "RDMA"
            self?.superview?.superview?.needsLayout = true
        }
        observe({ (session.supportsAudio, session.isAudioOn, state.showsStats, session.windowID) }, apply: { [weak self, weak page] hasAudio, isAudioOn, showsStats, _ in
            guard let page else { return }
            buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            func add(_ symbol: String, _ isActive: Bool, _ help: String, _ action: @escaping @MainActor () -> Void) {
                buttons.addArrangedSubview(RemoteDesktopBarButton(symbol, isActive: isActive, help: help, size: NSSize(width: 20, height: 20), pointSize: 10.5) { _ in action() })
            }
            if hasAudio { add(isAudioOn ? "speaker.wave.2.fill" : "speaker.slash", isAudioOn, isAudioOn ? String(localized: "关闭声音") : String(localized: "打开声音")) { session.toggleAudio() } }
            add("gauge.with.dots.needle.67percent", showsStats, showsStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率")) { state.showsStats.toggle() }
            if let promote = page.promoteToDockApp { add("arrow.up.forward.app", false, String(localized: "以独立 App 投射（Dock / ⌘Tab）")) { promote() } }
            if let toggle = page.onToggleNativeMode { add("macwindow.on.rectangle", false, String(localized: "切换为经典投屏框")) { toggle() } }
            if let dismiss = page.onDismissWindow { add("xmark", false, String(localized: "关闭投影窗口")) { dismiss() } }
            self?.superview?.superview?.needsLayout = true
        })
    }
}

/// 深色胶囊，淡入淡出；鼠标在上面就不收。
final class RemoteDesktopFloatingBar: NSView {
    var onHover: ((Bool) -> Void)?
    var onResize: (() -> Void)?
    var isShown = false { didSet {
        guard isShown != oldValue else { return }
        if isShown { isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            animator().alphaValue = isShown ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { if let self, !self.isShown { self.isHidden = true } }
        }
    } }
    private let row = NSStackView()
    private var isMovable = false
    private var reported = NSSize.zero

    init() {
        super.init(frame: .zero)
        isHidden = true
        alphaValue = 0
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.9).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.5
        row.spacing = 8
        fill(with: row, insets: NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter isMovable: 拖空白处移动窗口（无边框窗口没有别的地方可拖）。
    func show(_ views: [NSView], isMovable: Bool) {
        self.isMovable = isMovable
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.forEach(row.addArrangedSubview)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let size = fittingSize
        guard size != reported else { return }
        reported = size
        DispatchQueue.main.async { [weak self] in self?.onResize?() }
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { if isMovable { window?.performDrag(with: event) } }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// 顶边正中等鼠标的那一小条；全屏时画一枚淡淡的拉手。
final class RemoteDesktopRevealZone: NSView {
    var showsTab = false { didSet { needsDisplay = true } }
    var onHover: ((Bool) -> Void)?
    var onClick: (() -> Void)?

    init() {
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        guard showsTab else { return }
        NSColor.white.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 22, y: 2, width: 44, height: 3.5), xRadius: 1.75, yRadius: 1.75).fill()
    }
}

// MARK: - 盖在画面上的几层

/// 整块压暗，内容居中；挡住底下的画面。
final class RemoteDesktopCover: NSView {
    init(_ content: NSView, opacity: CGFloat) {
        super.init(frame: .zero)
        fill(with: FillView(.black.withAlphaComponent(opacity)))
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: centerXAnchor), content.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48)])
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// 贴着底边居中的一块，其余地方照样点得到画面。
final class RemoteDesktopBottomLayer: NSView {
    private let isInteractive: Bool

    init(_ content: NSView, isInteractive: Bool) {
        self.isInteractive = isInteractive
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: centerXAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
                                     content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)])
        setContentHuggingPriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive, let hit = super.hitTest(point), hit !== self else { return nil }
        return hit
    }
}

/// 深色底上的一句话。
final class RemoteDesktopCaption: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        let label = UDLabel(text, style: .note, color: .white, yieldsWidth: true)
        label.alignment = .center
        fill(with: TintBox(label, .black.withAlphaComponent(0.72), radius: 15, insets: NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 14)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 顶上闪一下的提示，几秒后自己消失。
final class RemoteDesktopToast: NSView {
    private var hiding: Task<Void, Never>?
    private var caption: RemoteDesktopCaption?

    init() { super.init(frame: .zero) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { hiding?.cancel() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: String, seconds: Double) {
        hiding?.cancel()
        caption?.removeFromSuperview()
        let caption = RemoteDesktopCaption(text)
        self.caption = caption
        caption.translatesAutoresizingMaskIntoConstraints = false
        addSubview(caption)
        NSLayoutConstraint.activate([caption.centerXAnchor.constraint(equalTo: centerXAnchor), caption.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                                     caption.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)])
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text])
        hiding = Task { [weak self, weak caption] in
            guard (try? await Task.sleep(for: .seconds(seconds))) != nil, let caption else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                caption.animator().alphaValue = 0
            } completionHandler: { MainActor.assumeIsolated { caption.removeFromSuperview() } }
            if self?.caption === caption { self?.caption = nil }
        }
    }
}
