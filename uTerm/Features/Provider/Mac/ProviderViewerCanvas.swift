import AppKit
import AVFoundation
import SwiftUI

/// Provider 查看器的画面与键鼠。画面由 `ProviderViewerModel` 直接送进这里的显示层，不经主线程。
struct ProviderViewerCanvas: NSViewRepresentable {
    let model: ProviderViewerModel
    /// 作为参数传进来，SwiftUI 才会在它们变化时调 `updateNSView`。
    let contentSize: CGSize?
    let canControl: Bool
    let profile: ProviderInputProfile?
    /// 本机剪贴板里的文字没能粘过去时给用户看的一句话。
    var onPasteNote: (String) -> Void = { _ in }

    func makeNSView(context: Context) -> ProviderCanvasNSView {
        ProviderCanvasNSView(model: model)
    }

    func updateNSView(_ view: ProviderCanvasNSView, context: Context) {
        view.onPasteNote = onPasteNote
        view.update(contentSize: contentSize, canControl: canControl, profile: profile)
    }

    static func dismantleNSView(_ view: ProviderCanvasNSView, coordinator: ()) {
        view.teardown()
    }
}

/// 画布本体：图层宿主视图，根图层是黑底，显示层按画面比例摆在中间。
///
/// 坐标一律以画面为准（左上角 0,0），黑边上的事件不发；按着鼠标键或手指拖出画面时钳到边上，
/// 否则抬起会丢，那边一直以为按着。
final class ProviderCanvasNSView: NSView {
    private let model: ProviderViewerModel
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var contentSize: CGSize?
    private var canControl = false
    private var profile: ProviderInputProfile?
    var onPasteNote: (String) -> Void = { _ in }

    private var trackingArea: NSTrackingArea?
    private var lastMove: CGPoint?
    /// 按着的键与鼠标键：失焦时本机收不到抬起，要自己补。
    private var pressedKeys: Set<UInt16> = []
    private var pressedButtons: Set<ProviderInputMessage.Button> = []
    private var touching = false
    /// 上次报给 Provider 的画布像素尺寸，以及等尺寸停稳再报的那一拍。
    private var reportedViewport: CGSize?
    private var viewportReport: Task<Void, Never>?
    /// 上次按哪个画面比例对过窗口。
    private var fittedAspect: CGFloat?

    init(model: ProviderViewerModel) {
        self.model = model
        super.init(frame: .zero)
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        root.masksToBounds = true
        root.isGeometryFlipped = true
        layer = root
        wantsLayer = true
        displayLayer.videoGravity = .resize
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.isHidden = true
        root.addSublayer(displayLayer)
        model.attach(displayLayer.sampleBufferRenderer)
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                               name: NSWindow.didResignKeyNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func teardown() {
        viewportReport?.cancel()
        NotificationCenter.default.removeObserver(self)
        releaseAll()
        model.attach(nil)
    }

    func update(contentSize: CGSize?, canControl: Bool, profile: ProviderInputProfile?) {
        let lostControl = self.canControl && !canControl
        self.canControl = canControl
        self.profile = profile
        if lostControl { forgetPressed() }
        guard contentSize != self.contentSize else { return }
        self.contentSize = contentSize
        layoutPicture()
        fitWindowIfNeeded()
    }

    // MARK: - 布局

    private var pictureFrame: CGRect? {
        contentSize.flatMap { ProviderCanvasGeometry.fit($0, in: bounds) }
    }

    override func layout() {
        super.layout()
        layoutPicture()
        scheduleViewportReport()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 2
        scheduleViewportReport()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    private func layoutPicture() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let frame = pictureFrame {
            if displayLayer.frame != frame { displayLayer.frame = frame }
            displayLayer.isHidden = false
        } else {
            displayLayer.isHidden = true
        }
        CATransaction.commit()
    }

    /// 窗口拖动改尺寸时每个指针事件都会走到这里：等尺寸停稳一拍再报，Provider 那边换编码会话代价不小。
    private func scheduleViewportReport() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard pixels.width > 0, pixels.height > 0, pixels != reportedViewport else { return }
        viewportReport?.cancel()
        let delay = reportedViewport == nil ? 0 : 250
        viewportReport = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let self else { return }
            reportedViewport = pixels
            model.setViewport(pixels: pixels)
        }
    }

    /// 拿到（或换了比例的）画面时把窗口对上它的比例，免得竖着的手机画面两边一大片黑边。
    /// 同一个比例只对一次，之后用户怎么拉都不再管；全屏时不动。
    private func fitWindowIfNeeded() {
        guard let contentSize, contentSize.width > 0, contentSize.height > 0,
              let window, !window.styleMask.contains(.fullScreen), bounds.width > 0, bounds.height > 0,
              let screen = window.screen ?? NSScreen.main else { return }
        let aspect = contentSize.width / contentSize.height
        if let fittedAspect, abs(fittedAspect - aspect) / aspect < 0.01 { return }
        fittedAspect = aspect
        let target = ProviderCanvasGeometry.fittedWindowFrame(window: window.frame, canvas: bounds.size,
                                                              content: contentSize, visible: screen.visibleFrame)
        if target != window.frame { window.setFrame(target, display: true, animate: true) }
    }

    // MARK: - 指针

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func picturePoint(_ event: NSEvent, clamped: Bool) -> CGPoint? {
        guard let frame = pictureFrame else { return nil }
        return ProviderCanvasGeometry.normalized(convert(event.locationInWindow, from: nil), in: frame, clamped: clamped)
    }

    override func mouseMoved(with event: NSEvent) { pointerMoved(event) }
    override func mouseDragged(with event: NSEvent) { pointerMoved(event) }
    override func rightMouseDragged(with event: NSEvent) { pointerMoved(event) }
    override func otherMouseDragged(with event: NSEvent) { pointerMoved(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pointerButton(.left, down: true, event: event)
    }

    override func mouseUp(with event: NSEvent) { pointerButton(.left, down: false, event: event) }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pointerButton(.right, down: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) { pointerButton(.right, down: false, event: event) }

    // 只认中键；侧键（前进 / 后退）协议里没有对应的按钮。
    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        pointerButton(.middle, down: true, event: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        pointerButton(.middle, down: false, event: event)
    }

    private func pointerMoved(_ event: NSEvent) {
        guard canControl else { return }
        switch profile {
        case .pointer:
            guard let p = picturePoint(event, clamped: !pressedButtons.isEmpty), p != lastMove else { return }
            lastMove = p
            model.send(.move(x: p.x, y: p.y))
        case .touch:
            guard touching, event.type == .leftMouseDragged, let p = picturePoint(event, clamped: true) else { return }
            model.send(.touch(.move, x: p.x, y: p.y))
        case nil:
            break
        }
    }

    private func pointerButton(_ button: ProviderInputMessage.Button, down: Bool, event: NSEvent) {
        guard canControl else { return }
        switch profile {
        case .pointer:
            if down {
                guard let p = picturePoint(event, clamped: false) else { return }
                pressedButtons.insert(button)
                lastMove = p
                model.send(.button(button, down: true, x: p.x, y: p.y))
            } else {
                guard pressedButtons.remove(button) != nil else { return }
                let p = picturePoint(event, clamped: true)
                model.send(.button(button, down: false, x: p.map { Double($0.x) }, y: p.map { Double($0.y) }))
            }
        case .touch:
            guard button == .left else { return }
            if down {
                guard let p = picturePoint(event, clamped: false) else { return }
                touching = true
                model.send(.touch(.down, x: p.x, y: p.y))
            } else {
                guard touching, let p = picturePoint(event, clamped: true) else { return }
                touching = false
                model.send(.touch(.up, x: p.x, y: p.y))
            }
        case nil:
            break
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard canControl, profile == .pointer,
              RemoteDesktopEventMapper.scrollPhase(phase: event.phase, momentumPhase: event.momentumPhase) != nil,
              let p = picturePoint(event, clamped: false) else { return }
        let delta = ProviderCanvasGeometry.wheel(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                                                 precise: event.hasPreciseScrollingDeltas)
        guard delta.dx != 0 || delta.dy != 0 else { return }
        model.send(.wheel(dx: delta.dx, dy: delta.dy, x: p.x, y: p.y))
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        guard canControl, profile != nil else { return }
        if RemoteDesktopEventMapper.isPasteShortcut(code: event.keyCode, flags: event.modifierFlags),
           !event.isARepeat, pasteFromLocalClipboard() {
            return
        }
        pressedKeys.insert(event.keyCode)
        model.sendKey(virtualKey: event.keyCode, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard canControl, pressedKeys.remove(event.keyCode) != nil else { return }
        model.sendKey(virtualKey: event.keyCode, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        guard canControl, profile != nil,
              let flag = RemoteDesktopEventMapper.modifier(forKeyCode: event.keyCode) else { return }
        // 大写锁定每按一次才来一个事件（开 / 关）：在那边完整按一下。
        if flag == .capsLock {
            model.sendKey(virtualKey: event.keyCode, down: true)
            model.sendKey(virtualKey: event.keyCode, down: false)
            return
        }
        let down = event.modifierFlags.contains(flag)
        if down { pressedKeys.insert(event.keyCode) } else { pressedKeys.remove(event.keyCode) }
        model.sendKey(virtualKey: event.keyCode, down: down)
    }

    /// ⌘ 组合先到这里（早于本机菜单）：画布有焦点时当按键发过去。⌘W 由窗口的监听先拦下，关本机窗口。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, canControl, profile != nil, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        // 按着 ⌘ 时 AppKit 不派发 keyUp：不补一个松开，那边就当这个键一直按着。
        if event.modifierFlags.contains(.command), pressedKeys.remove(event.keyCode) != nil {
            model.sendKey(virtualKey: event.keyCode, down: false)
        }
        return true
    }

    /// ⌘V：本机剪贴板里有文字时把它送过去，不转发按键。返回 false 时照常按 ⌘V，粘出的是那边自己剪贴板里的东西。
    private func pasteFromLocalClipboard() -> Bool {
        let board = NSPasteboard.general
        guard !(board.types ?? []).contains(.fileURL), let text = board.string(forType: .string), !text.isEmpty
        else { return false }
        let accepts = profile == .touch ? model.target.has(.text) : model.target.has(.clipboard)
        guard accepts else { return false }
        let limit = profile == .touch ? ProviderInputMessage.maxTextBytes : ProviderInputMessage.maxClipboardBytes
        guard text.utf8.count <= limit else {
            onPasteNote(String(localized: "剪贴板里的文字太长，没有粘贴过去。"))
            return true
        }
        model.paste(text)
        return true
    }

    // MARK: - 失焦

    override func resignFirstResponder() -> Bool {
        releaseAll()
        return super.resignFirstResponder()
    }

    @objc private func windowResignedKey(_ note: Notification) {
        guard (note.object as? NSWindow) === window else { return }
        releaseAll()
    }

    /// 切走窗口后本机收不到抬起：让 Provider 放开这条连接按着的一切。
    private func releaseAll() {
        guard !pressedKeys.isEmpty || !pressedButtons.isEmpty || touching else { return }
        forgetPressed()
        model.releaseAll()
    }

    private func forgetPressed() {
        pressedKeys.removeAll()
        pressedButtons.removeAll()
        touching = false
        lastMove = nil
    }
}

/// 画布的几何换算。纯函数。
nonisolated enum ProviderCanvasGeometry {
    /// 鼠标滚轮（非连续滚动）一格换算多少像素，同 `RemoteDesktopEventMapper.lineScrollPixels`。
    static let lineScrollPixels = Double(RemoteDesktopEventMapper.lineScrollPixels)

    /// 画面等比放进 `bounds` 后的位置，四周留黑边。
    static func fit(_ content: CGSize, in bounds: CGRect) -> CGRect? {
        guard content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / content.width, bounds.height / content.height)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: bounds.minX + (bounds.width - size.width) / 2,
                      y: bounds.minY + (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// 视图点 → 画面上的 0...1（视图是翻转的，y 向下）。点在黑边上时：`clamped` 钳到最近的边，否则返回 nil。
    static func normalized(_ point: CGPoint, in picture: CGRect, clamped: Bool) -> CGPoint? {
        guard picture.width > 0, picture.height > 0 else { return nil }
        let x = (point.x - picture.minX) / picture.width
        let y = (point.y - picture.minY) / picture.height
        if clamped { return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y))) }
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// `scrollingDelta` → 协议的像素滚动量。协议沿用浏览器 `WheelEvent` 的符号（正的 `dy` 往下翻），
    /// AppKit 的 `scrollingDeltaY` 已按本机「自然滚动」换算过、符号相反。
    static func wheel(dx: CGFloat, dy: CGFloat, precise: Bool) -> (dx: Double, dy: Double) {
        let factor = precise ? 1 : lineScrollPixels
        return (-Double(dx) * factor, -Double(dy) * factor)
    }

    /// 窗口要多大，画布才正好是画面的比例：上沿与画布高度不动、按比例改宽度；放不下就按可见区缩小，并挪回屏幕里。
    static func fittedWindowFrame(window: CGRect, canvas: CGSize, content: CGSize, visible: CGRect) -> CGRect {
        guard canvas.width > 0, canvas.height > 0, content.width > 0, content.height > 0 else { return window }
        let chrome = CGSize(width: window.width - canvas.width, height: window.height - canvas.height)
        let aspect = content.width / content.height
        var height = canvas.height
        var width = (height * aspect).rounded()
        let maxWidth = visible.width - chrome.width
        if width > maxWidth, maxWidth > 0 {
            width = maxWidth
            height = (width / aspect).rounded()
        }
        let size = CGSize(width: max(width + chrome.width, minWindowWidth), height: height + chrome.height)
        var x = window.minX
        if x + size.width > visible.maxX { x = max(visible.minX, visible.maxX - size.width) }
        return CGRect(x: x, y: window.maxY - size.height, width: size.width, height: size.height)
    }

    /// 窗口至少这么宽：顶栏要放下名字和按键。比这窄的竖画面两边留黑边。
    static let minWindowWidth: CGFloat = 420
}
