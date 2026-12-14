import AVFoundation
import SwiftUI
import UIKit

/// Provider 查看器的画布：解码后的画面按比例摆在中间、四周黑底，触摸按输入档翻成 `input-v1` 的消息。
struct ProviderViewerCanvas: UIViewRepresentable {
    let model: ProviderViewerModel
    let keys: RemoteDesktopKeyState
    /// 软键盘是否弹出（由外面的键盘按钮控制，系统收走键盘时写回 false）。
    @Binding var keyboardVisible: Bool
    /// 以下几个由 SwiftUI 读出来再传进来：模型的变化只有经过 `body`，`updateUIView` 才会被调用。
    let contentSize: CGSize?
    let profile: ProviderInputProfile
    let interactive: Bool
    /// 软键盘弹着时画布变矮，这时不把尺寸报给 Provider：否则每开关一次键盘，画面就要换一次编码尺寸。
    let reportsViewport: Bool

    func makeUIView(context: Context) -> ProviderCanvasView {
        let view = ProviderCanvasView(model: model, keys: keys)
        update(view)
        return view
    }

    func updateUIView(_ view: ProviderCanvasView, context: Context) {
        update(view)
    }

    private func update(_ view: ProviderCanvasView) {
        view.onKeyboardDismissed = { keyboardVisible = false }
        view.configure(contentSize: contentSize, profile: profile, interactive: interactive,
                       reportsViewport: reportsViewport)
        view.setKeyboardVisible(keyboardVisible)
    }

    static func dismantleUIView(_ view: ProviderCanvasView, coordinator: ()) {
        view.teardown()
    }
}

@MainActor
final class ProviderCanvasView: UIView {
    private let model: ProviderViewerModel
    private let keys: RemoteDesktopKeyState
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let cursorLayer = CAShapeLayer()
    private let keyInput = RemoteKeyInputView()
    var onKeyboardDismissed: (() -> Void)?

    private var contentSize: CGSize?
    private var profile = ProviderInputProfile.pointer
    private var interactive = false
    private var reportsViewport = true
    private var reportedViewport: CGSize?
    /// 画面此刻画在哪（视图坐标）。发出去的坐标以它为准，不以整个视图为准。
    private(set) var pictureFrame = CGRect.zero

    // `touch` 档：只跟第一根手指，协议的版本 1 是单指。
    private weak var finger: UITouch?

    // `pointer` 档：触控板式，指针位置在本地记着（画面上的 0…1）。
    private var gesture = RemoteTrackpadGesture()
    private weak var holdTouch: UITouch?
    private var tickLink: CADisplayLink?
    private var pointer = CGPoint(x: 0.5, y: 0.5)
    private var dragging = false
    private var dragModifiers: RemoteKeyModifiers = []

    init(model: ProviderViewerModel, keys: RemoteDesktopKeyState) {
        self.model = model
        self.keys = keys
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)
        cursorLayer.path = RemoteDesktopArrowCursor.path()
        cursorLayer.fillColor = UIColor.black.cgColor
        cursorLayer.strokeColor = UIColor.white.cgColor
        cursorLayer.lineWidth = 1.5
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.35
        cursorLayer.shadowRadius = 1.5
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)
        addSubview(keyInput)
        keyInput.keys = keys
        keyInput.send = { [weak model] input in model?.sendKeyboardInput(input) }
        keyInput.onResign = { [weak self] in self?.onKeyboardDismissed?() }
        keyInput.onPaste = { [weak self] in
            guard let self, let text = UIPasteboard.general.string else { return }
            self.model.paste(text)
        }
        // 目标不收按键、只收文字时（iOS 虚拟机常见），英文键盘打的字也按文字发：不然按键全被丢掉，什么都打不进去。
        if !model.target.has(.keyboard), model.target.has(.text) {
            keyInput.languageOverride = "und"
        }
        model.attach(displayLayer.sampleBufferRenderer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func teardown() {
        cancelTouches()
        stopTicking()
        keyInput.dismissKeyboard()
        model.attach(nil)
    }

    func configure(contentSize: CGSize?, profile: ProviderInputProfile, interactive: Bool, reportsViewport: Bool) {
        if profile != self.profile || interactive != self.interactive {
            cancelTouches()
        }
        self.profile = profile
        self.interactive = interactive
        let reportChanged = reportsViewport != self.reportsViewport
        self.reportsViewport = reportsViewport
        if contentSize != self.contentSize {
            // 目标转了向：模型已经替按着的手指发了 `release`，这根手指在新画面上对不上位置，后面的移动不再发。
            finger = nil
            self.contentSize = contentSize
            setNeedsLayout()
        }
        if reportChanged { reportViewport() }
        updateCursor()
    }

    // MARK: - 布局

    override func layoutSubviews() {
        super.layoutSubviews()
        pictureFrame = Self.fit(contentSize, in: bounds)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = pictureFrame.isEmpty ? bounds : pictureFrame
        CATransaction.commit()
        keyInput.frame = CGRect(x: 0, y: max(0, bounds.height - 48), width: bounds.width, height: min(48, bounds.height))
        updateCursor()
        reportViewport()
    }

    /// 画面按比例放进 `bounds`，居中，边对齐到像素（避免画面边上发虚）。
    nonisolated static func fit(_ content: CGSize?, in bounds: CGRect) -> CGRect {
        guard let content, content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else {
            return .zero
        }
        return AVMakeRect(aspectRatio: content, insideRect: bounds).integral.intersection(bounds)
    }

    /// 视图上的一点在画面里的位置：左上角 (0, 0)，收在 0…1 里。
    nonisolated static func unit(_ point: CGPoint, in picture: CGRect) -> CGPoint {
        guard picture.width > 0, picture.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(1, max(0, (point.x - picture.minX) / picture.width)),
                       y: min(1, max(0, (point.y - picture.minY) / picture.height)))
    }

    private func reportViewport() {
        guard reportsViewport, bounds.width > 0, bounds.height > 0 else { return }
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        let pixels = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard pixels != reportedViewport else { return }
        reportedViewport = pixels
        model.setViewport(pixels: pixels)
    }

    // MARK: - 触摸

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        switch profile {
        case .touch: beginFinger(touches)
        case .pointer: feedTrackpad(event)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        switch profile {
        case .touch:
            guard let finger, touches.contains(finger) else { return }
            sendFinger(.move, finger)
        case .pointer:
            feedTrackpad(event)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        switch profile {
        case .touch:
            guard let finger, touches.contains(finger) else { return }
            sendFinger(.up, finger)
            self.finger = nil
        case .pointer:
            feedTrackpad(event)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        switch profile {
        case .touch:
            guard let finger, touches.contains(finger) else { return }
            sendFinger(.cancel, finger)
            self.finger = nil
        case .pointer:
            apply(gesture.cancel())
            holdTouch = nil
            stopTicking()
        }
    }

    private func cancelTouches() {
        if let finger {
            sendFinger(.cancel, finger)
            self.finger = nil
        }
        apply(gesture.cancel())
        holdTouch = nil
        stopTicking()
    }

    // MARK: `touch` 档

    /// 起手在画面外（黑边上）的手指不算：那里没有对应的坐标，钳到边上会变成一次贴边的触摸。
    private func beginFinger(_ touches: Set<UITouch>) {
        guard interactive, finger == nil, !pictureFrame.isEmpty else { return }
        guard let touch = touches.first(where: { pictureFrame.contains($0.location(in: self)) }) else { return }
        finger = touch
        sendFinger(.down, touch)
    }

    private func sendFinger(_ phase: ProviderInputMessage.TouchPhase, _ touch: UITouch) {
        let point = Self.unit(touch.location(in: self), in: pictureFrame)
        model.send(.touch(phase, x: point.x, y: point.y))
    }

    // MARK: `pointer` 档

    /// 时间一律取送达画布的这一刻，和 `tick` 的显示时钟同一个（原因见 `RemoteDesktopCanvasView.feedTouches`）。
    private func feedTrackpad(_ event: UIEvent?) {
        guard interactive else { return }
        let active = (event?.touches(for: self) ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        let touches = active.map {
            RemoteTrackpadTouch(id: Int(bitPattern: ObjectIdentifier($0)), location: $0.location(in: self))
        }
        apply(gesture.update(touches, at: CACurrentMediaTime()))
        holdTouch = gesture.needsTick && active.count == 1 ? active.first : nil
        if gesture.needsTick { startTicking() } else { stopTicking() }
    }

    private func startTicking() {
        guard tickLink == nil else { return }
        let link = CADisplayLink(target: ProviderCanvasTick(self), selector: #selector(ProviderCanvasTick.fire(_:)))
        link.add(to: .main, forMode: .common)
        tickLink = link
    }

    private func stopTicking() {
        tickLink?.invalidate()
        tickLink = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let lifted = holdTouch.map { $0.phase == .ended || $0.phase == .cancelled } ?? false
        apply(gesture.tick(at: link.timestamp, fingerLifted: lifted))
        if !gesture.needsTick { stopTicking() }
    }

    private func apply(_ actions: [RemoteTrackpadAction]) {
        for action in actions { apply(action) }
    }

    private func apply(_ action: RemoteTrackpadAction) {
        switch action {
        case .movePointer(let delta, let speed), .dragMoved(let delta, let speed, _):
            movePointer(by: delta, speed: speed)
        case .click(let button):
            click(button == .right ? .right : .left)
        case .dragBegan:
            dragging = true
            dragModifiers = keys.consume()
            pressModifiers(dragModifiers, down: true)
            model.send(.button(.left, down: true, x: pointer.x, y: pointer.y))
            MHaptics.emphasis()
        case .dragEnded:
            guard dragging else { return }
            dragging = false
            model.send(.button(.left, down: false, x: pointer.x, y: pointer.y))
            pressModifiers(dragModifiers, down: false)
            dragModifiers = []
        case .scrollMoved(let delta):
            scroll(by: delta)
        case .scrollBegan, .scrollEnded, .zoomed, .panned, .swiped, .pointerJumped:
            break
        }
    }

    /// 手指走多少视图点，指针按画面上的比例走多少，再乘触控板的加速系数（慢移精确、快甩横穿）。
    private func movePointer(by delta: CGSize, speed: CGFloat) {
        guard delta != .zero, pictureFrame.width > 0, pictureFrame.height > 0 else { return }
        let gain = RemoteTrackpad.acceleration(speed: speed)
        pointer = CGPoint(x: min(1, max(0, pointer.x + delta.width * gain / pictureFrame.width)),
                          y: min(1, max(0, pointer.y + delta.height * gain / pictureFrame.height)))
        model.send(.move(x: pointer.x, y: pointer.y))
        updateCursor()
    }

    /// 键盘条上点亮的修饰键作用于这一下点击（⌘ 点击多选）：协议的按钮消息不带修饰，所以在点击前后按下、抬起修饰键。
    private func click(_ button: ProviderInputMessage.Button) {
        let modifiers = keys.consume()
        pressModifiers(modifiers, down: true)
        model.send(.button(button, down: true, x: pointer.x, y: pointer.y))
        model.send(.button(button, down: false, x: pointer.x, y: pointer.y))
        pressModifiers(modifiers, down: false)
        MHaptics.press(intensity: 0.5)
    }

    /// 双指滚动是自然方向：手指往下，内容跟着往下走，也就是页面往上翻（`dy` 为负）。
    /// 手指走过整幅画面的高度，内容就走过整幅画面（换算成目标的点；没有显示尺寸时用画面像素）。
    private func scroll(by delta: CGSize) {
        guard pictureFrame.width > 0, pictureFrame.height > 0 else { return }
        let target = model.displaySize ?? contentSize ?? pictureFrame.size
        let dx = -delta.width * target.width / pictureFrame.width
        let dy = -delta.height * target.height / pictureFrame.height
        guard dx != 0 || dy != 0 else { return }
        model.send(.wheel(dx: dx, dy: dy, x: pointer.x, y: pointer.y))
    }

    private func pressModifiers(_ modifiers: RemoteKeyModifiers, down: Bool) {
        let codes = ProviderKeyBridge.modifierKeys(modifiers)
        for code in down ? codes : codes.reversed() { model.sendKey(virtualKey: code, down: down) }
    }

    private func updateCursor() {
        let visible = profile == .pointer && interactive && !pictureFrame.isEmpty
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = !visible
        if visible {
            cursorLayer.position = CGPoint(x: pictureFrame.minX + pointer.x * pictureFrame.width,
                                           y: pictureFrame.minY + pointer.y * pictureFrame.height)
        }
        CATransaction.commit()
    }

    // MARK: - 键盘

    private var wantsKeyboard = false
    private var responderChangeQueued = false

    /// 只记下要的状态，这一轮主线程任务跑完再换第一响应者：调用方是 `updateUIView`，当场换会让 SwiftUI
    /// 在更新途中读图，判成环卡死主线程（见 `RemoteDesktopCanvasView.setKeyboardVisible`）。
    func setKeyboardVisible(_ visible: Bool) {
        wantsKeyboard = visible
        guard visible != keyInput.isFirstResponder, !responderChangeQueued else { return }
        responderChangeQueued = true
        DispatchQueue.main.async { [weak self] in self?.applyResponder() }
    }

    private func applyResponder() {
        responderChangeQueued = false
        guard window != nil else { return }
        if wantsKeyboard {
            if !keyInput.isFirstResponder { _ = keyInput.becomeFirstResponder() }
        } else if keyInput.isFirstResponder {
            keyInput.dismissKeyboard()
            becomeFirstResponder()
        }
    }

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // 外接键盘：画布自己当第一响应者，不弹软键盘也收得到按键。挂窗口发生在 SwiftUI 更新途中，同样排到下一轮。
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.keyInput.isFirstResponder else { return }
            self.becomeFirstResponder()
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !interactive || !keyInput.handle(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !interactive || !keyInput.handle(presses, down: false) { super.pressesEnded(presses, with: event) }
    }
}

/// `CADisplayLink` 强引用它的 target：中间隔一层弱引用，画布拆掉时不会被定时器留住。
private final class ProviderCanvasTick: NSObject {
    weak var view: ProviderCanvasView?

    init(_ view: ProviderCanvasView) {
        self.view = view
    }

    @objc func fire(_ link: CADisplayLink) {
        guard let view else { return link.invalidate() }
        view.tick(link)
    }
}
