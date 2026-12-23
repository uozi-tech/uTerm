import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import os

// MARK: - 原生 macOS 27 红绿灯容器（自适应标题栏底色遮盖系统 `[📺👤]` 共享徽章 + 内嵌真实 NSWindow.standardWindowButton）

@MainActor
/// 画伸出窗口外的菜单、面板：透明、没有边框，挂在窗口上跟着走；不抢焦点，鼠标事件交给画布按窗口坐标发出去。
/// 全透明的地方系统自己会让点击穿过去。
final class ProxyPopupPanel: NSPanel {
    private final class Content: NSView {
        weak var canvas: ProxyCanvasView?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseMoved(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseDown(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseUp(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func mouseDragged(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func rightMouseDown(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func rightMouseUp(with event: NSEvent) { canvas?.handlePopupEvent(event) }
        override func scrollWheel(with event: NSEvent) { canvas?.handlePopupEvent(event) }
    }

    /// 在画布坐标里占的地方。
    private(set) var area = CGRect.zero
    private let content = Content()

    init(canvas: ProxyCanvasView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        content.canvas = canvas
        content.wantsLayer = true
        content.layer?.contentsGravity = .resize
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(_ image: CGImage, area: CGRect, frame: CGRect) {
        self.area = area
        if self.frame != frame { setFrame(frame, display: false) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.contents = image
        CATransaction.commit()
        if !isVisible { orderFront(nil) }
    }

    static func image(_ overlay: RemotePopupOverlay) -> CGImage? {
        guard let provider = CGDataProvider(data: overlay.pixels as CFData), let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: overlay.pixelWidth, height: overlay.pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: overlay.pixelWidth * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// 那台 Mac 锁着屏或弹着系统验证框时盖在画面上的提示。需要密码时接管键鼠（锁屏压暗居中，验证框停在底部卡片）；只提示时不挡操作。
final class ProxyLockOverlay: NSView, NSTextFieldDelegate {
    var onSubmit: (String) -> Void = { _ in }
    var onCancel: () -> Void = {}
    private(set) var blocksInput = false
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let field = NSSecureTextField()
    private let button = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let form = NSStackView()
    private let card = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        messageLabel.font = .systemFont(ofSize: 12.5)
        messageLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        messageLabel.alignment = .center
        messageLabel.preferredMaxLayoutWidth = 420
        field.delegate = self
        field.target = self
        field.action = #selector(submit)
        field.bezelStyle = .roundedBezel
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        button.target = self
        button.action = #selector(submit)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        form.setViews([field, button, cancelButton], in: .center)
        form.spacing = 8
        // 转圈单独占一行：和输入框放同一行时，输入框藏起来后它会靠到行首。
        let stack = NSStackView(views: [titleLabel, messageLabel, form, spinner])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        addSubview(card)
        appearance = NSAppearance(named: .darkAqua)
        centered = [card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor)]
        bottom = [card.centerXAnchor.constraint(equalTo: centerXAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)]
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var centered: [NSLayoutConstraint] = []
    private var bottom: [NSLayoutConstraint] = []

    func apply(_ notice: WindowProxyWire.LockNotice) {
        blocksInput = notice.form != nil
        let dims = blocksInput && notice.shouldDimScreen
        titleLabel.stringValue = notice.title
        titleLabel.isHidden = notice.form == nil
        messageLabel.stringValue = notice.message
        field.placeholderString = notice.form?.placeholder
        button.title = notice.form?.button ?? ""
        if let cancelTitle = notice.form?.cancelButton, !cancelTitle.isEmpty {
            cancelButton.title = cancelTitle
            cancelButton.isHidden = false
        } else {
            cancelButton.isHidden = true
        }
        form.isHidden = notice.form == nil || notice.working
        spinner.isHidden = !notice.working
        if notice.working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        layer?.backgroundColor = dims ? NSColor.black.withAlphaComponent(0.75).cgColor : nil
        card.layer?.backgroundColor = dims ? nil : NSColor.black.withAlphaComponent(blocksInput ? 0.82 : 0.65).cgColor
        NSLayoutConstraint.deactivate(dims ? bottom : centered)
        NSLayoutConstraint.activate(dims ? centered : bottom)
        button.isEnabled = !field.stringValue.isEmpty
        if blocksInput, !form.isHidden, field.currentEditor() == nil { window?.makeFirstResponder(field) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if blocksInput, !form.isHidden { window?.makeFirstResponder(field) }
    }

    func controlTextDidChange(_ notification: Notification) { button.isEnabled = !field.stringValue.isEmpty }

    @objc private func submit() {
        let password = field.stringValue
        guard !password.isEmpty else { return }
        field.stringValue = ""
        onSubmit(password)
    }

    @objc private func cancel() {
        field.stringValue = ""
        onCancel()
    }

    // 只是一句说明时不挡鼠标；盖住画面时鼠标到此为止，不再传给下面的画布。
    override func hitTest(_ point: NSPoint) -> NSView? { blocksInput ? super.hitTest(point) ?? self : nil }
    override func mouseDown(with event: NSEvent) { if !form.isHidden { window?.makeFirstResponder(field) } }
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

final class ProxyTrafficLightsView: NSView {
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}
    var isWindowActive: Bool = true {
        didSet {
            // 点了最小化之后鼠标不再「移出」这里：窗口回来时按此刻的位置重新算。
            updateHover(window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false)
            refreshButtons()
        }
    }

    private var titlebarTopRGB: (CGFloat, CGFloat, CGFloat) = (0.11, 0.11, 0.11)
    private var titlebarBottomRGB: (CGFloat, CGFloat, CGFloat) = (0.11, 0.11, 0.11)
    /// 远端窗口的三个按钮在这个视图里的位置；无论是否读到，底层一律用标题栏采样色画胶囊遮盖 `[📺👤]` 共享徽章。
    var spots: [CGRect]? {
        didSet {
            guard spots != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private let nativeButtons: [NSButton]

    override init(frame frameRect: NSRect) {
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        self.nativeButtons = kinds.compactMap { NSWindow.standardWindowButton($0, for: .titled) }
        super.init(frame: frameRect)
        wantsLayer = true
        let actions: [Selector] = [#selector(didTapClose), #selector(didTapMinimize), #selector(didTapZoom)]
        for (idx, btn) in nativeButtons.enumerated() {
            btn.target = self
            btn.action = actions[idx]
            addSubview(btn)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// AppKit `_NSThemeWidgetCell` 通过此协议向父视图查询整组红绿灯的悬停态，确保原生组合悬停符号同步显隐。
    @objc func _mouseInGroup(_ button: NSButton) -> Bool { isHovered }

    @objc private func didTapClose() { onClose() }
    @objc private func didTapMinimize() { onMinimize() }
    @objc private func didTapZoom() { onZoom() }

    func updateTitlebarColor(top: (CGFloat, CGFloat, CGFloat), bottom: (CGFloat, CGFloat, CGFloat)) {
        titlebarTopRGB = top
        titlebarBottomRGB = bottom
        let r = (top.0 + bottom.0) * 0.5
        let g = (top.1 + bottom.1) * 0.5
        let b = (top.2 + bottom.2) * 0.5
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        let desired = NSAppearance(named: luminance > 0.5 ? .aqua : .darkAqua)
        if appearance?.name != desired?.name {
            appearance = desired
        }
        needsDisplay = true
        refreshButtons()
    }

    func updateTitlebarColor(r: CGFloat, g: CGFloat, b: CGFloat) {
        updateTitlebarColor(top: (r, g, b), bottom: (r, g, b))
    }

    private func refreshButtons() {
        for btn in nativeButtons {
            btn.needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        // 不知道远端的按钮在哪儿时照 macOS 27 带工具栏窗口的位置摆（相对窗口 18、41、64，中心高 26）。
        let leading: CGFloat = 12
        let pitch: CGFloat = 23
        for (idx, btn) in nativeButtons.enumerated() {
            let size = btn.frame.size.width > 0 ? btn.frame.size : CGSize(width: 14, height: 14)
            if let spots, idx < spots.count {
                btn.frame = CGRect(x: (spots[idx].midX - size.width / 2).rounded(), y: (spots[idx].midY - size.height / 2).rounded(),
                                   width: size.width, height: size.height)
                continue
            }
            let x = leading + CGFloat(idx) * pitch
            let y = (20 - size.height / 2).rounded()
            btn.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { updateHover(true) }
    override func mouseExited(with event: NSEvent) { updateHover(false) }

    /// 鼠标进到这一组里，三个按钮一起露出符号。光重画不够（macOS 27）：按钮自己记着悬停态，只在 `mouseEnteredOrExited`
    /// 里来问 `_mouseInGroup`，系统自己又只给绿灯装了跟踪区，不叫一声就只有绿灯有符号。
    private func updateHover(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        let update = NSSelectorFromString("mouseEnteredOrExited")
        for button in nativeButtons where button.responds(to: update) { button.perform(update) }
        refreshButtons()
    }

    override func mouseDown(with event: NSEvent) {
        // 点在红绿灯周围留白区允许直接拖窗，不穿透到远端 `[📺👤]` 共享徽章。
        window?.performDrag(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // 无论是否已拿到远端红绿灯精确坐标，底层均绘制贴合标题栏垂直渐变的跑道型胶囊，
        // 彻底遮盖 macOS 26/27 ScreenCaptureKit `desktopIndependentWindow` 注入的 `[📺👤]` 液态玻璃胶囊及其边框。
        let radius = spots != nil ? min(bounds.height / 2, bounds.width / 2) : min(9, bounds.height / 2)
        let coverPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let topColor = NSColor(srgbRed: titlebarTopRGB.0, green: titlebarTopRGB.1, blue: titlebarTopRGB.2, alpha: 1.0).cgColor
        let bottomColor = NSColor(srgbRed: titlebarBottomRGB.0, green: titlebarBottomRGB.1, blue: titlebarBottomRGB.2, alpha: 1.0).cgColor
        ctx.saveGState()
        ctx.addPath(coverPath)
        ctx.clip()
        if let space = CGColorSpace(name: CGColorSpace.sRGB),
           let gradient = CGGradient(colorsSpace: space, colors: [topColor, bottomColor] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: bounds.midX, y: bounds.minY),
                end: CGPoint(x: bounds.midX, y: bounds.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            ctx.setFillColor(topColor)
            ctx.fill(bounds)
        }
        ctx.restoreGState()
    }
}
