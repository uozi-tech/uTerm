import AppKit
import SwiftUI

/// 图片预览画布的缩放状态与操作入口（供浮动缩放条与测试用例驱动）。
@MainActor
@Observable
final class ImageZoomController {
    private(set) var scale: CGFloat = 1
    private(set) var fitScale: CGFloat = 1
    private(set) var isFitting: Bool = true

    @ObservationIgnored weak var scrollView: ImageZoomScrollView?
    @ObservationIgnored private var pendingSync: (scale: CGFloat, fitScale: CGFloat, isFitting: Bool)?
    @ObservationIgnored private var syncScheduled = false

    var percent: Int { ImagePreviewZoom.percent(for: scale) }
    var canZoomIn: Bool { scale < ImagePreviewZoom.maxScale - 0.001 }
    var canZoomOut: Bool { scale > ImagePreviewZoom.minScale(fitScale: fitScale) + 0.001 }
    var isActualSize: Bool { abs(scale - 1) <= 0.01 }
    var fitDiffersFromActual: Bool { abs(fitScale - 1) > 0.01 }
    var isAtFit: Bool { isFitting || abs(scale - fitScale) <= 0.005 }

    func zoomIn() {
        scrollView?.stepZoomIn()
    }

    func zoomOut() {
        scrollView?.stepZoomOut()
    }

    func zoomToFit() {
        scrollView?.zoomToFit(animated: true)
    }

    func zoomToActualSize() {
        scrollView?.zoomToActualSize(animated: true)
    }

    /// 百分比按钮：不在 100% 时切到 1:1；已在 100% 且适应比例不同时切回适应窗口。
    func toggleActualSizeOrFit() {
        if !isActualSize {
            zoomToActualSize()
        } else if fitDiffersFromActual {
            zoomToFit()
        }
    }

    fileprivate func report(scale: CGFloat, fitScale: CGFloat, isFitting: Bool, deferToNextTurn: Bool) {
        if deferToNextTurn {
            pendingSync = (scale, fitScale, isFitting)
            guard !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                if let latest = self.pendingSync {
                    self.pendingSync = nil
                    self.apply(scale: latest.scale, fitScale: latest.fitScale, isFitting: latest.isFitting)
                }
            }
            return
        }
        pendingSync = nil
        apply(scale: scale, fitScale: fitScale, isFitting: isFitting)
    }

    private func apply(scale newScale: CGFloat, fitScale newFitScale: CGFloat, isFitting newIsFitting: Bool) {
        if abs(scale - newScale) > 0.002 { scale = newScale }
        if abs(fitScale - newFitScale) > 0.002 { fitScale = newFitScale }
        if isFitting != newIsFitting { isFitting = newIsFitting }
    }
}

/// 基于 `NSScrollView` 原生缩放的图片画布：
/// - 打开时自动按视口尺寸等比适应（大图缩小居中，小图保持 1:1），不再被双向 `ScrollView` 的无界提议撑回原始像素大小；
/// - 支持触控板双指捏合缩放（带回弹）、⌘/⌃ + 滚轮按指针位置缩放、双击切换适应与 1:1、放大后按住拖动平移；
/// - 点击画布获焦后支持 ⌘+ / ⌘- / ⌘0 / ⌘9（焦点在终端或输入框时不抢快捷键）。
struct ImageZoomCanvas: NSViewRepresentable {
    let image: NSImage
    let bufferID: UUID
    let controller: ImageZoomController

    func makeNSView(context: Context) -> ImageZoomScrollView {
        let view = ImageZoomScrollView()
        view.controller = controller
        controller.scrollView = view
        view.setImage(image, identity: bufferID)
        return view
    }

    func updateNSView(_ nsView: ImageZoomScrollView, context: Context) {
        nsView.controller = controller
        controller.scrollView = nsView
        nsView.setImage(image, identity: bufferID)
    }
}

// MARK: - AppKit 画布实现

/// 画面比视口小时自动居中的 `NSClipView`（`proposedBounds` 已处于缩放后的文档坐标系）。
final class CenteringClipView: NSClipView {
    override var isFlipped: Bool { true }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return rect }
        let docFrame = documentView.frame
        if docFrame.width < rect.width {
            rect.origin.x = (docFrame.width - rect.width) / 2
        }
        if docFrame.height < rect.height {
            rect.origin.y = (docFrame.height - rect.height) / 2
        }
        return rect
    }
}

/// 不拦截鼠标命中的 `NSImageView`（保留 GIF 动图与多分辨率选图，但把点击、双击与拖拽留给外层 `ImageZoomScrollView`）。
private final class InertImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class ImageDocumentView: NSView {
    override var isFlipped: Bool { true }

    private let imageView: InertImageView = {
        let view = InertImageView()
        view.imageScaling = .scaleAxesIndependently
        view.imageFrameStyle = .none
        view.animates = true
        view.isEditable = false
        view.allowsCutCopyPaste = false
        view.autoresizingMask = [.width, .height]
        return view
    }()

    weak var zoomScrollView: ImageZoomScrollView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(image: NSImage, size: CGSize) {
        if frame.size != size || frame.origin != .zero {
            frame = NSRect(origin: .zero, size: size)
        }
        imageView.frame = bounds
        if imageView.image !== image {
            imageView.image = image
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if zoomScrollView?.canPan == true {
            addCursorRect(visibleRect, cursor: .openHand)
        }
    }
}

final class ImageZoomScrollView: NSScrollView {
    weak var controller: ImageZoomController?

    private let docView = ImageDocumentView(frame: .zero)
    private(set) var naturalSize: CGSize = .zero
    private(set) var currentFitScale: CGFloat = 1
    private(set) var isFitting = true

    private var currentIdentity: UUID?
    private var currentImage: NSImage?
    private var lastViewportSize: CGSize = .zero
    private var hasAppliedInitialFit = false
    private var inLayoutPass = false
    private var isProgrammaticMagnify = false
    private var lastCanPan = false

    private var isDraggingPan = false
    private var lastDragWindowPoint: NSPoint = .zero
    private var pushedClosedHand = false

    override var acceptsFirstResponder: Bool { true }

    /// 放大后任一轴超出视口时允许鼠标按住拖移。
    var canPan: Bool {
        guard naturalSize.width > 0, naturalSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        return naturalSize.width * magnification > bounds.width + 0.5
            || naturalSize.height * magnification > bounds.height + 0.5
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = CenteringClipView(frame: bounds)
        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        contentView = clip

        docView.zoomScrollView = self
        documentView = docView

        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        allowsMagnification = true
        minMagnification = ImagePreviewZoom.floorScale
        maxMagnification = ImagePreviewZoom.maxScale

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(clipBoundsDidChange(_:)),
                       name: NSView.boundsDidChangeNotification, object: clip)
        nc.addObserver(self, selector: #selector(willStartLiveMagnify(_:)),
                       name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        nc.addObserver(self, selector: #selector(didEndLiveMagnify(_:)),
                       name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func clipBoundsDidChange(_ notification: Notification) {
        handleClipBoundsChanged()
    }

    @objc private func willStartLiveMagnify(_ notification: Notification) {
        isFitting = false
    }

    @objc private func didEndLiveMagnify(_ notification: Notification) {
        reportState(deferToNextTurn: false)
    }

    static func naturalSize(of image: NSImage) -> CGSize {
        if image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return CGSize(width: 1, height: 1)
    }

    func setImage(_ image: NSImage, identity: UUID) {
        let newSize = Self.naturalSize(of: image)
        let identityChanged = currentIdentity != identity
        let sizeChanged = naturalSize != newSize
        let imageChanged = currentImage !== image
        guard identityChanged || sizeChanged || imageChanged else { return }

        currentIdentity = identity
        currentImage = image
        naturalSize = newSize
        docView.apply(image: image, size: newSize)

        if identityChanged {
            isFitting = true
            hasAppliedInitialFit = false
        }
        applyLayoutAndFitIfNeeded(deferSync: true)
    }

    override func layout() {
        inLayoutPass = true
        super.layout()
        inLayoutPass = false

        if bounds.size != lastViewportSize || !hasAppliedInitialFit {
            lastViewportSize = bounds.size
            applyLayoutAndFitIfNeeded(deferSync: true)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            endDragPan()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: 缩放控制

    func stepZoomIn(animated: Bool = true) {
        let target = ImagePreviewZoom.stepIn(from: magnification, fitScale: currentFitScale)
        setManualZoom(target, centeredAt: viewportCenterInContent, animated: animated)
    }

    func stepZoomOut(animated: Bool = true) {
        let target = ImagePreviewZoom.stepOut(from: magnification, fitScale: currentFitScale)
        setManualZoom(target, centeredAt: viewportCenterInContent, animated: animated)
    }

    func zoomToFit(animated: Bool) {
        isFitting = true
        let target = currentFitScale
        applyMagnification(target, centeredAt: NSPoint(x: naturalSize.width / 2, y: naturalSize.height / 2), animated: animated)
    }

    func zoomToActualSize(animated: Bool) {
        setManualZoom(1.0, centeredAt: viewportCenterInContent, animated: animated)
    }

    func setManualZoom(_ rawScale: CGFloat, centeredAt anchor: NSPoint, animated: Bool) {
        isFitting = false
        let target = ImagePreviewZoom.clamp(rawScale, fitScale: currentFitScale)
        applyMagnification(target, centeredAt: anchor, animated: animated)
    }

    private var viewportCenterInContent: NSPoint {
        NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    private func applyMagnification(_ target: CGFloat, centeredAt anchor: NSPoint, animated: Bool) {
        let shouldAnimate = animated
            && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && abs(target - magnification) > 0.001

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().setMagnification(target, centeredAt: anchor)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.recenterClipBounds()
                    self.invalidatePanCursorIfNeeded()
                    self.reportState(deferToNextTurn: false)
                }
            }
        } else {
            isProgrammaticMagnify = true
            setMagnification(target, centeredAt: anchor)
            isProgrammaticMagnify = false
            recenterClipBounds()
            invalidatePanCursorIfNeeded()
            reportState(deferToNextTurn: false)
        }
    }

    private func applyLayoutAndFitIfNeeded(deferSync: Bool) {
        guard bounds.width > 0, bounds.height > 0,
              naturalSize.width > 0, naturalSize.height > 0 else {
            return
        }
        let fit = ImagePreviewZoom.fitScale(imageSize: naturalSize, viewportSize: bounds.size)
        currentFitScale = fit
        minMagnification = ImagePreviewZoom.minScale(fitScale: fit)
        maxMagnification = ImagePreviewZoom.maxScale

        isProgrammaticMagnify = true
        if isFitting {
            hasAppliedInitialFit = true
            if abs(magnification - fit) > 0.0005 {
                setMagnification(fit, centeredAt: NSPoint(x: naturalSize.width / 2, y: naturalSize.height / 2))
            }
        } else {
            let clamped = ImagePreviewZoom.clamp(magnification, fitScale: fit)
            if abs(clamped - magnification) > 0.0005 {
                setMagnification(clamped, centeredAt: viewportCenterInContent)
            }
        }
        recenterClipBounds()
        isProgrammaticMagnify = false
        invalidatePanCursorIfNeeded()
        reportState(deferToNextTurn: deferSync)
    }

    private func recenterClipBounds() {
        let constrained = contentView.constrainBoundsRect(contentView.bounds)
        if constrained.origin != contentView.bounds.origin {
            contentView.scroll(to: constrained.origin)
            reflectScrolledClipView(contentView)
        }
    }

    private func handleClipBoundsChanged() {
        invalidatePanCursorIfNeeded()
        reportState(deferToNextTurn: inLayoutPass || isProgrammaticMagnify)
    }

    private func invalidatePanCursorIfNeeded() {
        let now = canPan
        guard now != lastCanPan else { return }
        lastCanPan = now
        window?.invalidateCursorRects(for: docView)
    }

    private func reportState(deferToNextTurn: Bool) {
        controller?.report(scale: magnification,
                           fitScale: currentFitScale,
                           isFitting: isFitting,
                           deferToNextTurn: deferToNextTurn)
    }

    // MARK: 鼠标、触控板与键盘交互

    override func magnify(with event: NSEvent) {
        isFitting = false
        super.magnify(with: event)
        reportState(deferToNextTurn: false)
    }

    override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command || mods == .control {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.006 : event.scrollingDeltaY * 0.08
            guard delta != 0 else { return }
            let anchor = contentView.convert(event.locationInWindow, from: nil)
            setManualZoom(magnification * exp(delta), centeredAt: anchor, animated: false)
            return
        }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            endDragPan()
            let anchor = contentView.convert(event.locationInWindow, from: nil)
            let target = ImagePreviewZoom.doubleClickTarget(current: magnification,
                                                            isFitting: isFitting,
                                                            fitScale: currentFitScale)
            if target.fits {
                zoomToFit(animated: true)
            } else {
                setManualZoom(target.scale, centeredAt: anchor, animated: true)
            }
            return
        }
        if canPan {
            isDraggingPan = true
            lastDragWindowPoint = event.locationInWindow
            if !pushedClosedHand {
                NSCursor.closedHand.push()
                pushedClosedHand = true
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingPan else { return }
        let p0 = contentView.convert(lastDragWindowPoint, from: nil)
        let p1 = contentView.convert(event.locationInWindow, from: nil)
        let nextOrigin = NSPoint(
            x: contentView.bounds.origin.x + (p0.x - p1.x),
            y: contentView.bounds.origin.y + (p0.y - p1.y))
        let constrained = contentView.constrainBoundsRect(
            NSRect(origin: nextOrigin, size: contentView.bounds.size)).origin
        contentView.scroll(to: constrained)
        reflectScrolledClipView(contentView)
        lastDragWindowPoint = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        endDragPan()
    }

    private func endDragPan() {
        isDraggingPan = false
        if pushedClosedHand {
            NSCursor.pop()
            pushedClosedHand = false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function])
        let chars = event.charactersIgnoringModifiers ?? ""
        if mods == .command || mods == [.command, .shift] {
            switch chars {
            case "+", "=":
                stepZoomIn()
                return true
            case "-", "_":
                stepZoomOut()
                return true
            default:
                break
            }
        }
        if mods == .command {
            switch chars {
            case "0":
                zoomToActualSize(animated: true)
                return true
            case "9":
                zoomToFit(animated: true)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
