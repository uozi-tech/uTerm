import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import os

// MARK: - 无边框可调尺寸代理窗口（彻底消除 .titled 与 .darkAqua 叠加的系统黑边）

@MainActor
final class ProxyWindow: NSWindow {
    /// 跨屏实时拼接期间允许窗口突出屏幕边缘，绕过 AppKit 默认的屏幕边界回弹约束。
    var allowsUnconstrainedSeamPlacement = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if allowsUnconstrainedSeamPlacement { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    /// 系统的 `performClose` 要找标题栏上的关闭按钮，无边框窗口没有，什么都不做（红灯、⌘W 都关不掉）。
    override func performClose(_ sender: Any?) {
        if delegate?.windowShouldClose?(self) ?? true { close() }
    }
}

// MARK: - 单窗口控制器（每扇远端窗口对应一个 ProxyWindowController）

@MainActor
final class ProxyWindowController: NSObject, NSWindowDelegate {
    let windowID: UInt32
    let window: NSWindow
    let canvasView: ProxyCanvasView
    let presenter: ProxyMetalPresenter?

    var closedByHost = false
    private(set) var displayTitle: String = ""
    private var syncedContentSize: CGSize?
    private var liveResizeTimer: Timer?
    private var lastLiveRefitAt: ContinuousClock.Instant?
    private var lastVisibility: WindowProxyWire.WindowVisibilityDTO?
    private var occlusionObserver: NSObjectProtocol?

    private let onRefit: (CGSize, Bool) -> Void
    /// 跟着远端全屏时记着进入前的窗口位置、样式与尺寸约束（nil = 没在全屏）。
    private struct FullScreenRestoreState {
        var frame: NSRect
        var styleMask: NSWindow.StyleMask
        var minSize: NSSize
        var maxSize: NSSize
        var contentMinSize: NSSize
        var contentMaxSize: NSSize
    }
    private var fullScreenRestore: FullScreenRestoreState?
    var isRemoteFullScreen: Bool { fullScreenRestore != nil }
    var canToggleRemoteFullScreen: Bool
    private var fullScreenExit: DispatchWorkItem?
    private let onFocusChanged: (Bool) -> Void
    private let onVisibilityChanged: (WindowProxyWire.WindowVisibilityDTO) -> Void
    private let onToggleRemoteFullScreen: () -> Void
    private let onFullScreenStateChanged: () -> Void
    private let onUserClosed: () -> Void

    init(windowID: UInt32,
         appName: String,
         macName: String,
         spec: WindowProxyWire.WindowOpenDTO,
         cascadeOffset: CGFloat,
         presenter: ProxyMetalPresenter?,
         strings: WindowProxyWire.UIStrings,
         onInput: @escaping (WindowProxyWire.InputEvent) -> Void,
         onPaste: @escaping () -> Void,
         onToggleSound: @escaping () -> Void,
         onUnlock: @escaping (String) -> Void,
         onCancelAuthPrompt: @escaping () -> Void,
         onBringBack: @escaping () -> Void,
         onRefit: @escaping (CGSize, Bool) -> Void,
         onFocusChanged: @escaping (Bool) -> Void,
         onVisibilityChanged: @escaping (WindowProxyWire.WindowVisibilityDTO) -> Void,
         onCycleWindows: @escaping (Bool) -> Bool,
         onToggleRemoteFullScreen: @escaping () -> Void,
         onFullScreenStateChanged: @escaping () -> Void,
         onSeamReturnDrag: @escaping (WindowProxyWire.SeamReturnDragDTO) -> Void = { _ in },
         onUserClosed: @escaping () -> Void) {
        self.windowID = windowID
        self.presenter = presenter
        self.canToggleRemoteFullScreen = spec.canToggleFullScreen
        self.onRefit = onRefit
        self.onFocusChanged = onFocusChanged
        self.onVisibilityChanged = onVisibilityChanged
        self.onToggleRemoteFullScreen = onToggleRemoteFullScreen
        self.onFullScreenStateChanged = onFullScreenStateChanged
        self.onUserClosed = onUserClosed

        let targetSize = Self.clampedInitialSize(width: spec.displayWidth, height: spec.displayHeight)
        let initialRect: NSRect
        if let cgFrame = spec.initialCGFrame, let converted = Self.cgToAppKit(cgFrame) {
            initialRect = converted
        } else {
            let screenVis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let startX = min(screenVis.maxX - targetSize.width, max(screenVis.minX + 40, screenVis.midX - targetSize.width / 2 + cascadeOffset))
            let startY = max(screenVis.minY + 40, min(screenVis.maxY - targetSize.height - 20, screenVis.midY - targetSize.height / 2 - cascadeOffset))
            initialRect = NSRect(x: startX.rounded(), y: startY.rounded(), width: targetSize.width, height: targetSize.height)
        }

        // 使用 `.borderless` 彻底关闭系统标题栏边框（避免与远端窗口自身边缘叠加成黑边），
        // 同时保留 `.resizable` / `.miniaturizable` / `.closable`，原生支持四边八角拖拽调尺寸、缩放、最小化与关闭。
        let style: NSWindow.StyleMask = [.borderless, .closable, .miniaturizable, .resizable]
        let win = ProxyWindow(contentRect: initialRect, styleMask: style, backing: .buffered, defer: false)
        win.allowsUnconstrainedSeamPlacement = spec.unconstrainedSeam == true
        if spec.hiddenUntilPeek == true {
            win.alphaValue = 0
        }
        let titleText = spec.windowTitle.isEmpty ? appName : spec.windowTitle
        self.displayTitle = titleText
        // 代码建的窗口默认在 close() 时自己再 release 一次，ARC 还会再放一次：关窗即崩（2026-12-17 真机）。
        win.isReleasedWhenClosed = false
        win.title = "\(titleText) · \(macName)"
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.acceptsMouseMovedEvents = true
        win.minSize = NSSize(width: 240, height: 180)
        // 壳上没有图标（第一次开、远端没给）时，最小化后的角标是一块空白：不如不画。
        win.dockTile.showsApplicationBadge = FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/.icon.png").path)
        self.window = win

        let view = ProxyCanvasView(presenter: presenter, initialTitle: titleText, strings: strings)
        view.canControl = spec.canControl
        view.isBorrowed = spec.borrowed == true
        if spec.displayWidth > 0, spec.displayHeight > 0 {
            view.seedRemoteWindowSize(CGSize(width: spec.displayWidth, height: spec.displayHeight))
        }
        view.onInput = onInput
        view.onPaste = onPaste
        view.onToggleSound = onToggleSound
        view.onUnlock = onUnlock
        view.onCancelAuthPrompt = onCancelAuthPrompt
        view.onBringBack = onBringBack
        view.onCycleWindows = onCycleWindows
        view.onSeamReturnDrag = onSeamReturnDrag
        view.onClose = { [weak win] in win?.performClose(nil) }
        view.onMinimize = { [weak win] in win?.miniaturize(nil) }
        view.updateBadge(macName: macName, isRDMA: spec.isRDMA, linkGbps: spec.rdmaLinkGbps)
        self.canvasView = view

        super.init()
        view.onZoom = { [weak self, weak win] in
            guard let self else { return }
            // 默认绿灯 `⤢` 语义为切换远端窗口原生全屏；按住 Option 点击（`+`）或老版本被控端回退传统本机 Zoom。
            if !NSEvent.modifierFlags.contains(.option), self.canToggleRemoteFullScreen {
                self.onToggleRemoteFullScreen()
                return
            }
            guard self.fullScreenRestore == nil else { return }
            win?.zoom(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                self?.emitRefitCurrentSize(live: false)
            }
        }
        win.delegate = self
        win.contentView = view
        win.initialFirstResponder = view
        _ = win.makeFirstResponder(view)
        self.syncedContentSize = targetSize

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.emitVisibilityIfChanged() }
        }
    }

    func teardown() {
        fullScreenExit?.cancel()
        fullScreenExit = nil
        if fullScreenRestore != nil {
            fullScreenRestore = nil
            onFullScreenStateChanged()
        }
        canvasView.closePopups()
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        canvasView.stopDisplayLink()
        presenter?.invalidate()
        canvasView.cancelSeamDragIfNeeded()
        canvasView.releasePressedKeys()
    }

    func applyTitle(_ title: String, appName: String, macName: String) {
        let display = title.isEmpty ? appName : title
        self.displayTitle = display
        window.title = "\(display) · \(macName)"
        canvasView.updatePlaceholderTitle(display)
    }

    func updateBadge(macName: String, isRDMA: Bool, linkGbps: Int?) {
        canvasView.updateBadge(macName: macName, isRDMA: isRDMA, linkGbps: linkGbps)
    }

    func applySeamConfig(_ config: WindowProxyWire.SeamConfigDTO) {
        canvasView.applySeamConfig(config)
    }

    func applySeamPlacement(_ dto: WindowProxyWire.SeamPlacementDTO) {
        if let borrowed = dto.borrowed { canvasView.isBorrowed = borrowed }
        guard let appKitRect = Self.cgToAppKit(dto.cgFrame) else { return }
        if let proxyWin = window as? ProxyWindow,
           proxyWin.allowsUnconstrainedSeamPlacement != dto.unconstrained {
            proxyWin.allowsUnconstrainedSeamPlacement = dto.unconstrained
        }
        let previousSynced = syncedContentSize
        syncedContentSize = appKitRect.size
        if dto.hidden {
            if window.alphaValue > 0.01 { window.alphaValue = 0 }
            if window.frame != appKitRect {
                window.setFrame(appKitRect, display: false, animate: false)
            }
            return
        }
        let wasHidden = window.alphaValue < 0.05
        if wasHidden {
            window.setFrame(appKitRect, display: true, animate: false)
            window.alphaValue = 1
            if dto.animateSettle {
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
                _ = window.makeFirstResponder(canvasView)
                canvasView.setWindowActive(true)
                NSApp.activate(ignoringOtherApps: true)
                refitAfterSeamSettleIfNeeded(previousSynced: previousSynced)
            } else {
                window.orderFrontRegardless()
            }
            window.invalidateShadow()
        } else if dto.animateSettle {
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            _ = window.makeFirstResponder(canvasView)
            canvasView.setWindowActive(true)
            NSApp.activate(ignoringOtherApps: true)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().setFrame(appKitRect, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.window.invalidateShadow()
                    self?.refitAfterSeamSettleIfNeeded(previousSynced: previousSynced)
                }
            })
        } else {
            let sizeChanged = abs(window.frame.width - appKitRect.width) >= 0.5
                || abs(window.frame.height - appKitRect.height) >= 0.5
            if sizeChanged {
                window.setFrame(appKitRect, display: true, animate: false)
                window.invalidateShadow()
            } else if window.frame.origin != appKitRect.origin {
                window.setFrameOrigin(appKitRect.origin)
            }
        }
    }

    private func refitAfterSeamSettleIfNeeded(previousSynced: CGSize?) {
        guard fullScreenRestore == nil, window.alphaValue > 0.05, !window.inLiveResize else { return }
        let settled = canvasView.bounds.size
        guard settled.width >= 200, settled.height >= 150 else { return }
        let remote = canvasView.currentRemoteWindowSize
        let differsFromRemote = remote.width > 0 && (abs(settled.width - remote.width) >= 1.0 || abs(settled.height - remote.height) >= 1.0)
        let differsFromPrevious = previousSynced.map {
            abs(settled.width - $0.width) >= 1.0 || abs(settled.height - $0.height) >= 1.0
        } ?? false
        if differsFromRemote || differsFromPrevious {
            emitRefitCurrentSize(live: false)
        }
    }

    static func cgToAppKit(_ cgRect: CGRect) -> NSRect? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height, primaryHeight > 0 else { return nil }
        return NSRect(
            x: cgRect.minX.rounded(),
            y: (primaryHeight - cgRect.maxY).rounded(),
            width: max(160, cgRect.width.rounded()),
            height: max(120, cgRect.height.rounded())
        )
    }

    /// 远端窗口进、出全屏：本机的窗口跟着铺满屏幕（菜单栏、程序坞自动收起）、退出时回到原来的位置大小。
    /// 不用系统的全屏：没有边框的窗口进不去，而且要另开一个桌面、带一秒多的动画。
    func setRemoteFullScreen(_ on: Bool) {
        // 进全屏的过渡里会报来一两个中间值（实测约 0.1 秒）：退出晚一点认，免得窗口来回跳。
        fullScreenExit?.cancel()
        fullScreenExit = nil
        if on {
            applyFullScreen(true)
        } else if fullScreenRestore != nil {
            let work = DispatchWorkItem { [weak self] in self?.applyFullScreen(false) }
            fullScreenExit = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
        }
    }

    private func applyFullScreen(_ on: Bool) {
        guard on != (fullScreenRestore != nil), let screen = window.screen ?? NSScreen.main else { return }
        if on {
            fullScreenRestore = FullScreenRestoreState(
                frame: window.frame,
                styleMask: window.styleMask,
                minSize: window.minSize,
                maxSize: window.maxSize,
                contentMinSize: window.contentMinSize,
                contentMaxSize: window.contentMaxSize
            )
            // 先切换 presentationOptions 与画布全屏态，再移除 `.resizable`、锁死尺寸并 setFrame：
            // 否则无刘海屏上 `constrainFrameRect` 会按尚未收起的顶部菜单栏把窗口下压 24pt，且首帧 layout 会读到旧的全屏标志。
            onFullScreenStateChanged()
            canvasView.setFillsScreen(true)
            var frame = screen.frame
            frame.size.height -= screen.safeAreaInsets.top
            window.styleMask.remove(.resizable)
            window.isMovable = false
            window.minSize = frame.size
            window.maxSize = frame.size
            window.contentMinSize = frame.size
            window.contentMaxSize = frame.size
            window.setFrame(frame, display: true, animate: false)
        } else if let saved = fullScreenRestore {
            fullScreenRestore = nil
            syncedContentSize = nil
            onFullScreenStateChanged()
            canvasView.setFillsScreen(false)
            window.styleMask = saved.styleMask
            window.isMovable = true
            window.minSize = saved.minSize
            window.maxSize = saved.maxSize
            window.contentMinSize = saved.contentMinSize
            window.contentMaxSize = saved.contentMaxSize
            window.setFrame(saved.frame, display: true, animate: false)
        }
        window.hasShadow = !on
        window.invalidateShadow()
    }

    func syncWindowSize(to remote: CGSize) {
        if let proxyWin = window as? ProxyWindow, proxyWin.allowsUnconstrainedSeamPlacement { return }
        guard window.alphaValue > 0.05,
              fullScreenRestore == nil, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
              remote.width >= 160, remote.height >= 120,
              let screen = window.screen ?? NSScreen.main else { return }
        let vis = screen.visibleFrame
        var w = max(240, remote.width.rounded())
        var h = max(180, remote.height.rounded())
        if w > vis.width || h > vis.height {
            let s = min(vis.width / w, vis.height / h)
            w = max(240, (w * s).rounded())
            h = max(180, (h * s).rounded())
        }
        let target = CGSize(width: w, height: h)
        if let prev = syncedContentSize, abs(prev.width - w) < 1.5, abs(prev.height - h) < 1.5 { return }
        syncedContentSize = target
        let cur = window.frame
        let frameSize = window.frameRect(forContentRect: CGRect(origin: .zero, size: target)).size
        var x = cur.minX
        var y = cur.maxY - frameSize.height
        if x + frameSize.width > vis.maxX { x = vis.maxX - frameSize.width }
        if x < vis.minX { x = vis.minX }
        if y < vis.minY { y = vis.minY }
        if y + frameSize.height > vis.maxY { y = vis.maxY - frameSize.height }
        window.setFrame(CGRect(x: x.rounded(), y: y.rounded(), width: frameSize.width, height: frameSize.height),
                        display: true, animate: false)
        window.invalidateShadow()
    }

    private static func clampedInitialSize(width: Double, height: Double) -> CGSize {
        let vis = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var w = width >= 160 ? CGFloat(width).rounded() : 960
        var h = height >= 120 ? CGFloat(height).rounded() : 640
        if w > vis.width || h > vis.height {
            let s = min(vis.width / w, vis.height / h)
            w = max(240, (w * s).rounded())
            h = max(180, (h * s).rounded())
        }
        return CGSize(width: max(240, w), height: max(180, h))
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        hideLocalTrafficLights()
        canvasView.setWindowActive(true)
        canvasView.focusIfAppropriate()
        emitVisibilityIfChanged()
        onFocusChanged(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView.setWindowActive(false)
        canvasView.handleWindowResignedKey()
        canvasView.releasePressedKeys()
        onFocusChanged(false)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        canvasView.updateScreenRefreshRate()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        canvasView.releasePressedKeys()
        emitVisibilityIfChanged()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        hideLocalTrafficLights()
        canvasView.focusIfAppropriate()
        emitVisibilityIfChanged()
    }

    func windowDidResize(_ notification: Notification) {
        hideLocalTrafficLights()
        guard fullScreenRestore == nil, window.inLiveResize else { return }
        // 注意：窗口开启了 `.fullSizeContentView`，必须使用完整内容区 `canvasView.bounds.size`，
        // 绝不能用 `window.contentLayoutRect.size`（它会扣掉 32 pt 标题栏高度，导致远端窗口矮 32 pt 而被纵向拉窄）。
        let size = canvasView.bounds.size
        guard size.width >= 200, size.height >= 150 else { return }
        // 拖拽进行中按 25 ms（~40 Hz）前沿 + 尾沿节流发 `live: true` 零冻结快调，
        // 被控端不阻塞采集与编码，SCStream 下一帧 VSync 直接出实时尺寸；松手再发 `live: false` 做一次 2× 原生精修。
        let now = ContinuousClock.now
        let throttle = Duration.milliseconds(25)
        if lastLiveRefitAt == nil || (now - lastLiveRefitAt!) >= throttle {
            liveResizeTimer?.invalidate()
            liveResizeTimer = nil
            lastLiveRefitAt = now
            emitRefitCurrentSize(live: true)
        } else if liveResizeTimer == nil {
            liveResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveResizeTimer = nil
                    self.lastLiveRefitAt = ContinuousClock.now
                    self.emitRefitCurrentSize(live: true)
                }
            }
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        liveResizeTimer?.invalidate()
        liveResizeTimer = nil
        lastLiveRefitAt = nil
        window.invalidateShadow()
        emitRefitCurrentSize(live: false)
    }

    func windowWillClose(_ notification: Notification) {
        onUserClosed()
    }

    private func hideLocalTrafficLights() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(btn)?.isHidden = true
        }
    }

    private func emitRefitCurrentSize(live: Bool) {
        let size = canvasView.bounds.size
        guard fullScreenRestore == nil, size.width >= 200, size.height >= 150 else { return }
        syncedContentSize = size
        onRefit(size, live)
    }

    private func emitVisibilityIfChanged() {
        let minimized = window.isMiniaturized
        let occluded = !window.occlusionState.contains(.visible)
        let visible = !minimized && !occluded
        let dto = WindowProxyWire.WindowVisibilityDTO(visible: visible, minimized: minimized, occluded: occluded)
        guard dto != lastVisibility else { return }
        lastVisibility = dto
        onVisibilityChanged(dto)
    }
}
