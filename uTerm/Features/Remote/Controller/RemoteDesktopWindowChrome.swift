import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 记录当前处于「独占全屏」的窗口，防止 `RemoteNativeWindowChromeBridge` 在 `didResize` / `didBecomeKey` 时把红绿灯与阴影重新打开。
@MainActor
private enum RemoteExclusiveFullScreenRegistry {
    private static var activeWindowIDs: Set<ObjectIdentifier> = []

    static func mark(_ window: NSWindow, active: Bool) {
        let id = ObjectIdentifier(window)
        if active { activeWindowIDs.insert(id) } else { activeWindowIDs.remove(id) }
    }

    static func isActive(_ window: NSWindow) -> Bool {
        activeWindowIDs.contains(ObjectIdentifier(window))
    }
}

/// 原生无边框窗口模式与经典投屏框模式之间的 `NSWindow` 外观桥接：
/// 保留 `.titled | .resizable | .fullSizeContentView` 以便继续享有原生 8 向缩边、Stage Manager 与窗口平铺，
/// 同时在原生模式下隐藏本机三个红绿灯并置透明底 + 原生阴影，消除双红绿灯与黑边。
struct RemoteNativeWindowChromeBridge: NSViewRepresentable {
    let enabled: Bool

    final class ChromeBridgeView: NSView {
        var enabled = false
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            let nc = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didResizeNotification] {
                observers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
            }
            apply()
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }

        func apply() {
            guard let window else { return }
            // 独占全屏期间由 `RemoteExclusiveFullScreenController` 全权隐藏系统 chrome，这里绝不能把红绿灯或阴影恢复出来。
            guard !RemoteExclusiveFullScreenRegistry.isActive(window) else { return }
            let isFullScreen = window.styleMask.contains(.fullScreen)
            let hideButtons = enabled && !isFullScreen
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(type)?.isHidden = hideButtons
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.hasShadow = true
            if enabled && !isFullScreen {
                window.isOpaque = false
                window.backgroundColor = .clear
            } else {
                window.isOpaque = true
                window.backgroundColor = .black
            }
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }

    func makeNSView(context: Context) -> ChromeBridgeView {
        let view = ChromeBridgeView()
        view.enabled = enabled
        return view
    }

    func updateNSView(_ view: ChromeBridgeView, context: Context) {
        if view.enabled != enabled {
            view.enabled = enabled
            view.apply()
        }
    }
}

/// 窗口顶上那条栏：黑底、可拖动窗口。标题居中（和别的窗口一样），按钮靠右，左边让出红绿灯。
/// 把这扇窗口本身（`NSWindow.appearance`）固定成深色。窗口里的 SwiftUI 已经强制深色，但弹窗（`NSPopover`）、菜单、
/// 悬停提示跟的是窗口的外观：App 用浅色主题时弹窗是浅底，字却是白的，看不清（2026-12-08 用户截图：窗口模式菜单）。
struct RemoteDesktopDarkWindowAppearance: NSViewRepresentable {
    final class PinView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func makeNSView(context: Context) -> PinView { PinView() }
    func updateNSView(_ view: PinView, context: Context) {}
}

/// 监听所在 `NSWindow` 进出全屏，供远程桌面在全屏时自动隐藏 38pt 顶栏以实现真正的 1:1 点对点铺满屏幕。
struct RemoteDesktopFullScreenObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            observedWindow = window
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(enteredFullScreen),
                           name: NSWindow.willEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(enteredFullScreen),
                           name: NSWindow.didEnterFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(exitedFullScreen),
                           name: NSWindow.willExitFullScreenNotification, object: window)
            nc.addObserver(self, selector: #selector(exitedFullScreen),
                           name: NSWindow.didExitFullScreenNotification, object: window)
            onChange?(window.styleMask.contains(.fullScreen))
        }

        private func detach() {
            if let observedWindow {
                NotificationCenter.default.removeObserver(self, name: nil, object: observedWindow)
                self.observedWindow = nil
            }
        }

        @objc private func enteredFullScreen() { onChange?(true) }
        @objc private func exitedFullScreen() { onChange?(false) }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }
}

/// 监听所在 `NSWindow` 成为 / 失去 `keyWindow`，驱动阶段 2 顶部系统菜单栏实时热切。
struct RemoteWindowKeyObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    final class KeyView: NSView {
        var onChange: ((Bool) -> Void)?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else {
                onChange?(false)
                return
            }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(true) }
            })
            observers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onChange?(false) }
            })
            onChange?(window.isKeyWindow)
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.onChange = onChange
    }
}

/// 独占全屏控制器（Parallels / Moonlight 同款机制）：
/// - 避开 macOS 原生 Space 全屏强制 `.autoHideMenuBar` 导致鼠标贴顶弹出本机顶部状态栏的限制；
/// - 彻底隐藏系统标题栏容器（`NSTitlebarContainerView`）、三颗红绿灯、窗口阴影与可拖动行为；
/// - 先切 `window.level = .statusBar` 与 `NSApp.presentationOptions = [.hideMenuBar, .hideDock]` 再设 `screen.frame`，
///   避免 `.titled` 窗口被 AppKit `constrainFrameRect` 卡在本机菜单栏下方；
/// - 点击左上角绿色全屏按钮也直接进入独占全屏；切走焦点 / 失活 / 退出 / 关窗时立刻完整还原，绝不困住用户。
struct RemoteExclusiveFullScreenController: NSViewRepresentable {
    let active: Bool
    let nativeBorderless: Bool
    let onToggleRequested: () -> Void
    let onEscapeAction: (RemoteDesktopKeyboardCapture.EscapeAction) -> Void
    let onForceExit: (Bool) -> Void

    final class ControllerView: NSView {
        var active = false
        var nativeBorderless = false
        var onToggleRequested: (() -> Void)?
        var onEscapeAction: ((RemoteDesktopKeyboardCapture.EscapeAction) -> Void)?
        var onForceExit: ((Bool) -> Void)?
        private weak var managedWindow: NSWindow?
        /// 进入独占全屏修改 `styleMask` 前提前缓存系统 `NSTitlebarContainerView`，
        /// 避免移除 `.closable` 销毁标准按钮后 `standardWindowButton(.closeButton)` 变 nil 导致容器藏不掉。
        private weak var cachedTitlebarContainer: NSView?
        private var savedFrame: NSRect?
        private var savedStyleMask: NSWindow.StyleMask?
        private var savedMinSize: NSSize?
        private var savedMaxSize: NSSize?
        private var savedContentMinSize: NSSize?
        private var savedContentMaxSize: NSSize?
        private var savedMovableByBackground: Bool?
        private weak var originalZoomTarget: AnyObject?
        private var originalZoomAction: Selector?
        private var isLockingScreen = false
        private var enforceScheduled = false
        nonisolated(unsafe) private var isApplied = false
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
        nonisolated(unsafe) private var escapeMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if managedWindow !== window {
                if isApplied { exitExclusive() }
                restoreZoomButton()
                detach()
                managedWindow = window
                attachObservers()
                interceptZoomButton()
            }
            sync()
        }

        private func interceptZoomButton() {
            guard let zoom = managedWindow?.standardWindowButton(.zoomButton) else { return }
            if zoom.target !== self {
                originalZoomTarget = zoom.target
                originalZoomAction = zoom.action
            }
            zoom.target = self
            zoom.action = #selector(zoomButtonClicked)
        }

        private func restoreZoomButton() {
            guard let zoom = managedWindow?.standardWindowButton(.zoomButton), zoom.target === self else { return }
            zoom.target = originalZoomTarget
            zoom.action = originalZoomAction
            originalZoomTarget = nil
            originalZoomAction = nil
        }

        @objc private func zoomButtonClicked() {
            onToggleRequested?()
        }

        private func attachObservers() {
            guard let window else { return }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyPresentationIfNeeded() }
            })
            observers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendPresentation() }
            })
            observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyPresentationIfNeeded() }
            })
            observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendPresentation() }
            })
            observers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.exitExclusive()
                    self?.onForceExit?(true)
                }
            })
            observers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isApplied, let win = self.managedWindow,
                          let screen = win.screen ?? NSScreen.main else { return }
                    self.lockWindowToScreen(win, screen: screen)
                }
            })
            // 独占全屏期间同步守住尺寸与样式：SwiftUI 重绘或 NSHostingView 刷新可能把 contentMaxSize 冲回无限大
            // 或把 `.resizable`/`.closable` 写回 styleMask，这里带防重入锁立即收紧。
            observers.append(nc.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enforceExclusiveLockIfNeeded()
                }
            })
            // 兜底监听：即便未授予辅助功能权限、关闭了系统快捷键透传、或焦点落在工具栏上，
            // `⌃⌥⌘F` / `⌃⌥⌘Esc` 依然能随时切换或退出全屏，绝不困住用户。
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let win = self.managedWindow, event.window === win else { return event }
                let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
                guard let action = RemoteDesktopKeyboardCapture.escapeAction(keyCode: Int64(event.keyCode), flags: flags) else {
                    return event
                }
                if !event.isARepeat {
                    self.onEscapeAction?(action)
                }
                return nil
            }
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }
        }

        func sync() {
            if active && !isApplied {
                enterExclusive()
            } else if !active && isApplied {
                exitExclusive()
            }
        }

        private static func titlebarContainer(in window: NSWindow) -> NSView? {
            var cursor = window.standardWindowButton(.closeButton)?.superview
            while let view = cursor {
                let name = NSStringFromClass(type(of: view))
                if name.contains("TitlebarContainer") { return view }
                cursor = view.superview
            }
            if let fallback = window.standardWindowButton(.closeButton)?.superview {
                return fallback
            }
            // `.closable` 已被移除导致 standardWindowButton 为 nil 时，从窗口根视图（NSThemeFrame）兜底查找。
            var root: NSView? = window.contentView
            while let parent = root?.superview { root = parent }
            return root?.subviews.first { NSStringFromClass(type(of: $0)).contains("TitlebarContainer") }
        }

        private func hideSystemChrome(in window: NSWindow) {
            // 必须在修改 `styleMask` 移除 `.closable` 之前先取到并缓存标题栏容器，
            // 否则移除 `.closable` 会当场销毁三颗标准按钮，后续靠 `closeButton?.superview` 永远找不到容器。
            if let container = Self.titlebarContainer(in: window) {
                cachedTitlebarContainer = container
            }
            cachedTitlebarContainer?.isHidden = true
            // 移除 `.resizable` / `.closable` / `.miniaturizable`（保留 `.titled | .fullSizeContentView` 维持 `canBecomeKey`），
            // 彻底禁用边缘缩边光标与窗口大小调节。
            let lockedMask = window.styleMask.subtracting([.resizable, .closable, .miniaturizable])
            if window.styleMask != lockedMask {
                window.styleMask = lockedMask
            }
            cachedTitlebarContainer?.isHidden = true
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(btn)?.isHidden = true
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.hasShadow = false
            window.isMovable = false
            window.isMovableByWindowBackground = false
            window.isOpaque = true
            window.backgroundColor = .black
        }

        private func lockWindowToScreen(_ window: NSWindow, screen: NSScreen) {
            guard !isLockingScreen else { return }
            isLockingScreen = true
            defer { isLockingScreen = false }
            hideSystemChrome(in: window)
            let size = screen.frame.size
            if window.minSize != size { window.minSize = size }
            if window.maxSize != size { window.maxSize = size }
            if window.contentMinSize != size { window.contentMinSize = size }
            if window.contentMaxSize != size { window.contentMaxSize = size }
            if window.frame != screen.frame {
                window.setFrame(screen.frame, display: true, animate: false)
            }
        }

        /// 独占全屏激活期间，防止 SwiftUI 重绘把 `.resizable` 或 `contentMaxSize` 冲掉。
        func enforceExclusiveLockIfNeeded() {
            guard isApplied, !isLockingScreen, let window = managedWindow else { return }
            if let screen = window.screen ?? NSScreen.main {
                lockWindowToScreen(window, screen: screen)
            } else {
                hideSystemChrome(in: window)
            }
        }

        /// 合并排一次当前事务结束后的兜底锁定，拦截 SwiftUI `updateNSView` 之后宿主对窗口尺寸约束的异步回写。
        func scheduleExclusiveEnforcement() {
            guard isApplied, !enforceScheduled else { return }
            enforceScheduled = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.enforceScheduled = false
                    self.enforceExclusiveLockIfNeeded()
                }
            }
        }

        private func restoreSystemChrome(in window: NSWindow) {
            if let savedStyleMask, window.styleMask != savedStyleMask {
                window.styleMask = savedStyleMask
            }
            if let savedMinSize { window.minSize = savedMinSize }
            if let savedMaxSize { window.maxSize = savedMaxSize }
            if let savedContentMinSize { window.contentMinSize = savedContentMinSize }
            if let savedContentMaxSize { window.contentMaxSize = savedContentMaxSize }
            cachedTitlebarContainer?.isHidden = false
            Self.titlebarContainer(in: window)?.isHidden = false
            cachedTitlebarContainer = nil
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(btn)?.isHidden = nativeBorderless
            }
            window.isMovable = true
            if let savedMovableByBackground {
                window.isMovableByWindowBackground = savedMovableByBackground
            }
            window.hasShadow = true
            window.isOpaque = !nativeBorderless
            window.backgroundColor = nativeBorderless ? .clear : .black
            // styleMask 还原后 AppKit 会新建三颗标准红绿灯实例：立即通知 WorkspaceWindowChrome 重绑观察者并按 38pt 居中，
            // 同时重新接管绿色全屏按钮指向独占全屏切换。
            NotificationCenter.default.post(name: .workspaceWindowChromeNeedsRebind, object: window)
            interceptZoomButton()
        }

        private func enterExclusive() {
            guard let window = managedWindow, let screen = window.screen ?? NSScreen.main else { return }
            savedFrame = window.frame
            savedStyleMask = window.styleMask
            savedMinSize = window.minSize
            savedMaxSize = window.maxSize
            savedContentMinSize = window.contentMinSize
            savedContentMaxSize = window.contentMaxSize
            savedMovableByBackground = window.isMovableByWindowBackground
            isApplied = true
            RemoteExclusiveFullScreenRegistry.mark(window, active: true)
            // 先隐藏系统菜单栏与程序坞并抬高窗口层级，再锁尺寸并铺满 screen.frame，防止被 constrainFrameRect 卡在菜单栏下方。
            applyPresentationIfNeeded()
            lockWindowToScreen(window, screen: screen)
            DispatchQueue.main.async { [weak self, weak window] in
                MainActor.assumeIsolated {
                    guard let self, self.isApplied, let window,
                          let screen = window.screen ?? NSScreen.main else { return }
                    self.lockWindowToScreen(window, screen: screen)
                }
            }
        }

        private func applyPresentationIfNeeded() {
            guard isApplied, let window = managedWindow, NSApp.isActive, window.isKeyWindow else { return }
            window.level = .statusBar
            NSApp.presentationOptions = [.hideMenuBar, .hideDock]
            if let screen = window.screen ?? NSScreen.main {
                lockWindowToScreen(window, screen: screen)
            } else {
                hideSystemChrome(in: window)
            }
        }

        private func suspendPresentation() {
            guard isApplied, let window = managedWindow else { return }
            window.level = .normal
            if NSApp.presentationOptions.contains(.hideMenuBar) || NSApp.presentationOptions.contains(.hideDock) {
                NSApp.presentationOptions = []
            }
        }

        private func exitExclusive() {
            guard isApplied else { return }
            isApplied = false
            if NSApp.presentationOptions.contains(.hideMenuBar) || NSApp.presentationOptions.contains(.hideDock) {
                NSApp.presentationOptions = []
            }
            if let window = managedWindow {
                RemoteExclusiveFullScreenRegistry.mark(window, active: false)
                window.level = .normal
                restoreSystemChrome(in: window)
                if let savedFrame {
                    window.setFrame(savedFrame, display: true, animate: false)
                }
            }
            savedFrame = nil
            savedStyleMask = nil
            savedMinSize = nil
            savedMaxSize = nil
            savedContentMinSize = nil
            savedContentMaxSize = nil
            savedMovableByBackground = nil
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            let wasApplied = isApplied
            if wasApplied {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if NSApp.presentationOptions.contains(.hideMenuBar) || NSApp.presentationOptions.contains(.hideDock) {
                            NSApp.presentationOptions = []
                        }
                    }
                }
            }
        }
    }

    func makeNSView(context: Context) -> ControllerView {
        let view = ControllerView()
        view.active = active
        view.nativeBorderless = nativeBorderless
        view.onToggleRequested = onToggleRequested
        view.onEscapeAction = onEscapeAction
        view.onForceExit = onForceExit
        return view
    }

    func updateNSView(_ view: ControllerView, context: Context) {
        view.nativeBorderless = nativeBorderless
        view.onToggleRequested = onToggleRequested
        view.onEscapeAction = onEscapeAction
        view.onForceExit = onForceExit
        if view.active != active {
            view.active = active
            view.sync()
        } else if active {
            view.enforceExclusiveLockIfNeeded()
            view.scheduleExclusiveEnforcement()
        }
    }
}

/// 顶栏的排版：标题居中，按钮靠右。窗口窄、按钮多（竖着的 iOS 虚拟机）时居中的标题会和按钮叠在一起，
