import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 屏幕窗口里的内容。窗口尺寸、场景窗口的标题栏显隐归外壳，画面、顶栏、遮罩都在 `RemoteDesktopPage`。
struct RemoteDesktopContent: View {
    let model: RemoteDesktopWindowModel
    /// 所属 Mac ID：多窗口模式下用于从窗口选择器新开独立窗口。
    var macID: String? = nil
    /// 原生无边框 1:1 窗口模式（仅独立单窗口启用）。
    var nativeWindowMode = false
    var onToggleNativeMode: (() -> Void)? = nil
    var onDismissWindow: (() -> Void)? = nil
    /// 连不上时给的「网络诊断」入口；nil 不显示。
    var onDiagnose: (() -> Void)?

    /// 配对 Mac 的目录（仅 `RemoteDesktopWindowView` 注入，用于「以独立 App 投射」）；
    /// `ProviderViewerWindow` 复用本视图时不注入它，必须按可选值读取，否则挂载即崩。
    @Environment(RemoteMacDirectory.self) private var directory: RemoteMacDirectory?
    @Environment(\.preferencesStore) private var store
    @State private var state = RemoteDesktopPage.State()

    var body: some View {
        AppKitHost {
            state.nativeWindowMode = nativeWindowMode
            let page = RemoteDesktopPage(model: model, state: state, macID: macID, directory: directory, store: store, onToggleNativeMode: onToggleNativeMode,
                                         onDismissWindow: onDismissWindow, onDiagnose: onDiagnose)
            state.page = page
            return page
        }
        .onChange(of: nativeWindowMode) { state.nativeWindowMode = nativeWindowMode }
        .onDisappear { state.page?.stop() }
        // 场景窗口的标题栏显隐与 `.resizable` 归 SwiftUI 管：只在独占全屏的控制器里改 AppKit，它下一次更新就写回去，
        // 藏好的标题栏又露出来、三颗红绿灯重新长出来（灰、灰、绿），压在那台 Mac 的菜单栏上。所以同样的意思要告诉它。
        .toolbarVisibility(state.isExclusiveFullScreen ? .hidden : .automatic, for: .windowToolbar)
        .windowResizeBehavior(state.isExclusiveFullScreen ? .disabled : .automatic)
    }

    /// 进独占全屏时的提示。「发送系统快捷键」关着时一并说出来：看着像整块屏都是那台 Mac，⌘Tab 却切了本机的 App，
    /// 很容易当成坏了（2026-12-20 user 反馈）。
    static func fullScreenNote(shortcutsStayLocal: Bool) -> String {
        shortcutsStayLocal
            ? String(localized: "独占全屏 · 按 ⌃⌥⌘F 退出。⌘Tab 等系统快捷键留在本机，点按控制栏里的 ⌘ 可改为发给那台 Mac")
            : String(localized: "独占全屏 · 按 ⌃⌥⌘F 退出，鼠标移至顶边居中呼出控制栏")
    }

    static func systemShortcutsNote(sent: Bool) -> String {
        sent ? String(localized: "⌘Tab 等系统快捷键现在发给那台 Mac")
             : String(localized: "⌘Tab 等系统快捷键现在留在本机")
    }
}

/// 画面铺满，顶上一条 38pt 的栏；全屏和无边框窗口里没有这条栏，换成鼠标移到顶边才浮出来的一枚胶囊。
final class RemoteDesktopPage: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var nativeWindowMode = false
        var isExclusiveFullScreen = false
        @ObservationIgnored weak var page: RemoteDesktopPage?

        var showsStats = false
        fileprivate var isFullScreen = false
        /// 顶上的胶囊浮出来了（全屏、无边框窗口）。
        fileprivate var showsBar = false
        fileprivate var isWindowKey = false
        /// 窗口墙开着（全屏时顶栏跟着留在屏幕上）。
        fileprivate var isPickingWindow = false
        var zoom: CGFloat = 1
        fileprivate var isUnlocking = false
        fileprivate var unlockError: String?
        /// 替那台 Mac 的验证框填的密码：在途、失败原因。
        fileprivate var isAnsweringPrompt = false
        fileprivate var promptError: String?

        var isAnyFullScreen: Bool { isFullScreen || isExclusiveFullScreen }
    }

    let model: RemoteDesktopWindowModel
    let state: State
    private let macID: String?
    private let directory: RemoteMacDirectory?
    let onToggleNativeMode: (() -> Void)?
    let onDismissWindow: (() -> Void)?
    private let onDiagnose: (() -> Void)?
    private let openWindow = AppWindowOpener()

    let sendsShortcuts: Preference<Bool>
    private let fitsWindow: Preference<Bool>
    private let independentInput: Preference<Bool>
    let textScale: Preference<Double>
    let fitsCanvas: Preference<Bool>
    private let statsExpanded: Preference<Bool>

    /// 画面和盖在上面的东西；无边框窗口里圆角裁掉。
    private let picture = NSView()
    private let canvas: RemoteDesktopCanvasNSView
    private let titleBar: RemoteDesktopTitleBar
    private let stateLayer = PageSlot(), lockLayer = PageSlot(), promptLayer = PageSlot()
    private let toast = RemoteDesktopToast()
    private let outline = PassthroughView()
    /// 全屏、无边框窗口顶上的胶囊，以及它藏着时等鼠标的那一小条。
    private let floatingBar = RemoteDesktopFloatingBar()
    private let revealZone = RemoteDesktopRevealZone()

    private let exclusive = RemoteExclusiveFullScreenView()
    private var barTask: Task<Void, Never>?
    private var refitTask: Task<Void, Never>?
    private var reconfigureTask: Task<Void, Never>?
    private var canvasSize = CGSize.zero

    var session: RemoteDesktopSession { model.session }
    var client: RemoteMacClient { model.client }
    fileprivate var isNativeWindow: Bool { model.isStandaloneWindow && state.nativeWindowMode && !state.isAnyFullScreen }
    private var hidesTitleBar: Bool { state.isAnyFullScreen || (model.isStandaloneWindow && state.nativeWindowMode) }

    init(model: RemoteDesktopWindowModel, state: State, macID: String?, directory: RemoteMacDirectory?, store: UserDefaults,
         onToggleNativeMode: (() -> Void)?, onDismissWindow: (() -> Void)?, onDiagnose: (() -> Void)?) {
        self.model = model
        self.state = state
        self.macID = macID
        self.directory = directory
        self.onToggleNativeMode = onToggleNativeMode
        self.onDismissWindow = onDismissWindow
        self.onDiagnose = onDiagnose
        sendsShortcuts = Preference(DefaultsKey.remoteDesktopSendSystemShortcuts, default: true, store: store)
        fitsWindow = Preference(DefaultsKey.remoteDesktopFitWindow, default: false, store: store)
        independentInput = Preference(DefaultsKey.remoteDesktopWindowIndependentInput, default: true, store: store)
        textScale = Preference(DefaultsKey.remoteDesktopTextScale, default: RemoteDesktopTextScale.standard, store: store)
        fitsCanvas = Preference(DefaultsKey.remoteDesktopFitCanvas, default: false, store: store)
        statsExpanded = Preference(DefaultsKey.remoteDesktopStatsExpanded, default: false, store: store)
        canvas = RemoteDesktopCanvasNSView(session: model.session)
        titleBar = RemoteDesktopTitleBar()
        super.init()
        appearance = NSAppearance(named: .darkAqua)
        titleBar.show(title: RemoteDesktopTitle(self), trailing: RemoteDesktopButtons(self))

        picture.wantsLayer = true
        picture.layer?.masksToBounds = true
        picture.layer?.cornerCurve = .continuous
        canvas.autoresizingMask = [.width, .height]
        picture.addSubview(canvas)
        let session = model.session
        let hud = RemoteDesktopHUDView(content: { session.state == .streaming ? session.hudContent : nil }, store: store,
                                       mode: { [state, statsExpanded] in RemoteDesktopHUDMode(shown: state.showsStats, expanded: statsExpanded.value) },
                                       setMode: { [state, statsExpanded] in
                                           state.showsStats = $0.stored.shown
                                           if let isExpanded = $0.stored.expanded { statsExpanded.value = isExpanded }
                                       })
        for layer in [stateLayer, lockLayer, promptLayer, hud, toast] as [NSView] { picture.fill(with: layer) }
        addSubview(picture)
        outline.wantsLayer = true
        outline.layer?.borderWidth = 0.5
        outline.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        outline.layer?.cornerRadius = 10
        outline.layer?.cornerCurve = .continuous
        addSubview(outline)
        for view in [titleBar, revealZone, floatingBar, exclusive] as [NSView] { addSubview(view) }

        connectCanvas()
        connectBars()
        connectOverlays()
        connectWindow()
    }

    override var isFlipped: Bool { true }

    /// 视图撤下时放手：画布的解码回调、窗口样式、菜单栏。
    func stop() {
        for task in [barTask, refitTask, reconfigureTask] { task?.cancel() }
        state.isExclusiveFullScreen = false
        exclusive.isActive = false
        session.onMenuSubmenuUpdate = nil
        RemoteMenuBarSwitcher.shared.deactivate(ownerID: ObjectIdentifier(session))
        canvas.teardown()
    }

    // MARK: - 摆放

    override func layout() {
        super.layout()
        let top: CGFloat = hidesTitleBar ? 0 : RemoteDesktopTitleBar.height
        titleBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: RemoteDesktopTitleBar.height)
        picture.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        outline.frame = bounds
        exclusive.frame = .zero
        let bar = floatingBar.fittingSize
        floatingBar.frame = NSRect(x: ((bounds.width - bar.width) / 2).rounded(), y: isNativeWindow ? 6 : 8, width: bar.width, height: bar.height)
        // 极窄一条，在远端左右菜单栏之间的空白区，快速扫过不误触。
        let zone = isNativeWindow ? NSSize(width: 240, height: 6) : NSSize(width: 72, height: 8)
        revealZone.frame = NSRect(x: ((bounds.width - zone.width) / 2).rounded(), y: 0, width: zone.width, height: zone.height)
        if canvas.frame != picture.bounds { canvas.frame = picture.bounds }
        canvasResized(picture.bounds.size)
    }

    private func canvasResized(_ size: CGSize) {
        guard size != canvasSize else { return }
        canvasSize = size
        if !(model.isStandaloneWindow && state.nativeWindowMode) { scheduleWindowRefit(size) }
        if fitsCanvas.value, !state.isAnyFullScreen, session.windowID == nil, !session.isExternal { scheduleDisplayReconfigure() }
    }

    // MARK: - 画布

    private func connectCanvas() {
        canvas.onPasteNote = { [weak self] in self?.show($0) }
        canvas.onShortcutCaptureFailed = { [weak self] in
            self?.show(String(localized: "发送 ⌘Tab 等系统快捷键，需在「系统设置 › 隐私与安全性 › \(SystemControlPermission.current.name)」中允许 uTerm。"), seconds: 6)
        }
        canvas.onEscapeAction = { [weak self] in self?.handleEscape($0) }
        canvas.onZoomChanged = { [state] in state.zoom = $0 }
        canvas.onNativeWindowResize = { [session] size in Task { await session.refitWindow(to: size, allowInitialFit: true) } }
        observe { [weak self] in
            guard let self else { return }
            canvas.sendSystemShortcuts = sendsShortcuts.value
            canvas.update(nativeWindowMode: isNativeWindow)
            canvas.update(isExclusiveFullScreen: state.isExclusiveFullScreen)
        }
        observe { [canvas, session] in
            canvas.update(displaySize: session.info.map { CGSize(width: $0.displayWidth, height: $0.displayHeight) })
            canvas.update(contentFraction: session.contentFraction, origin: session.contentOrigin)
            canvas.update(transitionToken: session.transitionToken)
            canvas.update(canControl: session.canControl)
        }
        observe { [canvas, session] in canvas.update(cursorImage: session.cursorImage) }
    }

    func stepZoom() { canvas.stepZoom() }

    /// 盖在画面上的东西收起后把键盘还给画布，接着打字就进那台 Mac。等面板里的输入框先撤掉：同一轮里它还在，撤掉时会
    /// 把焦点带回窗口。
    private func focusCanvas() {
        DispatchQueue.main.async { [weak canvas] in if let canvas { canvas.window?.makeFirstResponder(canvas) } }
    }

    // MARK: - 顶栏与胶囊

    private func connectBars() {
        observe { [weak self] in
            guard let self else { return }
            let isNative = isNativeWindow, isFloating = isNative || state.isAnyFullScreen
            let showsBar = isFloating && (state.showsBar || session.state != .streaming || (state.isAnyFullScreen && state.isPickingWindow))
            titleBar.isHidden = hidesTitleBar
            outline.isHidden = !isNative
            picture.layer?.cornerRadius = isNative ? 10 : 0
            revealZone.isHidden = !isFloating || showsBar
            revealZone.showsTab = !isNative
            exclusive.isNativeBorderless = model.isStandaloneWindow && state.nativeWindowMode
            exclusive.isActive = state.isExclusiveFullScreen
            floatingBar.isShown = showsBar
            needsLayout = true
        }
        observe({ [weak self] in self?.isNativeWindow == true }, apply: { [weak self] isNative in
            guard let self else { return }
            floatingBar.show(isNative ? [RemoteDesktopNativePill(self)] : [RemoteDesktopTitle(self), Self.separator(), RemoteDesktopButtons(self)], isMovable: isNative)
            needsLayout = true
        })
        floatingBar.onResize = { [weak self] in self?.needsLayout = true }
        floatingBar.onHover = { [weak self] in $0 ? self?.revealBar() : self?.hideBar() }
        // 全屏时停留 220 ms 才浮出，绝不遮挡远端菜单栏；无边框窗口、点按立即浮出。
        revealZone.onHover = { [weak self] isInside in
            guard let self else { return }
            isInside ? revealBar(after: isNativeWindow ? .zero : .milliseconds(220)) : barTask?.cancel()
        }
        revealZone.onClick = { [weak self] in self?.revealBar() }
        observe({ [state] in state.isAnyFullScreen }, apply: { [weak self] isFullScreen in
            guard let self else { return }
            if !isFullScreen { resetBar() }
            if fitsCanvas.value { scheduleDisplayReconfigure(immediately: true) }
        })
    }

    static func separator(height: CGFloat = 14) -> NSView { FillView(.white.withAlphaComponent(0.16)).pinned(width: 1, height: height) }

    private func revealBar(after delay: Duration = .zero) {
        barTask?.cancel()
        guard delay > .zero else { return state.showsBar = true }
        barTask = Task { [state] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            state.showsBar = true
        }
    }

    private func hideBar() {
        barTask?.cancel()
        barTask = Task { [state] in
            guard (try? await Task.sleep(for: .milliseconds(420))) != nil else { return }
            state.showsBar = false
        }
    }

    private func resetBar() {
        barTask?.cancel()
        state.showsBar = false
    }

    // MARK: - 全屏

    func toggleFullScreen() {
        if state.isFullScreen { return window?.toggleFullScreen(nil) ?? () }
        let isEntering = !state.isExclusiveFullScreen
        state.isExclusiveFullScreen = isEntering
        guard isEntering else { return resetBar() }
        let staysLocal = session.canControl && !sendsShortcuts.value
        show(RemoteDesktopContent.fullScreenNote(shortcutsStayLocal: staysLocal), seconds: staysLocal ? 6 : 3.2)
    }

    private func leaveExclusiveFullScreen() {
        guard state.isExclusiveFullScreen else { return }
        state.isExclusiveFullScreen = false
        resetBar()
    }

    private func handleEscape(_ action: RemoteDesktopKeyboardCapture.EscapeAction) {
        switch action {
        case .toggleFullScreen: toggleFullScreen()
        case .releaseInput:
            if state.isExclusiveFullScreen { leaveExclusiveFullScreen() } else if state.isFullScreen { window?.toggleFullScreen(nil) }
            show(String(localized: "已释放键盘捕获 · 快捷键已交回本机"), seconds: 2.5)
        }
    }

    // MARK: - 窗口与会话

    private func connectWindow() {
        exclusive.onToggleRequested = { [weak self] in self?.toggleFullScreen() }
        exclusive.onEscapeAction = { [weak self] in self?.handleEscape($0) }
        exclusive.onForceExit = { [state] in state.isExclusiveFullScreen = false }
        let session = session, client = client, model = model
        session.onClipboard = { [weak self] in self?.show(RemoteDesktopMacPasteSource.receive($0)) }
        session.onNote = { [weak self] in self?.show($0, seconds: 6) }
        let ownerID = ObjectIdentifier(session)
        session.onMenuSubmenuUpdate = { RemoteMenuBarSwitcher.shared.applySubmenuUpdate(ownerID: ownerID, path: $0, items: $1) }

        observe({ [state] in (state.isWindowKey, session.state) }, apply: { [weak self] _ in self?.syncMenuBar() })
        observe({ [state] in (session.menuSnapshot, state.showsStats, state.nativeWindowMode) }, apply: { [weak self] _ in self?.applyMirroredMenu() })
        var last = client.state
        observe({ client.state }, apply: {
            guard $0 != last else { return }
            last = $0
            Task { await model.startStreamIfConnected() }
        })
        observe({ session.audioState }, apply: { [weak self] in
            // 那台 Mac 上没开、采集停了、本机输出设备没了：按钮已经复位，这里说一声为什么。
            if case .unavailable(let reason) = $0 { self?.show(reason, seconds: 4) }
        })
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        if let window { center.removeObserver(self, name: nil, object: window) }
        guard let newWindow else { return state.isWindowKey = false }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                     NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: newWindow)
        }
        state.isWindowKey = newWindow.isKeyWindow
        state.isFullScreen = newWindow.styleMask.contains(.fullScreen)
    }

    @objc private func windowChanged(_ note: Notification) {
        switch note.name {
        case NSWindow.didBecomeKeyNotification: state.isWindowKey = true
        case NSWindow.didResignKeyNotification: state.isWindowKey = false
        case NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification:
            state.isFullScreen = true
            state.isExclusiveFullScreen = false
        default: state.isFullScreen = false
        }
    }

    private func syncMenuBar() {
        guard model.isStandaloneWindow, state.isWindowKey, session.state == .streaming, session.supportsWindowMenu else {
            return RemoteMenuBarSwitcher.shared.deactivate(ownerID: ObjectIdentifier(session))
        }
        session.requestWindowMenu(path: nil)
        applyMirroredMenu()
    }

    private func applyMirroredMenu() {
        guard model.isStandaloneWindow, state.isWindowKey, session.state == .streaming, let snapshot = session.menuSnapshot else { return }
        var extras: [RemoteMenuBarSwitcher.ExtraAction] = [
            .init(title: state.showsStats ? String(localized: "隐藏延迟与帧率") : String(localized: "显示延迟与帧率")) { [state] in state.showsStats.toggle() },
        ]
        if let onToggleNativeMode {
            extras.append(.init(title: state.nativeWindowMode ? String(localized: "切换为经典投屏框") : String(localized: "切换为无边框原生窗口")) { onToggleNativeMode() })
        }
        if let promote = promoteToDockApp { extras.append(.init(title: String(localized: "以独立 App 投射（Dock / ⌘Tab）")) { promote() }) }
        if let onDismissWindow { extras.append(.init(title: String(localized: "关闭投影窗口")) { onDismissWindow() }) }
        RemoteMenuBarSwitcher.shared.activate(ownerID: ObjectIdentifier(session), snapshot: snapshot, macName: client.macName, extraAppActions: extras,
                                              onRequestSubmenu: { [session] in session.requestWindowMenu(path: $0) },
                                              onInvoke: { [session] in session.invokeWindowMenu(path: $0, expectedTitle: $1) })
    }

    /// 「以独立 App 投射」；这扇窗口不支持时为 nil。
    var promoteToDockApp: (() -> Void)? {
        guard let macID, let windowID = session.windowID, let directory else { return nil }
        return { [weak self] in
            guard let self else { return }
            let info = session.info
            let summary = RemoteDesktopWindowSummary(id: windowID, app: info?.appName ?? info?.windowTitle ?? "", title: info?.windowTitle ?? "",
                                                     width: info?.displayWidth ?? 960, height: info?.displayHeight ?? 640, pid: info?.appPID, bundleID: info?.appBundleID)
            // 独占全屏在 `.statusBar` 层级：先退出，不然把新弹出的代理窗口盖住。
            leaveExclusiveFullScreen()
            let openWindow = openWindow, dismiss = onDismissWindow
            model.close()
            dismiss?()
            openWindow.openRemoteWindow(summary, macID: macID, directory: directory, forcesDockApp: true)
        }
    }

    // MARK: - 显示器与大小

    func openVirtualDisplay() {
        guard let macID else { return }
        let open = { [openWindow] in openWindow(value: RemoteDesktopWindowID(macID: macID, virtualDisplay: true)) }
        guard session.isVirtualDisplay, let primary = session.info?.displays?.first else { return open() }
        Task { [session] in
            await session.switchDisplay(to: primary.id)
            open()
        }
    }

    var opensVirtualDisplaySeparately: Bool { session.supportsMultiStream && macID != nil && !model.isStandaloneVirtualDisplay }

    func scheduleDisplayReconfigure(immediately: Bool = false) {
        reconfigureTask?.cancel()
        guard !session.isExternal, session.windowID == nil, !model.isStandaloneWindow else { return }
        let size = canvasSize, textScale = RemoteDesktopTextScale.normalized(textScale.value)
        let usesCanvas = fitsCanvas.value && !state.isAnyFullScreen && size.width >= 320 && size.height >= 240
        reconfigureTask = Task { [weak self, session] in
            if !immediately {
                guard (try? await Task.sleep(for: .milliseconds(250))) != nil, self?.canvasSize == size else { return }
            }
            var target = RemoteDesktopWindowModel.requestedPixels()
            if usesCanvas {
                let backing = self?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
                target = (max(640, Int((size.width * backing).rounded()) & ~1), max(480, Int((size.height * backing).rounded()) & ~1),
                          RemoteDesktopRequestSize.pointScale(displayScale: backing))
            }
            await session.reconfigureDisplay(maxWidth: target.width, maxHeight: target.height, pointScale: target.scale, displayTextScale: textScale)
        }
    }

    private func scheduleWindowRefit(_ size: CGSize) {
        refitTask?.cancel()
        guard fitsWindow.value, session.windowID != nil, session.windowFit != nil, size.width > 0, size.height > 0 else { return }
        refitTask = Task { [weak self, session] in
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil, self?.canvasSize == size, let fit = RemoteDesktopWindowFit.size(canvas: size, textScale: 1) else { return }
            await session.refitWindow(to: fit)
        }
    }

    // MARK: - 窗口墙

    /// 选「只看哪一个窗口」：一面带缩略图的窗口墙（`RemoteWindowWall`）。点一个 = 这扇窗口换成只看它；
    /// 格子上的箭头（或 ⌘↩）= 另开一扇窗口看。
    func showWindowWall() {
        state.isPickingWindow = true
        var options = [windowOption(String(localized: "适应屏幕大小"), String(localized: "结束后恢复原尺寸"), fitsWindow)]
        if session.supportsWindowInput {
            options.append(windowOption(String(localized: "独立键鼠"), String(localized: "不移动 Mac 的指针"), independentInput) {
                RemoteWindowProxyHub.shared.applyIndependentInputPreference($0)
            })
        }
        RemoteWindowWallPanel.present(
            RemoteWindowWallModel(client: client, offersApps: session.supportsApps), over: window,
            actions: .init(current: session.windowID.map { .window($0) } ?? .screen, options: options, onPick: { [weak self] in self?.chooseWindow($0.id) },
                           onOpenScreen: { [weak self] in self?.chooseWindow(nil) },
                           onOpenInNewWindow: session.supportsMultiStream && macID != nil ? { [weak self] in self?.openInNewWindow($0) } : nil,
                           onDismiss: { [weak self] in
                               self?.state.isPickingWindow = false
                               self?.focusCanvas()
                           }))
    }

    /// 选项一改就按新的重开这个窗口的流。
    private func windowOption(_ title: String, _ detail: String, _ preference: Preference<Bool>, onChange: @escaping (Bool) -> Void = { _ in }) -> RemoteWindowWallActions.Option {
        .init(title: title, detail: detail, isOn: { preference.value }, set: { [weak self] in
            guard $0 != preference.value else { return }
            preference.value = $0
            onChange($0)
            if let self, let id = session.windowID { chooseWindow(id) }
        })
    }

    private func openInNewWindow(_ window: RemoteDesktopWindowSummary) {
        guard let macID, let directory else { return }
        leaveExclusiveFullScreen()
        Task { [weak self, openWindow] in
            // 这扇正在看的就是它：先切回整个屏幕，避免被新窗口挤掉。
            if let self, !model.isStandaloneWindow, session.windowID == window.id { await switchWindow(to: nil) }
            openWindow.openRemoteWindow(window, macID: macID, directory: directory)
        }
    }

    private func chooseWindow(_ id: UInt32?) { Task { await switchWindow(to: id) } }

    /// 换成只看这个窗口（nil = 整个屏幕），按此刻的窗口选项。
    private func switchWindow(to id: UInt32?) async {
        let fit = id != nil && fitsWindow.value && canvasSize.width > 0 && canvasSize.height > 0 ? RemoteDesktopWindowFit.size(canvas: canvasSize, textScale: 1) : nil
        await session.switchWindow(to: id, fit: fit, independentInput: independentInput.value)
    }

    // MARK: - 遮罩

    private func connectOverlays() {
        // 内容没变就不重建：输到一半的密码框不能丢。
        var shown: RemoteDesktopOverlay?
        observe({ [weak self] in self?.stateOverlay ?? .none }, apply: { [weak self] overlay in
            guard let self, overlay != shown else { return }
            shown = overlay
            stateLayer.show(view(overlay))
        })
        var shownLock: RemoteDesktopOverlay?
        observe({ [weak self] in self?.lockOverlay ?? .none }, apply: { [weak self] overlay in
            guard let self, overlay != shownLock else { return }
            shownLock = overlay
            lockLayer.show(view(overlay))
        })
        var shownPrompt: RemoteDesktopOverlay?, promptID: UInt32?
        observe({ [weak self] in (self?.promptOverlay ?? .none, self?.session.screen.authPrompt?.id) }, apply: { [weak self] overlay, id in
            guard let self else { return }
            if id != promptID {
                let isGone = promptID != nil && id == nil
                promptID = id
                state.promptError = nil
                if isGone { focusCanvas() }
            }
            guard overlay != shownPrompt else { return }
            shownPrompt = overlay
            promptLayer.show(view(overlay))
        })
    }

    private var stateOverlay: RemoteDesktopOverlay {
        if case .awaitingApproval(let code) = client.state { return .pairing(code) }
        if case .failed(let message) = client.state, session.state != .streaming {
            return .notice(.init(title: String(localized: "无法连接 \(client.macName)"), message: message, buttons: [.restart] + (onDiagnose == nil ? [] : [.diagnose])))
        }
        if session.watchOnly, let other = session.occupiedBy, case .failed = session.state {
            // 旁观被拒：别的设备正看着那台 Mac。旁观会把它挤掉，让人决定（也可以点顶栏的「接管」，或者关掉这扇窗口）。
            return .notice(.init(title: String(localized: "\(other) 正在看 \(client.macName) 的屏幕"), message: String(localized: "旁观将结束对方的远程桌面。关闭此窗口则不受影响。"),
                                 buttons: [.watchAnyway]))
        }
        if let notice = session.notice(macName: client.macName, showsClose: false) {
            return .notice(.init(isWorking: notice.spinner, title: notice.title, message: notice.message, isDim: notice.dim, buttons: notice.actions.map(RemoteDesktopOverlay.Button.session)))
        }
        return session.controlCaption.map(RemoteDesktopOverlay.caption) ?? .none
    }

    /// 那台 Mac 停在锁屏：在这里输登录密码解锁（不保存）。解锁后那台 Mac 进入帘幕，锁屏状态由它推来，这层自然消失。
    /// 什么时候显示见 `lockPrompt`；没开远程解锁时只在底部提示一句，不挡画面（仍可直接在锁屏上输密码）。
    private var lockOverlay: RemoteDesktopOverlay {
        switch session.lockPrompt(macName: client.macName) {
        case .none: .none
        case .caption(let text): .caption(text)
        case .unlock:
            .notice(.init(isWorking: state.isUnlocking, title: String(localized: "\(client.macName) 已锁定"),
                          message: state.unlockError ?? String(localized: "输入那台 Mac 的登录密码。解锁后进入帘幕，密码不会保存。"),
                          footnote: session.autoUnlockHint(macName: client.macName), buttons: state.isUnlocking ? [] : [.unlock]))
        }
    }

    /// 那台 Mac 屏上有要 Touch ID / 密码的系统框：在这里填它的登录密码（不保存），或取消那个请求。
    /// 不盖住画面，只在底部放一张卡片：框本身还要看得见。什么时候显示见 `authPromptBanner`。
    private var promptOverlay: RemoteDesktopOverlay {
        switch session.authPromptBanner(macName: client.macName) {
        case .none: .none
        case .caption(let text): .caption(text)
        case .actionable(let prompt, let title, let message):
            .prompt(prompt, title: title, message: state.promptError ?? message, isWorking: state.isAnsweringPrompt)
        }
    }

    private func view(_ overlay: RemoteDesktopOverlay) -> NSView? {
        switch overlay {
        case .none: nil
        case .pairing(let code): RemoteDesktopCover(RemoteMacPairingCode.content(macName: client.macName, code: code), opacity: 1)
        case .caption(let text): RemoteDesktopBottomLayer(RemoteDesktopCaption(text), isInteractive: false)
        case .notice(let notice): RemoteDesktopCover(noticeContent(notice), opacity: notice.isDim ? 0.45 : 0.75)
        case .prompt(let prompt, let title, let message, let isWorking):
            RemoteDesktopBottomLayer(promptCard(prompt, title, message, isWorking), isInteractive: true)
        }
    }

    private static func label(_ text: String, size: CGFloat, weight: UDTextStyle.Weight = .regular, alpha: CGFloat = 1, width: CGFloat = 420) -> UDLabel {
        let label = UDLabel(text, style: UDTextStyle(size: size, line: size + 6, weight: weight), color: .white.withAlphaComponent(alpha), yieldsWidth: true)
        label.alignment = .center
        label.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        return label
    }

    private func noticeContent(_ notice: RemoteDesktopOverlay.Notice) -> NSView {
        var views: [NSView] = notice.isWorking ? [UDIndeterminateBarView().pinned(width: 140)] : []
        views.append(Self.label(notice.title, size: 15, weight: .semibold))
        if let message = notice.message, !message.isEmpty { views.append(Self.label(message, size: 13, alpha: 0.75)) }
        if notice.buttons == [.unlock] {
            views.append(passwordRow(String(localized: "解锁", comment: "按钮：解锁那台 Mac"), width: 220) { [weak self] in self?.unlock($0) })
        } else if !notice.buttons.isEmpty {
            views.append(UDDialogStack.row(notice.buttons.enumerated().map { index, button in
                UDButtonView(button.title, style: index == 0 ? .primary : .secondary) { [weak self] in self?.perform(button) }
            }, spacing: 8))
        }
        if let footnote = notice.footnote { views.append(Self.label(footnote, size: 12, alpha: 0.6)) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 12
        return stack
    }

    private func promptCard(_ prompt: RemoteDesktopAuthPrompt, _ title: String, _ message: String, _ isWorking: Bool) -> NSView {
        let cancel = UDButtonView(String(localized: "取消请求"), style: .secondary) { [weak self] in self?.answer(prompt, .cancel, nil) }
        let stack = NSStackView(views: [
            Self.label(title, size: 14, weight: .semibold), Self.label(message, size: 12, alpha: 0.75, width: 380),
            isWorking ? UDIndeterminateBarView().pinned(width: 140)
                : passwordRow(String(localized: "填入密码"), width: 200, trailing: [cancel]) { [weak self] in self?.answer(prompt, .fill, $0) },
        ])
        stack.orientation = .vertical
        stack.spacing = 10
        return TintBox(stack, .black.withAlphaComponent(0.8), radius: 12, insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
    }

    /// 密码框一出现就拿到焦点；空着时按钮不可用。
    private func passwordRow(_ title: String, width: CGFloat, trailing: [NSView] = [], submit: @escaping (String) -> Void) -> NSView {
        let field = UDTextFieldView(placeholder: String(localized: "登录密码"), isSecure: true).pinned(width: width)
        let send = { [weak field] in
            guard let field, !field.text.isEmpty else { return }
            let secret = field.text
            field.text = ""
            submit(secret)
        }
        let button = UDButtonView(title, onPress: send)
        button.isEnabled = false
        field.onChange = { [weak button] in button?.isEnabled = !$0.isEmpty }
        field.onSubmit = send
        DispatchQueue.main.async { [weak field] in field?.focus() }
        return UDDialogStack.row([field, button] + trailing, spacing: 8)
    }

    private func perform(_ button: RemoteDesktopOverlay.Button) {
        switch button {
        // 流结束了：先把连接接上（可能已经断了），再开流。
        case .restart, .session(.reconnect): Task { [model] in await model.start() }
        case .session(.retry): Task { [session] in await session.start() }
        case .session(.close): window?.performClose(nil)
        case .watchAnyway: Task { [model] in await model.watchAnyway() }
        case .diagnose: onDiagnose?()
        case .unlock: break
        }
    }

    private func unlock(_ password: String) {
        guard !state.isUnlocking else { return }
        state.isUnlocking = true
        state.unlockError = nil
        Task { [session, state] in
            let outcome = await session.unlock(password: password)
            state.isUnlocking = false
            state.unlockError = outcome.failureMessage
        }
    }

    private func answer(_ prompt: RemoteDesktopAuthPrompt, _ action: RemoteDesktopAuthPromptRequest.Action, _ password: String?) {
        guard !state.isAnsweringPrompt else { return }
        state.isAnsweringPrompt = true
        state.promptError = nil
        Task { [session, state] in
            let outcome = await session.answerAuthPrompt(prompt, action: action, password: password)
            state.isAnsweringPrompt = false
            state.promptError = outcome.failureMessage
        }
    }

    // MARK: - 提示

    func show(_ text: String, seconds: Double = 2.5) { toast.show(text, seconds: seconds) }
}

/// 画面上盖什么。
enum RemoteDesktopOverlay: Equatable {
    enum Button: Equatable {
        case restart, diagnose, watchAnyway, unlock
        case session(RemoteDesktopNotice.Action)

        var title: String {
            switch self {
            case .restart: String(localized: "重试")
            case .diagnose: String(localized: "网络诊断")
            case .watchAnyway: String(localized: "仍要旁观", comment: "别的设备正看着那台 Mac 时：把它挤掉，改由这台 Mac 旁观")
            case .unlock: String(localized: "解锁", comment: "按钮：解锁那台 Mac")
            case .session(let action): action.title
            }
        }
    }

    struct Notice: Equatable {
        var isWorking = false
        var title: String
        var message: String?
        var footnote: String?
        /// 半透明（画面还在底下，比如重连中）。
        var isDim = false
        var buttons: [Button] = []
    }

    case none, pairing(String), caption(String), notice(Notice)
    case prompt(RemoteDesktopAuthPrompt, title: String, message: String, isWorking: Bool)
}
