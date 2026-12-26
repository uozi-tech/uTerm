import AppKit
import Observation
import SwiftUI
import UDesignKit

/// 这时标题改成跟在红绿灯后面，放不下就截断。
struct RemoteDesktopTitleBar<Title: View, Trailing: View>: View {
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
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentWindowInput = true
    @AppStorage(DefaultsKey.remoteDesktopTextScale) private var desktopTextScale = RemoteDesktopTextScale.standard
    @AppStorage(DefaultsKey.remoteDesktopFitCanvas) private var fitCanvas = false
    @State private var canvasSize = CGSize.zero
    @State private var refitTask: Task<Void, Never>?
    @State private var displayReconfigureTask: Task<Void, Never>?
    @State private var password = ""
    @State private var unlocking = false
    @State private var unlockError: String?
    /// 替那台 Mac 的验证框填的密码（不保存）、在途、失败原因。
    @State private var authPassword = ""
    @State private var authWorking = false
    @State private var authError: String?
    /// 窗口墙开着（全屏时顶栏跟着留在屏幕上）。
    @State private var pickingWindow = false
    /// 窗口墙收起时把键盘焦点还给画布，接着打字就进那台 Mac。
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
        fullScreenBarVisible || pickingWindow || session.state != .streaming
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
                        show(String(localized: "发送 ⌘Tab 等系统快捷键，需在「系统设置 › 隐私与安全性 › \(SystemControlPermission.current.name)」中允许 uTerm。"),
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
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                canvasSize = size
                if !(model.isStandaloneWindow && nativeWindowMode) {
                    scheduleWindowRefit(size)
                }
                if fitCanvas, !isAnyFullScreen, session.windowID == nil, !session.isExternal {
                    scheduleDisplayReconfigure(for: size)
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
        // 场景窗口的标题栏显隐与 `.resizable` 归 SwiftUI 管：只在上面的控制器里改 AppKit，它下一次更新就写回去，
        // 藏好的标题栏又露出来、三颗红绿灯重新长出来（灰、灰、绿），压在那台 Mac 的菜单栏上。所以同样的意思要告诉它。
        .toolbarVisibility(isExclusiveFullScreen ? .hidden : .automatic, for: .windowToolbar)
        .windowResizeBehavior(isExclusiveFullScreen ? .disabled : .automatic)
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
            displayReconfigureTask?.cancel()
            displayReconfigureTask = nil
            isExclusiveFullScreen = false
            session.onMenuSubmenuUpdate = nil
            RemoteMenuBarSwitcher.shared.deactivate(ownerID: ObjectIdentifier(session))
        }
        .onChange(of: isAnyFullScreen) { _, _ in
            if fitCanvas { scheduleDisplayReconfigure(for: canvasSize, immediate: true) }
        }
        .onChange(of: session.state) { _, _ in syncRemoteMenuBar() }
        .onChange(of: session.menuSnapshot) { _, _ in applyMirroredMenuIfKey() }
        .onChange(of: client.state) { _, _ in Task { await model.startStreamIfConnected() } }
        .onChange(of: session.audioState) { _, state in
            // 那台 Mac 上没开、采集停了、本机输出设备没了：按钮已经复位，这里说一声为什么。
            if case .unavailable(let reason) = state { show(reason, seconds: 4) }
        }
        .onChange(of: session.screen.authPrompt?.id) { oldID, newID in
            if oldID != nil, newID == nil {
                authPassword = ""
                authError = nil
                canvasFocusToken += 1
            }
        }
    }

    private func toggleFullScreen() {
        if isFullScreen {
            NSApp.keyWindow?.toggleFullScreen(nil)
        } else {
            let entering = !isExclusiveFullScreen
            isExclusiveFullScreen = entering
            if entering {
                let staysLocal = session.canControl && !sendSystemShortcuts
                show(Self.fullScreenNote(shortcutsStayLocal: staysLocal), seconds: staysLocal ? 6 : 3.2)
            } else {
                resetFullScreenBarTasks()
            }
        }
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
        guard let directory else { return }
        let info = session.info
        let window = RemoteDesktopWindowSummary(id: windowID, app: info?.appName ?? info?.windowTitle ?? "", title: info?.windowTitle ?? "",
                                                width: info?.displayWidth ?? 960, height: info?.displayHeight ?? 640,
                                                pid: info?.appPID, bundleID: info?.appBundleID)
        // 若当前处于独占全屏（`.statusBar` 层级），先退出独占全屏避免把新弹出的代理窗口盖住。
        if isExclusiveFullScreen {
            isExclusiveFullScreen = false
            resetFullScreenBarTasks()
        }
        let dismiss = onDismissWindow
        model.close()
        dismiss?()
        openWindow.openRemoteWindow(window, macID: macID, directory: directory, forcesDockApp: true)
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
                .foregroundStyle(UD.accentInk)
            Text("虚拟扩展屏", comment: "远程桌面：按需创建的独立虚拟扩展屏标记")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background {
            Capsule()
                .fill(UD.accentInk.opacity(0.16))
                .overlay { Capsule().strokeBorder(UD.accentLine.opacity(0.32), lineWidth: 0.5) }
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
                        presentWindowWall()
                    }
                }
                if session.canControl {
                    barButton("command", active: sendSystemShortcuts,
                              help: sendSystemShortcuts
                                ? String(localized: "⌘Tab 等系统快捷键发给那台 Mac。点按改为留在本机。")
                                : String(localized: "⌘Tab 等系统快捷键留在本机。点按改为发给那台 Mac。")) {
                        sendSystemShortcuts.toggle()
                        // 按钮开和关只差一点底色，误点了看不出来：说清楚现在发给谁。
                        show(Self.systemShortcutsNote(sent: sendSystemShortcuts))
                    }
                }
                if session.supportsAudio {
                    barButton(session.isAudioOn ? "speaker.wave.2.fill" : "speaker.slash", active: session.isAudioOn,
                              help: session.isAudioOn ? String(localized: "关闭声音")
                                                      : String(localized: "打开声音")) {
                        session.toggleAudio()
                    }
                }
                if !session.isExternal, session.windowID == nil, !session.watchOnly {
                    textScaleMenu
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

    /// 整屏桌面原生 HiDPI 文字缩放（100% / 125% / 150%）与非全屏「适应窗口」菜单。
    private var textScaleMenu: some View {
        let currentScale = RemoteDesktopTextScale.normalized(desktopTextScale)
        let active = currentScale > 1.01 || (fitCanvas && !isAnyFullScreen)
        return Menu {
            Button {
                fitCanvas.toggle()
                scheduleDisplayReconfigure(for: canvasSize, immediate: true)
            } label: {
                if fitCanvas {
                    Label(String(localized: "适应窗口"), systemImage: "checkmark")
                } else {
                    Text("适应窗口")
                }
            }
            Divider()
            ForEach([
                (RemoteDesktopTextScale.standard, "\(String(localized: "标准", comment: "远程窗口的文字大小")) (100%)"),
                (RemoteDesktopTextScale.large, "\(String(localized: "大", comment: "远程窗口的文字大小")) (125%)"),
                (RemoteDesktopTextScale.extraLarge, "\(String(localized: "特大", comment: "远程窗口的文字大小")) (150%)"),
            ], id: \.0) { scale, title in
                Button {
                    desktopTextScale = scale
                    scheduleDisplayReconfigure(for: canvasSize, immediate: true)
                } label: {
                    if abs(currentScale - scale) < 0.01 {
                        Label { Text(verbatim: title) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: title)
                    }
                }
            }
        } label: {
            Image(systemName: "textformat.size")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? .white : .white.opacity(0.6))
                .frame(width: 28, height: 24)
                .background(Color.white.opacity(active ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "文字大小"))
        .accessibilityLabel(Text("文字大小"))
    }

    private func scheduleDisplayReconfigure(for size: CGSize, immediate: Bool = false) {
        displayReconfigureTask?.cancel()
        guard !session.isExternal, session.windowID == nil, !model.isStandaloneWindow else { return }
        let targetTextScale = RemoteDesktopTextScale.normalized(desktopTextScale)
        let useCanvas = fitCanvas && !isAnyFullScreen && size.width >= 320 && size.height >= 240
        displayReconfigureTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, canvasSize == size else { return }
            }
            let targetWidth: Int
            let targetHeight: Int
            let targetPointScale: Double
            if useCanvas {
                let backing = NSApp.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                targetWidth = max(640, Int((size.width * backing).rounded()) & ~1)
                targetHeight = max(480, Int((size.height * backing).rounded()) & ~1)
                targetPointScale = RemoteDesktopRequestSize.pointScale(displayScale: backing)
            } else {
                let full = RemoteDesktopWindowModel.requestedPixels()
                targetWidth = full.width
                targetHeight = full.height
                targetPointScale = full.scale
            }
            await session.reconfigureDisplay(maxWidth: targetWidth, maxHeight: targetHeight,
                                             pointScale: targetPointScale, displayTextScale: targetTextScale)
        }
    }

    // MARK: - 窗口墙

    /// 选「只看哪一个窗口」：一面带缩略图的窗口墙（`RemoteWindowWall`）。点一个 = 这扇窗口换成只看它；
    /// 格子上的箭头（或 ⌘↩）= 另开一扇窗口看。
    private func presentWindowWall() {
        pickingWindow = true
        var options = [RemoteWindowWallActions.Option(id: "fit", title: "适应屏幕大小", detail: "结束后恢复原尺寸",
                                                      isOn: windowOptionBinding($fitsWindow))]
        if session.supportsWindowInput {
            options.append(.init(id: "input", title: "独立键鼠", detail: "不移动 Mac 的指针",
                                 isOn: windowOptionBinding($independentWindowInput) { value in
                                     RemoteWindowProxyHub.shared.applyIndependentInputPreference(value)
                                 }))
        }
        RemoteWindowWallPanel.present(
            RemoteWindowWallModel(client: client, offersApps: session.supportsApps), over: NSApp.keyWindow,
            actions: .init(current: session.windowID.map { .window($0) } ?? .screen, options: options,
                           onPick: { chooseWindow($0.id) }, onOpenScreen: { chooseWindow(nil) },
                           onOpenInNewWindow: session.supportsMultiStream && macID != nil ? { openInNewWindow($0) } : nil,
                           onDismiss: {
                               pickingWindow = false
                               canvasFocusToken += 1
                           }))
    }

    /// 选项一改就按新的重开这个窗口的流。
    private func windowOptionBinding(_ source: Binding<Bool>, onChange: ((Bool) -> Void)? = nil) -> Binding<Bool> {
        Binding(get: { source.wrappedValue }, set: { value in
            guard value != source.wrappedValue else { return }
            source.wrappedValue = value
            onChange?(value)
            applyWindowOptions()
        })
    }

    private func openInNewWindow(_ window: RemoteDesktopWindowSummary) {
        guard let macID else { return }
        // 从独占全屏弹出远端窗口时先退出独占全屏，避免 `.statusBar` 层级把新代理窗盖住。
        if isExclusiveFullScreen {
            isExclusiveFullScreen = false
            resetFullScreenBarTasks()
        }
        Task {
            // 这扇正在看的就是它：先切回整个屏幕，避免被新窗口挤掉。
            if !model.isStandaloneWindow, session.windowID == window.id { await switchWindow(to: nil) }
            openWindow.openRemoteWindow(window, macID: macID, directory: directory)
        }
    }

    private var desiredWindowFit: CGSize? {
        guard fitsWindow, canvasSize.width > 0, canvasSize.height > 0 else { return nil }
        return RemoteDesktopWindowFit.size(canvas: canvasSize, textScale: 1.0)
    }

    private func chooseWindow(_ id: UInt32?) {
        Task { await switchWindow(to: id) }
    }

    private func applyWindowOptions() {
        if let id = session.windowID { chooseWindow(id) }
    }

    /// 换成只看这个窗口（nil = 整个屏幕），按此刻的窗口选项。
    private func switchWindow(to id: UInt32?) async {
        await session.switchWindow(to: id, fit: id == nil ? nil : desiredWindowFit,
                                   independentInput: independentWindowInput)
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
        case .streaming: return session.watchOnly ? UD.accentInk : session.canControl ? UD.success : UD.warning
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
                   message: unlockError ?? String(localized: "输入那台 Mac 的登录密码。解锁后进入帘幕，密码不会保存。"),
                   footnote: session.autoUnlockHint(macName: client.macName)) {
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
                            UDTextField(placeholder: String(localized: "登录密码"), text: $authPassword, autoFocus: true,
                                        isSecure: true)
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

    private func notice<Buttons: View>(spinner: Bool, title: String, message: String?, footnote: String? = nil, dim: Bool = false,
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
                if let footnote {
                    Text(footnote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .padding(.top, 4)
                }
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
