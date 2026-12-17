import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 远程 Mac 屏幕窗口的身份：`windowID == nil && !virtualDisplay` 为整屏（一台 Mac 最多一个）；
/// `windowID != nil` 为独立投射的单窗口；`virtualDisplay == true` 为独立虚拟扩展屏窗口。
nonisolated struct RemoteDesktopWindowID: Codable, Hashable, Sendable {
    /// `RemoteMacDirectory.Mac.id`。
    let macID: String
    /// 非 nil 时该窗口独立投射远端这个窗口。
    var windowID: UInt32? = nil
    /// true 时该窗口以独立 2× HiDPI 虚拟扩展屏模式打开。
    var virtualDisplay: Bool = false

    init(macID: String, windowID: UInt32? = nil, virtualDisplay: Bool = false) {
        self.macID = macID
        self.windowID = windowID
        self.virtualDisplay = virtualDisplay && windowID == nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macID = try c.decode(String.self, forKey: .macID)
        windowID = try c.decodeIfPresent(UInt32.self, forKey: .windowID)
        virtualDisplay = (try c.decodeIfPresent(Bool.self, forKey: .virtualDisplay) ?? false) && windowID == nil
    }
}

/// 屏幕窗口的状态：连那台 Mac（与它的终端窗口共用一条连接），连上后开一路画面。
@MainActor
@Observable
final class RemoteDesktopWindowModel {
    let client: RemoteMacClient
    let session: RemoteDesktopSession
    /// 是否是以独立单窗口模式打开（从窗口选择器弹出独立窗口）。
    let isStandaloneWindow: Bool
    /// 是否是以独立虚拟扩展屏模式打开。
    let isStandaloneVirtualDisplay: Bool
    @ObservationIgnored private var closed = false

    init(client: RemoteMacClient, session: RemoteDesktopSession? = nil,
         virtualDisplay: Bool = false,
         windowID: UInt32? = nil, windowFit: CGSize? = nil,
         windowKeepFront: Bool = false, windowIndependentInput: Bool = true) {
        self.client = client
        self.isStandaloneWindow = windowID != nil
        self.isStandaloneVirtualDisplay = virtualDisplay && windowID == nil
        let size = Self.requestedPixels()
        let maxFPS = NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        self.session = session ?? RemoteDesktopSession(
            client: client, maxWidth: size.width, maxHeight: size.height,
            pointScale: size.scale, maxFrameRate: maxFPS,
            virtualDisplay: virtualDisplay,
            windowID: windowID, windowFit: windowFit,
            windowKeepFront: windowKeepFront, windowIndependentInput: windowIndependentInput,
            autoRestoreAudio: windowID == nil && !virtualDisplay, cursorImages: true)
    }

    /// 连上（第一次时在那台 Mac 上核对配对数字），再开流。已经在放就什么也不做。
    func start() async {
        closed = false
        // 外部画面源的会话没有要连的 Mac（`client` 只是个名字），直接开流。
        if !session.isExternal { await client.connect() }
        await startStreamIfConnected()
    }

    /// 连接状态变了（核对完配对、断线重连上）：还没在放就开流。
    func startStreamIfConnected() async {
        guard !closed, session.isExternal || client.state == .connected else { return }
        switch session.state {
        case .idle, .failed, .ended: await session.start()
        case .connecting, .streaming, .reconnecting, .unsupported: break
        }
    }

    /// 旁观时点了「接管」（`RemoteDesktopWatchRouter.tookOver`）。
    @ObservationIgnored var onTakeOver: (() -> Void)?

    /// 旁观（「允许并观看」开的窗口）时点了「接管」：变成普通的远程桌面，之后授权结束也不关这扇窗口。
    func takeOver() async {
        guard session.watchOnly else { return }
        onTakeOver?()
        await session.takeOver()
    }

    /// 别的设备正看着那台 Mac，人还是要旁观：把它挤掉。
    func watchAnyway() async {
        guard session.watchOnly, !closed else { return }
        await session.watchAnyway()
    }

    /// 关窗口：停掉这一路画面（那台 Mac 停止采集，帘幕随之撤掉）。连接由目录按窗口计数决定断不断。
    func close() {
        closed = true
        session.stop()
    }

    /// 要多大的画面：按本机最大那块屏幕的像素（见 `RemoteDesktopSession.requestedSize`）。那台 Mac 会按自己
    /// 显示器的比例套进这个框里；它没接显示器时按这些像素除以 `scale` 的点数建虚拟屏（和这块屏一样大）。
    /// `scale` 取像素最多的那块屏的。
    static func requestedPixels(screens: [NSScreen] = NSScreen.screens) -> (width: Int, height: Int, scale: Double) {
        requestedPixels(screens: screens.map { (size: $0.frame.size, scale: $0.backingScaleFactor) })
    }

    static func requestedPixels(screens: [(size: CGSize, scale: CGFloat)]) -> (width: Int, height: Int, scale: Double) {
        var long = 0, short = 0, scale = 2.0
        for screen in screens {
            let w = Int(screen.size.width * screen.scale), h = Int(screen.size.height * screen.scale)
            if max(w, h) > long { scale = Double(screen.scale) }
            long = max(long, max(w, h))
            short = max(short, min(w, h))
        }
        let size = RemoteDesktopSession.requestedSize(longPixels: long, shortPixels: short)
        return (size.width, size.height, scale)
    }
}

/// 一台远程 Mac 的屏幕窗口：整窗黑底，顶上一条细栏（居中是名字与状态点，右边是声音、读数、帘幕、全屏），
/// 下面全是画面，和手机上的远程桌面一样。画面上按状态盖遮罩（连接中 / 核对配对 / 失败 / 锁屏…）。
struct RemoteDesktopWindowView: View {
    let windowID: RemoteDesktopWindowID?

    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var model: RemoteDesktopWindowModel?
    @State private var missing = false
    /// 在 `RemoteDesktopWatchRouter` 登记时拿到的令牌（关窗口时交回）。
    @State private var watchToken: UUID?
    @AppStorage(DefaultsKey.remoteDesktopNativeWindowMode) private var nativeWindowModePref = true

    private var usesNativeWindowChrome: Bool {
        windowID?.windowID != nil && nativeWindowModePref
    }

    var body: some View {
        Group {
            if let model {
                RemoteDesktopContent(model: model, macID: windowID?.macID,
                                     nativeWindowMode: usesNativeWindowChrome,
                                     onToggleNativeMode: { nativeWindowModePref.toggle() },
                                     onDismissWindow: { dismiss() },
                                     onDiagnose: windowID.map { id in
                    { openWindow(value: RemoteDiagnosticsWindowID(macID: id.macID)) }
                })
            } else {
                RemoteDesktopEmptyWindow(title: missing ? String(localized: "找不到这台 Mac") : "",
                                         message: missing ? String(localized: "它可能已被忘记。在「我的 Mac」里重新配对。") : nil)
            }
        }
        .remoteDesktopWindowChrome(
            title: windowTitle,
            minWidth: usesNativeWindowChrome ? RemoteNativeWindowGeometry.minimumContentSize.width : 640,
            minHeight: usesNativeWindowChrome ? RemoteNativeWindowGeometry.minimumContentSize.height : 420,
            nativeBorderless: usesNativeWindowChrome
        )
        .task { await start() }
        .onDisappear {
            if let windowID, let watchToken {
                RemoteDesktopWatchRouter.shared.windowClosed(macID: windowID.macID, token: watchToken)
                self.watchToken = nil
            }
            guard let model else { return }
            model.close()
            if let windowID { directory.releaseClient(macID: windowID.macID) }
        }
    }

    private var windowTitle: String {
        guard let model else { return String(localized: "屏幕") }
        if model.isStandaloneWindow, let title = model.session.info?.windowTitle, !title.isEmpty {
            return "\(title) · \(model.client.macName)"
        }
        if model.isStandaloneVirtualDisplay || model.session.isVirtualDisplay {
            return String(localized: "\(model.client.macName) 的虚拟扩展屏")
        }
        return model.session.watchOnly
            ? String(localized: "\(model.client.macName) 的屏幕（旁观）")
            : String(localized: "\(model.client.macName) 的屏幕")
    }

    private func start() async {
        guard let windowID else {
            dismiss()
            return
        }
        guard model == nil else { return }
        if !directory.isActivated { directory.activate() }
        guard let mac = directory.mac(id: windowID.macID) else {
            missing = true
            return
        }
        let acquired = directory.acquireClient(for: mac)
        if let targetWindowID = windowID.windowID {
            let defaults = UserDefaults.standard
            let keepFront = defaults.bool(forKey: DefaultsKey.remoteDesktopWindowKeepFront)
            let independent = defaults.object(forKey: DefaultsKey.remoteDesktopWindowIndependentInput) as? Bool ?? true
            let model = RemoteDesktopWindowModel(client: acquired, windowID: targetWindowID,
                                                 windowKeepFront: keepFront, windowIndependentInput: independent)
            self.model = model
            await model.start()
        } else if windowID.virtualDisplay {
            let model = RemoteDesktopWindowModel(client: acquired, virtualDisplay: true)
            self.model = model
            await model.start()
        } else {
            // 授权面板上点「允许并观看」开的：从旁观起步；授权结束时由 router 关掉（还在旁观的话）。
            let dismiss = self.dismiss
            let registered = RemoteDesktopWatchRouter.shared.windowOpened(macID: windowID.macID) { dismiss() }
            watchToken = registered.token
            let model = RemoteDesktopWindowModel(client: acquired)
            model.session.setWatchOnly(registered.watching)
            model.onTakeOver = { RemoteDesktopWatchRouter.shared.tookOver(macID: windowID.macID) }
            self.model = model
            await model.start()
        }
    }
}

/// 还没有画面可放时的整扇窗口（找不到要看的那台、打不开）：顶栏上一个标题，黑底上一句说明。
struct RemoteDesktopEmptyWindow: View {
    let title: String
    var message: String?

    var body: some View {
        VStack(spacing: 0) {
            RemoteDesktopTitleBar { Text(verbatim: title).foregroundStyle(.white.opacity(0.9)) }
            Color.black.overlay {
                if let message {
                    Text(verbatim: message)
                        .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .padding(24)
                }
            }
        }
    }
}

extension View {
    /// 屏幕窗口的外框：整窗黑底、固定深色、内容顶到标题栏里、⌘W 只关这扇窗口。
    /// `nativeBorderless` 为 true 时隐藏本机红绿灯与背景黑底，让远端独立 App 窗口以 1:1 原生圆角窗口直接长在本机桌面上。
    func remoteDesktopWindowChrome(title: String, minWidth: CGFloat = 640, minHeight: CGFloat = 420,
                                   nativeBorderless: Bool = false) -> some View {
        ignoresSafeArea(.container, edges: .top)
            .background(nativeBorderless ? Color.clear : Color.black)
            .environment(\.colorScheme, .dark)
            .background { RemoteDesktopDarkWindowAppearance() }
            .background { WorkspaceWindowChrome(serverName: "", background: nativeBorderless ? .clear : .black) }
            .background { RemoteNativeWindowChromeBridge(enabled: nativeBorderless) }
            .background { WindowTitleBinding(title: title) }
            // ⌘W 关这扇窗口，不发给那台 Mac（本机窗口的监听比画布先拿到按键）。
            .background { WorkspaceCloseShortcutInstaller { window in window.performClose(nil) } }
            .frame(minWidth: minWidth, minHeight: minHeight)
    }
}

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
private struct RemoteNativeWindowChromeBridge: NSViewRepresentable {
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
private struct RemoteDesktopFullScreenObserver: NSViewRepresentable {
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
private struct RemoteWindowKeyObserver: NSViewRepresentable {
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
private struct RemoteExclusiveFullScreenController: NSViewRepresentable {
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
        private var savedFrame: NSRect?
        private var savedStyleMask: NSWindow.StyleMask?
        private var savedMinSize: NSSize?
        private var savedMaxSize: NSSize?
        private var savedContentMinSize: NSSize?
        private var savedContentMaxSize: NSSize?
        private var savedMovableByBackground: Bool?
        private weak var originalZoomTarget: AnyObject?
        private var originalZoomAction: Selector?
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
            return window.standardWindowButton(.closeButton)?.superview
        }

        private func hideSystemChrome(in window: NSWindow) {
            // 移除 `.resizable` / `.closable` / `.miniaturizable`（保留 `.titled | .fullSizeContentView` 维持 `canBecomeKey`），
            // 彻底禁用边缘缩边光标与窗口大小调节。
            let lockedMask = window.styleMask.subtracting([.resizable, .closable, .miniaturizable])
            if window.styleMask != lockedMask {
                window.styleMask = lockedMask
            }
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(btn)?.isHidden = true
            }
            Self.titlebarContainer(in: window)?.isHidden = true
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.hasShadow = false
            window.isMovable = false
            window.isMovableByWindowBackground = false
            window.isOpaque = true
            window.backgroundColor = .black
        }

        private func lockWindowToScreen(_ window: NSWindow, screen: NSScreen) {
            hideSystemChrome(in: window)
            let size = screen.frame.size
            window.minSize = size
            window.maxSize = size
            window.contentMinSize = size
            window.contentMaxSize = size
            if window.frame != screen.frame {
                window.setFrame(screen.frame, display: true, animate: false)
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
            Self.titlebarContainer(in: window)?.isHidden = false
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
            // styleMask 还原后确保绿色全屏按钮依然指向独占全屏切换。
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
        }
    }
}

/// 顶栏的排版：标题居中，按钮靠右。窗口窄、按钮多（竖着的 iOS 虚拟机）时居中的标题会和按钮叠在一起，
/// 这时标题改成跟在红绿灯后面，放不下就截断。
private struct RemoteDesktopTitleBar<Title: View, Trailing: View>: View {
    @ViewBuilder var title: () -> Title
    @ViewBuilder var trailing: () -> Trailing

    @State private var trailingWidth: CGFloat = 0

    /// 标题居中时两边各让出多少：至少让开红绿灯，按钮比它宽就让开按钮。
    private var sideInset: CGFloat { max(Self.trafficLights, trailingWidth + 16) }

    private static var trafficLights: CGFloat { 120 }
    /// 居中的标题至少要有这么宽才居中，不然只剩一两个字。
    nonisolated static func centersTitle(barWidth: CGFloat, sideInset: CGFloat) -> Bool {
        barWidth - sideInset * 2 >= 140
    }

    var body: some View {
        GeometryReader { proxy in
            let centered = Self.centersTitle(barWidth: proxy.size.width, sideInset: sideInset)
            ZStack {
                if centered {
                    title()
                        .padding(.horizontal, sideInset)
                }
                HStack(spacing: 6) {
                    if !centered {
                        title()
                            .padding(.leading, 78)
                            .layoutPriority(-1)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 6) { trailing() }
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trailingWidth = $0 }
                }
                .padding(.trailing, 10)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(height: 38)
        .frame(maxWidth: .infinity)
        .background { WindowDragHandle(fill: .black) }
    }
}

extension RemoteDesktopTitleBar where Trailing == EmptyView {
    init(@ViewBuilder title: @escaping () -> Title) {
        self.init(title: title) { EmptyView() }
    }
}

struct RemoteDesktopContent: View {
    @Bindable var model: RemoteDesktopWindowModel
    /// 所属 Mac ID：多窗口模式下用于从窗口选择器新开独立窗口。
    var macID: String? = nil
    /// 原生无边框 1:1 窗口模式（仅独立单窗口启用）。
    var nativeWindowMode = false
    var onToggleNativeMode: (() -> Void)? = nil
    var onDismissWindow: (() -> Void)? = nil
    /// 连不上时给的「网络诊断」入口；nil 不显示。
    var onDiagnose: (() -> Void)?

    @Environment(\.openWindow) private var openWindow
    /// 配对 Mac 的目录（仅 `RemoteDesktopWindowView` 注入，用于「以独立 App 投射」）；
    /// `ProviderViewerWindow` 复用本视图时不注入它，必须按可选值读取，否则挂载即崩。
    @Environment(RemoteMacDirectory.self) private var directory: RemoteMacDirectory?
    @AppStorage(DefaultsKey.remoteDesktopIndependentDockApp) private var independentDockAppPref = true

    @State private var note: String?
    @State private var noteTask: Task<Void, Never>?
    @State private var showStats = false
    @AppStorage(DefaultsKey.remoteDesktopStatsExpanded) private var statsExpanded = false
    @State private var isFullScreen = false
    @State private var isExclusiveFullScreen = false
    @State private var fullScreenBarVisible = false
    @State private var fullScreenRevealTask: Task<Void, Never>?
    @State private var fullScreenHideTask: Task<Void, Never>?
    @State private var nativePillVisible = false
    @State private var nativePillHideTask: Task<Void, Never>?
    @State private var isWindowKey = false
    @AppStorage(DefaultsKey.remoteDesktopSendSystemShortcuts) private var sendSystemShortcuts = true
    @AppStorage(DefaultsKey.remoteDesktopFitWindow) private var fitsWindow = false
    @AppStorage(DefaultsKey.remoteDesktopWindowKeepFront) private var keepsWindowFront = false
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentWindowInput = true
    @State private var canvasSize = CGSize.zero
    @State private var refitTask: Task<Void, Never>?
    @State private var password = ""
    @State private var unlocking = false
    @State private var unlockError: String?
    /// 替那台 Mac 的验证框填的密码（不保存）、在途、失败原因。
    @State private var authPassword = ""
    @State private var authWorking = false
    @State private var authError: String?
    /// 「只看一个窗口」的弹层和它的内容。
    @State private var pickingWindow = false
    @State private var windowChoices: [RemoteDesktopWindowSummary] = []
    @State private var windowNote: String?
    @State private var loadingWindows = false
    @State private var windowQuery = ""
    @State private var windowListHeight: CGFloat = 0
    @State private var windowIcons = RemoteDesktopWindowIcons()
    /// 弹层里换到「窗口选项」那一页（点齿轮进、点返回出）。
    @State private var showingWindowOptions = false
    /// 「打开 App」面板；nil = 没开着。
    @State private var appLauncher: RemoteAppLauncher?
    @State private var appLaunchTask: Task<Void, Never>?
    /// 面板收起时把键盘焦点还给画布，接着打字就进那台 Mac。
    @State private var canvasFocusToken = 0
    /// 放大镜：点一下换一档（画布自己记倍数，这里只留着给按钮高亮）。
    @State private var zoomStepToken = 0
    @State private var zoomLevel: CGFloat = 1

    private var session: RemoteDesktopSession { model.session }
    private var client: RemoteMacClient { model.client }

    private var isAnyFullScreen: Bool {
        isFullScreen || isExclusiveFullScreen
    }

    private var showsFullScreenBar: Bool {
        fullScreenBarVisible || pickingWindow || appLauncher != nil || session.state != .streaming
    }

    private var showsNativeHoverPill: Bool {
        nativePillVisible || session.state != .streaming
    }

    private var hidesFixedTitleBar: Bool {
        isAnyFullScreen || (model.isStandaloneWindow && nativeWindowMode)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ZStack {
                RemoteDesktopMacCanvas(
                    session: session,
                    displaySize: session.info.map { CGSize(width: $0.displayWidth, height: $0.displayHeight) },
                    contentFraction: session.contentFraction,
                    contentOrigin: session.contentOrigin,
                    onPasteNote: { show($0) },
                    sendSystemShortcuts: sendSystemShortcuts,
                    onShortcutCaptureFailed: {
                        show(String(localized: "发送 ⌘Tab 等系统快捷键，需在「系统设置 › 隐私与安全性 › 辅助功能」中允许 uTerm。"),
                             seconds: 6)
                    },
                    onEscapeAction: { handleEscapeAction($0) },
                    zoomStepToken: zoomStepToken,
                    focusToken: canvasFocusToken,
                    onZoomChanged: { zoomLevel = $0 },
                    nativeWindowMode: model.isStandaloneWindow && nativeWindowMode && !isAnyFullScreen,
                    isExclusiveFullScreen: isExclusiveFullScreen,
                    onNativeWindowResize: { newSize in
                        Task { await session.refitWindow(to: newSize, allowInitialFit: true) }
                    })
                stateOverlay
                lockOverlay
                authPromptOverlay
                appLauncherOverlay
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                canvasSize = size
                if !(model.isStandaloneWindow && nativeWindowMode) {
                    scheduleWindowRefit(size)
                }
            }
            .overlay(alignment: .top) { toast }
            .overlay { statsHUD }
            .padding(.top, hidesFixedTitleBar ? 0 : 38)
            .clipShape(RoundedRectangle(cornerRadius: (model.isStandaloneWindow && nativeWindowMode && !isAnyFullScreen) ? 10 : 0,
                                          style: .continuous))
            .overlay {
                if model.isStandaloneWindow && nativeWindowMode && !isAnyFullScreen {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }

            if model.isStandaloneWindow && nativeWindowMode && !isAnyFullScreen {
                if showsNativeHoverPill {
                    nativeHoverPill
                        .padding(.top, 6)
                        .onHover { hovering in
                            if hovering { revealNativePill() } else { scheduleHideNativePill() }
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    // 顶部居中极窄热区（避开左上角远端红绿灯与右上角按钮），鼠标滑到顶部才浮出控制药丸。
                    Color.clear
                        .frame(width: 240, height: 6)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering { revealNativePill() }
                        }
                }
            } else if isAnyFullScreen {
                // 全屏模式：仅在顶部正中留一个极窄悬停拉手（避开远端左上角菜单与右上角状态栏图标），
                // 悬停停留 220 ms 或点按才浮出居中紧凑控制胶囊，绝不遮挡远端菜单栏。
                if showsFullScreenBar {
                    fullScreenFloatingBar
                        .padding(.top, 8)
                        .onHover { hovering in
                            if hovering { revealFullScreenBarImmediately() } else { scheduleHideFullScreenBar() }
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    fullScreenTopPullTab
                        .onHover { hovering in
                            if hovering { scheduleRevealFullScreenBar() } else { cancelPendingRevealFullScreenBar() }
                        }
                        .onTapGesture { revealFullScreenBarImmediately() }
                }
            } else {
                RemoteDesktopTitleBar { title } trailing: { buttons }
            }
        }
        .background {
            RemoteDesktopFullScreenObserver { fullScreen in
                isFullScreen = fullScreen
                if fullScreen && isExclusiveFullScreen {
                    isExclusiveFullScreen = false
                }
                if !isAnyFullScreen {
                    resetFullScreenBarTasks()
                }
            }
        }
        .background {
            RemoteExclusiveFullScreenController(
                active: isExclusiveFullScreen,
                nativeBorderless: model.isStandaloneWindow && nativeWindowMode,
                onToggleRequested: { toggleFullScreen() },
                onEscapeAction: { handleEscapeAction($0) },
                onForceExit: { exited in
                    if exited { isExclusiveFullScreen = false }
                }
            )
        }
        .background {
            RemoteWindowKeyObserver { key in
                isWindowKey = key
                syncRemoteMenuBar()
            }
        }
        .animation(.easeOut(duration: 0.16), value: showsFullScreenBar)
        .animation(.easeOut(duration: 0.16), value: showsNativeHoverPill)
        .onAppear {
            session.onClipboard = { content in show(RemoteDesktopMacPasteSource.receive(content)) }
            session.onNote = { show($0, seconds: 6) }
            let ownerID = ObjectIdentifier(session)
            session.onMenuSubmenuUpdate = { path, items in
                RemoteMenuBarSwitcher.shared.applySubmenuUpdate(ownerID: ownerID, path: path, items: items)
            }
        }
        .onDisappear {
            resetFullScreenBarTasks()
            nativePillHideTask?.cancel()
            nativePillHideTask = nil
            isExclusiveFullScreen = false
            session.onMenuSubmenuUpdate = nil
            RemoteMenuBarSwitcher.shared.deactivate(ownerID: ObjectIdentifier(session))
        }
        .onChange(of: session.state) { _, _ in syncRemoteMenuBar() }
        .onChange(of: session.menuSnapshot) { _, _ in applyMirroredMenuIfKey() }
        .onChange(of: client.state) { _, _ in Task { await model.startStreamIfConnected() } }
        .onChange(of: session.audioState) { _, state in
            // 那台 Mac 上没开、采集停了、本机输出设备没了：按钮已经复位，这里说一声为什么。
            if case .unavailable(let reason) = state { show(reason, seconds: 4) }
        }
    }

    private func toggleFullScreen() {
        if isFullScreen {
            NSApp.keyWindow?.toggleFullScreen(nil)
        } else {
            let entering = !isExclusiveFullScreen
            isExclusiveFullScreen = entering
            if entering {
                show(String(localized: "独占全屏 · 按 ⌃⌥⌘F 退出，鼠标移至顶边居中呼出控制栏"), seconds: 3.2)
            } else {
                resetFullScreenBarTasks()
            }
        }
    }

    private func handleEscapeAction(_ action: RemoteDesktopKeyboardCapture.EscapeAction) {
        switch action {
        case .toggleFullScreen:
            toggleFullScreen()
        case .releaseInput:
            if isExclusiveFullScreen {
                isExclusiveFullScreen = false
                resetFullScreenBarTasks()
            } else if isFullScreen {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }
            show(String(localized: "已释放键盘捕获 · 快捷键已交回本机"), seconds: 2.5)
        }
    }

    private func resetFullScreenBarTasks() {
        fullScreenRevealTask?.cancel()
        fullScreenRevealTask = nil
        fullScreenHideTask?.cancel()
        fullScreenHideTask = nil
        fullScreenBarVisible = false
    }

    private func scheduleRevealFullScreenBar() {
        fullScreenHideTask?.cancel()
        fullScreenHideTask = nil
        guard !fullScreenBarVisible, fullScreenRevealTask == nil else { return }
        fullScreenRevealTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            fullScreenRevealTask = nil
            fullScreenBarVisible = true
        }
    }

    private func cancelPendingRevealFullScreenBar() {
        fullScreenRevealTask?.cancel()
        fullScreenRevealTask = nil
    }

    private func revealFullScreenBarImmediately() {
        fullScreenRevealTask?.cancel()
        fullScreenRevealTask = nil
        fullScreenHideTask?.cancel()
        fullScreenHideTask = nil
        if !fullScreenBarVisible { fullScreenBarVisible = true }
    }

    private func scheduleHideFullScreenBar() {
        fullScreenRevealTask?.cancel()
        fullScreenRevealTask = nil
        fullScreenHideTask?.cancel()
        fullScreenHideTask = Task {
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            fullScreenBarVisible = false
        }
    }

    /// 全屏顶部正中极窄拉手（68×6pt，落在远端左右菜单栏之间的空白区，快速扫过不误触）。
    private var fullScreenTopPullTab: some View {
        ZStack(alignment: .top) {
            Color.clear.frame(width: 72, height: 8)
            Capsule()
                .fill(Color.white.opacity(0.28))
                .frame(width: 44, height: 3.5)
                .padding(.top, 2)
        }
        .contentShape(Rectangle())
    }

    /// 全屏居中紧凑悬浮控制胶囊：不占满顶边宽度，绝不遮盖远端菜单栏与状态图标。
    private var fullScreenFloatingBar: some View {
        HStack(spacing: 8) {
            title
            Rectangle().fill(Color.white.opacity(0.16)).frame(width: 0.5, height: 14)
            buttons
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background {
            Capsule()
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.90)))
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.50), radius: 14, y: 6)
        }
        .fixedSize()
    }

    private func revealNativePill() {
        nativePillHideTask?.cancel()
        nativePillHideTask = nil
        if !nativePillVisible { nativePillVisible = true }
    }

    private func scheduleHideNativePill() {
        nativePillHideTask?.cancel()
        nativePillHideTask = Task {
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            nativePillVisible = false
        }
    }

    private func syncRemoteMenuBar() {
        let ownerID = ObjectIdentifier(session)
        guard model.isStandaloneWindow, isWindowKey, session.state == .streaming, session.supportsWindowMenu else {
            RemoteMenuBarSwitcher.shared.deactivate(ownerID: ownerID)
            return
        }
        session.requestWindowMenu(path: nil)
        applyMirroredMenuIfKey()
    }

    private func applyMirroredMenuIfKey() {
        let ownerID = ObjectIdentifier(session)
        guard model.isStandaloneWindow, isWindowKey, session.state == .streaming,
              let snapshot = session.menuSnapshot else { return }
        var extras: [RemoteMenuBarSwitcher.ExtraAction] = [
            .init(title: showStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率")) {
                showStats.toggle()
            }
        ]
        if let onToggleNativeMode {
            extras.append(.init(title: nativeWindowMode ? String(localized: "切换为经典投屏框") : String(localized: "切换为无边框原生窗口")) {
                onToggleNativeMode()
            })
        }
        if let macID, let wid = session.windowID, directory != nil {
            extras.append(.init(title: String(localized: "以独立 App 投射（Dock / ⌘Tab）")) {
                promoteToIndependentDockApp(macID: macID, windowID: wid)
            })
        }
        if let onDismissWindow {
            extras.append(.init(title: String(localized: "关闭投影窗口")) {
                onDismissWindow()
            })
        }
        RemoteMenuBarSwitcher.shared.activate(
            ownerID: ownerID,
            snapshot: snapshot,
            macName: client.macName,
            extraAppActions: extras,
            onRequestSubmenu: { [session] path in session.requestWindowMenu(path: path) },
            onInvoke: { [session] path, title in session.invokeWindowMenu(path: path, expectedTitle: title) }
        )
    }

    /// 原生无边框窗口顶部悬停微胶囊：平时完全隐身，鼠标划到顶边才浮出，提供拖拽、RDMA 状态、性能 HUD 与切回投屏框。
    private var nativeHoverPill: some View {
        HStack(spacing: 6) {
            Circle().fill(statusDot).frame(width: 6, height: 6)
            Text(verbatim: client.macName)
                .font(UD.font(11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            if session.state == .streaming, session.isUsingRDMA {
                HStack(spacing: 3) {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(UD.success)
                    Text(verbatim: client.rdmaLinkGbps.map { "\($0)G" } ?? "RDMA")
                        .font(UD.mono(10, weight: .semibold))
                        .foregroundStyle(UD.success)
                }
            }
            Rectangle().fill(Color.white.opacity(0.16)).frame(width: 0.5, height: 12)
            if session.supportsAudio {
                pillIconButton(session.isAudioOn ? "speaker.wave.2.fill" : "speaker.slash",
                               active: session.isAudioOn,
                               help: session.isAudioOn ? String(localized: "关闭声音") : String(localized: "打开声音")) {
                    session.toggleAudio()
                }
            }
            pillIconButton("gauge.with.dots.needle.67percent", active: showStats,
                           help: showStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率")) {
                showStats.toggle()
            }
            if let macID, let wid = session.windowID, directory != nil {
                pillIconButton("arrow.up.forward.app", active: false,
                               help: String(localized: "以独立 App 投射（Dock / ⌘Tab）")) {
                    promoteToIndependentDockApp(macID: macID, windowID: wid)
                }
            }
            if let onToggleNativeMode {
                pillIconButton("macwindow.on.rectangle", active: false,
                               help: String(localized: "切换为经典投屏框")) {
                    onToggleNativeMode()
                }
            }
            if let onDismissWindow {
                pillIconButton("xmark", active: false, help: String(localized: "关闭投影窗口")) {
                    onDismissWindow()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background {
            Capsule()
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.88)))
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
        }
        .background { WindowDragHandle(fill: .clear) }
        .fixedSize()
    }

    private func pillIconButton(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.72))
                .frame(width: 20, height: 20)
                .background(active ? Color.white.opacity(0.18) : .clear, in: Circle())
        }
        .buttonStyle(.udPlain)
        .help(help)
    }

    private func promoteToIndependentDockApp(macID: String, windowID: UInt32) {
        guard let dir = directory else { return }
        let appHint = session.info?.appName ?? session.info?.windowTitle ?? "Remote App"
        let appPID = session.info?.appPID
        let appBundleID = session.info?.appBundleID
        let titleHint = session.info?.windowTitle
        let sizeHint = session.info.map { CGSize(width: $0.displayWidth, height: $0.displayHeight) }
        // 若当前处于独占全屏（`.statusBar` 层级），先退出独占全屏避免把新弹出的代理窗口盖住。
        if isExclusiveFullScreen {
            isExclusiveFullScreen = false
            resetFullScreenBarTasks()
        }
        let dismiss = onDismissWindow
        let openWin = openWindow
        model.close()
        dismiss?()
        Task {
            let ok = await RemoteWindowProxyHub.shared.openProxy(
                macID: macID,
                windowID: windowID,
                appNameHint: appHint,
                appPIDHint: appPID,
                appBundleIDHint: appBundleID,
                windowTitleHint: titleHint,
                initialSizeHint: sizeHint,
                directory: dir,
                onBringBack: { openWin(value: $0) }
            )
            if !ok {
                openWin(value: RemoteDesktopWindowID(macID: macID, windowID: windowID))
            }
        }
    }

    // MARK: - 顶栏

    /// 居中：状态点 + 名字；不是正常可控时在名字后面跟一句状态。
    private var title: some View {
        HStack(spacing: 7) {
            Circle().fill(statusDot).frame(width: 7, height: 7)
            Text(model.isStandaloneWindow
                 ? (session.info?.windowTitle.flatMap { $0.isEmpty ? nil : "\($0) · \(client.macName)" } ?? client.macName)
                 : client.macName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            if session.watchOnly {
                watchBadge
            }
            if session.state == .streaming, session.isVirtualDisplay {
                virtualDisplayBadge
            }
            if session.state == .streaming, session.isUsingRDMA {
                rdmaBadge
            }
            if let statusText, !(session.watchOnly && session.state == .streaming) {
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
        }
        .allowsHitTesting(false)
    }

    /// 旁观时名字后面那块醒目的标记：只看画面，本机键鼠不发过去。
    private var watchBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "eye.fill")
                .font(.system(size: 10, weight: .semibold))
            Text("旁观中", comment: "远程桌面：只看画面，本机键鼠不发过去")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background { Capsule().fill(UD.accent) }
        .accessibilityElement(children: .combine)
    }

    /// 处于独立 2× HiDPI 虚拟扩展屏模式时的顶栏标记。
    private var virtualDisplayBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "rectangle.badge.plus")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(UD.accent)
            Text("虚拟扩展屏", comment: "远程桌面：按需创建的独立虚拟扩展屏标记")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background {
            Capsule()
                .fill(UD.accent.opacity(0.16))
                .overlay { Capsule().strokeBorder(UD.accent.opacity(0.32), lineWidth: 0.5) }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// 经雷电 RDMA 零编码无损直传画面时的顶栏标记（仅在实际走 RDMA 时显示）。
    private var rdmaBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "bolt.horizontal.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(UD.success)
            Text(verbatim: RemoteDesktopStat.rdmaBadgeLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            if let gbps = client.rdmaLinkGbps, gbps > 0 {
                Text(verbatim: "· \(gbps)G")
                    .font(UD.mono(10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background {
            Capsule()
                .fill(UD.success.opacity(0.14))
                .overlay { Capsule().strokeBorder(UD.success.opacity(0.28), lineWidth: 0.5) }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: RemoteDesktopStat.rdmaBadgeText(linkGbps: client.rdmaLinkGbps)))
    }

    /// 旁观时顶栏右边的「接管」：点了才把本机的键鼠发过去（重开一次这一路画面）。
    private var takeOverButton: some View {
        Button {
            Task { await model.takeOver() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("接管", comment: "旁观远程 Mac 时：改为自己控制它")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Color.white.opacity(0.18), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.udPlain)
        .help(String(localized: "改为由你控制这台 Mac。操作期间程序会暂停。"))
    }

    private var buttons: some View {
        HStack(spacing: 4) {
            if session.watchOnly {
                takeOverButton
                    .padding(.trailing, 4)
            }
            if session.state == .streaming {
                if model.isStandaloneWindow, !nativeWindowMode, let onToggleNativeMode {
                    barButton("rectangle.dashed", active: false,
                              help: String(localized: "切换为无边框原生窗口")) {
                        onToggleNativeMode()
                    }
                }
                ForEach(session.externalActions) { action in
                    barButton(action.symbol, active: false, help: action.title) { session.perform(action) }
                }
                let displays = session.info?.displays ?? []
                if displays.count > 1 || (session.supportsVirtualDisplay && !session.watchOnly) {
                    displayMenu(displays)
                }
                if session.supportsWindows, !session.watchOnly {
                    barButton("macwindow", active: session.windowID != nil,
                              help: session.windowID != nil ? String(localized: "窗口模式：点按切换窗口或回到整个屏幕")
                                                            : String(localized: "窗口模式")) {
                        pickingWindow = true
                    }
                    .popover(isPresented: $pickingWindow, arrowEdge: .bottom) { windowPicker }
                }
                if session.supportsApps {
                    barButton("square.grid.2x2", active: appLauncher != nil, help: String(localized: "打开 App")) {
                        if appLauncher == nil { openAppLauncher() } else { closeAppLauncher() }
                    }
                }
                if session.canControl {
                    barButton("command", active: sendSystemShortcuts,
                              help: sendSystemShortcuts
                                ? String(localized: "⌘Tab 等系统快捷键发给那台 Mac。点按改为留在本机。")
                                : String(localized: "⌘Tab 等系统快捷键留在本机。点按改为发给那台 Mac。")) {
                        sendSystemShortcuts.toggle()
                    }
                }
                if session.supportsAudio {
                    barButton(session.isAudioOn ? "speaker.wave.2.fill" : "speaker.slash", active: session.isAudioOn,
                              help: session.isAudioOn ? String(localized: "关闭声音")
                                                      : String(localized: "打开声音")) {
                        session.toggleAudio()
                    }
                }
                barButton(zoomLevel > 1 ? "minus.magnifyingglass" : "plus.magnifyingglass", active: zoomLevel > 1,
                          help: zoomLevel > 1
                            ? String(localized: "已放大。点按切换倍率，也可双指捏合。")
                            : String(localized: "放大画面，也可双指捏合。")) {
                    zoomStepToken += 1
                }
                barButton("gauge.with.dots.needle.33percent", active: showStats,
                          help: showStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率")) {
                    showStats.toggle()
                }
                if !session.watchOnly, session.screen.canToggleCurtain(supportsUnlock: session.supportsUnlock) {
                    barButton(session.screen.curtained ? "eye.slash.fill" : "eye.slash",
                              active: session.screen.curtained,
                              help: session.screen.curtained ? String(localized: "关闭帘幕")
                                                             : String(localized: "帘幕：那台 Mac 的屏幕变黑并暂停其键鼠")) {
                        session.setCurtain(!session.screen.curtained)
                    }
                }
            }
            barButton(isAnyFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      active: isAnyFullScreen,
                      help: isAnyFullScreen ? String(localized: "退出全屏") : String(localized: "独占全屏（隐藏本机顶部菜单栏与程序坞）")) {
                toggleFullScreen()
            }
        }
    }

    /// 那台 Mac 接着多块显示器，或支持按需新建虚拟扩展屏时：切换物理显示器或虚拟扩展屏。
    private func displayMenu(_ displays: [RemoteDesktopDisplaySummary]) -> some View {
        Menu {
            ForEach(displays, id: \.id) { display in
                Button {
                    Task { await session.switchDisplay(to: display.id) }
                } label: {
                    if !session.isVirtualDisplay, session.windowID == nil, display.id == session.info?.displayID {
                        Label(display.menuTitle, systemImage: "checkmark")
                    } else {
                        Text(display.menuTitle)
                    }
                }
            }
            if session.supportsVirtualDisplay, !session.watchOnly {
                if !displays.isEmpty {
                    Divider()
                }
                Button {
                    Task { await session.switchToVirtualDisplay() }
                } label: {
                    if session.isVirtualDisplay {
                        Label(String(localized: "虚拟扩展屏"), systemImage: "checkmark")
                    } else {
                        Label(String(localized: "虚拟扩展屏"), systemImage: "rectangle.badge.plus")
                    }
                }
                if session.supportsMultiStream, let macID, !model.isStandaloneVirtualDisplay {
                    Button {
                        if session.isVirtualDisplay, let primary = displays.first {
                            Task {
                                await session.switchDisplay(to: primary.id)
                                openWindow(value: RemoteDesktopWindowID(macID: macID, virtualDisplay: true))
                            }
                        } else {
                            openWindow(value: RemoteDesktopWindowID(macID: macID, virtualDisplay: true))
                        }
                    } label: {
                        Label(String(localized: "在新窗口中打开虚拟扩展屏"), systemImage: "macwindow.badge.plus")
                    }
                }
            }
        } label: {
            Image(systemName: "display.2")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(session.isVirtualDisplay ? .white : .white.opacity(0.6))
                .frame(width: 28, height: 24)
                .background(Color.white.opacity(session.isVirtualDisplay ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "切换显示器"))
        .accessibilityLabel(Text("切换显示器"))
    }

    /// 窗口选择弹层的固定深色实体底（与 DesignKit 深色 `UD.overlay` `#2A2A2C` 一致）：
    /// 远程桌面窗口本身固定深色，但 macOS 26/27 Liquid Glass 弹层默认半透明，落在远端白底画面上时会透出大面积白光、
    /// 把浅色文字洗成白底白字；用常量深色实底同时配 `.presentationBackground` 与 `.background`，无论 App 是浅色还是
    /// 远端画面是纯白，弹层本体与箭头都保持稳定高对比。
    private static let pickerSurface = Color(.sRGB, red: 0x2A / 255, green: 0x2A / 255, blue: 0x2C / 255)
    private static let pickerDivider = Color.white.opacity(0.10)

    /// 选「只看哪一个窗口」：打开时向那台 Mac 要一次列表，窗口按 App 分组；选项在齿轮后面的那一页。
    private var windowPicker: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showingWindowOptions {
                windowOptions
            } else {
                windowChoiceList
            }
        }
        .padding(8)
        .frame(width: 340)
        .background(Self.pickerSurface)
        .background { RemoteDesktopDarkWindowAppearance() }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .presentationBackground(Self.pickerSurface)
        .task { await loadWindows() }
        .onDisappear { showingWindowOptions = false; windowQuery = ""; windowListHeight = 0 }
    }

    @ViewBuilder private var windowChoiceList: some View {
        HStack(spacing: 4) {
            windowRow(title: String(localized: "整个屏幕"), detail: nil, selected: session.windowID == nil) { chooseWindow(nil) }
            RemoteDesktopPickerIconButton(
                symbol: "gearshape",
                symbolSize: 12.5,
                size: CGSize(width: 28, height: 28),
                subtlePlate: false,
                help: String(localized: "窗口选项")
            ) {
                showingWindowOptions = true
            }
        }
        if session.supportsApps {
            windowRow(title: String(localized: "打开 App"), detail: nil, selected: false) { openAppLauncher() }
        }
        if RemoteDesktopWindowGrouping.needsSearch(windowChoices) {
            UDSearchField(text: $windowQuery, placeholder: String(localized: "搜索 App 或窗口"), showsHotkeyChip: false)
                .padding(.horizontal, 4).padding(.top, 6)
        }
        Rectangle().fill(Self.pickerDivider).frame(height: 1)
            .padding(.vertical, 6)
        let groups = RemoteDesktopWindowGrouping.groups(windowChoices, matching: windowQuery)
        if loadingWindows, windowChoices.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取窗口…").font(UD.font(12)).foregroundStyle(.white.opacity(0.68))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        if !groups.isEmpty {
            let estimatedHeight = CGFloat(groups.count) * 30 + CGFloat(groups.reduce(0) { $0 + $1.windows.count }) * 32
            let scrollHeight = min(340, windowListHeight > 0 ? windowListHeight : estimatedHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        HStack(spacing: 6) {
                            RemoteDesktopWindowIconView(image: windowIcons[group.app], side: 16)
                            Text(verbatim: group.app)
                                .font(UD.font(11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.62))
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, index == 0 ? 4 : 10)
                        .padding(.bottom, 3)
                        ForEach(group.windows, id: \.id) { window in
                            HStack(spacing: 4) {
                                windowRow(title: window.menuTitle, detail: nil, trailing: window.sizeText,
                                          selected: session.windowID == window.id) { chooseWindow(window.id) }
                                if session.supportsMultiStream, let macID,
                                   !(model.isStandaloneWindow && session.windowID == window.id) {
                                    RemoteDesktopPickerIconButton(
                                        symbol: "arrow.up.right.square",
                                        symbolSize: 12,
                                        size: CGSize(width: 26, height: 26),
                                        subtlePlate: true,
                                        help: String(localized: "在新窗口中打开")
                                    ) {
                                        pickingWindow = false
                                        // 从独占全屏弹出远端窗口时先退出独占全屏，避免 `.statusBar` 层级把新代理窗盖住。
                                        if isExclusiveFullScreen {
                                            isExclusiveFullScreen = false
                                            resetFullScreenBarTasks()
                                        }
                                        // 若当前主窗口正在看这同一个 App 窗口，先切回整屏再弹出独立窗口，避免被新窗口挤掉。
                                        let launchStandalone: @MainActor () -> Void = {
                                            if independentDockAppPref, let dir = directory {
                                                Task {
                                                    let ok = await RemoteWindowProxyHub.shared.openProxy(
                                                        macID: macID,
                                                        windowID: window.id,
                                                        appNameHint: window.app,
                                                        appPIDHint: window.pid,
                                                        appBundleIDHint: window.bundleID,
                                                        windowTitleHint: window.title,
                                                        initialSizeHint: CGSize(width: window.width, height: window.height),
                                                        directory: dir,
                                                        onBringBack: { openWindow(value: $0) }
                                                    )
                                                    if !ok {
                                                        openWindow(value: RemoteDesktopWindowID(macID: macID, windowID: window.id))
                                                    }
                                                }
                                            } else {
                                                openWindow(value: RemoteDesktopWindowID(macID: macID, windowID: window.id))
                                            }
                                        }
                                        if !model.isStandaloneWindow, session.windowID == window.id {
                                            let keepFront = keepsWindowFront
                                            let independent = independentWindowInput
                                            Task {
                                                await session.switchWindow(to: nil, fit: nil,
                                                                           keepFront: keepFront,
                                                                           independentInput: independent)
                                                launchStandalone()
                                            }
                                        } else {
                                            launchStandalone()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(windowListHeight - height) > 0.5 {
                        windowListHeight = height
                    }
                }
            }
            .frame(height: scrollHeight)
        }
        if let windowNote {
            Text(verbatim: windowNote).font(UD.font(11.5)).foregroundStyle(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8).padding(.vertical, 8)
        } else if !loadingWindows, groups.isEmpty {
            Group {
                if windowChoices.isEmpty { Text("没有可单独查看的窗口") } else { Text("没有匹配的窗口") }
            }
            .font(UD.font(11.5)).foregroundStyle(.white.opacity(0.65))
            .padding(.horizontal, 8).padding(.vertical, 8)
        }
    }

    // MARK: - 打开 App

    /// 盖在画面上的「打开 App」面板；点面板外面收起。画面停了（断线、锁屏后失去控制）也收起。
    @ViewBuilder private var appLauncherOverlay: some View {
        if let appLauncher {
            ZStack(alignment: .top) {
                Color.black.opacity(0.25)
                    .contentShape(Rectangle())
                    .onTapGesture { closeAppLauncher() }
                RemoteAppLauncherPanel(launcher: appLauncher, onChoose: openApp, onClose: closeAppLauncher)
                    .padding(.horizontal, 20)
                    .padding(.top, max(20, min(90, canvasSize.height * 0.12)))
                    .padding(.bottom, 20)
            }
            .onChange(of: session.supportsApps && session.state == .streaming) { _, usable in
                if !usable { closeAppLauncher() }
            }
        }
    }

    private func openAppLauncher() {
        pickingWindow = false
        appLauncher = RemoteAppLauncher(client: client)
    }

    private func closeAppLauncher() {
        appLaunchTask?.cancel()
        appLaunchTask = nil
        appLauncher = nil
        canvasFocusToken += 1
    }

    /// 打开选中的 App，窗口出来后改成只看它。等窗口的时候收起面板 = 不换过去（App 照样在那台 Mac 上开着）。
    private func openApp(_ app: RemoteDesktopApp) {
        guard let appLauncher, appLauncher.launching == nil else { return }
        appLaunchTask = Task {
            let window = await appLauncher.launch(app, activate: !independentWindowInput)
            guard !Task.isCancelled, let window else { return }
            closeAppLauncher()
            chooseWindow(window.id)
        }
    }

    @ViewBuilder private var windowOptions: some View {
        RemoteDesktopPickerBackButton(title: String(localized: "窗口选项")) {
            showingWindowOptions = false
        }
        Rectangle().fill(Self.pickerDivider).frame(height: 1)
            .padding(.vertical, 6)
        VStack(alignment: .leading, spacing: 10) {
            windowOption("适应屏幕大小", "结束后恢复原尺寸", isOn: $fitsWindow)
            if session.supportsWindowFront {
                windowOption("保持在最前", "会打断 Mac 前的使用者", isOn: $keepsWindowFront)
            }
            if session.supportsWindowInput {
                windowOption("独立键鼠", "不移动 Mac 的指针", isOn: $independentWindowInput)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .onChange(of: fitsWindow) { _, _ in applyWindowOptions() }
        .onChange(of: independentWindowInput) { _, _ in applyWindowOptions() }
        .onChange(of: keepsWindowFront) { _, _ in applyWindowOptions() }
    }

    private func windowOption(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(UD.font(12.5)).foregroundStyle(.white.opacity(0.92))
                Text(detail).font(UD.font(11)).foregroundStyle(.white.opacity(0.58))
            }
        }
    }

    private func windowRow(title: String, detail: String?, trailing: String? = nil, selected: Bool,
                           action: @escaping () -> Void) -> some View {
        RemoteDesktopPickerRow(title: title, detail: detail, trailing: trailing, selected: selected, action: action)
    }

    private var desiredWindowFit: CGSize? {
        guard fitsWindow, canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        return RemoteDesktopWindowFit.size(canvas: canvasSize, textScale: 1.0)
    }

    private func chooseWindow(_ id: UInt32?) {
        pickingWindow = false
        let fit = id == nil ? nil : desiredWindowFit
        let keepFront = keepsWindowFront
        let independent = independentWindowInput
        Task { await session.switchWindow(to: id, fit: fit, keepFront: keepFront, independentInput: independent) }
    }

    private func applyWindowOptions() {
        guard let id = session.windowID else { return }
        let fit = desiredWindowFit
        let keepFront = keepsWindowFront
        let independent = independentWindowInput
        Task { await session.switchWindow(to: id, fit: fit, keepFront: keepFront, independentInput: independent) }
    }

    private func scheduleWindowRefit(_ size: CGSize) {
        refitTask?.cancel()
        guard fitsWindow, session.windowID != nil, session.windowFit != nil, size.width > 0, size.height > 0 else { return }
        refitTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, canvasSize == size,
                  let fit = RemoteDesktopWindowFit.size(canvas: size, textScale: 1.0) else { return }
            await session.refitWindow(to: fit)
        }
    }

    private func loadWindows() async {
        loadingWindows = true
        defer { loadingWindows = false }
        do {
            let list = try await client.desktopWindows()
            windowChoices = list.windows
            windowNote = list.message
            windowIcons = RemoteDesktopWindowIcons(list)
        } catch {
            windowNote = error.localizedDescription
        }
    }

    /// 性能 HUD（见 `RemoteDesktopHUD`）。顶边多让一截，不盖住对面的菜单栏。
    @ViewBuilder private var statsHUD: some View {
        if showStats, session.state == .streaming {
            RemoteDesktopHUD(session: session, mode: hudMode,
                             insets: EdgeInsets(top: 34, leading: 12, bottom: 12, trailing: 12))
        }
    }

    private var hudMode: Binding<RemoteDesktopHUDMode> { .hud(shown: $showStats, expanded: $statsExpanded) }

    private var statusDot: Color {
        if case .awaitingApproval = client.state { return UD.warning }
        switch session.state {
        case .streaming: return session.watchOnly ? UD.accent : session.canControl ? UD.success : UD.warning
        case .idle, .connecting, .reconnecting: return .white.opacity(0.35)
        case .failed, .ended, .unsupported: return UD.danger
        }
    }

    /// 正常可控时不写字（绿点就够了）。
    private var statusText: String? {
        switch client.state {
        case .connecting where session.state != .streaming: return String(localized: "正在连接…")
        case .awaitingApproval: return String(localized: "等待那台 Mac 确认配对")
        default: break
        }
        return session.statusText(controlling: nil)
    }

    private func barButton(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.6))
                .frame(width: 28, height: 24)
                .background(Color.white.opacity(active ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .help(help)
        .accessibilityLabel(Text(help))
    }

    // MARK: - 遮罩

    @ViewBuilder private var stateOverlay: some View {
        if case .awaitingApproval(let code) = client.state {
            RemoteMacPairingCodeView(macName: client.macName, code: code).background(Color.black)
        } else if case .failed(let message) = client.state, session.state != .streaming {
            notice(spinner: false, title: String(localized: "无法连接 \(client.macName)"), message: message) {
                HStack(spacing: 8) {
                    UDButton(title: String(localized: "重试")) { Task { await model.start() } }
                    if let onDiagnose {
                        UDButton(title: String(localized: "网络诊断"), style: .secondary, action: onDiagnose)
                    }
                }
            }
        } else {
            sessionOverlay
        }
    }

    @ViewBuilder private var sessionOverlay: some View {
        if session.watchOnly, let other = session.occupiedBy, case .failed = session.state {
            // 旁观被拒：别的设备正看着那台 Mac。旁观会把它挤掉，让人决定（也可以点顶栏的「接管」，或者关掉这扇窗口）。
            notice(spinner: false, title: String(localized: "\(other) 正在看 \(client.macName) 的屏幕"),
                   message: String(localized: "旁观将结束对方的远程桌面。关闭此窗口则不受影响。")) {
                UDButton(title: String(localized: "仍要旁观", comment: "别的设备正看着那台 Mac 时：把它挤掉，改由这台 Mac 旁观")) {
                    Task { await model.watchAnyway() }
                }
            }
        } else if let notice = session.notice(macName: client.macName, showsClose: false) {
            self.notice(spinner: notice.spinner, title: notice.title, message: notice.message, dim: notice.dim) {
                ForEach(Array(notice.actions.enumerated()), id: \.offset) { index, action in
                    UDButton(title: action.title, style: index == 0 ? .primary : .secondary) { perform(action) }
                }
            }
        } else if let caption = session.controlCaption {
            bottomCaption(caption)
        }
    }

    private func perform(_ action: RemoteDesktopNotice.Action) {
        switch action {
        case .retry: Task { await session.start() }
        // 流结束了：先把连接接上（可能已经断了），再开流。
        case .reconnect: Task { await model.start() }
        case .close: NSApp.keyWindow?.performClose(nil)
        }
    }

    /// 底部一句说明，不挡画面、不接鼠标。
    private func bottomCaption(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background { Capsule().fill(.black.opacity(0.6)) }
                .padding(.bottom, 20).padding(.horizontal, 20)
        }
        .allowsHitTesting(false)
    }

    /// 那台 Mac 停在锁屏：在这里输登录密码解锁（不保存）。解锁后那台 Mac 进入帘幕，锁屏状态由它推来，这层自然消失。
    /// 什么时候显示见 `lockPrompt`；没开远程解锁时只在底部提示一句，不挡画面（仍可直接在锁屏上输密码）。
    @ViewBuilder private var lockOverlay: some View {
        switch session.lockPrompt(macName: client.macName) {
        case .none:
            EmptyView()
        case .caption(let text):
            bottomCaption(text)
        case .unlock:
            notice(spinner: unlocking, title: String(localized: "\(client.macName) 已锁定"),
                   message: unlockError ?? String(localized: "输入那台 Mac 的登录密码。解锁后进入帘幕，密码不会保存。")) {
                if !unlocking {
                    HStack(spacing: 8) {
                        UDTextField(placeholder: String(localized: "登录密码"), text: $password, autoFocus: true,
                                    isSecure: true)
                            .frame(width: 220)
                            .onSubmit { submitUnlock() }
                        UDButton(title: String(localized: "解锁", comment: "按钮：解锁那台 Mac")) { submitUnlock() }
                            .disabled(password.isEmpty)
                    }
                }
            }
        }
    }

    /// 那台 Mac 屏上有要 Touch ID / 密码的系统框：在这里填它的登录密码（不保存），或取消那个请求。
    /// 不盖住画面，只在底部放一张卡片：框本身还要看得见。什么时候显示见 `authPromptBanner`。
    @ViewBuilder private var authPromptOverlay: some View {
        switch session.authPromptBanner(macName: client.macName) {
        case .none:
            EmptyView()
        case .caption(let text):
            bottomCaption(text)
        case .actionable(let prompt, let title, let message):
            VStack {
                Spacer()
                VStack(spacing: 10) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(authError ?? message)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                    if authWorking {
                        UDIndeterminateBar().frame(width: 140)
                    } else {
                        HStack(spacing: 8) {
                            UDTextField(placeholder: String(localized: "登录密码"), text: $authPassword, isSecure: true)
                                .frame(width: 200)
                                .onSubmit { answerAuthPrompt(prompt, action: .fill) }
                            UDButton(title: String(localized: "填入密码")) { answerAuthPrompt(prompt, action: .fill) }
                                .disabled(authPassword.isEmpty)
                            UDButton(title: String(localized: "取消请求"), style: .secondary) { answerAuthPrompt(prompt, action: .cancel) }
                        }
                    }
                }
                .padding(16)
                .background { RoundedRectangle(cornerRadius: 12).fill(.black.opacity(0.8)) }
                .padding(.bottom, 24).padding(.horizontal, 20)
            }
            .onChange(of: prompt.id) { _, _ in authError = nil }
        }
    }

    private func answerAuthPrompt(_ prompt: RemoteDesktopAuthPrompt, action: RemoteDesktopAuthPromptRequest.Action) {
        guard !authWorking, action == .cancel || !authPassword.isEmpty else { return }
        let secret = action == .fill ? authPassword : nil
        authPassword = ""
        authWorking = true
        authError = nil
        Task {
            let outcome = await session.answerAuthPrompt(prompt, action: action, password: secret)
            authWorking = false
            authError = outcome.failureMessage
        }
    }

    private func submitUnlock() {
        guard !password.isEmpty, !unlocking else { return }
        let secret = password
        password = ""
        unlocking = true
        unlockError = nil
        Task {
            let outcome = await session.unlock(password: secret)
            unlocking = false
            unlockError = outcome.failureMessage
        }
    }

    private func notice(spinner: Bool, title: String, message: String?, dim: Bool = false) -> some View {
        notice(spinner: spinner, title: title, message: message, dim: dim) { EmptyView() }
    }

    private func notice<Buttons: View>(spinner: Bool, title: String, message: String?, dim: Bool = false,
                                       @ViewBuilder buttons: () -> Buttons) -> some View {
        ZStack {
            Color.black.opacity(dim ? 0.45 : 0.75)
            VStack(spacing: 12) {
                if spinner { UDIndeterminateBar().frame(width: 140) }
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                HStack(spacing: 10) { buttons() }
                    .padding(.top, 4)
            }
            .padding(24)
        }
    }

    // MARK: - 提示

    @ViewBuilder private var toast: some View {
        if let note {
            Text(note)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background { Capsule().fill(.black.opacity(0.75)) }
                .padding(.top, 10)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    private func show(_ text: String, seconds: Double = 2.5) {
        noteTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { note = text }
        noteTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { note = nil }
        }
    }
}

// MARK: - 窗口选择器控件

private struct RemoteDesktopPickerRow: View {
    let title: String
    let detail: String?
    let trailing: String?
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(UD.accent)
                    .frame(width: 12)
                    .opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(UD.font(12.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(.white.opacity(selected || hovering ? 0.96 : 0.88))
                        .lineLimit(1)
                    if let detail {
                        Text(verbatim: detail)
                            .font(UD.font(11))
                            .foregroundStyle(.white.opacity(0.58))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let trailing {
                    Text(verbatim: trailing)
                        .font(UD.mono(11))
                        .foregroundStyle(.white.opacity(hovering ? 0.72 : 0.56))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(rowBackground)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.udPlain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var rowBackground: Color {
        if hovering { return Color.white.opacity(0.11) }
        if selected { return UD.accent.opacity(0.18) }
        return .clear
    }
}

private struct RemoteDesktopPickerIconButton: View {
    let symbol: String
    let symbolSize: CGFloat
    let size: CGSize
    let subtlePlate: Bool
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .medium))
                .foregroundStyle(.white.opacity(hovering ? 0.96 : 0.68))
                .frame(width: size.width, height: size.height)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(plateFill)
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.udPlain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(Text(verbatim: help))
    }

    private var plateFill: Color {
        if hovering { return Color.white.opacity(0.16) }
        return subtlePlate ? Color.white.opacity(0.06) : .clear
    }
}

private struct RemoteDesktopPickerBackButton: View {
    let title: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(hovering ? 0.96 : 0.72))
                Text(verbatim: title)
                    .font(UD.font(12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? Color.white.opacity(0.10) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.udPlain)
        .onHover { hovering = $0 }
    }
}
