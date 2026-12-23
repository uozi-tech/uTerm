import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import os

// MARK: - 代理进程画布视图

@MainActor
final class ProxyCanvasView: NSView {
    private final class IMEPreeditView: NSVisualEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private let presenter: ProxyMetalPresenter?
    private let pictureLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var pendingDragDown: NSEvent?
    private var pendingDragOrigin: CGPoint?
    private var pressedKeys: Set<UInt16> = []
    private var pressedButtons: Set<UInt8> = []
    private var markedTextStorage = ""
    private var markedSelectedRange = NSRange(location: 0, length: 0)
    private var imeAnchorInView: CGPoint?
    private var isHandlingKeyDown = false
    private var hadMarkedTextBeforeKey = false
    private var didMutateMarkedTextInKey = false
    private var didInvokeDoCommandInKey = false
    private var insertedTextsInKey: [String] = []
    private let imePreeditPill = IMEPreeditView()
    private let imePreeditLabel = NSTextField(labelWithString: "")
    private var remoteCursor: NSCursor?
    private var mouseInside = false
    private var lastPointerInView: CGPoint?
    private var contentOrigin = CGPoint.zero
    private var contentFraction = CGSize(width: 1, height: 1)
    private var framePixelSize = CGSize.zero
    private var pictureFrame = CGRect.zero

    // 首帧前深色占位界面（避免透明裸开窗看不到窗口）
    private let placeholderStack = NSStackView()
    private let placeholderSpinner = NSProgressIndicator()
    private let placeholderLabel = NSTextField(labelWithString: "")
    private var hasShownFirstFrame = false

    // 原生质感自定义红绿灯（自动采样标题栏背景色遮盖 ScreenCaptureKit 系统 `[📺👤]` 共享徽章）
    private let trafficLightsView = ProxyTrafficLightsView()

    // 顶部悬浮控制药丸（纯 AutoLayout 定位，彻底消除 frame 与约束冲突）
    private let hoverPill = NSVisualEffectView()
    private let pillLabel = NSTextField(labelWithString: "")
    private let bringBackButton = NSButton(title: "", target: nil, action: nil)
    private let soundButton = NSButton(title: "", target: nil, action: nil)
    private var soundOn: Bool?
    /// 伸出窗口外的菜单、面板画在这里。
    private var popupPanel: ProxyPopupPanel?
    private var strings: WindowProxyWire.UIStrings
    private var badge: (macName: String, isRDMA: Bool, linkGbps: Int?) = ("", false, nil)
    private var pillHideTimer: Timer?

    /// 发给那台 Mac 的键鼠。盖着解锁入口时不发（见 `holdsInput`）。
    var onInput: (WindowProxyWire.InputEvent) -> Void {
        get { { [weak self] in if self?.holdsInput != true { self?.rawInput($0) } } }
        set { rawInput = newValue }
    }
    private var rawInput: (WindowProxyWire.InputEvent) -> Void = { _ in }
    var onPaste: () -> Void = {}
    var onToggleSound: () -> Void = {}
    var onUnlock: (String) -> Void = { _ in }
    var onCancelAuthPrompt: () -> Void = {}
    private var lockOverlay: ProxyLockOverlay?
    /// 盖着解锁入口：键鼠不发给那台 Mac。
    private var holdsInput: Bool { lockOverlay?.blocksInput == true }
    var canControl = true
    var onBringBack: () -> Void = {}
    var onCycleWindows: (Bool) -> Bool = { _ in false }
    var onSeamReturnDrag: (WindowProxyWire.SeamReturnDragDTO) -> Void = { _ in }
    /// 文件拖进、拖出。
    let share = ProxyShare()
    var onClose: () -> Void = {}
    var onMinimize: () -> Void = {}
    var onZoom: () -> Void = {}

    // 跨屏接缝反向拖回源 Mac（Flow 2）
    private var seamConfig: WindowProxyWire.SeamConfigDTO?
    private struct SeamDragState {
        var startMouseScreen: NSPoint
        var startWindowOrigin: NSPoint
        let grabOffsetCG: CGPoint
        var isCursorOnPeer = false
        var localVirtualCG = CGPoint.zero
        var edgePush: CGFloat = 0
        var isPeeking = false
        var lastPeekSentAt: ContinuousClock.Instant?
    }
    private var seamDrag: SeamDragState?
    private var returnDragSequence = ProxyInteractionRules.ReturnDragSequence()
    /// 这扇窗是从那台 Mac 借来的（跨屏拖过来的）：只有它能拖过接缝还回去，也只有它放弃系统的窗口拖动。
    var isBorrowed = false
    nonisolated(unsafe) private var seamDragGlobalMonitor: Any?
    nonisolated(unsafe) private var seamDragWatchdog: Timer?

    func applySeamConfig(_ config: WindowProxyWire.SeamConfigDTO) {
        if config.bridgedEdge != nil, config.seamScreenCGFrame != nil, config.peerScreenSize != nil {
            seamConfig = config
        } else {
            // 拖到一半接缝没了：先告诉源 Mac 取消，不然原窗停在露头的位置。
            cancelSeamDragIfNeeded()
            seamConfig = nil
        }
    }

    init(presenter: ProxyMetalPresenter?, initialTitle: String, strings: WindowProxyWire.UIStrings) {
        self.presenter = presenter
        self.strings = strings
        super.init(frame: .zero)
        let root = CALayer()
        // 首帧到达前保持深色不透明圆角底，窗口一弹出来立刻肉眼可见；首帧渲染后切透明，避免底色在圆角边缘渗出黑边。
        root.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor
        root.cornerRadius = 16
        root.cornerCurve = .continuous
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        // macOS 14+ NSView.clipsToBounds 默认 false，挂为 NSWindow.contentView 时 AppKit 会把 layer.masksToBounds 重置成 clipsToBounds，
        // 必须显式设为 true 并在 pictureLayer 同步圆角裁切，圆角才会生效。
        clipsToBounds = true
        pictureLayer.cornerRadius = 16
        pictureLayer.cornerCurve = .continuous
        pictureLayer.masksToBounds = true
        pictureLayer.isGeometryFlipped = true
        root.addSublayer(pictureLayer)
        if let presenter {
            pictureLayer.addSublayer(presenter.layer)
            pictureLayer.addSublayer(presenter.directLayer)
        }

        registerForDraggedTypes(RemoteShareDragIn.types)
        setupPlaceholder(title: initialTitle)
        setupTrafficLights()
        setupHoverPill()
        setupIMEPreeditPill()

        presenter?.setFirstFrameHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.markFirstFrameRendered()
            }
        }
        presenter?.setTitlebarColorHandler { [weak self] topR, topG, topB, bottomR, bottomG, bottomB in
            Task { @MainActor [weak self] in
                self?.trafficLightsView.updateTitlebarColor(
                    top: (topR, topG, topB),
                    bottom: (bottomR, bottomG, bottomB)
                )
                self?.matchPillToTitlebar()
            }
        }
        presenter?.setRefreshWantedHandler { [weak self] running in
            Task { @MainActor [weak self] in self?.setRefreshRunning(running) }
        }
        presenter?.setFrameSizeHandler { [weak self] size in
            Task { @MainActor [weak self] in
                self?.updateFramePixelSize(size)
            }
        }
    }

    private func setupTrafficLights() {
        trafficLightsView.translatesAutoresizingMaskIntoConstraints = false
        trafficLightsView.onClose = { [weak self] in self?.onClose() }
        trafficLightsView.onMinimize = { [weak self] in self?.onMinimize() }
        trafficLightsView.onZoom = { [weak self] in self?.onZoom() }
        addSubview(trafficLightsView)
        lightsFrame = [
            trafficLightsView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trafficLightsView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            // 不知道远端的按钮在哪儿时垫的这一块：要盖得住 macOS 27 的（16 点大，最靠下到 34、最靠右到 80）。
            trafficLightsView.widthAnchor.constraint(equalToConstant: 92),
            trafficLightsView.heightAnchor.constraint(equalToConstant: 34),
        ]
        NSLayoutConstraint.activate(lightsFrame)
    }

    /// 左、上、宽、高。
    private var lightsFrame: [NSLayoutConstraint] = []
    private var remoteButtons: [CGRect] = []
    private var remoteWindowSize = CGSize.zero
    var currentRemoteWindowSize: CGSize { remoteWindowSize }

    func seedRemoteWindowSize(_ size: CGSize) {
        if remoteWindowSize.width <= 0, size.width > 0 {
            remoteWindowSize = size
        }
    }

    /// 远端窗口自己的红绿灯在哪儿（点，相对它的左上角）。知道了就把本机的三个按钮正好叠在上面、不再垫底色；
    /// 不知道（老版本的 Mac、读不到）照旧放在左上角、垫一块标题栏颜色的底盖住远端的。
    func updateRemoteButtons(_ values: [Double]?, windowSize: CGSize) {
        let frames = WindowProxyCanvasLayout.mergedRemoteButtons(incoming: values, previous: remoteButtons)
        let nextSize = windowSize.width > 0 && windowSize.height > 0 ? windowSize : remoteWindowSize
        let changed = frames != remoteButtons || nextSize != remoteWindowSize
        remoteButtons = frames
        remoteWindowSize = nextSize
        if changed {
            syncMetalLayout()
        } else {
            placeTrafficLights()
        }
    }

    private func placeTrafficLights() {
        guard lightsFrame.count == 4 else { return }
        let placement = WindowProxyCanvasLayout.trafficLightPlacement(
            pictureFrame: pictureFrame,
            remoteWindowWidth: remoteWindowSize.width,
            remoteButtons: remoteButtons
        )
        let g = placement.groupFrame
        for (constraint, value) in zip(lightsFrame, [g.minX, g.minY, g.width, g.height]) where abs(constraint.constant - value) > 0.01 {
            constraint.constant = value
        }
        trafficLightsView.spots = placement.spots
    }

    func setWindowActive(_ active: Bool) {
        trafficLightsView.isWindowActive = active
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupPlaceholder(title: String) {
        placeholderSpinner.style = .spinning
        placeholderSpinner.controlSize = .small
        placeholderSpinner.startAnimation(nil)

        placeholderLabel.stringValue = title
        placeholderLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        placeholderLabel.textColor = .white.withAlphaComponent(0.68)
        placeholderLabel.lineBreakMode = .byTruncatingTail

        placeholderStack.orientation = .vertical
        placeholderStack.alignment = .centerX
        placeholderStack.spacing = 8
        placeholderStack.translatesAutoresizingMaskIntoConstraints = false
        placeholderStack.addArrangedSubview(placeholderSpinner)
        placeholderStack.addArrangedSubview(placeholderLabel)
        addSubview(placeholderStack)
        NSLayoutConstraint.activate([
            placeholderStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholderStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholderStack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    func updatePlaceholderTitle(_ title: String) {
        if !hasShownFirstFrame {
            placeholderLabel.stringValue = title
        }
    }

    private func markFirstFrameRendered() {
        guard !hasShownFirstFrame else { return }
        hasShownFirstFrame = true
        placeholderSpinner.stopAnimation(nil)
        placeholderStack.isHidden = true
        layer?.backgroundColor = NSColor.clear.cgColor
        window?.invalidateShadow()
    }

    private func setupHoverPill() {
        hoverPill.translatesAutoresizingMaskIntoConstraints = false
        hoverPill.material = .popover
        hoverPill.blendingMode = .withinWindow
        hoverPill.state = .active
        hoverPill.wantsLayer = true
        hoverPill.layer?.cornerRadius = 12
        hoverPill.layer?.borderWidth = 0.5
        hoverPill.layer?.masksToBounds = true
        hoverPill.alphaValue = 0
        hoverPill.isHidden = true

        pillLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        pillLabel.setContentHuggingPriority(.required, for: .horizontal)

        let backBtn = bringBackButton
        backBtn.title = strings.bringBackButton
        backBtn.target = self
        backBtn.action = #selector(didTapBringBack)
        backBtn.bezelStyle = .inline
        backBtn.font = .systemFont(ofSize: 10.5, weight: .medium)
        backBtn.isBordered = false
        backBtn.contentTintColor = .labelColor

        let closeBtn = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) ?? NSImage(),
                                target: self, action: #selector(didTapClose))
        closeBtn.isBordered = false
        closeBtn.contentTintColor = .secondaryLabelColor

        soundButton.target = self
        soundButton.action = #selector(didTapSound)
        soundButton.isBordered = false
        soundButton.contentTintColor = .labelColor
        soundButton.isHidden = true

        let stack = NSStackView(views: [pillLabel, soundButton, backBtn, closeBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 10, bottom: 3, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        hoverPill.addSubview(stack)
        addSubview(hoverPill)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hoverPill.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hoverPill.trailingAnchor),
            stack.topAnchor.constraint(equalTo: hoverPill.topAnchor),
            stack.bottomAnchor.constraint(equalTo: hoverPill.bottomAnchor),
            hoverPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            hoverPill.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            hoverPill.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
        ])
        matchPillToTitlebar()
    }

    private func setupIMEPreeditPill() {
        imePreeditPill.material = .popover
        imePreeditPill.blendingMode = .withinWindow
        imePreeditPill.state = .active
        imePreeditPill.wantsLayer = true
        imePreeditPill.layer?.cornerRadius = 6
        imePreeditPill.layer?.borderWidth = 0.5
        imePreeditPill.layer?.borderColor = NSColor.separatorColor.cgColor
        imePreeditPill.layer?.masksToBounds = true
        imePreeditPill.isHidden = true

        imePreeditLabel.font = .systemFont(ofSize: 13, weight: .regular)
        imePreeditLabel.textColor = .labelColor
        imePreeditLabel.lineBreakMode = .byTruncatingHead
        imePreeditLabel.maximumNumberOfLines = 1
        imePreeditPill.addSubview(imePreeditLabel)
        addSubview(imePreeditPill)
    }

    private func effectiveIMEAnchor() -> CGPoint {
        let raw = imeAnchorInView ?? lastPointerInView ?? CGPoint(x: bounds.midX, y: bounds.height * 0.72)
        let maxX = max(16, bounds.width - 24)
        let maxY = max(24, bounds.height - 28)
        return CGPoint(x: min(max(raw.x, 16), maxX), y: min(max(raw.y, 24), maxY))
    }

    private func updateIMEPreeditOverlay() {
        guard !markedTextStorage.isEmpty else {
            imePreeditPill.isHidden = true
            return
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        let attr = NSMutableAttributedString(string: markedTextStorage, attributes: attrs)
        let totalLen = attr.length
        if markedSelectedRange.location != NSNotFound,
           markedSelectedRange.length > 0,
           markedSelectedRange.location + markedSelectedRange.length <= totalLen {
            attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue, range: markedSelectedRange)
        }
        imePreeditLabel.attributedStringValue = attr
        imePreeditLabel.sizeToFit()
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let pillW = min(max(36, ceil(imePreeditLabel.frame.width) + padX * 2), max(80, bounds.width - 32))
        let pillH = ceil(imePreeditLabel.frame.height) + padY * 2
        let anchor = effectiveIMEAnchor()
        let x = min(max(12, anchor.x), max(12, bounds.width - pillW - 12))
        let y = min(max(12, anchor.y - pillH * 0.5), max(12, bounds.height - pillH - 12))
        imePreeditPill.frame = NSRect(x: x.rounded(), y: y.rounded(), width: pillW, height: pillH)
        imePreeditLabel.frame = NSRect(x: padX, y: padY, width: max(1, pillW - padX * 2), height: max(1, pillH - padY * 2))
        imePreeditPill.isHidden = false
    }

    private func discardMarkedTextIfNeeded() {
        guard !markedTextStorage.isEmpty else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    /// 悬浮条压在远端标题栏上，深浅跟标题栏走，不跟本机的外观走。
    private func matchPillToTitlebar() {
        let appearance = trafficLightsView.appearance ?? NSAppearance(named: .darkAqua)
        hoverPill.appearance = appearance
        appearance?.performAsCurrentDrawingAppearance {
            hoverPill.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    /// 走雷电时的绿色，和程序坞图标上的角标一个意思；浅底上压深一些才看得清。
    private static let rdmaTint = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.30, green: 0.86, blue: 0.50, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.49, blue: 0.24, alpha: 1)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        badge = (macName, isRDMA, linkGbps)
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let text = NSMutableAttributedString(string: macName + "   ", attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        if isRDMA {
            let tint: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Self.rdmaTint]
            if let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold)) {
                let attachment = NSTextAttachment()
                attachment.image = bolt
                let mark = NSMutableAttributedString(attachment: attachment)
                mark.addAttributes(tint, range: NSRange(location: 0, length: mark.length))
                text.append(mark)
            }
            text.append(NSAttributedString(string: " " + (linkGbps.map { "\($0)G RDMA" } ?? "RDMA"), attributes: tint))
        } else {
            text.append(NSAttributedString(string: strings.remoteBadge,
                                           attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        pillLabel.attributedStringValue = text
    }

    func updateSound(_ on: Bool?) {
        soundOn = on
        soundButton.isHidden = on == nil
        guard let on else { return }
        let hint = on ? strings.turnSoundOff : strings.turnSoundOn
        soundButton.image = NSImage(systemSymbolName: on ? "speaker.wave.2.fill" : "speaker.slash.fill", accessibilityDescription: hint)
        soundButton.contentTintColor = on ? .labelColor : .secondaryLabelColor
        soundButton.toolTip = hint
    }

    func applyStrings(_ newStrings: WindowProxyWire.UIStrings) {
        strings = newStrings
        updateSound(soundOn)
        bringBackButton.title = newStrings.bringBackButton
        updateBadge(macName: badge.macName, isRDMA: badge.isRDMA, linkGbps: badge.linkGbps)
    }

    @objc private func didTapSound() { onToggleSound() }
    @objc private func didTapBringBack() { onBringBack() }
    @objc private func didTapClose() { onClose() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clipsToBounds = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        syncMetalLayout()
        window?.invalidateShadow()
        updateScreenRefreshRate()
    }

    func updateScreenRefreshRate() {
        guard let screen = window?.screen else { return }
        presenter?.setScreenRefreshRate(screen.maximumFramesPerSecond)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncMetalLayout()
    }

    override func layout() {
        super.layout()
        syncMetalLayout()
    }

    func updateContentGeometry(origin: CGPoint, fraction: CGSize) {
        let clampedOrigin = CGPoint(x: min(0.99, max(0, origin.x)), y: min(0.99, max(0, origin.y)))
        let clampedFraction = CGSize(
            width: min(1 - clampedOrigin.x, max(0.01, fraction.width)),
            height: min(1 - clampedOrigin.y, max(0.01, fraction.height))
        )
        guard clampedOrigin != contentOrigin || clampedFraction != contentFraction else { return }
        contentOrigin = clampedOrigin
        contentFraction = clampedFraction
        // 菜单、浮层伸出窗口时系统把整帧缩小，窗口内容不再是 1:1 像素：查「画面发虚」先看这一行。
        ProxyMetalPresenter.log.notice("窗口画面：内容占比 \(clampedFraction.width, format: .fixed(precision: 4))×\(clampedFraction.height, format: .fixed(precision: 4))，起点 \(clampedOrigin.x, format: .fixed(precision: 4)),\(clampedOrigin.y, format: .fixed(precision: 4))")
        syncMetalLayout()
    }

    // MARK: 屏幕刷新

    /// 只转发，不让 `CADisplayLink` 强持有视图。
    private final class RefreshTarget: NSObject {
        weak var presenter: ProxyMetalPresenter?
        @objc func tick(_ link: CADisplayLink) { presenter?.refreshTick() }
    }
    private var refreshLink: CADisplayLink?

    private func setRefreshRunning(_ running: Bool) {
        if running, refreshLink == nil, window != nil {
            let target = RefreshTarget()
            target.presenter = presenter
            let link = displayLink(target: target, selector: #selector(RefreshTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            refreshLink = link
        }
        refreshLink?.isPaused = !running
        presenter?.refreshRunningChanged(running && refreshLink != nil)
    }

    func stopDisplayLink() {
        refreshLink?.invalidate()
        refreshLink = nil
        presenter?.refreshRunningChanged(false)
    }

    private func updateFramePixelSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != framePixelSize else { return }
        framePixelSize = size
        syncMetalLayout()
    }

    private func syncMetalLayout() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let fw = max(0.01, contentFraction.width)
        let fh = max(0.01, contentFraction.height)
        let screenVis = (window?.screen ?? NSScreen.main)?.visibleFrame.size
        let targetPicture = WindowProxyCanvasLayout.pictureFrame(
            bounds: bounds,
            framePixelSize: framePixelSize,
            contentFraction: contentFraction,
            remoteWindowSize: remoteWindowSize,
            screenVisibleSize: screenVis,
            fillsScreen: trafficLightsView.isHidden
        )
        pictureFrame = targetPicture
        placeTrafficLights()

        let videoWidth = targetPicture.width / fw
        let videoHeight = targetPicture.height / fh
        let videoRect = CGRect(
            x: -contentOrigin.x * videoWidth,
            // `pictureLayer` 里 y 朝上（视图翻一次、它自己又翻一次）：内容在画面的上面，要按顶边对齐，下面空着的那截才裁得掉。
            // 写成 0 就成了按底边对齐：顶上被裁掉、底下露出系统补的黑（2026-12-17 真机）。
            y: targetPicture.height - videoHeight + contentOrigin.y * videoHeight,
            width: videoWidth,
            height: videoHeight
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pictureLayer.frame != targetPicture { pictureLayer.frame = targetPicture }
        if let presenter {
            for layer in [presenter.layer, presenter.directLayer] {
                if layer.frame != videoRect { layer.frame = videoRect }
                if layer.contentsScale != scale { layer.contentsScale = scale }
            }
        }
        CATransaction.commit()
        if window != nil, videoWidth >= 16, videoHeight >= 16 {
            presenter?.notifyReady(targetPixels: CGSize(width: videoWidth * scale, height: videoHeight * scale))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    func applyCursor(_ cur: WindowProxyWire.Cursor) {
        if cur.png.isEmpty {
            remoteCursor = nil
        } else if let img = NSImage(data: cur.png) {
            img.size = NSSize(width: cur.width, height: cur.height)
            remoteCursor = NSCursor(image: img, hotSpot: NSPoint(x: cur.hotX, y: cur.hotY))
        } else {
            return
        }
        if let window {
            let livePoint = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if bounds.contains(livePoint) {
                mouseInside = true
                lastPointerInView = livePoint
            }
        }
        window?.invalidateCursorRects(for: self)
        applyEffectiveCursor(at: lastPointerInView)
    }

    private static let resizeBorderInset: CGFloat = 6

    private func isOverLocalChrome(_ point: CGPoint?) -> Bool {
        guard let point else { return false }
        if !trafficLightsView.isHidden && trafficLightsView.frame.contains(point) { return true }
        if !hoverPill.isHidden && hoverPill.frame.contains(point) { return true }
        return false
    }

    /// 无边框 `.resizable` 窗口的四边与四角预留 6pt 给系统缩放指针，严禁在 `mouseMoved`/`cursorUpdate` 里用 `.arrow` 覆写。
    private func isNearResizableBorder(_ point: CGPoint?) -> Bool {
        guard let point, let window, window.styleMask.contains(.resizable), !trafficLightsView.isHidden else {
            return false
        }
        let inset = Self.resizeBorderInset
        return point.x <= inset || point.x >= bounds.width - inset
            || point.y <= inset || point.y >= bounds.height - inset
    }

    private func applyEffectiveCursor(at point: CGPoint?) {
        if seamDrag != nil {
            if NSApp.isActive { NSCursor.arrow.set() }
            return
        }
        guard mouseInside else { return }
        if isNearResizableBorder(point) { return }
        guard NSApp.isActive else { return }
        if isOverLocalChrome(point) {
            NSCursor.arrow.set()
        } else {
            (remoteCursor ?? .arrow).set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastPointerInView = p
        mouseInside = bounds.contains(p)
        applyEffectiveCursor(at: p)
    }

    func focusIfAppropriate() {
        guard !holdsInput,
              let window,
              !(window.firstResponder is NSTextView),
              window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }

    override func mouseEntered(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        mouseInside = true
        lastPointerInView = p
        if window?.isKeyWindow == true { focusIfAppropriate() }
        applyEffectiveCursor(at: p)
        updateHoverPillVisibility(at: p)
        if !isOverLocalChrome(p) {
            let n = normalized(p)
            onInput(.move(x: n.0, y: n.1))
        }
    }

    override func mouseExited(with event: NSEvent) {
        mouseInside = false
        lastPointerInView = nil
        NSCursor.arrow.set()
        if !hoverPill.isHidden {
            updateHoverPillVisibility(at: CGPoint(x: -100, y: -100))
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        var activeRect = pictureFrame.width >= 16 && pictureFrame.height >= 16 ? pictureFrame : bounds
        if window?.styleMask.contains(.resizable) == true, !trafficLightsView.isHidden,
           activeRect.width > Self.resizeBorderInset * 3, activeRect.height > Self.resizeBorderInset * 3 {
            activeRect = activeRect.insetBy(dx: Self.resizeBorderInset, dy: Self.resizeBorderInset)
        }
        if let remoteCursor { addCursorRect(activeRect, cursor: remoteCursor) }
    }

    private func normalized(_ point: CGPoint) -> (Float, Float) {
        let rect = pictureFrame.width >= 16 && pictureFrame.height >= 16 ? pictureFrame : bounds
        let w = max(1, rect.width), h = max(1, rect.height)
        let x = (point.x - rect.minX) / w, y = (point.y - rect.minY) / h
        // 伸出窗口外的菜单上照实给（可以小于 0、大于 1），别处夹在窗口里。
        if let popupPanel, popupPanel.isVisible, popupPanel.area.contains(point) { return (Float(x), Float(y)) }
        return (Float(min(1, max(0, x))), Float(min(1, max(0, y))))
    }

    // MARK: 跟着远端全屏

    private var windowedBackground: CGColor??

    /// 铺满屏幕时去掉圆角和红绿灯，画面四周垫黑（画面和屏幕比例不一样时两边不透出桌面）。
    func setFillsScreen(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if on, windowedBackground == nil { windowedBackground = .some(layer?.backgroundColor) }
        layer?.backgroundColor = on ? NSColor.black.cgColor : (windowedBackground ?? layer?.backgroundColor)
        if !on { windowedBackground = nil }
        layer?.cornerRadius = on ? 0 : 16
        pictureLayer.cornerRadius = on ? 0 : 16
        CATransaction.commit()
        trafficLightsView.isHidden = on
        needsLayout = true
    }

    // MARK: 那台 Mac 锁着屏

    func showLock(_ notice: WindowProxyWire.LockNotice?) {
        guard let notice else {
            guard let overlay = lockOverlay else { return }
            lockOverlay = nil
            overlay.removeFromSuperview()
            focusIfAppropriate()
            return
        }
        let wasHolding = holdsInput
        let overlay = lockOverlay ?? {
            let view = ProxyLockOverlay()
            view.onSubmit = { [weak self] in self?.onUnlock($0) }
            view.onCancel = { [weak self] in self?.onCancelAuthPrompt() }
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            // 红绿灯和悬浮条留在上面：锁着也要能关窗、回 uTerm。
            addSubview(view, positioned: .below, relativeTo: subviews.first { $0 === trafficLightsView || $0 === hoverPill })
            lockOverlay = view
            return view
        }()
        // 先松开按着的键再盖（盖上之后就不发了）。
        if notice.form != nil, !wasHolding {
            discardMarkedTextIfNeeded()
            closePopups()
            releasePressedKeys()
        }
        overlay.apply(notice)
        if wasHolding && !holdsInput {
            focusIfAppropriate()
        }
    }

    // MARK: 伸出窗口外的菜单

    func showPopups(_ overlay: RemotePopupOverlay) {
        guard !overlay.isGone, let window, pictureFrame.width >= 16, let image = ProxyPopupPanel.image(overlay) else {
            if let popupPanel {
                window?.removeChildWindow(popupPanel)
                popupPanel.orderOut(nil)
            }
            return
        }
        let scale = pictureFrame.width / max(1, overlay.windowSize.width)
        let area = CGRect(x: pictureFrame.minX + overlay.frame.minX * scale, y: pictureFrame.minY + overlay.frame.minY * scale,
                          width: overlay.frame.width * scale, height: overlay.frame.height * scale)
        let panel = popupPanel ?? ProxyPopupPanel(canvas: self)
        popupPanel = panel
        panel.show(image, area: area, frame: window.convertToScreen(convert(area, to: nil)))
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
    }

    func closePopups() { showPopups(.gone) }

    /// 浮层上的鼠标事件：和落在窗口里的一样发，坐标换成相对窗口的。
    func handlePopupEvent(_ event: NSEvent) {
        guard let window, let panel = event.window else { return }
        let point = convert(window.convertPoint(fromScreen: panel.convertPoint(toScreen: event.locationInWindow)), from: nil)
        switch event.type {
        case .leftMouseDown: sendMouseButton(event, at: point, buttonRaw: 0, down: true)
        case .leftMouseUp: sendMouseButton(event, at: point, buttonRaw: 0, down: false)
        case .rightMouseDown: sendMouseButton(event, at: point, buttonRaw: 1, down: true)
        case .rightMouseUp: sendMouseButton(event, at: point, buttonRaw: 1, down: false)
        case .scrollWheel:
            if event.momentumPhase.isEmpty && !event.phase.contains(.mayBegin)
                && (event.phase.isEmpty || event.phase.contains(.began)) {
                let n = normalized(point)
                onInput(.move(x: n.0, y: n.1))
            }
            scrollWheel(with: event)
        default:
            (remoteCursor ?? .arrow).set()
            let n = normalized(point)
            onInput(.move(x: n.0, y: n.1))
        }
    }

    private static func mapModifiers(_ flags: NSEvent.ModifierFlags) -> UInt16 {
        var bits: UInt16 = 0
        if flags.contains(.shift) { bits |= 1 << 0 }
        if flags.contains(.control) { bits |= 1 << 1 }
        if flags.contains(.option) { bits |= 1 << 2 }
        if flags.contains(.command) { bits |= 1 << 3 }
        if flags.contains(.capsLock) { bits |= 1 << 4 }
        if flags.contains(.function) { bits |= 1 << 5 }
        return bits
    }

    private static func modifierFlag(forKeyCode code: UInt16) -> NSEvent.ModifierFlags? {
        switch code {
        case 0x38, 0x3C: return .shift
        case 0x3B, 0x3E: return .control
        case 0x3A, 0x3D: return .option
        case 0x37, 0x36: return .command
        case 0x39: return .capsLock
        case 0x3F: return .function
        default: return nil
        }
    }

    private func updateHoverPillVisibility(at point: CGPoint) {
        let inTopTrigger = point.y <= 6 && abs(point.x - bounds.midX) <= 120
        let inPill = !hoverPill.isHidden && hoverPill.frame.insetBy(dx: -8, dy: -6).contains(point)
        if inTopTrigger || inPill {
            pillHideTimer?.invalidate()
            pillHideTimer = nil
            if hoverPill.isHidden {
                hoverPill.isHidden = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    hoverPill.animator().alphaValue = 1
                }
            }
        } else if !hoverPill.isHidden && pillHideTimer == nil {
            pillHideTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pillHideTimer = nil
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.14
                        self.hoverPill.animator().alphaValue = 0
                    }, completionHandler: {
                        Task { @MainActor in self.hoverPill.isHidden = true }
                    })
                }
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        mouseInside = true
        lastPointerInView = p
        applyEffectiveCursor(at: p)
        updateHoverPillVisibility(at: p)
        // 指针停在本地红绿灯或顶部悬浮药丸上时不向远端同步坐标，避免触发远端顶部控件或胶囊。
        guard !isOverLocalChrome(p) else { return }
        if window?.isKeyWindow == true { focusIfAppropriate() }
        let n = normalized(p)
        onInput(.move(x: n.0, y: n.1))
    }

    override func mouseDown(with event: NSEvent) {
        discardMarkedTextIfNeeded()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if isOverLocalChrome(p) {
            if !hoverPill.isHidden && hoverPill.frame.contains(p) {
                beginWindowMoveDrag(with: event)
            }
            return
        }
        imeAnchorInView = p
        let rel = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if !trafficLightsView.isHidden {
            if rel == .option {
                beginWindowMoveDrag(with: event)
                return
            }
            let titlebarDragMaxY = min(max(46, trafficLightsView.frame.maxY + 10), max(34, bounds.height * 0.25))
            let titlebarDragMinX = max(84, trafficLightsView.frame.maxX + 4)
            if p.y >= 0 && p.y <= titlebarDragMaxY && p.x >= titlebarDragMinX && p.x <= bounds.width - 8 {
                pendingDragDown = event
                pendingDragOrigin = p
                return
            }
        }
        sendMouseButton(event, buttonRaw: 0, down: true)
    }

    override func mouseDragged(with event: NSEvent) {
        if seamDrag != nil {
            updateSeamDrag(with: event)
            return
        }
        let p = convert(event.locationInWindow, from: nil)
        if let down = pendingDragDown, let origin = pendingDragOrigin {
            // 适当放宽到 8 pt，避免点击 Chrome 标签页时轻微手抖误判成拖窗。
            if hypot(p.x - origin.x, p.y - origin.y) >= 8 {
                pendingDragDown = nil
                pendingDragOrigin = nil
                beginWindowMoveDrag(with: down)
                if seamDrag != nil { updateSeamDrag(with: event) }
            }
            return
        }
        if pressedButtons.contains(0), let window, !holdsInput, seamDrag == nil,
           !window.frame.contains(window.convertPoint(toScreen: event.locationInWindow)),
           share.dragOut(from: self, event: event, released: { [weak self] in self?.pressedButtons.remove(0) != nil }) {
            return
        }
        let n = normalized(p)
        onInput(.move(x: n.0, y: n.1))
    }

    // MARK: 文件拖进来

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canControl, !holdsInput, RemoteShareDragIn.accepts(sender) else { return [] }
        let n = normalized(convert(sender.draggingLocation, from: nil))
        onInput(.move(x: n.0, y: n.1))
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canControl, !holdsInput else { return false }
        return share.drop(sender, at: normalized(convert(sender.draggingLocation, from: nil)))
    }

    override func mouseUp(with event: NSEvent) {
        if seamDrag != nil {
            finishSeamDrag()
            return
        }
        if let down = pendingDragDown {
            pendingDragDown = nil
            pendingDragOrigin = nil
            sendMouseButton(down, buttonRaw: 0, down: true)
            // 留出 16 ms 离散间隔再发抬起，避免 Chromium / Electron 丢弃 0 ms 同帧按下抬起点击。
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
                self?.sendMouseButton(event, buttonRaw: 0, down: false)
            }
            return
        }
        sendMouseButton(event, buttonRaw: 0, down: false)
    }

    func handleWindowResignedKey() {
        discardMarkedTextIfNeeded()
        // 拖回跨屏接缝时系统通用控制（Universal Control）可能短暂抢走焦点，此时左键仍按着，绝不能取消归还拖拽。
        if seamDrag != nil, (NSEvent.pressedMouseButtons & 1) != 0 {
            return
        }
        cancelSeamDragIfNeeded()
    }

    func cancelSeamDragIfNeeded() {
        stopSeamDragMonitors()
        ProxySeamCursorHider.shared.setHidden(false)
        guard let drag = seamDrag else { return }
        seamDrag = nil
        if drag.isPeeking {
            sendReturnDrag("cancel")
        }
        if let proxyWin = window as? ProxyWindow {
            proxyWin.allowsUnconstrainedSeamPlacement = false
        }
    }

    private func startSeamDragMonitors() {
        stopSeamDragMonitors()
        seamDragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.seamDrag != nil else { return }
                if event.type == .leftMouseUp {
                    self.finishSeamDrag()
                } else {
                    self.updateSeamDrag(with: event)
                }
            }
        }
        seamDragWatchdog = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seamDrag != nil else { return }
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    self.finishSeamDrag()
                }
            }
        }
    }

    private func stopSeamDragMonitors() {
        if let monitor = seamDragGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            seamDragGlobalMonitor = nil
        }
        seamDragWatchdog?.invalidate()
        seamDragWatchdog = nil
    }

    deinit {
        if let monitor = seamDragGlobalMonitor {
            NSEvent.removeMonitor(monitor)
        }
        seamDragWatchdog?.invalidate()
    }

    private func beginWindowMoveDrag(with event: NSEvent) {
        guard let window else { return }
        pillHideTimer?.invalidate()
        pillHideTimer = nil
        if !hoverPill.isHidden {
            hoverPill.alphaValue = 0
            hoverPill.isHidden = true
        }
        guard ProxyInteractionRules.windowDrag(isBorrowed: isBorrowed, hasSeam: seamConfig != nil) == .seam else {
            window.performDrag(with: event)
            return
        }
        let mouseNS = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let mouseCG = CGPoint(x: mouseNS.x, y: primaryHeight - mouseNS.y)
        let winCG = CGRect(
            x: window.frame.minX,
            y: primaryHeight - window.frame.maxY,
            width: window.frame.width,
            height: window.frame.height
        )
        let grabOffset = CGPoint(
            x: min(max(mouseCG.x - winCG.minX, 0), winCG.width),
            y: min(max(mouseCG.y - winCG.minY, 0), winCG.height)
        )
        NSCursor.arrow.set()
        seamDrag = SeamDragState(
            startMouseScreen: mouseNS,
            startWindowOrigin: window.frame.origin,
            grabOffsetCG: grabOffset
        )
        startSeamDragMonitors()
    }

    private func sendReturnDrag(_ phase: String, projected: CGRect = .zero, cursorOnHome: CGPoint? = nil) {
        onSeamReturnDrag(.init(phase: phase, projectedFrameOnHome: projected,
                               sequence: returnDragSequence.next(), cursorOnHome: cursorOnHome))
    }

    private func updateSeamDrag(with event: NSEvent) {
        guard var drag = seamDrag,
              let window,
              let cfg = seamConfig,
              let edge = cfg.bridgedEdge,
              let seamCG = cfg.seamScreenCGFrame,
              let peerSize = cfg.peerScreenSize,
              let primaryHeight = NSScreen.screens.first?.frame.height,
              primaryHeight > 0 else { return }

        let mouseNS = NSEvent.mouseLocation
        let mouseCG = CGPoint(x: mouseNS.x, y: primaryHeight - mouseNS.y)
        let offset = CGFloat(cfg.alignmentOffset ?? 0)
        let step = Self.stepVirtualCursor(
            isOnPeer: &drag.isCursorOnPeer,
            localVirtualCG: &drag.localVirtualCG,
            mouseCG: mouseCG,
            deltaCG: CGPoint(x: event.deltaX, y: event.deltaY),
            localScreen: seamCG,
            peerSize: peerSize,
            edge: edge,
            offset: offset
        )
        drag.edgePush = step.edgePush
        ProxySeamCursorHider.shared.setHidden(drag.isCursorOnPeer)

        let candidateCG: CGRect
        let targetOrigin: NSPoint
        if let reentry = step.reenteredLocalAt {
            Self.warpCursor(toGlobalCG: reentry)
            targetOrigin = NSPoint(
                x: (reentry.x - drag.grabOffsetCG.x).rounded(),
                y: (primaryHeight - (reentry.y - drag.grabOffsetCG.y + window.frame.height)).rounded()
            )
            candidateCG = CGRect(
                x: targetOrigin.x,
                y: primaryHeight - (targetOrigin.y + window.frame.height),
                width: window.frame.width,
                height: window.frame.height
            )
            drag.startMouseScreen = NSPoint(x: reentry.x, y: primaryHeight - reentry.y)
            drag.startWindowOrigin = targetOrigin
        } else if drag.isCursorOnPeer {
            candidateCG = CGRect(
                x: (drag.localVirtualCG.x - drag.grabOffsetCG.x).rounded(),
                y: (drag.localVirtualCG.y - drag.grabOffsetCG.y).rounded(),
                width: window.frame.width,
                height: window.frame.height
            )
            targetOrigin = NSPoint(x: candidateCG.minX, y: (primaryHeight - candidateCG.maxY).rounded())
        } else {
            let dx = mouseNS.x - drag.startMouseScreen.x
            let dy = mouseNS.y - drag.startMouseScreen.y
            targetOrigin = NSPoint(
                x: (drag.startWindowOrigin.x + dx).rounded(),
                y: (drag.startWindowOrigin.y + dy).rounded()
            )
            candidateCG = CGRect(
                x: targetOrigin.x,
                y: primaryHeight - (targetOrigin.y + window.frame.height),
                width: window.frame.width,
                height: window.frame.height
            )
        }

        let overhang = Self.seamOverhang(of: candidateCG, beyond: seamCG, edge: edge)
        let overlaps = Self.overlapsSeamSpan(windowCG: candidateCG, localScreen: seamCG, peerSize: peerSize, edge: edge, offset: offset)
        let wantUnconstrained = overhang > 0 && overlaps

        if let proxyWin = window as? ProxyWindow,
           proxyWin.allowsUnconstrainedSeamPlacement != wantUnconstrained {
            proxyWin.allowsUnconstrainedSeamPlacement = wantUnconstrained
        }
        if window.frame.origin != targetOrigin {
            window.setFrameOrigin(targetOrigin)
        }

        if overhang > 2 && overlaps {
            let now = ContinuousClock.now
            if !drag.isPeeking || drag.lastPeekSentAt == nil || (now - drag.lastPeekSentAt!) >= .milliseconds(4) {
                drag.isPeeking = true
                drag.lastPeekSentAt = now
                let projected = Self.projectToPeer(windowCG: candidateCG, localScreen: seamCG, peerSize: peerSize, edge: edge, offset: offset)
                let cursorOnHome: CGPoint? = drag.isCursorOnPeer
                    ? CGPoint(x: projected.minX + drag.grabOffsetCG.x, y: projected.minY + drag.grabOffsetCG.y)
                    : nil
                sendReturnDrag("peek", projected: projected, cursorOnHome: cursorOnHome)
            }
        } else if drag.isPeeking {
            drag.isPeeking = false
            sendReturnDrag("cancel")
        }
        seamDrag = drag
    }

    private func finishSeamDrag() {
        stopSeamDragMonitors()
        ProxySeamCursorHider.shared.setHidden(false)
        guard let drag = seamDrag else { return }
        seamDrag = nil
        guard let window,
              let cfg = seamConfig,
              let edge = cfg.bridgedEdge,
              let seamCG = cfg.seamScreenCGFrame,
              let peerSize = cfg.peerScreenSize,
              let primaryHeight = NSScreen.screens.first?.frame.height,
              primaryHeight > 0 else { return }

        let currentNS = window.frame
        let currentCG: CGRect = if drag.isCursorOnPeer {
            CGRect(
                x: drag.localVirtualCG.x - drag.grabOffsetCG.x,
                y: drag.localVirtualCG.y - drag.grabOffsetCG.y,
                width: currentNS.width,
                height: currentNS.height
            )
        } else {
            CGRect(
                x: currentNS.minX,
                y: primaryHeight - currentNS.maxY,
                width: currentNS.width,
                height: currentNS.height
            )
        }
        let offset = CGFloat(cfg.alignmentOffset ?? 0)
        let overhang = Self.seamOverhang(of: currentCG, beyond: seamCG, edge: edge)
        let overlaps = Self.overlapsSeamSpan(windowCG: currentCG, localScreen: seamCG, peerSize: peerSize, edge: edge, offset: offset)
        let span = (edge == "left" || edge == "right") ? currentCG.width : currentCG.height
        let neededOverhang = max(40, min(180, span * 0.35))
        let shouldCommit = overlaps && (overhang >= neededOverhang || drag.edgePush >= 48)

        let mouseNS = NSEvent.mouseLocation
        let mouseCG = CGPoint(x: mouseNS.x, y: primaryHeight - mouseNS.y)

        if shouldCommit {
            let projected = Self.projectToPeer(windowCG: currentCG, localScreen: seamCG, peerSize: peerSize, edge: edge, offset: offset)
            let cursorOnHome: CGPoint? = drag.isCursorOnPeer
                ? CGPoint(x: projected.minX + drag.grabOffsetCG.x, y: projected.minY + drag.grabOffsetCG.y)
                : nil
            sendReturnDrag("commit", projected: projected, cursorOnHome: cursorOnHome)
            window.alphaValue = 0
            return
        }

        if let escape = Self.hotZoneEscapePoint(mouseCG: mouseCG, localScreen: seamCG, edge: edge) {
            Self.warpCursor(toGlobalCG: escape)
        }

        if drag.isPeeking {
            sendReturnDrag("cancel")
        }
        if let proxyWin = window as? ProxyWindow {
            proxyWin.allowsUnconstrainedSeamPlacement = false
        }
        if overhang > 0, let visCG = cfg.seamVisibleCGFrame {
            var clampedCG = currentCG
            if clampedCG.maxX > visCG.maxX { clampedCG.origin.x = visCG.maxX - clampedCG.width }
            if clampedCG.minX < visCG.minX { clampedCG.origin.x = visCG.minX }
            if clampedCG.maxY > visCG.maxY { clampedCG.origin.y = visCG.maxY - clampedCG.height }
            if clampedCG.minY < visCG.minY { clampedCG.origin.y = visCG.minY }
            if let snapNS = ProxyWindowController.cgToAppKit(clampedCG) {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().setFrame(snapNS, display: true)
                }
            }
        }
        if window.alphaValue > 0.05 {
            if !window.isKeyWindow {
                window.makeKeyAndOrderFront(nil)
            }
            focusIfAppropriate()
            setWindowActive(true)
        }
    }

    private static func warpCursor(toGlobalCG point: CGPoint) {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private static func peerVirtualRect(localScreen: CGRect, peerSize: CGSize, edge: String, offset: CGFloat) -> CGRect {
        switch edge {
        case "right": CGRect(x: localScreen.maxX, y: localScreen.minY + offset, width: peerSize.width, height: peerSize.height)
        case "left": CGRect(x: localScreen.minX - peerSize.width, y: localScreen.minY + offset, width: peerSize.width, height: peerSize.height)
        case "bottom": CGRect(x: localScreen.minX + offset, y: localScreen.maxY, width: peerSize.width, height: peerSize.height)
        case "top": CGRect(x: localScreen.minX + offset, y: localScreen.minY - peerSize.height, width: peerSize.width, height: peerSize.height)
        default: localScreen
        }
    }

    private static func outwardPush(of point: CGPoint, beyond screen: CGRect, edge: String) -> CGFloat {
        switch edge {
        case "right": point.x - screen.maxX
        case "left": screen.minX - point.x
        case "bottom": point.y - screen.maxY
        case "top": screen.minY - point.y
        default: 0
        }
    }

    private static func isPinnedAtEdge(mouseCG: CGPoint, localScreen: CGRect, edge: String, tolerance: CGFloat = 2.5) -> Bool {
        switch edge {
        case "right": mouseCG.x >= localScreen.maxX - tolerance
        case "left": mouseCG.x <= localScreen.minX + tolerance
        case "bottom": mouseCG.y >= localScreen.maxY - tolerance
        case "top": mouseCG.y <= localScreen.minY + tolerance
        default: false
        }
    }

    private static func hotZoneEscapePoint(mouseCG: CGPoint, localScreen: CGRect, edge: String, clearance: CGFloat = 8) -> CGPoint? {
        guard isPinnedAtEdge(mouseCG: mouseCG, localScreen: localScreen, edge: edge, tolerance: 3) else { return nil }
        let safe = localScreen.insetBy(dx: 4, dy: 4)
        switch edge {
        case "right": return CGPoint(x: localScreen.maxX - clearance, y: min(max(mouseCG.y, safe.minY), safe.maxY))
        case "left": return CGPoint(x: localScreen.minX + clearance, y: min(max(mouseCG.y, safe.minY), safe.maxY))
        case "bottom": return CGPoint(x: min(max(mouseCG.x, safe.minX), safe.maxX), y: localScreen.maxY - clearance)
        case "top": return CGPoint(x: min(max(mouseCG.x, safe.minX), safe.maxX), y: localScreen.minY + clearance)
        default: return nil
        }
    }

    private static func stepVirtualCursor(isOnPeer: inout Bool,
                                          localVirtualCG: inout CGPoint,
                                          mouseCG: CGPoint,
                                          deltaCG: CGPoint,
                                          localScreen: CGRect,
                                          peerSize: CGSize,
                                          edge: String,
                                          offset: CGFloat) -> (edgePush: CGFloat, reenteredLocalAt: CGPoint?) {
        let peerRect = peerVirtualRect(localScreen: localScreen, peerSize: peerSize, edge: edge, offset: offset)
        func clampOnPeer(_ raw: CGPoint) -> CGPoint {
            var p = raw
            switch edge {
            case "right":
                p.x = min(p.x, peerRect.maxX - 4)
                p.y = min(max(p.y, peerRect.minY + 2), peerRect.maxY - 2)
            case "left":
                p.x = max(p.x, peerRect.minX + 4)
                p.y = min(max(p.y, peerRect.minY + 2), peerRect.maxY - 2)
            case "bottom":
                p.y = min(p.y, peerRect.maxY - 4)
                p.x = min(max(p.x, peerRect.minX + 2), peerRect.maxX - 2)
            case "top":
                p.y = max(p.y, peerRect.minY + 4)
                p.x = min(max(p.x, peerRect.minX + 2), peerRect.maxX - 2)
            default:
                break
            }
            return p
        }

        let deltaOut: CGFloat = switch edge {
        case "right": deltaCG.x
        case "left": -deltaCG.x
        case "bottom": deltaCG.y
        case "top": -deltaCG.y
        default: 0
        }

        if !isOnPeer {
            guard isPinnedAtEdge(mouseCG: mouseCG, localScreen: localScreen, edge: edge), deltaOut > 0 else {
                return (0, nil)
            }
            let entry: CGPoint = switch edge {
            case "right": CGPoint(x: localScreen.maxX + deltaCG.x, y: mouseCG.y)
            case "left": CGPoint(x: localScreen.minX + deltaCG.x, y: mouseCG.y)
            case "bottom": CGPoint(x: mouseCG.x, y: localScreen.maxY + deltaCG.y)
            case "top": CGPoint(x: mouseCG.x, y: localScreen.minY + deltaCG.y)
            default: mouseCG
            }
            let clamped = clampOnPeer(entry)
            isOnPeer = true
            localVirtualCG = clamped
            return (max(0, outwardPush(of: clamped, beyond: localScreen, edge: edge)), nil)
        }

        let nextRaw = CGPoint(x: localVirtualCG.x + deltaCG.x, y: localVirtualCG.y + deltaCG.y)
        if outwardPush(of: nextRaw, beyond: localScreen, edge: edge) <= 0 {
            let reentry: CGPoint = switch edge {
            case "right": CGPoint(x: localScreen.maxX - 6, y: min(max(nextRaw.y, localScreen.minY + 6), localScreen.maxY - 6))
            case "left": CGPoint(x: localScreen.minX + 6, y: min(max(nextRaw.y, localScreen.minY + 6), localScreen.maxY - 6))
            case "bottom": CGPoint(x: min(max(nextRaw.x, localScreen.minX + 6), localScreen.maxX - 6), y: localScreen.maxY - 6)
            case "top": CGPoint(x: min(max(nextRaw.x, localScreen.minX + 6), localScreen.maxX - 6), y: localScreen.minY + 6)
            default: mouseCG
            }
            isOnPeer = false
            localVirtualCG = .zero
            return (0, reentry)
        }

        let clamped = clampOnPeer(nextRaw)
        localVirtualCG = clamped
        return (max(0, outwardPush(of: clamped, beyond: localScreen, edge: edge)), nil)
    }

    private static func seamOverhang(of frame: CGRect, beyond screen: CGRect, edge: String) -> CGFloat {
        switch edge {
        case "right": return max(0, frame.maxX - screen.maxX)
        case "left": return max(0, screen.minX - frame.minX)
        case "bottom": return max(0, frame.maxY - screen.maxY)
        case "top": return max(0, screen.minY - frame.minY)
        default: return 0
        }
    }

    private static func overlapsSeamSpan(windowCG: CGRect, localScreen: CGRect, peerSize: CGSize, edge: String, offset: CGFloat) -> Bool {
        if edge == "left" || edge == "right" {
            let seamMinY = max(localScreen.minY, localScreen.minY + offset)
            let seamMaxY = min(localScreen.maxY, localScreen.minY + offset + peerSize.height)
            guard seamMaxY > seamMinY else { return false }
            return min(windowCG.maxY, seamMaxY) > max(windowCG.minY, seamMinY)
        } else {
            let seamMinX = max(localScreen.minX, localScreen.minX + offset)
            let seamMaxX = min(localScreen.maxX, localScreen.minX + offset + peerSize.width)
            guard seamMaxX > seamMinX else { return false }
            return min(windowCG.maxX, seamMaxX) > max(windowCG.minX, seamMinX)
        }
    }

    private static func projectToPeer(windowCG: CGRect, localScreen: CGRect, peerSize: CGSize, edge: String, offset: CGFloat) -> CGRect {
        let origin: CGPoint
        switch edge {
        case "right":
            origin = CGPoint(x: windowCG.minX - localScreen.maxX, y: (windowCG.minY - localScreen.minY) - offset)
        case "left":
            origin = CGPoint(x: peerSize.width + (windowCG.minX - localScreen.minX), y: (windowCG.minY - localScreen.minY) - offset)
        case "bottom":
            origin = CGPoint(x: (windowCG.minX - localScreen.minX) - offset, y: windowCG.minY - localScreen.maxY)
        case "top":
            origin = CGPoint(x: (windowCG.minX - localScreen.minX) - offset, y: peerSize.height + (windowCG.minY - localScreen.minY))
        default:
            origin = .zero
        }
        return CGRect(origin: origin, size: windowCG.size)
    }

    override func rightMouseDown(with event: NSEvent) {
        discardMarkedTextIfNeeded()
        window?.makeFirstResponder(self)
        sendMouseButton(event, buttonRaw: 1, down: true)
    }
    override func rightMouseUp(with event: NSEvent) { sendMouseButton(event, buttonRaw: 1, down: false) }
    override func rightMouseDragged(with event: NSEvent) {
        let n = normalized(convert(event.locationInWindow, from: nil))
        onInput(.move(x: n.0, y: n.1))
    }
    override func otherMouseDown(with event: NSEvent) {
        focusIfAppropriate()
        sendMouseButton(event, buttonRaw: 2, down: true)
    }
    override func otherMouseUp(with event: NSEvent) { sendMouseButton(event, buttonRaw: 2, down: false) }

    private func sendMouseButton(_ event: NSEvent, buttonRaw: UInt8, down: Bool) {
        sendMouseButton(event, at: convert(event.locationInWindow, from: nil), buttonRaw: buttonRaw, down: down)
    }

    private func sendMouseButton(_ event: NSEvent, at point: CGPoint, buttonRaw: UInt8, down: Bool) {
        let n = normalized(point)
        if down { pressedButtons.insert(buttonRaw) } else { pressedButtons.remove(buttonRaw) }
        if buttonRaw == 0 { share.reset() }
        onInput(.button(buttonRaw: buttonRaw, down: down,
                        clickCount: UInt8(clamping: max(1, event.clickCount)),
                        x: n.0, y: n.1, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func scrollWheel(with event: NSEvent) {
        // 手指刚碰到触控板 / Magic Mouse（`mayBegin`）尚未产生滚动：不能发 `.none` 过去，否则会提前掐断远端正在滑行的惯性。
        if event.momentumPhase.isEmpty && event.phase.contains(.mayBegin) { return }
        let phaseRaw: UInt8
        if event.phase.isEmpty {
            phaseRaw = 0
        } else if event.phase.contains(.began) {
            phaseRaw = 1
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            phaseRaw = 3
        } else {
            phaseRaw = 2
        }
        let momRaw: UInt8
        if event.momentumPhase.isEmpty {
            momRaw = 0
        } else if event.momentumPhase.contains(.began) {
            momRaw = 1
        } else if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
            momRaw = 3
        } else {
            momRaw = 2
        }
        let tsNanos: UInt64?
        if let cg = event.cgEvent, cg.timestamp > 0 {
            tsNanos = cg.timestamp
        } else if event.timestamp.isFinite, event.timestamp > 0 {
            tsNanos = UInt64((event.timestamp * 1_000_000_000).rounded())
        } else {
            tsNanos = nil
        }
        onInput(.scroll(dx: Float(event.scrollingDeltaX), dy: Float(event.scrollingDeltaY),
                        precise: event.hasPreciseScrollingDeltas, phaseRaw: phaseRaw,
                        momentumRaw: momRaw, timestampNanos: tsNanos))
    }

    private static let unmarkedIMEBypassKeyCodes: Set<UInt16> = [
        36, 76,             // Return, Keypad Enter
        48,                 // Tab
        51, 117,            // Backspace, Forward Delete
        53,                 // Escape
        114,                // Help / Insert
        115, 119, 116, 121, // Home, End, PageUp, PageDown
        123, 124, 125, 126, // Left, Right, Down, Up
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1–F12
        105, 107, 113, 106, 64, 79, 80, 90,                     // F13–F20
    ]

    private static func bypassesIMEWhenUnmarked(keyCode: UInt16) -> Bool {
        unmarkedIMEBypassKeyCodes.contains(keyCode)
    }

    private static func shouldSendCommittedTextAsRawKey(_ text: String, event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.option),
              text.utf8.count == 1,
              let ascii = text.utf8.first,
              ascii >= 0x20, ascii <= 0x7E,
              text == event.characters else {
            return false
        }
        return true
    }

    private func sendRawKeyDown(_ event: NSEvent) {
        pressedKeys.insert(event.keyCode)
        onInput(.key(code: event.keyCode, down: true, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func keyDown(with event: NSEvent) {
        guard canControl, !holdsInput else { return }
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if rel == .command && event.keyCode == 9 && !event.isARepeat { // ⌘V
            discardMarkedTextIfNeeded()
            onPaste()
            return
        }
        if !hasMarkedText(),
           event.modifierFlags.contains(.command)
            || event.modifierFlags.contains(.control)
            || Self.bypassesIMEWhenUnmarked(keyCode: event.keyCode) {
            sendRawKeyDown(event)
            return
        }
        if ProxyInteractionRules.forwardsRepeatDirectly(isARepeat: event.isARepeat, hasMarkedText: hasMarkedText(),
                                                        sentRawOnPress: pressedKeys.contains(event.keyCode)) {
            sendRawKeyDown(event)
            return
        }

        isHandlingKeyDown = true
        hadMarkedTextBeforeKey = hasMarkedText()
        didMutateMarkedTextInKey = false
        didInvokeDoCommandInKey = false
        insertedTextsInKey.removeAll(keepingCapacity: true)
        let handled = inputContext?.handleEvent(event) ?? false
        isHandlingKeyDown = false

        if didMutateMarkedTextInKey || hasMarkedText() || hadMarkedTextBeforeKey {
            for text in insertedTextsInKey where !text.isEmpty {
                onInput(.text(text))
            }
            return
        }
        if !insertedTextsInKey.isEmpty {
            let committed = insertedTextsInKey.joined()
            if Self.shouldSendCommittedTextAsRawKey(committed, event: event) {
                sendRawKeyDown(event)
            } else if !committed.isEmpty {
                onInput(.text(committed))
            }
            return
        }
        if !handled || didInvokeDoCommandInKey {
            sendRawKeyDown(event)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard pressedKeys.remove(event.keyCode) != nil else { return }
        onInput(.key(code: event.keyCode, down: false, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
    }

    override func flagsChanged(with event: NSEvent) {
        guard canControl, !holdsInput, let flag = Self.modifierFlag(forKeyCode: event.keyCode) else { return }
        let mods = Self.mapModifiers(event.modifierFlags)
        if flag == .capsLock {
            onInput(.key(code: event.keyCode, down: true, modifiersRaw: mods))
            onInput(.key(code: event.keyCode, down: false, modifiersRaw: mods))
            return
        }
        let down = event.modifierFlags.contains(flag)
        if down {
            pressedKeys.insert(event.keyCode)
        } else {
            pressedKeys.remove(event.keyCode)
        }
        onInput(.key(code: event.keyCode, down: down, modifiersRaw: mods))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, !holdsInput,
           let window, window.isKeyWindow, !(window.firstResponder is NSTextView),
           window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        guard window?.firstResponder === self, event.type == .keyDown, !holdsInput else { return super.performKeyEquivalent(with: event) }
        let rel = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘Q 退出此远端 App 代理进程；⌘M 最小化；⌘H 隐藏；多窗口打开时 ⌘`/⌘~ 同 App 内切窗。
        // ⌘W 在可控时直接透传给远端 App（用于关闭浏览器/编辑器标签页，远端单窗关闭后会经拓扑/流同步自动收掉本机代理窗）；只读旁观时才本地关窗。
        if rel == .command && event.keyCode == 12 { // ⌘Q
            discardMarkedTextIfNeeded()
            releasePressedKeys()
            NSApp.terminate(nil)
            return true
        }
        if !canControl && rel == .command && event.keyCode == 13 { // 旁观态 ⌘W
            window?.performClose(nil)
            return true
        }
        if (rel == .command || rel == [.command, .shift]) && event.keyCode == 50 { // ⌘` / ⌘~
            if onCycleWindows(rel.contains(.shift)) {
                return true
            }
        }
        if rel == .command && event.keyCode == 46 { // ⌘M
            discardMarkedTextIfNeeded()
            releasePressedKeys()
            window?.miniaturize(nil)
            return true
        }
        if rel == .command && event.keyCode == 4 { // ⌘H
            discardMarkedTextIfNeeded()
            releasePressedKeys()
            NSApp.hide(nil)
            return true
        }
        if hasMarkedText() {
            if event.modifierFlags.contains(.command) {
                discardMarkedTextIfNeeded()
            } else {
                // 输入法组字期间放行 ⌃N / ⌃P 等非 ⌘ 组合键给 `keyDown` → `NSTextInputContext` 处理。
                return false
            }
        }
        guard event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) else {
            return false
        }
        guard canControl else { return super.performKeyEquivalent(with: event) }
        if rel == .command && event.keyCode == 9 && !event.isARepeat { // ⌘V
            onPaste()
            return true
        }
        sendRawKeyDown(event)
        if event.modifierFlags.contains(.command), pressedKeys.contains(event.keyCode) {
            pressedKeys.remove(event.keyCode)
            onInput(.key(code: event.keyCode, down: false, modifiersRaw: Self.mapModifiers(event.modifierFlags)))
        }
        return true
    }

    // MARK: - NSTextInputClient 内部实现（在代理窗口所在 Mac 上原生调用该设备输入法，上屏文字直注远端）

    private static func plainString(from input: Any) -> String {
        if let str = input as? String { return str }
        if let attr = input as? NSAttributedString { return attr.string }
        return ""
    }

    override func doCommand(by selector: Selector) {
        if isHandlingKeyDown {
            didInvokeDoCommandInKey = true
        }
    }

    fileprivate func handleInsertText(_ string: Any, replacementRange: NSRange) {
        let str = Self.plainString(from: string)
        handleUnmarkText()
        if isHandlingKeyDown {
            if !str.isEmpty { insertedTextsInKey.append(str) }
        } else if canControl, !holdsInput, !str.isEmpty {
            // 异步上屏（例如 ⌃⌘Space 表情面板或语音听写）直接以 Unicode 注入远端窗口。
            onInput(.text(str))
        }
    }

    fileprivate func handleSetMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let str = Self.plainString(from: string)
        markedTextStorage = str
        markedSelectedRange = str.isEmpty ? NSRange(location: 0, length: 0) : selectedRange
        didMutateMarkedTextInKey = true
        updateIMEPreeditOverlay()
    }

    fileprivate func handleUnmarkText() {
        if !markedTextStorage.isEmpty {
            didMutateMarkedTextInKey = true
        }
        markedTextStorage = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
        imePreeditPill.isHidden = true
    }

    fileprivate func handleSelectedRange() -> NSRange {
        markedTextStorage.isEmpty ? NSRange(location: 0, length: 0) : markedSelectedRange
    }

    fileprivate func handleMarkedRange() -> NSRange {
        guard !markedTextStorage.isEmpty else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: (markedTextStorage as NSString).length)
    }

    fileprivate func handleHasMarkedText() -> Bool {
        !markedTextStorage.isEmpty
    }

    fileprivate func handleAttributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard !markedTextStorage.isEmpty, range.location != NSNotFound else { return nil }
        let ns = markedTextStorage as NSString
        let total = ns.length
        let start = min(max(0, range.location), total)
        let len = min(max(0, range.length), total - start)
        let clamped = NSRange(location: start, length: len)
        actualRange?.pointee = clamped
        guard clamped.length > 0 else { return nil }
        return NSAttributedString(string: ns.substring(with: clamped))
    }

    fileprivate func handleFirstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let viewRect: NSRect
        if !imePreeditPill.isHidden {
            viewRect = imePreeditPill.frame
        } else {
            let anchor = effectiveIMEAnchor()
            viewRect = NSRect(x: anchor.x, y: anchor.y, width: 2, height: 20)
        }
        guard let window else { return viewRect }
        let winRect = convert(viewRect, to: nil)
        return window.convertToScreen(winRect)
    }

    func releasePressedKeys() {
        for code in pressedKeys { onInput(.key(code: code, down: false, modifiersRaw: 0)) }
        pressedKeys.removeAll()
        for btn in pressedButtons {
            onInput(.button(buttonRaw: btn, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiersRaw: 0))
        }
        pressedButtons.removeAll()
    }
}

extension ProxyCanvasView: @MainActor NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        handleInsertText(string, replacementRange: replacementRange)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handleSetMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    func unmarkText() {
        handleUnmarkText()
    }

    func selectedRange() -> NSRange {
        handleSelectedRange()
    }

    func markedRange() -> NSRange {
        handleMarkedRange()
    }

    func hasMarkedText() -> Bool {
        handleHasMarkedText()
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        handleAttributedSubstring(forProposedRange: range, actualRange: actualRange)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .underlineColor, .foregroundColor, .backgroundColor]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        handleFirstRect(forCharacterRange: range, actualRange: actualRange)
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }
}

private typealias ProxyCGSConnectionID = UInt32
@_silgen_name("CGSMainConnectionID")
private func ProxyCGSMainConnectionID() -> ProxyCGSConnectionID
@_silgen_name("CGSSetConnectionProperty")
private func ProxyCGSSetConnectionProperty(
    _ cid: ProxyCGSConnectionID,
    _ targetCID: ProxyCGSConnectionID,
    _ key: CFString,
    _ value: CFTypeRef
) -> CGError

/// 跨屏归还拖拽越过本机屏幕边缘进入源 Mac 时，平衡地全局隐藏本机卡在边框的指针（不依赖 `NSApp.isActive`），并带左键松开看门狗防止指针永久隐藏。
@MainActor
final class ProxySeamCursorHider {
    static let shared = ProxySeamCursorHider()

    private var enabledBackgroundCursor = false
    private var isHidden = false
    private var watchdog: Timer?

    private init() {}

    func setHidden(_ shouldHide: Bool) {
        let effective = shouldHide && (NSEvent.pressedMouseButtons & 1) != 0
        guard effective != isHidden else { return }
        if effective {
            if !enabledBackgroundCursor {
                enabledBackgroundCursor = true
                let cid = ProxyCGSMainConnectionID()
                _ = ProxyCGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
            }
            isHidden = true
            CGDisplayHideCursor(CGMainDisplayID())
            watchdog?.invalidate()
            watchdog = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isHidden else { return }
                    if (NSEvent.pressedMouseButtons & 1) == 0 {
                        self.setHidden(false)
                    }
                }
            }
        } else {
            isHidden = false
            watchdog?.invalidate()
            watchdog = nil
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }
}
