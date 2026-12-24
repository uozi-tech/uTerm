import AppKit
import AVFoundation
import SwiftUI

/// Mac 上看 / 控另一台 Mac 的画布。
struct RemoteDesktopMacCanvas: NSViewRepresentable {
    let session: RemoteDesktopSession
    /// 那台 Mac 的显示器点尺寸（开流后才有）。作为参数传进来，SwiftUI 才会在它变化时调 `updateNSView`。
    let displaySize: CGSize?
    /// 内容占视频帧的比例（只看一个窗口时可能小于 1，见 `RemoteDesktopSession.contentFraction`）。
    var contentFraction = CGSize(width: 1, height: 1)
    /// 内容在视频帧内的左上角起点比例（0…1）。
    var contentOrigin = CGPoint.zero
    /// ⌘V 时本机剪贴板里的内容粘过去了（或读不出来）：外面显示一句提示。
    var onPasteNote: (String) -> Void = { _ in }
    /// 把 ⌘Tab、⌘空格、⌘W 这些系统 / 本机快捷键也发过去（要「辅助功能」授权）。
    var sendSystemShortcuts = true
    /// 截取系统快捷键挂不上（没有「辅助功能」授权）。
    var onShortcutCaptureFailed: () -> Void = {}
    /// 命中本机保留的逃生热键（`⌃⌥⌘F` 切换全屏 / `⌃⌥⌘Esc` 紧急释放捕获）。
    var onEscapeAction: (RemoteDesktopKeyboardCapture.EscapeAction) -> Void = { _ in }
    /// 递增一次 = 放大镜换下一档（1 → 2 → 3 → 1 倍）。触控板上双指捏合也能放大。
    var zoomStepToken = 0
    /// 加一下就把键盘焦点拿回画布（盖在画面上的面板收起时）。
    var focusToken = 0
    /// 放大倍数变了（外面的按钮据此高亮）。
    var onZoomChanged: (CGFloat) -> Void = { _ in }
    /// 原生无边框单窗口模式：开窗 1:1 真实点数对齐、拖顶栏空白区或 ⌥+拖移本地窗、双边拖拽实时 refit。
    var nativeWindowMode = false
    /// 独占全屏模式（隐藏本机菜单栏与程序坞、铺满整屏物理像素）：与系统全屏同等对待（直角 + Direct-to-Display）。
    var isExclusiveFullScreen = false
    /// 原生模式下本地窗口拖拽改尺寸结束/节流后触发，请远端不断流改大小。
    var onNativeWindowResize: (CGSize) -> Void = { _ in }

    func makeNSView(context: Context) -> RemoteDesktopCanvasNSView {
        RemoteDesktopCanvasNSView(session: session)
    }

    func updateNSView(_ view: RemoteDesktopCanvasNSView, context: Context) {
        view.onPasteNote = onPasteNote
        view.onShortcutCaptureFailed = onShortcutCaptureFailed
        view.onEscapeAction = onEscapeAction
        view.sendSystemShortcuts = sendSystemShortcuts
        view.onZoomChanged = onZoomChanged
        view.onNativeWindowResize = onNativeWindowResize
        view.update(nativeWindowMode: nativeWindowMode)
        view.update(isExclusiveFullScreen: isExclusiveFullScreen)
        if view.zoomStepToken != zoomStepToken {
            view.zoomStepToken = zoomStepToken
            view.stepZoom()
        }
        if view.focusToken != focusToken {
            view.focusToken = focusToken
            // 等面板里的输入框先撤掉：同一轮里它还在，撤掉时会把焦点带回窗口。
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
            }
        }
        view.update(displaySize: displaySize)
        view.update(contentFraction: contentFraction, origin: contentOrigin)
        view.update(transitionToken: session.transitionToken)
        view.update(cursorImage: session.cursorImage)
        view.update(canControl: session.canControl)
    }

    static func dismantleNSView(_ view: RemoteDesktopCanvasNSView, coordinator: ()) {
        view.teardown()
    }
}

/// 画布本体。
///
/// - 画面：`AVSampleBufferDisplayLayer`，帧在解码队列上直接 enqueue，不经主线程（与手机端同一条路）。
///   视图是「图层宿主」（自己建根图层再 `wantsLayer`）：AppKit 不再管这棵图层树，不会在重绘 / 改透明度时
///   动到视频图层。视频图层的 frame 只在真的变了时才设：Mac 上鼠标一动光标回报每秒约 60 次，每次都重设
///   同一个 frame 也会让视频图层重新布局。
/// - 指针：绝对坐标。本机指针在画面上就是那台 Mac 的指针（那边采集时不画光标，本机光标就是它）；
///   本机指针不在画面上、或只能查看时，按那台 Mac 回报的位置画一个箭头。
/// - 键盘：画布是第一响应者时，按键（含 ⌘ 组合）原样发过去，不进本机菜单，也不进本机输入法：
///   中文等由那台 Mac 的输入法处理。⌘W 例外（关本机标签，由窗口拦下）；⌘V 在本机剪贴板有图片 / 文字时
///   改成「粘贴到那台 Mac」。系统级快捷键（⌘Tab、⌘空格）本机系统先拿走，发不过去。
/// - 失焦（切走窗口）时把按着的键和鼠标键全部抬起，那边不会卡住修饰键。
/// - 「发送系统快捷键」开着时，画布有焦点期间挂键盘事件钩子（`RemoteDesktopKeyboardCapture`），
///   ⌘Tab / ⌘空格 / 调度中心 / ⌘W / ⌘Q 也发过去；切走窗口或 app 立刻摘掉。
@MainActor
final class RemoteDesktopCanvasNSView: NSView {
    private let session: RemoteDesktopSession
    private let displayLayer = AVSampleBufferDisplayLayer()
    /// 雷电 RDMA 原始像素零拷贝 `CAMetalLayer` 直出层（8-bit BGRA / 10-bit Display P3 `'l10r'`）。
    private let metalPresenter = RemoteDesktopMetalPresenter()
    /// B3：用窗口所在屏幕的 `CADisplayLink`（不占用 `CAMetalLayer.nextDrawable`）按 1 Hz 采样 VBlank 相位同步给被控端。
    private var vblankDisplayLink: CADisplayLink?
    private var vblankRearmTimer: Timer?
    /// 画面区域：视频层放在它里面。视频帧里只有左上角一部分是内容时（只看一个窗口），视频层按比例放大，多出来的
    /// 由它裁掉。
    private let pictureLayer = CALayer()
    private var contentFraction = CGSize(width: 1, height: 1)
    private var contentOrigin = CGPoint.zero
    private var appliedTransitionToken = 0
    /// 放大后那台 Mac 只送来看得见的那一块（按原生像素），或本机对可见区做 MetalFX+CAS 超分后画在这层里面。
    private let regionSpace = CALayer()
    private let upscaler = RemoteDesktopUpscaler()
    private let zoomViewport = RemoteZoomViewport()
    private let regionScheduler = RemoteRegionReportScheduler()
    /// 放大倍数（1 = 整块适配进窗口）与指针最近的位置：放大时画面绕着指针走（`RemoteDesktopEventMapper.lensFrame`）。
    private var zoom: CGFloat = 1
    private var pointerLocation = CGPoint.zero
    var zoomStepToken = 0
    var focusToken = 0
    var onZoomChanged: (CGFloat) -> Void = { _ in }
    var onNativeWindowResize: (CGSize) -> Void = { _ in }
    private var nativeWindowMode = false
    private var isExclusiveFullScreen = false
    private var syncedNativeSize: CGSize?
    /// 原生模式顶部标题区按下待判定「点击 vs 拖移本地窗口」的暂存事件。
    private var pendingWindowDragDown: NSEvent?
    private var pendingWindowDragOrigin: CGPoint?
    private var liveResizeRefitWorkItem: DispatchWorkItem?
    static let maxZoom: CGFloat = 8
    let cursorLayer = CAShapeLayer()
    var onPasteNote: (String) -> Void = { _ in }
    var onShortcutCaptureFailed: () -> Void = {}
    var onEscapeAction: (RemoteDesktopKeyboardCapture.EscapeAction) -> Void = { _ in }
    var sendSystemShortcuts = true {
        didSet {
            guard sendSystemShortcuts != oldValue else { return }
            // 重新打开开关时，没有授权要再说一次，不然点了没反应也不知道为什么。
            if sendSystemShortcuts { reportedCaptureFailure = false }
            refreshCapture()
        }
    }
    private let capture = RemoteDesktopKeyboardCapture()
    private var reportedCaptureFailure = false
    /// 用户按 `⌃⌥⌘Esc` 紧急释放捕获后，鼠标移出再进入或点按画布前不再自动重挂快捷键钩子。
    private var captureSuppressedUntilReenter = false

    private var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 16, height: 10), viewSize: .zero)
    /// 量画布四角落在多大的窗口圆角里（见 `windowCornerRadius`）。
    private let cornerProbe = RemoteDesktopCornerProbeView()
    private var trackingArea: NSTrackingArea?
    private var mouseInside = false
    /// 最近一次发出的指针（归一化），重复的不再发。
    private var lastSentPointer: (x: Float, y: Float)?
    /// 那台 Mac 回报的光标。
    private var macCursor = RemoteDesktopCursor(x: 0.5, y: 0.5, visible: true)
    /// 按下还没抬起的键 / 鼠标键，失焦时补抬起。
    private var pressedKeys: [UInt16: RemoteKeyModifiers] = [:]
    private var pressedButtons: Set<UInt8> = []
    private var pasting = false

    init(session: RemoteDesktopSession) {
        self.session = session
        super.init(frame: .zero)
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        root.masksToBounds = true
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = NSColor.black.cgColor
        pictureLayer.addSublayer(displayLayer)
        if let metalLayer = metalPresenter?.layer {
            pictureLayer.addSublayer(metalLayer)
        }
        pictureLayer.addSublayer(regionSpace)
        layer?.addSublayer(pictureLayer)
        cursorLayer.path = RemoteDesktopArrowCursor.path()
        cursorLayer.fillColor = NSColor.black.cgColor
        cursorLayer.strokeColor = NSColor.white.cgColor
        cursorLayer.lineWidth = 1.5
        cursorLayer.shadowColor = NSColor.black.cgColor
        cursorLayer.shadowOpacity = 0.25
        cursorLayer.shadowRadius = 1.0
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        cursorLayer.isHidden = true
        layer?.addSublayer(cursorLayer)
        cornerProbe.onChange = { [weak self] in self?.cornersChanged() }
        addSubview(cornerProbe)
        registerForDraggedTypes(RemoteShareDragIn.types)
        session.attachCanvas(displayLayer, regionSpace: regionSpace, metalPresenter: metalPresenter,
                             upscaler: upscaler, zoomViewport: zoomViewport) { [weak self] cursor in
            self?.macCursorArrived(cursor)
        }
        AppLogger.info("远程桌面画布：建立", category: RemoteLog.category)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowResignedKey),
                           name: NSWindow.didResignKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowChangedScreen),
                           name: NSWindow.didChangeScreenNotification, object: nil)
        center.addObserver(self, selector: #selector(windowDidEndLiveResize),
                           name: NSWindow.didEndLiveResizeNotification, object: nil)
        for name in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification,
                     NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(focusChanged), name: name, object: nil)
        }
        capture.onKey = { [weak self] event in self?.captured(event) }
        capture.onEscape = { [weak self] action in self?.handleEscape(action) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func teardown() {
        AppLogger.info("远程桌面画布：拆除", category: RemoteLog.category)
        capture.set(active: false)
        releaseAll()
        NotificationCenter.default.removeObserver(self)
        regionScheduler.cancel()
        zoomViewport.cancel()
        liveResizeRefitWorkItem?.cancel()
        liveResizeRefitWorkItem = nil
        pendingWindowDragDown = nil
        pendingWindowDragOrigin = nil
        stopVBlankSync()
        metalPresenter?.setTargetSizeChangedHandler(nil)
        session.detachCanvas()
    }

    // MARK: - 画面

    private func macCursorArrived(_ cursor: RemoteDesktopCursor) {
        guard cursor != macCursor else { return }
        macCursor = cursor
        layoutContent()
    }

    // MARK: - 布局

    func update(contentFraction fraction: CGSize, origin: CGPoint = .zero) {
        guard fraction.width > 0, fraction.height > 0,
              fraction != contentFraction || origin != contentOrigin else { return }
        contentFraction = fraction
        contentOrigin = origin
        layoutContent()
    }

    func update(transitionToken token: Int) {
        guard token != appliedTransitionToken else { return }
        appliedTransitionToken = token
        addResizeFade()
    }

    /// 画面换尺寸时让新旧画面交叉淡入。
    private func addResizeFade() {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.16
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        pictureLayer.add(fade, forKey: "remoteResizeFade")
    }

    func update(isExclusiveFullScreen enabled: Bool) {
        guard enabled != isExclusiveFullScreen else { return }
        isExclusiveFullScreen = enabled
        if enabled {
            captureSuppressedUntilReenter = false
            if let window, window.isKeyWindow, !(window.firstResponder is NSTextView) {
                window.makeFirstResponder(self)
            }
        }
        needsLayout = true
        DispatchQueue.main.async { [weak self] in
            self?.syncMouseInside()
            self?.refreshCapture()
        }
    }

    private var isInAnyFullScreen: Bool {
        isExclusiveFullScreen || (window?.styleMask.contains(.fullScreen) == true)
    }

    func update(nativeWindowMode enabled: Bool) {
        guard enabled != nativeWindowMode else { return }
        nativeWindowMode = enabled
        syncedNativeSize = nil
        pendingWindowDragDown = nil
        pendingWindowDragOrigin = nil
        layer?.backgroundColor = enabled ? NSColor.clear.cgColor : NSColor.black.cgColor
        displayLayer.backgroundColor = enabled ? NSColor.clear.cgColor : NSColor.black.cgColor
        if enabled, viewport.contentSize != CGSize(width: 16, height: 10) {
            syncNativeWindowSize(to: viewport.contentSize)
        }
        needsLayout = true
    }

    /// 画面总是整块适配进窗口（留黑边，不裁不拉伸）；原生无边框单窗口模式下则精确 1:1 对齐真实逻辑点尺寸。
    func update(displaySize: CGSize?) {
        guard let size = displaySize, size.width > 0, size.height > 0, size != viewport.contentSize else { return }
        let hadPreviousContent = session.state == .streaming && !session.awaitingFirstFrame
            && viewport.viewSize.width > 0 && viewport.contentSize != CGSize(width: 16, height: 10)
        viewport.contentSize = size
        if hadPreviousContent { addResizeFade() }
        applyFit()
        if nativeWindowMode {
            syncNativeWindowSize(to: size)
        } else {
            fitWindowOnce()
        }
        refreshCapture()
    }

    /// 原生无边框单窗口模式：把本地 `NSWindow` 内容区精确对齐为远端窗口的 1:1 真实点数（左上角不动；超出可见屏则收敛并请远端同步缩）。
    private func syncNativeWindowSize(to remotePoints: CGSize) {
        guard let window, !isInAnyFullScreen, !window.inLiveResize,
              let screen = window.screen ?? NSScreen.main else { return }
        let target = RemoteNativeWindowGeometry.localContentSize(
            remotePoints: remotePoints,
            visibleScreen: screen.visibleFrame.size
        )
        if let prev = syncedNativeSize,
           abs(prev.width - target.width) < 1.5, abs(prev.height - target.height) < 1.5 {
            return
        }
        syncedNativeSize = target
        let currentContent = window.contentRect(forFrameRect: window.frame).size
        guard abs(currentContent.width - target.width) >= 1.5
            || abs(currentContent.height - target.height) >= 1.5 else { return }
        let newFrame = RemoteNativeWindowGeometry.frameKeepingTopLeft(
            currentFrame: window.frame,
            targetFrameSize: window.frameRect(forContentRect: CGRect(origin: .zero, size: target)).size,
            visibleScreen: screen.visibleFrame
        )
        window.setFrame(newFrame, display: true, animate: false)
        // 若远端窗口比当前屏幕还大而被钳制，顺带通知远端适配到钳制后的可见尺寸。
        if target.width + 2 < remotePoints.width || target.height + 2 < remotePoints.height {
            onNativeWindowResize(target)
        }
    }

    @objc private func windowDidEndLiveResize(_ note: Notification) {
        guard (note.object as? NSWindow) === window, nativeWindowMode else { return }
        liveResizeRefitWorkItem?.cancel()
        liveResizeRefitWorkItem = nil
        let size = bounds.size
        guard size.width >= 200, size.height >= 150 else { return }
        syncedNativeSize = size
        onNativeWindowResize(size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard nativeWindowMode, let window, window.inLiveResize,
              newSize.width >= 200, newSize.height >= 150 else { return }
        liveResizeRefitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.nativeWindowMode else { return }
            let sz = self.bounds.size
            guard sz.width >= 200, sz.height >= 150 else { return }
            self.syncedNativeSize = sz
            self.onNativeWindowResize(sz)
        }
        liveResizeRefitWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(110), execute: item)
    }

    /// 上次按哪块屏幕的尺寸对过窗口。
    private var fittedFor: CGSize?

    /// 拿到（或换了）那台屏幕的尺寸：把窗口高度对上它的比例（宽度不动，放不下就按屏幕高度缩宽度），画面上下不留黑边。
    /// 同一块屏幕只对一次，之后用户怎么拉都不再管。全屏时不动。
    ///
    /// 那块屏幕转了向（竖 ↔ 横，iOS 虚拟机转屏、显示器竖过来）时窗口跟着转：长边还是原来那么长。
    /// 只按宽度对的话，竖着的窗口里横过来的画面会缩成一小条。
    private func fitWindowOnce() {
        guard session.windowFit == nil, fittedFor != viewport.contentSize,
              let window, !isInAnyFullScreen, bounds.width > 0,
              let screen = window.screen ?? NSScreen.main else { return }
        let turned = fittedFor.map { Self.isPortrait($0) != Self.isPortrait(viewport.contentSize) } ?? false
        fittedFor = viewport.contentSize
        let target = Self.fittedFrame(window: window.frame, canvas: bounds.size, display: viewport.contentSize,
                                      visible: screen.visibleFrame, margin: Self.fittedMargin(corners: viewport.corners),
                                      turned: turned)
        if target != window.frame { window.setFrame(target, display: true, animate: true) }
    }

    nonisolated static func isPortrait(_ size: CGSize) -> Bool { size.height > size.width }

    /// 对窗口比例时给画面留的窄边：画布四角有圆角（贴着窗口底边，见 `windowCorners`）时，对好之后画面的角
    /// 一定落在弧线里，`RemoteDesktopCornerFit` 会让出窄边，窗口就把它算进去。
    nonisolated static func fittedMargin(corners: RemoteDesktopCornerRadii) -> CGFloat {
        corners.max > 0 ? RemoteDesktopCornerFit.gap : 0
    }

    /// 窗口要多大，画布扣掉四边各 `margin` 的窄边后才正好是那台屏幕的比例。上沿不动；超出可见区时等比缩小宽度。
    ///
    /// `turned`：那块屏幕刚转了向。这时从画布原来的高度起算宽度（长边不变），比可见区宽就缩到可见区，
    /// 左边不动、右边伸出可见区时往左挪回来。
    nonisolated static func fittedFrame(window: CGRect, canvas: CGSize, display: CGSize, visible: CGRect,
                                        margin: CGFloat = 0, turned: Bool = false) -> CGRect {
        guard canvas.width > margin * 2, display.width > 0, display.height > 0 else { return window }
        let chrome = CGSize(width: window.width - canvas.width, height: window.height - canvas.height)
        var width = canvas.width
        if turned, canvas.height > margin * 2 {
            width = max(margin * 2 + 1, min(canvas.height, visible.width - chrome.width))
        }
        var height = ((width - margin * 2) * display.height / display.width + margin * 2).rounded()
        let maxHeight = window.maxY - visible.minY - chrome.height
        if height > maxHeight, maxHeight > margin * 2 {
            height = maxHeight
            width = ((height - margin * 2) * display.width / display.height + margin * 2).rounded()
        }
        let size = CGSize(width: width + chrome.width, height: height + chrome.height)
        var x = window.minX
        if turned { x = max(visible.minX, min(x, visible.maxX - size.width)) }
        return CGRect(x: x, y: window.maxY - size.height, width: size.width, height: size.height)
    }

    override func layout() {
        super.layout()
        cornerProbe.frame = bounds
        let corners = windowCorners()
        let sizeChanged = viewport.viewSize != bounds.size
        guard sizeChanged || viewport.corners != corners else { return }
        viewport.viewSize = bounds.size
        viewport.corners = corners
        applyFit()
        if sizeChanged {
            syncMouseInside()
        }
    }

    /// 进出全屏、换窗口时角会变，尺寸却不一定变。
    private func cornersChanged() {
        needsLayout = true
    }

    /// 画布四个角各自落在多大的窗口圆角里：画布铺到窗口底边，下面两个角就是窗口的圆角，「适配屏幕」让画面
    /// 离四边留一圈窄边、自己的角切成同心圆角（`RemoteDesktopCornerFit`）。
    ///
    /// macOS 27 起用系统的同心圆角（探针视图与画布同框，全屏时也会给出屏幕自己的圆角）；
    /// macOS 26 没有这个接口：窗口模式下画布贴着窗口底边就按 `legacyWindowCornerRadius` 算，全屏按直角。
    private func windowCorners() -> RemoteDesktopCornerRadii {
        // 原生无边框单窗口模式或独占全屏：直角铺满，无需内缩留黑边。
        if nativeWindowMode || isExclusiveFullScreen { return .square }
        if #available(macOS 27.0, *), let radii = cornerProbe.effectiveCornerRadii {
            // 探针视图不翻转：top 是屏幕上方。
            return RemoteDesktopCornerRadii(topLeft: radii.topLeft, topRight: radii.topRight,
                                            bottomLeft: radii.bottomLeft, bottomRight: radii.bottomRight)
        }
        guard let window, !window.styleMask.contains(.fullScreen), let content = window.contentView else { return .square }
        let frame = convert(bounds, to: content)
        let touchesBottom = content.isFlipped ? abs(frame.maxY - content.bounds.maxY) < 1 : abs(frame.minY) < 1
        let r = Self.legacyWindowCornerRadius
        return touchesBottom ? RemoteDesktopCornerRadii(bottomLeft: r, bottomRight: r) : .square
    }

    static let legacyWindowCornerRadius: CGFloat = 16

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        metalPresenter?.layer.contentsScale = scale
        cursorLayer.contentsScale = scale
    }

    private func applyFit() {
        viewport.reset()
        layoutContent()
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - 放大

    /// 画面此刻画在哪儿：没放大时是适配框；放大时绕着指针放大。
    private var pictureFrame: CGRect {
        RemoteDesktopEventMapper.lensFrame(fit: viewport.contentFrame, pointer: pointerLocation, zoom: zoom)
    }

    private func setZoom(_ value: CGFloat) {
        let clamped = min(Self.maxZoom, max(1, value))
        // 捏到接近 1 倍就吸回去，不留一个 1.03 倍的半糊状态。
        let next = clamped < 1.05 ? 1 : clamped
        guard next != zoom else { return }
        zoom = next
        layoutContent()
        onZoomChanged(zoom)
    }

    /// 放大镜按钮：换下一档。
    func stepZoom() {
        setZoom(RemoteDesktopEventMapper.nextZoomStep(after: zoom))
    }

    override func magnify(with event: NSEvent) {
        pointerLocation = location(of: event)
        setZoom(zoom * (1 + event.magnification))
    }

    /// 双指轻点两下：在 1 倍和 2 倍之间切换。
    override func smartMagnify(with event: NSEvent) {
        pointerLocation = location(of: event)
        setZoom(zoom > 1 ? 1 : 2)
    }

    private func layoutContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = pictureFrame
        if pictureLayer.frame != frame { pictureLayer.frame = frame }
        let videoWidth = frame.width / contentFraction.width
        let videoHeight = frame.height / contentFraction.height
        let video = CGRect(x: -contentOrigin.x * videoWidth, y: -contentOrigin.y * videoHeight,
                           width: videoWidth, height: videoHeight)
        if displayLayer.frame != video { displayLayer.frame = video }
        if let metalLayer = metalPresenter?.layer {
            if metalLayer.frame != video { metalLayer.frame = video }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
            metalPresenter?.setTargetPixelSize(CGSize(width: videoWidth * scale, height: videoHeight * scale))
        }
        // 全屏原生 RDMA 零拷贝无缩放时关闭多余叠加层与圆角裁切，让 macOS WindowServer 可将 CAMetalLayer
        // 直接提升为 Direct-to-Display 硬件直扫（省掉 1 帧 16.67 ms 合成延迟）。
        let directScanout = isInAnyFullScreen
            && session.isUsingRDMA
            && metalPresenter != nil
            && zoom <= 1.001
            && contentFraction == CGSize(width: 1, height: 1)
            && contentOrigin == .zero
        displayLayer.isHidden = directScanout
        regionSpace.isHidden = directScanout
        // 放大后或 Direct-to-Display 全屏直扫时不切圆角。
        pictureLayer.applyRemoteDesktopCorners((zoom > 1 || directScanout) ? .square : viewport.pictureCorners)
        // 圆角那一步在四角都是直角时会把裁切关掉；视频层比画面区域大或有偏移时一定要裁。
        if contentFraction.width < 1 || contentFraction.height < 1 || contentOrigin != .zero {
            pictureLayer.masksToBounds = true
        }
        RemoteDesktopRegionPlacement.layout(regionSpace, in: CGRect(origin: .zero, size: frame.size))
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        zoomViewport.syncCanvasLayout(pictureFrame: frame, unzoomedFitSize: frame.size,
                                      viewBounds: bounds, zoom: zoom, displayScale: scale,
                                      contentOrigin: contentOrigin, contentFraction: contentFraction,
                                      upscaler: upscaler)
        cursorLayer.position = CGPoint(x: frame.minX + CGFloat(macCursor.x) * frame.width,
                                       y: frame.minY + CGFloat(macCursor.y) * frame.height)
        // 本机指针在画面上并且能控制时，本机光标就是那台 Mac 的光标，不再画一个；
        // 画面自带指针或目标是触摸屏时也从不画。
        let localIsCursor = session.canControl && mouseInside
        cursorLayer.isHidden = session.info == nil || !macCursor.visible || localIsCursor
            || session.pictureCarriesPointer || session.prefersDirectTouch
        CATransaction.commit()
        regionScheduler.schedule(session: session, pictureFrame: frame, viewBounds: bounds, zoom: zoom)
    }

    // MARK: - 光标形状

    private var remoteCursorImage: RemoteDesktopCursorImage?
    private var remoteCursor: NSCursor?

    /// 那台 Mac 的光标换了样子（I 形、调整大小…）：本机指针在画面上时就用它。
    func update(cursorImage: RemoteDesktopCursorImage?) {
        guard cursorImage != remoteCursorImage else { return }
        remoteCursorImage = cursorImage
        remoteCursor = cursorImage.flatMap(Self.cursor(from:))
        window?.invalidateCursorRects(for: self)
        if mouseInside, session.canControl { controlCursor.set() }
    }

    /// 能控制时本机指针在画面上的样子：那台 Mac 报来的光标形状，没报就是箭头。画面里已经画着它自己的指针时
    /// （外部画面源）本机的不显示，只留画面里那一个。
    private var controlCursor: NSCursor {
        session.pictureCarriesPointer ? Self.hiddenCursor : remoteCursor ?? .arrow
    }

    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16)), hotSpot: .zero)

    private var shownCanControl: Bool?

    /// 能控制时，⌘W 是否也透传给被控端（见 `WorkspaceCloseShortcutInstaller`）。
    var interceptsCloseShortcut: Bool {
        sendSystemShortcuts && session.canControl && !captureSuppressedUntilReenter
    }

    /// 在窗口视图树里找出当前活跃的远程画布（焦点不在本地文本输入框时用于快捷键路由）。
    static func activeCanvas(in window: NSWindow) -> RemoteDesktopCanvasNSView? {
        if window.firstResponder is NSTextView { return nil }
        if let direct = window.firstResponder as? RemoteDesktopCanvasNSView { return direct }
        func search(_ view: NSView) -> RemoteDesktopCanvasNSView? {
            if let canvas = view as? RemoteDesktopCanvasNSView { return canvas }
            for sub in view.subviews {
                if let found = search(sub) { return found }
            }
            return nil
        }
        return window.contentView.flatMap(search)
    }

    /// 当前窗口为 key window 且焦点不在密码/搜索输入框上、也未按 `⌃⌥⌘Esc` 临时释放时，确保画布成为 `firstResponder`。
    private func focusCanvasIfAppropriate() {
        guard !captureSuppressedUntilReenter,
              let window, window.isKeyWindow,
              !(window.firstResponder is NSTextView),
              window.firstResponder !== self else { return }
        window.makeFirstResponder(self)
    }

    /// 能不能控制变了（旁观后点了「接管」、重开的流拿到了控制权）：系统快捷键钩子、光标、本机指针那层跟着换。
    /// 只看时本机指针在画面上就是普通箭头，画面上另画那台 Mac 的指针。
    func update(canControl: Bool) {
        guard canControl != shownCanControl else { return }
        let first = shownCanControl == nil
        shownCanControl = canControl
        // 从能控制起就要收得到那台 Mac 拷贝了什么，不等第一次切窗口或粘贴。
        if canControl { _ = RemoteShareController.attached(to: session) }
        syncMouseInside()
        guard !first else { return }
        window?.invalidateCursorRects(for: self)
        if mouseInside { (canControl ? controlCursor : .arrow).set() }
        layoutContent()
    }

    nonisolated static func cursor(from image: RemoteDesktopCursorImage) -> NSCursor? {
        guard image.width > 0, image.height > 0, let picture = NSImage(data: image.png) else { return nil }
        picture.size = NSSize(width: image.width, height: image.height)
        return NSCursor(image: picture, hotSpot: NSPoint(x: image.hotX, y: image.hotY))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard session.canControl, remoteCursor != nil || session.pictureCarriesPointer else { return }
        let picture = viewport.contentFrame.intersection(bounds)
        guard !picture.isEmpty else { return }
        addCursorRect(picture, cursor: controlCursor)
    }

    // MARK: - 指针

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                                                         .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        syncMouseInside()
    }

    /// 主动按当前指针位置刷新 `mouseInside` 与画布第一响应者焦点，避免刚开窗、`bounds` 初次布局、切全屏、
    /// 点过顶栏按钮或鼠标在窗外 `⌘Tab` 切回时没触发 `mouseEntered` 导致快捷键落入 uTerm 本机菜单。
    private func syncMouseInside() {
        guard let window, window.isKeyWindow, NSApp.isActive else {
            if mouseInside {
                mouseInside = false
                layoutContent()
                refreshCapture()
            }
            return
        }
        // 跨屏停泊到屏幕外角时仅露出极窄边（< 32×32 pt）：绝不保持画布快捷键事件钩子，防止劫持本机快捷键。
        if let screen = window.screen ?? NSScreen.main {
            let visibleOverlap = window.frame.intersection(screen.frame)
            if visibleOverlap.isNull || visibleOverlap.width < 32 || visibleOverlap.height < 32 {
                if mouseInside {
                    mouseInside = false
                    layoutContent()
                }
                capture.set(active: false)
                releaseAll()
                return
            }
        }
        focusCanvasIfAppropriate()
        let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let inside = bounds.width > 0 && bounds.height > 0 && bounds.contains(pt)
        if inside != mouseInside {
            mouseInside = inside
            layoutContent()
        }
        refreshCapture()
    }

    override func mouseEntered(with event: NSEvent) {
        mouseInside = true
        // 鼠标移进远程画面且本窗在前台时，只要用户没在输入密码/搜索框，自动聚焦画布以立即透传系统快捷键。
        if !captureSuppressedUntilReenter,
           let window, window.isKeyWindow, !(window.firstResponder is NSTextView),
           window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        layoutContent()
        refreshCapture()
    }

    override func mouseExited(with event: NSEvent) {
        mouseInside = false
        captureSuppressedUntilReenter = false
        // 鼠标离开远程画面（例如滑向顶部悬浮栏、窗外或另一块本地显示器）：立刻摘掉快捷键钩子并抬起远端修饰键。
        capture.set(active: false)
        releaseAll()
        layoutContent()
    }

    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }

    override func mouseDragged(with event: NSEvent) {
        if let downEvent = pendingWindowDragDown, let origin = pendingWindowDragOrigin {
            let current = location(of: event)
            if RemoteNativeWindowDragPolicy.exceededDragThreshold(from: origin, to: current) {
                pendingWindowDragDown = nil
                pendingWindowDragOrigin = nil
                window?.performDrag(with: downEvent)
                return
            }
            return
        }
        if dragOutIfOutside(event) { return }
        pointerMoved(event)
    }

    // MARK: - 文件拖进、拖出（见 `RemoteShareController`）

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard RemoteShareDragIn.accepts(sender), RemoteShareController.attached(to: session) != nil else { return [] }
        sendMove(to: convert(sender.draggingLocation, from: nil))
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let share = RemoteShareController.attached(to: session) else { return false }
        let point = RemoteDesktopEventMapper.normalized(convert(sender.draggingLocation, from: nil), in: viewport)
        let session = self.session
        return RemoteShareDragIn.read(sender, folder: RemoteShareController.defaultFolder) {
            share.drop($0, failed: $1, at: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)), session: session)
        }
    }

    /// 左键按着拖出了窗口：那台 Mac 上正拖着文件的话，接成本机的一次拖放。
    private func dragOutIfOutside(_ event: NSEvent) -> Bool {
        guard pressedButtons.contains(RemoteMouseButton.left.rawValue), let window,
              !window.frame.contains(window.convertPoint(toScreen: event.locationInWindow)),
              let share = session.client.shareController as? RemoteShareController,
              let channel = session.attachment?.channel else { return false }
        let begin: @MainActor (RemoteShareOffer) -> Void = { [weak self] offer in
            guard let self, self.pressedButtons.remove(RemoteMouseButton.left.rawValue) != nil else { return }
            RemoteShareDragSource.begin(share.takeDrag(offer, channel: channel), from: self, event: event) { share.dragEnded() }
        }
        guard let offer = share.dragOffer else {
            // 清单还在路上：到了再接（那时左键还按着才算）。
            share.onDragOffer = begin
            return false
        }
        begin(offer)
        return true
    }

    override func rightMouseDragged(with event: NSEvent) { pointerMoved(event) }
    override func otherMouseDragged(with event: NSEvent) { pointerMoved(event) }

    override func mouseDown(with event: NSEvent) {
        captureSuppressedUntilReenter = false
        mouseInside = true
        window?.makeFirstResponder(self)
        refreshCapture()
        if nativeWindowMode, let window, !isInAnyFullScreen {
            let point = location(of: event)
            if RemoteNativeWindowDragPolicy.shouldImmediateDrag(modifiers: event.modifierFlags) {
                window.performDrag(with: event)
                return
            }
            if RemoteNativeWindowDragPolicy.isTitlebarDragCandidate(point: point, bounds: bounds) {
                pendingWindowDragDown = event
                pendingWindowDragOrigin = point
                return
            }
        }
        buttonEvent(event)
    }

    override func mouseUp(with event: NSEvent) {
        if let downEvent = pendingWindowDragDown {
            pendingWindowDragDown = nil
            pendingWindowDragOrigin = nil
            // 原地点击（未拖动超过阈值）：完整补发按下 + 抬起给远端标题栏控件/标签页。
            buttonEvent(downEvent)
            buttonEvent(event)
            return
        }
        buttonEvent(event)
    }
    override func rightMouseDown(with event: NSEvent) {
        captureSuppressedUntilReenter = false
        mouseInside = true
        window?.makeFirstResponder(self)
        refreshCapture()
        buttonEvent(event)
    }
    override func rightMouseUp(with event: NSEvent) { buttonEvent(event) }
    override func otherMouseDown(with event: NSEvent) {
        captureSuppressedUntilReenter = false
        mouseInside = true
        window?.makeFirstResponder(self)
        refreshCapture()
        buttonEvent(event)
    }
    override func otherMouseUp(with event: NSEvent) { buttonEvent(event) }

    private func location(of event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func pointerMoved(_ event: NSEvent) {
        let point = location(of: event)
        if bounds.contains(point) {
            let becameInside = !mouseInside
            mouseInside = true
            let neededFocus = window?.firstResponder !== self
            focusCanvasIfAppropriate()
            if becameInside || (neededFocus && window?.firstResponder === self) {
                refreshCapture()
            }
        }
        pointerLocation = point
        // 放大着：画面跟着指针走。
        if zoom > 1 { layoutContent() }
        sendMove(to: point)
    }

    private func sendMove(to point: CGPoint) {
        guard session.canControl else { return }
        let p = RemoteDesktopEventMapper.normalized(point, in: viewport)
        if let last = lastSentPointer, last == p { return }
        lastSentPointer = p
        session.send(.move(x: p.x, y: p.y))
    }

    private func buttonEvent(_ event: NSEvent) {
        guard session.canControl, let (button, down) = RemoteDesktopEventMapper.button(for: event.type) else { return }
        let p = RemoteDesktopEventMapper.normalized(location(of: event), in: viewport)
        lastSentPointer = p
        if down { pressedButtons.insert(button.rawValue) } else { pressedButtons.remove(button.rawValue) }
        if button == .left { (session.client.shareController as? RemoteShareController)?.dragEnded() }
        session.send(.button(button, down: down, clickCount: UInt8(clamping: max(1, event.clickCount)),
                             x: p.x, y: p.y, modifiers: RemoteDesktopEventMapper.modifiers(event.modifierFlags)))
    }

    override func scrollWheel(with event: NSEvent) {
        guard session.canControl,
              let input = RemoteDesktopEventMapper.scroll(
                  dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                  precise: event.hasPreciseScrollingDeltas,
                  phase: event.phase, momentumPhase: event.momentumPhase,
                  timestampNanos: RemoteDesktopEventMapper.timestampNanos(of: event))
        else { return }
        // 窗口未处于 key 状态悬停直滚时（跟踪区为 `.activeInKeyWindow`），起手先同步一次指针位置，确保滚在指针所指的子视图上。
        if event.momentumPhase.isEmpty && (event.phase.isEmpty || event.phase.contains(.began)) {
            sendMove(to: location(of: event))
        }
        session.send(input)
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        if let action = Self.escapeAction(event) {
            if !event.isARepeat { handleEscape(action) }
            return
        }
        guard session.canControl, !Self.isScreenshotShortcut(event) else { return }
        if RemoteDesktopEventMapper.isPasteShortcut(code: event.keyCode, flags: event.modifierFlags),
           !event.isARepeat, session.canPaste {
            pasteFromLocalClipboard(fallback: event)
            return
        }
        sendKey(event.keyCode, down: true, flags: event.modifierFlags)
    }

    override func keyUp(with event: NSEvent) {
        if Self.escapeAction(event) != nil { return }
        guard session.canControl, pressedKeys[event.keyCode] != nil, !Self.isScreenshotShortcut(event) else { return }
        sendKey(event.keyCode, down: false, flags: event.modifierFlags)
    }

    /// 截图快捷键留在本机（见 `RemoteDesktopKeyboardCapture.staysLocal`）。系统截图快捷键被关掉时它会落到这里，
    /// 同样不发。
    private static func isScreenshotShortcut(_ event: NSEvent) -> Bool {
        RemoteDesktopKeyboardCapture.staysLocal(keyCode: Int64(event.keyCode),
                                                flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)))
    }

    private static func escapeAction(_ event: NSEvent) -> RemoteDesktopKeyboardCapture.EscapeAction? {
        RemoteDesktopKeyboardCapture.escapeAction(keyCode: Int64(event.keyCode),
                                                  flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)))
    }

    private func handleEscape(_ action: RemoteDesktopKeyboardCapture.EscapeAction) {
        capture.set(active: false)
        releaseAll()
        if action == .releaseInput {
            captureSuppressedUntilReenter = true
            if window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        }
        onEscapeAction(action)
    }

    override func flagsChanged(with event: NSEvent) {
        guard session.canControl else { return }
        for input in RemoteDesktopEventMapper.modifierKey(code: event.keyCode, flags: event.modifierFlags) {
            if case .key(let code, let down, let modifiers) = input, code != 0x39 {
                if down { pressedKeys[code] = modifiers } else { pressedKeys.removeValue(forKey: code) }
            }
            session.send(input)
        }
    }

    /// ⌘ 组合先到这里（早于本机菜单）：画布可接管键盘时全部当按键发过去；本地逃生热键优先本机消化。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, let action = Self.escapeAction(event) {
            if !event.isARepeat { handleEscape(action) }
            return true
        }
        if event.type == .keyDown, session.canControl, !captureSuppressedUntilReenter,
           let window, window.isKeyWindow, !(window.firstResponder is NSTextView),
           window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        guard window?.firstResponder === self, session.canControl, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        // 按着 ⌘ 时 AppKit 不派发 keyUp（NSApplication 自己吞掉）：不补一个松开，远端就当这个键一直按着。
        if event.modifierFlags.contains(.command), pressedKeys[event.keyCode] != nil {
            sendKey(event.keyCode, down: false, flags: event.modifierFlags)
        }
        return true
    }

    private func sendKey(_ code: UInt16, down: Bool, flags: NSEvent.ModifierFlags) {
        let modifiers = RemoteDesktopEventMapper.modifiers(flags)
        if down { pressedKeys[code] = modifiers } else { pressedKeys.removeValue(forKey: code) }
        session.send(.key(code: code, down: down, modifiers: modifiers))
    }

    private func pasteFromLocalClipboard(fallback event: NSEvent) {
        guard !pasting else { return }
        pasting = true
        let code = event.keyCode, flags = event.modifierFlags
        Task { @MainActor [weak self] in
            defer { self?.pasting = false }
            guard let self else { return }
            do {
                if try await RemoteDesktopMacPasteSource.paste(into: session) { return }
            } catch {
                onPasteNote(error.localizedDescription)
                return
            }
            // 本机剪贴板里没有能粘的（或是文件）：照常按 ⌘V，粘出那台 Mac 自己剪贴板里的东西。
            sendKey(code, down: true, flags: flags)
            sendKey(code, down: false, flags: flags)
        }
    }

    // MARK: - 失焦

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        DispatchQueue.main.async { [weak self] in self?.refreshCapture() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        capture.set(active: false)
        releaseAll()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncMouseInside()
        refreshCapture()
        restartVBlankSync()
    }

    @objc private func windowChangedScreen(_ note: Notification) {
        guard (note.object as? NSWindow) === window else { return }
        restartVBlankSync()
    }

    private func stopVBlankSync() {
        vblankRearmTimer?.invalidate()
        vblankRearmTimer = nil
        vblankDisplayLink?.invalidate()
        vblankDisplayLink = nil
    }

    private func restartVBlankSync() {
        stopVBlankSync()
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(vblankTick(_:)))
        link.add(to: .main, forMode: .common)
        vblankDisplayLink = link
    }

    @objc private func vblankTick(_ link: CADisplayLink) {
        let target = link.targetTimestamp
        var period = link.duration
        if period < 0.003 || period > 0.050 {
            let maxFPS = window?.screen?.maximumFramesPerSecond ?? 60
            period = 1.0 / Double(max(30, min(240, maxFPS)))
        }
        if target > 0, period >= 0.003, period <= 0.050 {
            session.client.updateRDMAVBlank(targetNanos: UInt64(target * 1e9), periodNanos: UInt32(period * 1e9))
        }
        // 采样一次 VBlank 相位后即暂停，1 秒后再唤醒采下一拍：0% 空闲 CPU 占用，且完全不触碰 CAMetalLayer.nextDrawable。
        link.isPaused = true
        vblankRearmTimer?.invalidate()
        vblankRearmTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.vblankDisplayLink?.isPaused = false
            }
        }
    }

    @objc private func windowResignedKey(_ note: Notification) {
        guard (note.object as? NSWindow) === window else { return }
        captureSuppressedUntilReenter = false
        capture.set(active: false)
        releaseAll()
    }

    @objc private func focusChanged(_ note: Notification) {
        syncMouseInside()
        refreshCapture()
        if window?.isKeyWindow == true, NSApp.isActive { RemoteShareController.attached(to: session)?.windowActivated() }
    }

    // MARK: - 系统快捷键

    /// 按现在的焦点与鼠标位置挂上 / 摘掉键盘钩子。
    private func refreshCapture() {
        let wasActive = capture.isActive
        let active = RemoteDesktopKeyboardCapture.shouldCapture(
            enabled: sendSystemShortcuts, appActive: NSApp.isActive, windowKey: window?.isKeyWindow ?? false,
            canvasFocused: window?.firstResponder === self, canControl: session.canControl,
            mouseInside: mouseInside && !captureSuppressedUntilReenter)
        capture.set(active: active)
        if wasActive && !active {
            releaseAll()
        }
        if active, capture.failed, !reportedCaptureFailure {
            reportedCaptureFailure = true
            onShortcutCaptureFailed()
        }
    }

    /// 钩子截下的按键：和窗口收到的按键同一套处理（⌘V 照样先看本机剪贴板）。
    private func captured(_ event: NSEvent) {
        switch event.type {
        case .keyDown: keyDown(with: event)
        case .keyUp: keyUp(with: event)
        case .flagsChanged: flagsChanged(with: event)
        default: break
        }
    }

    /// 按着的键和鼠标键全部抬起：切走窗口后本机收不到抬起，那边会一直以为 ⌘ 按着。
    private func releaseAll() {
        guard session.canControl else {
            pressedKeys.removeAll()
            pressedButtons.removeAll()
            return
        }
        for (code, _) in pressedKeys { session.send(.key(code: code, down: false, modifiers: [])) }
        pressedKeys.removeAll()
        let p = lastSentPointer ?? (Float(macCursor.x), Float(macCursor.y))
        for raw in pressedButtons {
            guard let button = RemoteMouseButton(rawValue: raw) else { continue }
            session.send(.button(button, down: false, clickCount: 1, x: p.x, y: p.y, modifiers: []))
        }
        pressedButtons.removeAll()
    }
}

/// 只用来读画布四角的同心圆角（macOS 27 起）：自己不画、不接事件，圆角变了通知画布重新适配。
final class RemoteDesktopCornerProbeView: NSView {
    var onChange: (() -> Void)?

    @available(macOS 27.0, *)
    override var cornerConfiguration: NSViewCornerConfiguration? { .corners(radius: .containerConcentric) }

    @available(macOS 27.0, *)
    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        onChange?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 原生无边框单窗口模式的「标题栏拖移 vs 点击」纯判定规则。
nonisolated enum RemoteNativeWindowDragPolicy {
    /// 远端窗口顶部标题栏热区高度（避开标签页主点击区，覆盖原生 macOS 28pt 标题栏上半区）。
    static let titlebarHeight: CGFloat = 26
    /// 远端窗口左上角红绿灯让位宽度（点这里直接作用到远端红绿灯，不拦截）。
    static let trafficLightInset: CGFloat = 76
    /// 拖动超过该距离才进入本机窗口拖动；小于该距离抬起则按普通点击补发给远端。
    static let dragThresholdPoints: CGFloat = 4

    static func shouldImmediateDrag(modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.option, .command, .control, .shift])
        return relevant == .option
    }

    static func isTitlebarDragCandidate(point: CGPoint, bounds: CGRect) -> Bool {
        point.y >= 0 && point.y <= titlebarHeight && point.x >= trafficLightInset && point.x <= bounds.width - 8
    }

    static func exceededDragThreshold(from origin: CGPoint, to current: CGPoint) -> Bool {
        hypot(current.x - origin.x, current.y - origin.y) >= dragThresholdPoints
    }
}

/// 原生无边框单窗口模式的 1:1 点对点尺寸计算（AppKit 左下角原点坐标系）。
nonisolated enum RemoteNativeWindowGeometry {
    static let minimumContentSize = CGSize(width: 240, height: 180)

    /// 优先精确保持 1:1 真实逻辑点数；只有远端窗口比本机可见屏还大时才等比收敛到可见屏内。
    static func localContentSize(remotePoints: CGSize, visibleScreen: CGSize) -> CGSize {
        let w = max(minimumContentSize.width, remotePoints.width.rounded())
        let h = max(minimumContentSize.height, remotePoints.height.rounded())
        guard visibleScreen.width > minimumContentSize.width,
              visibleScreen.height > minimumContentSize.height else {
            return CGSize(width: w, height: h)
        }
        let maxW = visibleScreen.width
        let maxH = visibleScreen.height
        if w <= maxW && h <= maxH {
            return CGSize(width: w, height: h)
        }
        let scale = min(maxW / w, maxH / h)
        return CGSize(
            width: max(minimumContentSize.width, (w * scale).rounded()),
            height: max(minimumContentSize.height, (h * scale).rounded())
        )
    }

    /// 改窗口尺寸时保持左上角不动（AppKit 坐标系下 `maxY` 不变），再夹回可见屏幕内避免超出底部或右侧。
    static func frameKeepingTopLeft(currentFrame: CGRect, targetFrameSize: CGSize,
                                    visibleScreen: CGRect) -> CGRect {
        let topY = currentFrame.maxY
        var x = currentFrame.minX
        var y = topY - targetFrameSize.height
        if x + targetFrameSize.width > visibleScreen.maxX {
            x = visibleScreen.maxX - targetFrameSize.width
        }
        if x < visibleScreen.minX {
            x = visibleScreen.minX
        }
        if y < visibleScreen.minY {
            y = visibleScreen.minY
        }
        if y + targetFrameSize.height > visibleScreen.maxY {
            y = visibleScreen.maxY - targetFrameSize.height
        }
        return CGRect(x: x.rounded(), y: y.rounded(),
                      width: targetFrameSize.width.rounded(),
                      height: targetFrameSize.height.rounded())
    }
}
