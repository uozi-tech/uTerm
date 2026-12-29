import AVFoundation
import SwiftUI
import UIKit

/// 粘滞修饰键（键盘条上的 ⌃⌥⇧⌘）：点亮后作用于下一次按键或点击，用完自动熄灭。
@MainActor
@Observable
final class RemoteDesktopKeyState {
    private(set) var modifiers: RemoteKeyModifiers = []

    func toggle(_ modifier: RemoteKeyModifiers) {
        if modifiers.contains(modifier) { modifiers.remove(modifier) } else { modifiers.insert(modifier) }
    }

    /// 取走当前的修饰并熄灭。
    func consume() -> RemoteKeyModifiers {
        defer { modifiers = [] }
        return modifiers
    }
}

/// 远程桌面画布：解码后的画面 + 本地画的光标 + 触控板式手势。
struct RemoteDesktopCanvas: UIViewRepresentable {
    let session: RemoteDesktopSession
    let keys: RemoteDesktopKeyState
    /// 软键盘是否弹出（由外面的键盘按钮控制）。
    @Binding var keyboardVisible: Bool
    /// 用户点了系统键盘自带的「粘贴」：按「粘贴到 Mac」处理。
    var onSystemPaste: () -> Void = {}
    /// 三指轻点：弹出 / 收起键盘。
    var onToggleKeyboard: () -> Void = {}
    /// 画面放大了、或回到了整幅。
    var onZoomedChange: (Bool) -> Void = { _ in }
    /// 递增一次 = 回到「适配屏幕」。
    let fitToken: Int
    /// Mac 显示器的点尺寸（开流后才有）。作为参数传进来，SwiftUI 才会在它变化时调 `updateUIView`。
    let displaySize: CGSize?
    /// 内容占视频帧的比例（只看一个窗口时可能小于 1，见 `RemoteDesktopSession.contentFraction`）。
    var contentFraction = CGSize(width: 1, height: 1)
    /// 内容在视频帧内的左上角起点比例（0…1）。
    var contentOrigin = CGPoint.zero
    /// 触摸屏模式：点哪里就是哪里、不画指针（见 `RemoteTrackpadGesture.Mode.touch`）。
    var touchMode = false
    /// 手指此刻原样送给 Mac（Mac 准备好了：`RemoteDesktopSession.usesNativeTouch`）。
    var nativeTouch = false
    /// 键盘触控板（长按空格键滑动）移动什么。触摸屏模式下没有指针，一律移动文字光标。
    var keyboardTrackpad: RemoteKeyboardTrackpadMode = .defaultValue
    /// 视频帧的像素尺寸（开流后才有）。画面接近一比一时按它排（`RemoteDesktopViewport.nativeSize`）。
    var streamPixels: CGSize?
    /// 画面按多高适配（nil = 就按画布）：键盘弹起时画布变矮、画面仍按收着时的高度排，见 `RemoteDesktopViewport.fitViewSize`。
    var fitHeight: CGFloat?
    /// 画布底边被浮着的键盘条盖住多高：画面照样画到底，但排版、跟指针按没盖住的那块算。
    var coveredBottom: CGFloat = 0
    /// Mac 报来的系统光标形态（I 形、调整大小等）；nil 时画本地矢量箭头。
    var cursorImage: RemoteDesktopCursorImage?
    /// 现在打的字确定是 Mac 的密码（`RemoteDesktopScreenState.expectsPassword`）。
    var expectsPassword = false
    /// Mac 顶上此刻显示着的菜单栏多高（点），0 = 没有。见 `RemoteDesktopMenuBarFit`。
    var menuBarHeight: CGFloat = 0
    /// 只看一个窗口时四边各让出多少（`RemoteDesktopWindowRoom`），看整块屏时为 0。
    var windowInsets: RemoteDesktopEdgeInsets = .zero
    /// 正在出画面：开流、重连之后要重新告诉 Mac 哪几个角被屏幕圆角切掉。
    var streaming = false

    func makeUIView(context: Context) -> RemoteDesktopCanvasView {
        let view = RemoteDesktopCanvasView(session: session, keys: keys)
        view.semanticContentAttribute = .forceLeftToRight
        // 键盘可能在 SwiftUI 更新期间被收走（拆视图时 UIKit 卸第一响应者），不能当场写状态。
        view.onKeyboardDismissed = { DispatchQueue.main.async { keyboardVisible = false } }
        view.onSystemPaste = onSystemPaste
        view.onToggleKeyboard = onToggleKeyboard
        view.onZoomedChange = onZoomedChange
        return view
    }

    func updateUIView(_ view: RemoteDesktopCanvasView, context: Context) {
        view.setKeyboardVisible(keyboardVisible)
        if view.fitToken != fitToken {
            view.fitToken = fitToken
            view.resetViewport()
        }
        view.updateContentSize(displaySize)
        view.updateContentFraction(contentFraction, origin: contentOrigin)
        view.updateStreamPixels(streamPixels)
        view.updateMenuBarHeight(menuBarHeight)
        view.updateWindowInsets(windowInsets)
        view.updateSizeTransition(active: session.isTransitioningSize, token: session.transitionToken)
        view.updateCursorImage(cursorImage ?? session.cursorImage)
        view.setExpectsPassword(expectsPassword)
        view.setTouchMode(touchMode)
        view.nativeTouch = nativeTouch && touchMode
        view.setKeyboardTrackpad(touchMode ? .caret : keyboardTrackpad)
        if view.fitHeight != fitHeight || view.coveredBottom != coveredBottom {
            view.fitHeight = fitHeight
            view.coveredBottom = coveredBottom
            view.setNeedsLayout()
        }
        view.setStreaming(streaming)
    }

    static func dismantleUIView(_ view: RemoteDesktopCanvasView, coordinator: ()) {
        view.teardown()
    }
}

/// 画布本体。
///
/// - 画面：`AVSampleBufferDisplayLayer`，帧在解码队列上直接 enqueue（带 DisplayImmediately），不经主线程。
///   图层的位置与大小就是视口里显示器的位置（`RemoteDesktopViewport.contentFrame`），缩放平移只改图层 frame。
/// - 光标：Mac 不画光标（采集时 `showsCursor = false`），手机本地画。触控板模式下光标完全由本地预测，
///   手指一动光标就动，不等 Mac 回画面；手指离开一会儿后才采用 Mac 报回的位置（Mac 上有人动了鼠标）。
/// - 指针移动按屏幕刷新合并：一帧只发最新位置。
/// - 手势：触摸直接交给 `RemoteTrackpadGesture` 判定，这里只执行结果（判定规则见那边的注释）。
/// - 触摸屏模式（`setTouchMode`）：不画光标，手势先把指针放到手指的位置（`pointerJumped`）再点、拖、滚。
@MainActor
final class RemoteDesktopCanvasView: UIView, UIPointerInteractionDelegate {
    private let session: RemoteDesktopSession
    private let keys: RemoteDesktopKeyState
    private let displayLayer = AVSampleBufferDisplayLayer()
    /// 画面挂在这个视图上（位置大小 = `contentFrame`）。
    private let pictureView = UIView()
    private var contentFraction = CGSize(width: 1, height: 1)
    private var contentOrigin = CGPoint.zero
    private var transitionSnapshot: UIView?
    private var appliedTransitionToken = 0
    /// 放大后 Mac 只送来看得见的那一块（按原生像素）：画在这层里面，盖住下面那张整块的。它是单位坐标的图层，
    /// 里面的画面摆在哪儿由每帧自己带的区域定（`RemoteDesktopRegionStage`）。
    private let regionSpace = CALayer()
    /// 菜单栏让开屏幕圆角时盖在画面顶上的那一条。
    private let menuBarStage = RemoteDesktopMenuBarStage()
    /// 只看一个窗口时垫在窗口四周的毛玻璃。
    private let windowEdgeGlass = RemoteDesktopWindowEdgeGlass()
    /// 画面的像素比屏幕上要显示的少时（窗口模式：Mac 每点 2 像素，手机 3 像素；或捏合放大超过源像素密度）先经 MetalFX+CAS 超分再显示。
    private let upscaler = RemoteDesktopUpscaler()
    private let zoomViewport = RemoteZoomViewport()
    private let regionScheduler = RemoteRegionReportScheduler()
    /// 见 `RemoteDesktopCanvas.fitHeight`。
    var fitHeight: CGFloat?
    /// 见 `RemoteDesktopCanvas.coveredBottom`。
    var coveredBottom: CGFloat = 0
    /// 没被键盘条盖住的那块。
    private var openSize: CGSize { CGSize(width: bounds.width, height: max(0, bounds.height - coveredBottom)) }
    /// 画面此刻画在哪（视图坐标，测试读）。
    var pictureFrame: CGRect { viewport.contentFrame }
    /// 菜单栏此刻怎么收、收到位该是什么样（测试读）。
    var menuBarFit: RemoteDesktopMenuBarFit? { viewport.menuBarFit }
    var menuBarRestFit: RemoteDesktopMenuBarFit? { viewport.menuBarRestFit }
    /// 只看一个窗口时四边各让多少、此刻怎么补（测试读）。
    var windowInsets: RemoteDesktopEdgeInsets { viewport.windowInsets }
    var windowEdgeFill: RemoteDesktopWindowEdgeFill? { viewport.windowEdgeFill }
    private let cursorLayer = CAShapeLayer()
    private let remoteCursorLayer = CALayer()
    private var currentCursorPNG: Data?
    private var hasRemoteCursorImage = false
    private let keyInput = RemoteKeyInputView()
    /// 量画布四角落在多大的屏幕圆角里（见 `screenCornerRadius`）。不画东西、不接触摸。
    private let cornerProbe = UIView()
    var fitToken = 0
    var onZoomedChange: ((Bool) -> Void)?
    private var reportedZoomed = false
    var onKeyboardDismissed: (() -> Void)?
    var onSystemPaste: (() -> Void)?
    var onToggleKeyboard: (() -> Void)?
    private var streaming = false
    private var cornerReport: Task<Void, Never>?

    /// 放大后光标离画面边缘至少留这么多（视图点）。
    private static let pointerMargin: CGFloat = 48
    /// 最后一次本机输入之后节拍器再转这么久。发完一个位置就停的话，下一帧的触摸来时才叫醒它，它要到再下一帧才转：
    /// 远端画面静止时手指每帧都在动，位置却隔一帧才发给 Mac（60 Hz 屏上 33 ms 一次），ProMotion 的 120 Hz 投票也跟着一停一起。
    private static let inputKeepAlive: CFTimeInterval = 0.25

    private var viewport = RemoteDesktopViewport(contentSize: CGSize(width: 16, height: 10), viewSize: .zero,
                                                 bleedsIntoCorners: true)
    /// 指针（显示器归一化坐标）。
    private var pointer = CGPoint(x: 0.5, y: 0.5)
    private var lastSentPointer: CGPoint?
    private var lastLocalInput: CFTimeInterval = 0
    /// 触摸时间戳与显示时钟的偏差只记一次（排查用）。
    private var loggedClockSkew = false
    private var displayLink: CADisplayLink?
    /// 有视频帧连续到达时维持 `CADisplayLink` 的 `80–120 Hz` 投票，避免 `DisplayImmediately` 无时间戳样本被 iOS ProMotion 降到 60Hz；
    /// 画面静止 250 ms 后自动停掉定时器省电。
    private var videoActiveUntil: CFTimeInterval = 0
    private let proMotionGate = ProMotionVoteGate()
    private var gesture = RemoteTrackpadGesture()
    /// 见 `RemoteDesktopCanvas.nativeTouch`。
    var nativeTouch = false {
        didSet { if nativeTouch, !oldValue { adoptHeldTouches() } }
    }
    private var nativeTracker = RemoteNativeTouchTracker()
    /// 这一组手指（从第一根落下到全部抬起）走原生触摸。只有按着没动时会中途换过来（`adoptHeldTouches`）。
    ///
    /// Mac 的指针动过之后 2 秒内系统会丢掉触摸，但也不能趁这段时间退回模拟鼠标：那会让指针又动一次，接连几下就永远换不过来。
    /// 按着的手指被控端一直在重发，过了 2 秒系统自己会接上。
    private var nativeStroke = false
    /// 有手指在画布上。
    private var touching = false
    /// 这次按住到点时已经震过（触摸屏模式的悬停）。
    private var holdSignalled = false
    /// 长按到点的震动；测试里换成计数。
    var signalHold: () -> Void = { MHaptics.emphasis() }
    /// 按着没动的手指（一根或两根）：计时到点前先看是不是其实已经抬起（抬起事件可能晚到，见 `tick`）。
    private let holdTouches = NSHashTable<UITouch>.weakObjects()
    /// 正按着的键：拖拽是左键，两指按住是右键。
    private var pressedButton: RemoteMouseButton?
    private var dragging: Bool { pressedButton != nil }
    /// 按下时指针在哪：抬手时还在原处就是一次单击，接着再点要能算双击。
    private var dragOrigin = CGPoint.zero
    private var dragLocation: CGPoint?
    /// 拖拽离开过边缘区才开始自动走：从边缘起手的拖拽不该一按下光标就自己跑。
    private var dragEdgeArmed = false
    private var lastClick: (time: CFTimeInterval, point: CGPoint, count: UInt8)?
    private var scrolling = false
    /// 双指滚动期间按屏幕 VSync（120Hz `CADisplayLink`）合并 240Hz 触摸位移，避免不等距微包突发在主控链路上抖动。
    private var pendingScrollDelta: CGSize = .zero
    private var lastScrollNanos: UInt64 = 0
    private var momentum: CGPoint = .zero
    private var momentumActive = false
    /// Mac 报的光标是否在这块显示器上（光标挪到别的屏上时不画）。
    private var macCursorVisible = true

    init(session: RemoteDesktopSession, keys: RemoteDesktopKeyState) {
        self.session = session
        self.keys = keys
        super.init(frame: .zero)
        backgroundColor = .black
        // 放大后的画面不能盖到顶栏 / 键盘条上：由视图自己裁。SwiftUI 的 `.clipped()` 按安全区里的
        // 布局框裁，会把左右忽略安全区后多出来的那条也裁掉。
        clipsToBounds = true
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = UIColor.black.cgColor
        pictureView.isUserInteractionEnabled = false
        pictureView.layer.addSublayer(displayLayer)
        pictureView.layer.addSublayer(regionSpace)
        pictureView.layer.addSublayer(menuBarStage.layer)
        pictureView.layer.cornerCurve = .continuous
        addSubview(pictureView)
        layer.insertSublayer(windowEdgeGlass.layer, below: pictureView.layer)
        cursorLayer.path = RemoteDesktopArrowCursor.path()
        cursorLayer.fillColor = UIColor.black.cgColor
        cursorLayer.strokeColor = UIColor.white.cgColor
        cursorLayer.lineWidth = 1.5
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.25
        cursorLayer.shadowRadius = 1.0
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        layer.addSublayer(cursorLayer)
        remoteCursorLayer.isHidden = true
        layer.addSublayer(remoteCursorLayer)
        addInteraction(UIPointerInteraction(delegate: self))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)
        addSubview(keyInput)
        cornerProbe.isUserInteractionEnabled = false
        cornerProbe.alpha = 0
        if #available(iOS 26.0, *) { cornerProbe.cornerConfiguration = .corners(radius: .containerConcentric()) }
        addSubview(cornerProbe)
        keyInput.keys = keys
        keyInput.send = { [weak self] input in self?.send(input) }
        keyInput.onResign = { [weak self] in self?.onKeyboardDismissed?() }
        keyInput.onPaste = { [weak self] in self?.onSystemPaste?() }
        keyInput.movePointer = { [weak self] delta, speed in self?.moveWithKeyboardTrackpad(by: delta, speed: speed) }
        let gate = proMotionGate
        let menuBarStage = self.menuBarStage, windowEdgeGlass = self.windowEdgeGlass
        session.attachCanvas(displayLayer, regionSpace: regionSpace, upscaler: upscaler, zoomViewport: zoomViewport,
                             onWhole: {
                                 menuBarStage.present($0)
                                 windowEdgeGlass.present($0)
                             },
                             onPresent: { [weak self] in
            guard gate.shouldNotify(now: DispatchTime.now().uptimeNanoseconds) else { return }
            DispatchQueue.main.async { [weak self] in self?.noteVideoFramePresented() }
        }) { [weak self] cursor in
            self?.macCursor(cursor)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func teardown() {
        cancelTouches()
        stopMomentum()
        transitionSnapshot?.removeFromSuperview()
        transitionSnapshot = nil
        displayLink?.invalidate()
        displayLink = nil
        regionScheduler.cancel()
        cornerReport?.cancel()
        zoomViewport.cancel()
        session.detachCanvas()
    }

    // MARK: - 布局

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startDisplayLink()
            // 外接键盘（iPad）：画布自己当第一响应者，不弹软键盘也能收到按键。视图是在 SwiftUI 更新途中挂上来的，
            // 同样不当场换（见 `setKeyboardVisible`）。
            claimsResponder = true
            queueResponderChange()
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateNativeSize()
        viewport.resize(to: openSize, fitting: fitHeight.map { CGSize(width: bounds.width, height: $0) })
        cornerProbe.frame = bounds
        viewport.corners = screenCorners()
        if coveredBottom > 0 {
            // 没盖住的那块底边不在屏幕底边，碰不到下面两个圆角。
            viewport.corners.bottomLeft = 0
            viewport.corners.bottomRight = 0
        }
        viewport.clamp()
        layoutContent()
        keyInput.frame = CGRect(x: 0, y: max(0, openSize.height - 48), width: bounds.width, height: min(48, bounds.height))
        reportCornersWhenSettled()
    }

    func setStreaming(_ streaming: Bool) {
        guard streaming != self.streaming else { return }
        self.streaming = streaming
        reportCornersWhenSettled()
    }

    /// 适配屏幕时哪几个角被屏幕圆角切掉（测试读）。
    var cornerCuts: RemoteDesktopCornerCuts { viewport.cornerCuts }

    /// 告诉 Mac 哪几个角被屏幕圆角切掉，那边把窗口挪开。转屏、折叠开合途中尺寸会变几次，稳住了再报。
    /// 键盘弹着时画布的底边不在屏幕底边，量不出下面两个角，不报。
    private func reportCornersWhenSettled() {
        cornerReport?.cancel()
        guard streaming else { return }
        cornerReport = Task { [weak self] in
            try? await Task.sleep(for: Self.cornerReportSettle)
            guard !Task.isCancelled, let self, self.window != nil, self.fitHeight == nil else { return }
            self.session.reportCorners(self.viewport.cornerCuts)
        }
    }

    private static let cornerReportSettle: Duration = .milliseconds(400)

    /// 画布四个角各自落在多大的屏幕圆角里：画布铺到屏幕边，角（键盘条收起时是下面两个）正是屏幕的
    /// 物理圆角。「适配屏幕」留着黑边时把画面往黑边里挪、让角躲开弧线（`RemoteDesktopCornerFit`）；
    /// 挪不开（画面正好铺满画布，比如无显示器的 Mac 按画布比例建的虚拟屏）就贴边铺满，角由屏幕自己切
    /// （`bleedsIntoCorners`）。
    ///
    /// iOS 26 起用系统的同心圆角：探针视图与画布同框，`containerConcentric` 给出每个角离屏幕圆角
    /// 还剩多大的半径（不在屏幕角上的角是 0）。在 `layoutSubviews` 里读，变了系统会再排一次版。
    /// 更早的系统没有这个接口：画布的角贴着屏幕的角、且屏幕有 Home 条（全面屏）时按 55pt 算。
    private func screenCorners() -> RemoteDesktopCornerRadii {
        if #available(iOS 26.0, *) {
            return RemoteDesktopCornerRadii(topLeft: cornerProbe.effectiveRadius(corner: .topLeft),
                                            topRight: cornerProbe.effectiveRadius(corner: .topRight),
                                            bottomLeft: cornerProbe.effectiveRadius(corner: .bottomLeft),
                                            bottomRight: cornerProbe.effectiveRadius(corner: .bottomRight))
        }
        guard let window, window.safeAreaInsets.bottom > 0 else { return .square }
        let frame = convert(bounds, to: window)
        let screen = window.bounds
        let top = abs(frame.minY - screen.minY) < 1, bottom = abs(frame.maxY - screen.maxY) < 1
        let left = abs(frame.minX - screen.minX) < 1, right = abs(frame.maxX - screen.maxX) < 1
        let r = Self.legacyScreenCornerRadius
        return RemoteDesktopCornerRadii(topLeft: top && left ? r : 0, topRight: top && right ? r : 0,
                                        bottomLeft: bottom && left ? r : 0, bottomRight: bottom && right ? r : 0)
    }

    static let legacyScreenCornerRadius: CGFloat = 55

    func updateContentSize(_ size: CGSize?) {
        guard let size, size.width > 0, size.height > 0, size != viewport.contentSize else { return }
        viewport.contentSize = size
        viewport.clamp()
        layoutContent()
        reportCornersWhenSettled()
    }

    /// 视频帧里只有这一块是内容：把视频层按比例放大并对齐起点、让内容正好铺满画面区域，多出来的由画面区域裁掉。
    func updateContentFraction(_ fraction: CGSize, origin: CGPoint = .zero) {
        guard fraction.width > 0, fraction.height > 0,
              fraction != contentFraction || origin != contentOrigin else { return }
        contentFraction = fraction
        contentOrigin = origin
        updateNativeSize()
        layoutContent()
    }

    /// 窗口动态改尺寸（转屏、折叠开合）的视觉过渡（对应 Apple `SSFrameBufferView.startResizeVisualEffects`）：
    /// 开始换尺寸时拍下旧画面叠一层微模糊面纱，等新尺寸首帧与几何一起就位后 0.18s 平滑交叉淡入新画面。
    func updateSizeTransition(active: Bool, token: Int) {
        if active, transitionSnapshot == nil, pictureView.bounds.width > 0, pictureView.bounds.height > 0,
           let captured = pictureView.snapshotView(afterScreenUpdates: false) {
            let holder = UIView(frame: pictureView.frame)
            holder.isUserInteractionEnabled = false
            holder.clipsToBounds = true
            captured.frame = holder.bounds
            captured.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            holder.addSubview(captured)
            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
            blur.frame = holder.bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            blur.alpha = 0
            holder.addSubview(blur)
            insertSubview(holder, belowSubview: keyInput)
            layer.addSublayer(cursorLayer)
            layer.addSublayer(remoteCursorLayer)
            transitionSnapshot = holder
            UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                blur.alpha = 0.22
            }
        }
        guard token != appliedTransitionToken else { return }
        appliedTransitionToken = token
        guard !active, let snapshot = transitionSnapshot else { return }
        transitionSnapshot = nil
        let targetFrame = viewport.windowEdgeFill?.visible ?? viewport.contentFrame
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: {
            snapshot.frame = targetFrame
            snapshot.alpha = 0
        }, completion: { _ in
            snapshot.removeFromSuperview()
        })
    }

    func resetViewport() {
        viewport.reset()
        layoutContent()
    }

    private var streamPixels: CGSize?

    /// Mac 顶上的菜单栏出现、收走或换了高度（换显示器）。
    func updateMenuBarHeight(_ height: CGFloat) {
        guard height != viewport.menuBarHeight else { return }
        viewport.menuBarHeight = height
        layoutContent()
    }

    /// 换成只看一个窗口（或换回整块屏）、转屏换了要让的那几边。
    func updateWindowInsets(_ insets: RemoteDesktopEdgeInsets) {
        guard insets != viewport.windowInsets else { return }
        viewport.windowInsets = insets
        viewport.clamp()
        layoutContent()
        reportCornersWhenSettled()
    }

    /// 视频帧有多少像素。画面里内容的像素数和屏幕上要占的像素数只差一丝时，按原生像素一比一排（不拉伸）。
    func updateStreamPixels(_ pixels: CGSize?) {
        guard pixels != streamPixels else { return }
        streamPixels = pixels
        updateNativeSize()
        layoutContent()
    }

    private var effectiveDisplayScale: CGFloat {
        if let screenScale = window?.screen.scale, screenScale > 0 { return screenScale }
        let traitScale = traitCollection.displayScale
        return traitScale > 0 ? traitScale : 3
    }

    private func updateNativeSize() {
        let scale = effectiveDisplayScale
        viewport.pixelsPerPoint = scale
        guard let streamPixels, streamPixels.width > 0, streamPixels.height > 0, scale > 0 else {
            viewport.nativeSize = nil
            return
        }
        viewport.nativeSize = CGSize(width: streamPixels.width * contentFraction.width / scale,
                                     height: streamPixels.height * contentFraction.height / scale)
    }

    /// 换操作方式：进行到一半的手势先收尾（松开按着的左键、结束滚动），再换判定规则。
    func setTouchMode(_ enabled: Bool) {
        gesture.holdHovers = !session.prefersDirectTouch
        guard enabled != touchMode else { return }
        cancelTouches()
        gesture.mode = enabled ? .touch : .trackpad
        layoutContent()
    }

    private var touchMode: Bool { gesture.mode == .touch }

    func setKeyboardTrackpad(_ mode: RemoteKeyboardTrackpadMode) {
        keyInput.trackpadMode = mode
    }

    func setExpectsPassword(_ expected: Bool) {
        keyInput.secureInput = expected
    }

    /// Mac 报来了系统光标图案（I 形、十字、缩放箭头等）：在非触摸模式下按其热点直接渲染，收不到时回退本地矢量箭头。
    func updateCursorImage(_ image: RemoteDesktopCursorImage?) {
        guard image?.png != currentCursorPNG else { return }
        currentCursorPNG = image?.png
        if let image, image.width > 0, image.height > 0,
           let uiImage = UIImage(data: image.png), let cgImage = uiImage.cgImage {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            remoteCursorLayer.contents = cgImage
            remoteCursorLayer.contentsScale = max(1, CGFloat(cgImage.width) / CGFloat(image.width))
            remoteCursorLayer.bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            remoteCursorLayer.anchorPoint = CGPoint(x: image.hotX / image.width, y: image.hotY / image.height)
            CATransaction.commit()
            hasRemoteCursorImage = true
        } else {
            remoteCursorLayer.contents = nil
            hasRemoteCursorImage = false
        }
        layoutContent()
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard session.info != nil, session.canControl, !touchMode else { return nil }
        return .hidden()
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            hover(at: recognizer.location(in: self))
        default:
            break
        }
    }

    /// 鼠标、触控板或 Apple Pencil 悬停在画面上：Mac 的指针跟过去，两种操作方式都一样。
    /// 目标本身是触摸屏时不发：它没有悬停。
    func hover(at point: CGPoint) {
        guard session.canControl, !dragging, !session.prefersDirectTouch else { return }
        noteLocalInput()
        let next = viewport.source(at: point)
        guard next != pointer else { return }
        pointer = next
        macCursorVisible = true
        layoutContent()
        wake()
    }

    /// 键盘触控板移动指针：和单指滑动同一条路（本地先动光标，之后按帧发给 Mac）。
    private func moveWithKeyboardTrackpad(by delta: CGSize, speed: CGFloat) {
        noteLocalInput()
        stopMomentum()
        moveOrPan(by: delta, speed: speed)
    }

    private func layoutContent() {
        let zoomed = viewport.zoom > 1.001
        if zoomed != reportedZoomed {
            reportedZoomed = zoomed
            // 可能正在 SwiftUI 的更新途中（`updateUIView`）：晚一拍再报。
            DispatchQueue.main.async { [weak self] in self?.onZoomedChange?(zoomed) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = viewport.contentFrame
        let edgeFill = viewport.windowEdgeFill
        // 看窗口时画面收掉最外圈的描边：只露出 `visible`，里面的东西照旧按整个画面（`picture`）摆。
        let visible = edgeFill?.visible ?? frame
        let picture = CGRect(origin: .zero, size: frame.size)
        pictureView.frame = visible
        pictureView.bounds = visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let videoWidth = picture.width / contentFraction.width
        let videoHeight = picture.height / contentFraction.height
        displayLayer.frame = CGRect(x: -contentOrigin.x * videoWidth, y: -contentOrigin.y * videoHeight,
                                    width: videoWidth, height: videoHeight)
        displayLayer.applyRemoteDesktopCorners(viewport.pictureCorners)
        RemoteDesktopRegionPlacement.layout(regionSpace, in: picture)
        windowEdgeGlass.layout(edgeFill, view: openSize, contentFraction: contentFraction, contentOrigin: contentOrigin)
        // 窗口自己的圆角外面在画面里是黑的：切掉，露出垫在下面的玻璃。
        pictureView.layer.cornerRadius = edgeFill?.cornerRadius ?? 0
        pictureView.clipsToBounds = edgeFill != nil || contentFraction.width < 1 || contentFraction.height < 1 || contentOrigin != .zero
        menuBarStage.layout(viewport.menuBarFit, size: frame.size, needed: viewport.menuBarRestFit != nil,
                            contentFraction: contentFraction, contentOrigin: contentOrigin)
        zoomViewport.syncCanvasLayout(pictureFrame: frame, unzoomedFitSize: viewport.contentFrame.size,
                                      viewBounds: bounds, zoom: viewport.zoom, displayScale: effectiveDisplayScale,
                                      contentOrigin: contentOrigin, contentFraction: contentFraction,
                                      upscaler: upscaler)
        regionScheduler.schedule(session: session, pictureFrame: frame, viewBounds: bounds, zoom: viewport.zoom)
        let cursorPosition = viewport.displayedPoint(of: pointer)
        cursorLayer.position = cursorPosition
        remoteCursorLayer.position = cursorPosition
        // 画面里已经画着目标自己的指针（外部画面源）时不另画一个。
        let showsCursor = session.info != nil && macCursorVisible && !touchMode && !session.pictureCarriesPointer
        remoteCursorLayer.isHidden = !showsCursor || !hasRemoteCursorImage
        cursorLayer.isHidden = !showsCursor || hasRemoteCursorImage
        CATransaction.commit()
        if viewport.menuBarTarget != viewport.menuBarAmount { wake() }
    }

    // MARK: - 每帧合并

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
        let maxFPS = window?.screen.maximumFramesPerSecond ?? 120
        link.preferredFrameRateRange = maxFPS > 60
            ? CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            : CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        displayLink = link
    }

    private func noteVideoFramePresented() {
        videoActiveUntil = CACurrentMediaTime() + 0.25
        wake()
    }

    private func wake() {
        displayLink?.isPaused = false
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let lifted = holdTouches.allObjects.contains { $0.phase == .ended || $0.phase == .cancelled }
        apply(gesture.tick(at: link.timestamp, fingerLifted: lifted))
        if nativeStroke { sendNative(nativeTracker.tick(at: CACurrentMediaTime())) }
        let duration = link.targetTimestamp - link.timestamp
        flushScrollDelta(at: link.targetTimestamp)
        if momentumActive { stepMomentum(duration: duration, at: link.targetTimestamp) }
        let edgeMoving = stepDragEdge(duration: duration)
        let menuBarBefore = viewport.menuBarAmount
        let menuBarMoving = viewport.stepMenuBar(duration: duration)
        if viewport.menuBarAmount != menuBarBefore { layoutContent() }
        if lastSentPointer != pointer, session.canControl {
            lastSentPointer = pointer
            session.send(.move(x: Float(pointer.x), y: Float(pointer.y)))
        }
        let now = CACurrentMediaTime()
        let videoActive = now < videoActiveUntil
        let inputActive = now - lastLocalInput < Self.inputKeepAlive
        if !momentumActive && !scrolling && pendingScrollDelta == .zero && !videoActive && !inputActive && !edgeMoving
            && !menuBarMoving && !gesture.needsTick && !nativeTracker.needsTick && lastSentPointer == pointer {
            link.isPaused = true
        }
    }

    /// 限制跨线程唤醒主线程 `CADisplayLink` 的频率（最多每 80 ms 一次），既续上 250 ms 的 ProMotion 120Hz 窗口，又不给主线程添负担。
    nonisolated private final class ProMotionVoteGate: @unchecked Sendable {
        private let lock = NSLock()
        private var lastWakeNanos: UInt64 = 0

        func shouldNotify(now: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard now &- lastWakeNanos >= 80_000_000 else { return false }
            lastWakeNanos = now
            return true
        }
    }

    /// `CADisplayLink` 强持有 target：用一个弱引用的中转，画布才能正常释放。
    private final class DisplayLinkProxy {
        weak var owner: RemoteDesktopCanvasView?
        init(_ owner: RemoteDesktopCanvasView) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
    }

    // MARK: - Mac 光标回报

    private func macCursor(_ cursor: RemoteDesktopCursor) {
        // 手指刚动过：以本地预测为准，不让回报的旧位置把光标拽回去。
        // 双指抬手进入惯性滚动后手指已离开屏幕，立即允许宿主机实体鼠标接管并打断剩余惯性。
        let holdOff = momentumActive && !scrolling ? 0.08 : 0.4
        guard CACurrentMediaTime() - lastLocalInput > holdOff, !dragging else { return }
        let point = CGPoint(x: CGFloat(cursor.x), y: CGFloat(cursor.y))
        guard point != pointer else { return }
        if momentumActive, hypot(point.x - pointer.x, point.y - pointer.y) > 0.004 {
            stopMomentum()
        }
        pointer = point
        lastSentPointer = point
        macCursorVisible = cursor.visible
        layoutContent()
    }

    // MARK: - 手势

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // 手指一碰到就停住惯性，和 Mac 触控板一样；这一下不算点击。
        if momentumActive {
            stopMomentum()
            gesture.suppressNextTap()
        }
        if !loggedClockSkew, let timestamp = touches.first?.timestamp,
           abs(CACurrentMediaTime() - timestamp) > 0.2 {
            loggedClockSkew = true
            AppLogger.info("远程桌面：触摸时间与显示时钟差 \(Int((CACurrentMediaTime() - timestamp) * 1000)) ms",
                           category: RemoteLog.category)
        }
        feedTouches(event)
        wake()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        feedTouches(event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        feedTouches(event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        noteLocalInput()
        cancelTouches()
    }

    private func cancelTouches() {
        sendNative(nativeTracker.cancel())
        nativeStroke = false
        touching = false
        apply(gesture.cancel())
    }

    private func sendNative(_ outputs: [RemoteNativeTouchTracker.Output]) {
        for case .send(let fingers) in outputs {
            session.sendTouches(RemoteTouchFrame(contacts: fingers.map { finger in
                let point = viewport.source(at: finger.location)
                func scaled(_ value: CGFloat) -> UInt16 { UInt16((min(1, max(0, value)) * 65535).rounded()) }
                return RemoteTouchContact(id: finger.slot, x: scaled(point.x), y: scaled(point.y), down: finger.down)
            }))
        }
    }

    /// 时间一律取送达画布的这一刻，和 `tick` 的 `CADisplayLink` 同一个时钟（与 Moonlight 从
    /// touchesBegan 起计时一致）。不用 `UITouch.timestamp`：它和显示时钟对不上、或按下事件晚送到时，
    /// 按下那一刻就已「按满」，每一下都成了按住左键——点击变长按、移动光标变拖选。
    private func feedTouches(_ event: UIEvent?) {
        noteLocalInput()
        let active = (event?.touches(for: self) ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        let touches = active.map {
            RemoteTrackpadTouch(id: Int(bitPattern: ObjectIdentifier($0)), location: $0.location(in: self))
        }
        let now = CACurrentMediaTime()
        if !touching, !touches.isEmpty {
            nativeStroke = nativeTouch
        }
        touching = !touches.isEmpty
        if nativeStroke {
            let outputs = nativeTracker.update(touches, at: now)
            sendNative(outputs)
            if touches.isEmpty { nativeStroke = false }
            guard outputs.contains(.gesture) else { return }
        }
        gesture.twoFingerDragPans = viewport.zoom > 1.001 && !session.prefersDirectTouch
        apply(gesture.update(touches, at: now))
        if touches.isEmpty { holdSignalled = false }
        holdTouches.removeAllObjects()
        if gesture.isHolding { active.forEach(holdTouches.add) }
        if gesture.needsTick { MHaptics.prepareEmphasis() }
    }

    /// 按着的时候 Mac 才准备好（刚连上要登录几秒）：接着按原生触摸送，不用松手重按。
    private func adoptHeldTouches() {
        let held = holdTouches.allObjects.filter { $0.phase != .ended && $0.phase != .cancelled }
        guard touching, !nativeStroke, gesture.isHolding, !held.isEmpty else { return }
        apply(gesture.cancel())
        nativeStroke = true
        sendNative(nativeTracker.update(held.map {
            RemoteTrackpadTouch(id: Int(bitPattern: ObjectIdentifier($0)), location: $0.location(in: self))
        }, at: CACurrentMediaTime()))
        wake()
    }

    func apply(_ actions: [RemoteTrackpadAction]) {
        for action in actions {
            apply(action)
        }
    }

    private func apply(_ action: RemoteTrackpadAction) {
        switch action {
        case .movePointer(let delta, let speed):
            moveOrPan(by: delta, speed: speed)
        case .click(let button):
            click(button)
        case .dragBegan:
            beginPress(.left)
        case .rightPressBegan:
            beginPress(.right)
        case .dragMoved(let delta, let speed, let location):
            dragLocation = location
            moveOrPan(by: delta, speed: speed)
        case .dragEnded:
            endDrag()
        case .scrollBegan:
            beginScroll()
        case .scrollMoved(let delta):
            moveScroll(by: delta)
        case .scrollEnded(let velocity):
            finishScroll(velocity: velocity)
        case .zoomed(let factor, let anchor):
            viewport.zoom(by: factor, anchor: anchor)
            keepPointerInView()
            layoutContent()
        case .panned(let delta):
            viewport.pan(by: delta)
            keepPointerInView()
            layoutContent()
        case .swiped(let direction):
            swipe(direction)
        case .fourFingerSwiped(let direction):
            fourFingerSwipe(direction)
        case .threeFingerTapped:
            guard session.canControl else { return }
            onToggleKeyboard?()
            MHaptics.press(intensity: 0.5)
        case .pointerJumped(let point):
            jumpPointer(to: point)
        case .hoverBegan:
            // 触摸屏模式没有指针，按没按到时候全靠这一震：和长按同一档。原先是最轻的一档、力度减半，拿在手里感觉不到，
            // 像是移动了才震（2026-12-25 user）。
            guard session.canControl else { return }
            holdSignalled = true
            signalHold()
        }
    }

    /// 触摸屏模式：指针直接到手指的位置（落在画面外的收到画面边上）。只能看时不动。
    private func jumpPointer(to point: CGPoint) {
        guard session.canControl else { return }
        let target = viewport.source(at: point)
        guard target != pointer else { return }
        pointer = target
        macCursorVisible = true
        wake()
    }

    private func noteLocalInput() {
        lastLocalInput = CACurrentMediaTime()
    }

    private func moveOrPan(by delta: CGSize, speed: CGFloat) {
        guard session.canControl else {
            // 只能看：单指拖动用来平移放大后的画面（指针跟着 Mac 报回的位置走）。
            viewport.pan(by: delta)
            layoutContent()
            return
        }
        movePointer(by: delta, gain: RemoteTrackpad.acceleration(speed: speed))
    }

    /// 捏合把光标留在了画面外时，让它跟着留在画面边上：否则下一次移动或点击都发生在看不见的地方，
    /// 画面还会被拽回光标那边，刚放大的位置就没了。
    private func keepPointerInView() {
        // 触摸屏模式没有光标，指针下一次用之前总会先放到手指的位置。
        guard !touchMode else { return }
        pointer = Self.pointerKeptInView(pointer, viewport: viewport, canControl: session.canControl,
                                         cursorVisible: macCursorVisible)
        if session.canControl, macCursorVisible, lastSentPointer != pointer { wake() }
    }

    /// 只能看、或光标在别的显示器上时不动它：那时指针跟着 Mac 报回的位置走。
    static func pointerKeptInView(_ pointer: CGPoint, viewport: RemoteDesktopViewport,
                                  canControl: Bool, cursorVisible: Bool) -> CGPoint {
        guard canControl, cursorVisible else { return pointer }
        return viewport.keepingVisible(pointer, margin: pointerMargin)
    }

    private func movePointer(by delta: CGSize, gain: CGFloat) {
        guard delta != .zero else { return }
        pointer = RemoteTrackpad.advance(pointer, by: delta, gain: gain, viewport: viewport)
        viewport.ensureVisible(pointer, margin: Self.pointerMargin)
        macCursorVisible = true
        layoutContent()
        wake()
    }

    /// 连点的两下最多隔这么久。触控板模式同 macOS 默认的双击间隔；触摸屏模式短一些：
    /// 那里连点会把第二下挪到第一下的位置，隔久了多半是点旁边的另一个东西。
    private var repeatInterval: CFTimeInterval { touchMode ? 0.35 : 0.5 }

    /// 点一下 = 按下 + 抬起。连点（`repeatInterval` 内、位置几乎不动）自己数 clickCount，Mac 才认得出双击 / 三击，
    /// 也不用等系统的双击手势判定（那会让每次单击都晚 300 ms）。
    private func click(_ button: RemoteMouseButton) {
        guard session.canControl else { return }
        flushPointer()
        let now = CACurrentMediaTime()
        var count: UInt8 = 1
        if button == .left, let last = lastClick, now - last.time < repeatInterval, isRepeat(of: last.point) {
            count = min(3, last.count + 1)
            // 触摸屏模式下连点的几下手指落点差着几个点：都点在第一下的位置，双击才落在同一个目标上。
            if touchMode { pointer = last.point }
            flushPointer()
        }
        lastClick = button == .left ? (now, pointer, count) : nil
        let modifiers = keys.consume()
        let (x, y) = (Float(pointer.x), Float(pointer.y))
        session.send(.button(button, down: true, clickCount: count, x: x, y: y, modifiers: modifiers))
        session.send(.button(button, down: false, clickCount: count, x: x, y: y, modifiers: modifiers))
        MHaptics.press(intensity: 0.5)
    }

    /// 这一下和上一下点的是不是同一个地方。触控板模式下指针没动才算（差不到画面的 1%）；
    /// 触摸屏模式下每一下都是手指重新落的，落点差在 `touchRepeatRadius` 以内都算。
    private func isRepeat(of last: CGPoint) -> Bool {
        guard touchMode else { return hypot(last.x - pointer.x, last.y - pointer.y) < 0.01 }
        let frame = viewport.contentFrame
        return hypot((last.x - pointer.x) * frame.width, (last.y - pointer.y) * frame.height) < Self.touchRepeatRadius
    }

    /// 触摸屏模式下连点的落点差在这么多视图点以内算同一处（系统双击手势的容差也在这个量级）。
    static let touchRepeatRadius: CGFloat = 28

    /// 按住一个键：左键之后手指移动就是拖拽（选文字、拖窗口），右键是按着菜单挑，抬手松开。
    private func beginPress(_ button: RemoteMouseButton) {
        guard session.canControl else { return }
        flushPointer()
        pressedButton = button
        dragOrigin = pointer
        dragLocation = nil
        dragEdgeArmed = false
        session.send(.button(button, down: true, clickCount: 1, x: Float(pointer.x), y: Float(pointer.y),
                             modifiers: keys.modifiers))
        // 按住到点时已经震过了，接着移动不再震第二下。
        if !(holdSignalled && button == .left) { signalHold() }
    }

    private func endDrag() {
        guard let button = pressedButton else { return }
        pressedButton = nil
        dragLocation = nil
        flushPointer()
        session.send(.button(button, down: false, clickCount: 1, x: Float(pointer.x), y: Float(pointer.y),
                             modifiers: keys.consume()))
        lastClick = button == .left && pointer == dragOrigin ? (CACurrentMediaTime(), pointer, 1) : nil
    }

    /// 手指停在边缘时光标继续走，放大后才能拖到屏幕外的位置。返回这一帧有没有在走。
    private func stepDragEdge(duration: CFTimeInterval) -> Bool {
        guard dragging, let dragLocation else { return false }
        let velocity = RemoteTrackpad.edgeVelocity(at: dragLocation, in: openSize)
        if velocity == .zero {
            dragEdgeArmed = true
            return false
        }
        guard dragEdgeArmed else { return false }
        let dt = CGFloat(max(1.0 / 240, min(1.0 / 30, duration)))
        // 走多快由 `edgeVelocity` 定，不再乘手指的加速。
        movePointer(by: CGSize(width: velocity.width * dt, height: velocity.height * dt), gain: 1)
        return true
    }

    /// 双指拖动 = 触控板双指滚动（自然方向）：手指移动多少视图点，Mac 上的内容就走多少对应的点。
    private func beginScroll() {
        guard session.canControl else { return }
        scrolling = true
        pendingScrollDelta = .zero
        flushPointer()
        sendScroll(phase: .began)
        wake()
    }

    private func moveScroll(by delta: CGSize) {
        guard scrolling else {
            // 只能看时触摸屏模式的单指拖动没有别的用处：拿来平移放大后的画面（触控板模式下是单指移动在平移）。
            if touchMode, !session.canControl {
                viewport.pan(by: delta)
                layoutContent()
            }
            return
        }
        pendingScrollDelta.width += delta.width
        pendingScrollDelta.height += delta.height
        wake()
    }

    /// 滚动都带本机时刻（和 Mac 主控端一样），被控端据此还原相邻两次的真实间隔：网络把几次攒到一起送到时，
    /// 那边的 app 仍按原来的节奏算速度和惯性。时刻只增不减，倒退会被当成新的一次滚动。
    private func sendScroll(dx: CGFloat = 0, dy: CGFloat = 0, phase: RemoteScrollPhase, at time: CFTimeInterval? = nil) {
        lastScrollNanos = max(lastScrollNanos, UInt64((time ?? CACurrentMediaTime()) * 1e9))
        session.send(.scroll(dx: Float(dx), dy: Float(dy), phase: phase, timestampNanos: lastScrollNanos))
    }

    private func flushScrollDelta(at time: CFTimeInterval? = nil) {
        guard scrolling, pendingScrollDelta != .zero else { return }
        let delta = pendingScrollDelta
        pendingScrollDelta = .zero
        let scale = max(0.01, viewport.scale)
        sendScroll(dx: delta.width / scale, dy: delta.height / scale, phase: .changed, at: time)
    }

    private func finishScroll(velocity: CGPoint) {
        guard scrolling else { return }
        flushScrollDelta()
        endScroll(phase: .ended)
        let scale = max(0.01, viewport.scale)
        let speed = CGPoint(x: velocity.x / scale, y: velocity.y / scale)
        if Self.coasts(after: speed, targetIsTouchScreen: session.prefersDirectTouch) {
            momentum = speed
            momentumActive = true
            sendScroll(phase: .momentumBegan)
            wake()
        }
    }

    /// 手指抬起后要不要在本机接着算惯性。
    ///
    /// 目标本身是触摸屏时不算：手指带着速度抬起，它自己会滑下去，这边的惯性一格也不发给它。
    /// 算了反而坏事：惯性没「停」的那一两秒里，下一次触摸被当成停住惯性的那一下、不算点击（`touchesBegan`），
    /// 划完马上点一个东西就没反应，得再点一次。
    static func coasts(after speed: CGPoint, targetIsTouchScreen: Bool) -> Bool {
        !targetIsTouchScreen && hypot(speed.x, speed.y) > 120
    }

    private func endScroll(phase: RemoteScrollPhase) {
        flushScrollDelta()
        scrolling = false
        pendingScrollDelta = .zero
        sendScroll(phase: phase)
    }

    /// 所有结束惯性的路径都走这里：Mac 上的 app 要收到结束信号，滚动状态才会复位。
    private func stopMomentum() {
        guard momentumActive else { return }
        momentumActive = false
        sendScroll(phase: .momentumEnded)
    }

    /// 惯性：速度按每秒衰减到约 5%（接近 macOS 触控板的手感），低于阈值结束。
    private func stepMomentum(duration: CFTimeInterval, at time: CFTimeInterval) {
        let dt = CGFloat(max(1.0 / 240, min(1.0 / 30, duration)))
        let decay = pow(0.05, dt)
        momentum = CGPoint(x: momentum.x * decay, y: momentum.y * decay)
        if hypot(momentum.x, momentum.y) < 20 {
            stopMomentum()
            return
        }
        sendScroll(dx: momentum.x * dt, dy: momentum.y * dt, phase: .momentum, at: time)
    }

    /// 点击 / 拖拽前先把最新的指针位置发出去（不等下一帧合并），保证点在手指看到的位置上。
    /// 三指扫动 = Mac 触控板的三指扫动：按对应的系统快捷键（见 `RemoteSwipeDirection.action`）。
    /// 不吃键盘条上了膛的修饰键：再叠一个 ⌥ / ⌘ 就不是那个快捷键了。
    private func swipe(_ direction: RemoteSwipeDirection) {
        guard session.canControl else { return }
        guard let strokes = session.strokes(for: direction.action) else { return }
        for stroke in strokes { send(.key(code: stroke.code, down: stroke.down, modifiers: stroke.modifiers)) }
        MHaptics.press(intensity: 0.5)
    }

    /// 四指扫动：切 App、聚焦搜索、显示桌面都是整台 Mac 的事，只看一个窗口时不做；目标本身是手机时也没有这些。
    private func fourFingerSwipe(_ direction: RemoteSwipeDirection) {
        guard session.canControl, session.info?.windowID == nil, !session.prefersDirectTouch else { return }
        let strokes = direction.fourFingerAction.map { session.strokes(for: $0) ?? [] } ?? RemoteSwipeDirection.appSwitchStrokes
        for stroke in strokes {
            send(.key(code: stroke.code, down: stroke.down, modifiers: stroke.modifiers))
        }
        MHaptics.press(intensity: 0.5)
    }

    private func flushPointer() {
        guard lastSentPointer != pointer else { return }
        lastSentPointer = pointer
        session.send(.move(x: Float(pointer.x), y: Float(pointer.y)))
    }

    private func send(_ input: RemoteDesktopInput) {
        noteLocalInput()
        stopMomentum()
        session.send(input)
    }

    // MARK: - 键盘

    /// 外面要软键盘弹着还是收着。
    private var wantsKeyboard = false
    private var responderChangeQueued = false
    /// 刚挂上窗口：画布要当一次第一响应者。
    private var claimsResponder = false

    /// 软键盘弹不弹。只记下要的状态，这一轮主线程任务跑完再换第一响应者，**不能当场换**：
    /// 调用方是 `updateUIView`，那时 SwiftUI 正在更新；换第一响应者时 UIKit 顺着视图树通知到 SwiftUI 的宿主视图，
    /// 它当场去读图上的值，AttributeGraph 判成环，主线程就在 `AG::Graph::print_cycle` 里空转，触摸全无反应、
    /// 画面照常在放（解码不经主线程）。2026-11-18 Duo 窗口模式下点键盘按钮撞到，系统的 CPU 报告里 90 秒都停在
    /// `updateUIView` → `setKeyboardVisible` → `becomeFirstResponder` → `print_cycle`。
    func setKeyboardVisible(_ visible: Bool) {
        wantsKeyboard = visible
        guard visible != keyInput.isFirstResponder else { return }
        queueResponderChange()
    }

    private func queueResponderChange() {
        guard !responderChangeQueued else { return }
        responderChangeQueued = true
        DispatchQueue.main.async { [weak self] in self?.applyResponder() }
    }

    /// 按 `wantsKeyboard` 摆第一响应者：要软键盘就是输入视图；不要就是画布自己（外接键盘不弹软键盘也能收到按键）。
    private func applyResponder() {
        responderChangeQueued = false
        defer { claimsResponder = false }
        guard window != nil else { return }
        if wantsKeyboard {
            if !keyInput.isFirstResponder { _ = keyInput.becomeFirstResponder() }
        } else {
            // 只在刚挂上窗口、或刚从输入视图手里收回时才拿：别的时候第一响应者可能是弹层里的输入框，不能抢。
            let wasTyping = keyInput.isFirstResponder
            if wasTyping { keyInput.dismissKeyboard() }
            if wasTyping || claimsResponder, !isFirstResponder { becomeFirstResponder() }
        }
    }

    /// 外接键盘（画布是第一响应者时）：按物理键位发 Mac 键码。
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !keyInput.handle(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !keyInput.handle(presses, down: false) { super.pressesEnded(presses, with: event) }
    }
}
