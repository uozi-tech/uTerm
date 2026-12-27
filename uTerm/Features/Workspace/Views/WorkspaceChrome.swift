import UDesignKit
import QuartzCore
import SwiftUI
import AppKit

enum ServerChromeTitle {
    nonisolated static func serverTitle(serverName: String, groupName: String?) -> String {
        let group = groupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !group.isEmpty else { return serverName }
        return "\(serverName) · \(group)"
    }

    nonisolated static func sftpWindowTitle(serverName: String, groupName: String?) -> String {
        windowTitle(serverTitle(serverName: serverName, groupName: groupName), kind: "SFTP")
    }

    nonisolated static func terminalWindowTitle(serverName: String, groupName: String?) -> String {
        windowTitle(serverTitle(serverName: serverName, groupName: groupName),
                    kind: String(localized: "终端", comment: "窗口类型，用于窗口标题「主机 — 终端」"))
    }

    nonisolated static func portForwardWindowTitle(serverName: String, groupName: String?) -> String {
        windowTitle(serverTitle(serverName: serverName, groupName: groupName),
                    kind: String(localized: "端口转发", comment: "窗口类型，用于窗口标题「主机 — 端口转发」"))
    }

    nonisolated static func parallelRunWindowTitle(commandName: String?) -> String {
        windowTitle(commandName ?? "", kind: String(localized: "并行执行", comment: "窗口类型，用于窗口标题"))
    }

    nonisolated static func localShellWindowTitle(tabTitle: String?) -> String {
        windowTitle(tabTitle ?? "", kind: String(localized: "本机终端", comment: "窗口类型，用于窗口标题"))
    }

    /// Dock 菜单、「窗口」菜单和调度中心列出的窗口标题：内容在前、窗口类型在后，
    /// 同一台服务器开多个窗口时也分得清。没有内容时只显示类型。
    private nonisolated static func windowTitle(_ subject: String, kind: String) -> String {
        subject.isEmpty ? kind : "\(subject) — \(kind)"
    }
}

/// 自绘标题栏里居中的标题，跟系统标题一致：窗口在前台（key 或 main）用主文字色，退到后台变灰。不用强调色：强调色只给
/// 选中态和可点的控件。纯展示，鼠标穿过去，否则会截走标题栏上的双击（缩放）和拖动。
final class WindowTitleLabel: NSView {
    private let label: UDLabel
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// - Parameter accessory: 标题右边的（连接状态）。
    init(monospaced: Bool = false, accessory: NSView? = nil) {
        label = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: monospaced ? .regular : .medium, isMonospaced: monospaced), lines: 1, truncation: monospaced ? .byTruncatingMiddle : .byTruncatingTail)
        super.init(frame: .zero)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = UDDialogStack.row([label] + [accessory].compactMap { $0 }, spacing: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: centerXAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor), row.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor)])
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.recolor() } })
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    var text: String {
        get { label.text }
        set { label.text = newValue }
    }

    private func recolor() { label.color = window?.isKeyWindow == true || window?.isMainWindow == true ? UDNSColor.text : UDNSColor.text3 }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        recolor()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 只写窗口标题，给会随内容变化的标题用。不走 `ChromeView`：它每次更新都要重排红绿灯、遍历视图树去玻璃，
/// 跟不上 shell 标题的变化频率。
final class WindowTitleView: NSView {
    var title = "" { didSet { apply() } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply()
    }

    private func apply() {
        guard let window, !title.isEmpty, window.title != title else { return }
        window.title = title
    }
}

struct WindowTitleBinding: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> WindowTitleView { WindowTitleView() }
    func updateNSView(_ nsView: WindowTitleView, context: Context) { nsView.title = title }
}

/// 自绘标题栏里的连接状态：圆点（连着、连接中会呼吸，动画在 Core Animation 里，不占主线程）加文字，外裹胶囊。
final class StatusPill: NSView {
    private let dot = UDStatusDotView(color: .clear, diameter: 7)
    private let label = UDLabel(style: .label, lines: 1)
    private var capsule = NSColor.clear

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        fill(with: UDDialogStack.row([dot, label], spacing: 5), insets: NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 8))
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] { setContentHuggingPriority(.required, for: axis) }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(String(localized: "连接状态"))
        for view in [dot, label] as [NSView] { view.setAccessibilityElement(false) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, dot color: NSColor, text textColor: NSColor, fill: NSColor, pulses: Bool) {
        label.text = text
        label.color = textColor
        dot.color = color
        dot.pulses = pulses
        capsule = fill
        setAccessibilityValue(text)
        needsDisplay = true
    }

    func show(_ state: TerminalSession.ConnectionState) {
        let display = ConnectionStatusDisplay(state: state), color = NSColor(display.tint.color), isIdle = state == .idle
        show(display.label, dot: color, text: isIdle ? UDNSColor.text2 : color, fill: isIdle ? NSColor(UD.uw03) : color.withAlphaComponent(0.14), pulses: state == .connected || state == .connecting)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = capsule.cgColor }
        layer?.cornerRadius = bounds.height / 2
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 工作区窗口自绘的标题栏，直接画在窗口画布上，38 高：让开红绿灯后是「文件」开关，居中主机名和连接状态，右端 Agent、
/// 端口转发、设置。空白处拖动窗口。
final class WorkspaceTitleBar: SettingsSectionView {
    init(workspace: WorkspaceModel, title: @escaping () -> String, forwardCount: @escaping () -> Int, onOpenForwarding: @escaping () -> Void) {
        super.init()
        fill(with: WindowDragHandle.DragView(fill: WS.canvasNSColor))
        let status = StatusPill(), name = WindowTitleLabel(accessory: status)
        fill(with: name, insets: NSEdgeInsets(top: 0, left: 110, bottom: 0, right: 110))
        let files = WindowIconButton("sidebar.leading", String(localized: "显示/隐藏文件（⌥⌘1）")) { workspace.toggleLeftSidebar() }
        let agent = WindowIconButton("bubble.left", "") { workspace.toggleRightInspector() }
        let forwarding = WindowIconButton("arrow.left.arrow.right", String(localized: "端口转发"), onPress: onOpenForwarding)
        let settings = WindowIconButton("gearshape", String(localized: "设置（⌘,）")) { AppWindowOpener()(id: SettingsWindow.id) }
        fill(with: PassthroughRow(filling: [NSView().pinned(width: 68), files, UDDialogStack.spacer(), agent, forwarding, settings], spacing: 4), insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        _ = pinned(height: TerminalTabBar.height)
        observe {
            name.text = title()
            let state = workspace.focusedTerminalSession()?.connectionState
            status.isHidden = state == nil
            if let state { status.show(state) }
            let isShown = workspace.uiState.rightInspectorPresented
            agent.button.systemImage = isShown ? "bubble.left.fill" : "bubble.left"
            agent.help = isShown ? String(localized: "隐藏 Agent（⌥⌘2）") : String(localized: "显示 Agent（⌥⌘2）")
            agent.isSelected = isShown
            forwarding.badgeCount = forwardCount()
        }
    }
}

/// 关掉 AppKit 的「窗口移动时按屏幕布局调整位置」。
///
/// 这个配置默认开启：窗口换屏时，AppKit 经 `-[NSWindow _setFrameAfterMove:]` →
/// `_adjustWindowFrame:forMoveFromScreen:toScreen:` 把窗口挪到它在目标屏记住的位置。
/// 用户正在拖动时也一样，而系统拖动按增量继续，光标与窗口的相对位置就一直错开，严重时
/// 光标落到窗口外。AppKit 首次用到时才读取并缓存，所以要在创建任何窗口之前调用。
enum WindowMoveBehavior {
    nonisolated static let screenLayoutAdjustKey = DefaultsKey.screenLayoutAdjustOnWindowMove

    nonisolated static func disableScreenLayoutAdjustment() {
        UserDefaults.standard.register(defaults: [screenLayoutAdjustKey: false])
    }
}

/// 把窗口顶部的系统标题栏带从 WindowServer 的拖动区里摘掉，窗口只能经 `WindowDragHandle`
/// 拖动。必须挂在窗口根视图的最外层（比 `.background` 铺的底色更靠外）。
///
/// 不摘的后果：透明标题栏的顶部约 32pt 归 WindowServer 管，按下就开始移窗，早于 mouseDown。
/// 手柄的 `performDrag` 再叠上来，AppKit 就收不到拖动开始（日志里的 `Window move completed
/// without beginning`），于是拖动中每约 100ms 把旧位置约束后写回窗口。快速跨屏时这一下写回
/// 把窗口拽开，之后系统按增量继续拖，光标和窗口的相对位置就永久错开了。
///
/// 为什么不靠手柄自己声明可命中形状：SwiftUI 把窗口里所有可命中内容的并集当防拖动区，这个
/// 并集一旦包含整个窗口（`NSHostingView` 的 `preventionRegionCoversEntireWindow`），结果
/// 就作废、按「没有防拖动区」处理。uTerm 的窗口铺满了可命中内容，正好触发。这里在根部直接
/// 声明这个类别的形状，子视图不再参与并集，判断也就不会触发。
///
/// `0x100` 是 `ContentShapeKinds.windowDragPreventionUnderTitlebar` 的值（私有符号，macOS
/// 27.2 实测），用的是公开的 `init(rawValue:)`。系统改了这个值只会退回旧的跳动，不会崩；
/// `WindowDragRegionTests` 会报出来。
struct TitlebarDragRegion: ViewModifier {
    private static let preventionUnderTitlebar = ContentShapeKinds(rawValue: 0x100)

    func body(content: Content) -> some View {
        content.contentShape(Self.preventionUnderTitlebar, Band())
    }

    /// 根视图的坐标从安全区顶部算起，标题栏带在 y < 0 那一侧。往上多留足够高度，往下多盖
    /// 10pt 防标题栏高度有出入；形状只影响拖动区，不影响点击。
    private nonisolated struct Band: Shape {
        nonisolated func path(in rect: CGRect) -> Path {
            Path(CGRect(x: 0, y: -100, width: rect.width, height: 110))
        }
    }
}

/// 让自绘标题栏的空白处充当**窗口拖动手柄**：仅在本 NSView 命中区按下并拖动才移动
/// 窗口。取代窗口级 `isMovableByWindowBackground`——后者把整窗背景都变成拖动区，连
/// `WorkspaceColumns` 的列分隔条、`UPaneSplitterView` 的终端分屏手柄都被 AppKit 抢成
/// 「拖窗口」，导致无法调宽。标题栏上的按钮 / 红绿灯是更靠前的控件，点击会被它们
/// 自身消费，不会落到手柄；故只有标题栏空白处拖动才移窗。顺带画上 `UD.panel` 实色
/// 底（取代原 `.background(UD.panel)`）——若再叠一层 SwiftUI 色块会遮挡命中、夺走拖动。
///
/// 标题栏里的**纯展示内容**（居中标题文字、状态胶囊等）必须 `.allowsHitTesting(false)`：
/// 带 `.help` 的 `Text`、带 `Capsule` 底的胶囊都会被 SwiftUI 判为可命中，宿主视图随即
/// 截走 mouseDown，`DragView` 收不到 —— 表现为「双击标题栏文字不缩放、按住文字拖不动窗口」
/// （2026-09-09 在 1.10.3 实测：双击空白处缩放正常，双击服务器名 / 状态胶囊无反应）。
struct WindowDragHandle: NSViewRepresentable {
    /// 手柄实色底。旧分区窗口用 `UD.panel`（默认）；分区方案 v3 的窗口（标题栏在画布上）
    /// 传 `WS.canvasNSColor`。
    var fill: NSColor = WS.panelNSColor

    func makeNSView(context: Context) -> NSView {
        DragView(fill: fill)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        private let fill: NSColor

        init(fill: NSColor) {
            self.fill = fill
            super.init(frame: .zero)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// 拖动由 `performDrag` 发起，不交给 WindowServer（见 `TitlebarDragRegion`）。
        override var mouseDownCanMoveWindow: Bool { false }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = fill.cgColor }
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            // 双击标题栏遵循系统「双击标题栏时」偏好（最小化 / 缩放 / 不操作）。
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: DefaultsKey.appleActionOnDoubleClick) {
                case "Minimize": window.miniaturize(nil)
                case "None":     break
                default:         window.zoom(nil)   // 缺省 = Maximize/Zoom
                }
                return
            }
            window.performDrag(with: event)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }
}

/// 把工作区 `NSWindow` 配成**自绘扁平深色窗口**：透明标题栏 + full-size content +
/// 红绿灯浮在自绘标题栏上、标题栏可拖动移动窗口（WindowDragHandle，非整窗背景）；
/// 不透明 WS 底色、深色外观。
/// 已无系统 toolbar / NavigationSplitView，理论上不存在系统材质；仍保留一次
/// `NSVisualEffectView` 去玻璃遍历做兜底。
struct WorkspaceWindowChrome: NSViewRepresentable {
    /// 写进 `NSWindow.title`；传空串表示标题另有来源（见 `WindowTitleBinding`）。
    let serverName: String
    /// 窗口钉色。旧分区窗口 = `UD.bg`（默认）；分区方案 v3 的窗口传 `WS.canvasNSColor`，
    /// 与 SwiftUI 根视图的 `UD.pageBg` 同值。
    var background: NSColor = WS.bgNSColor

    func makeNSView(context: Context) -> NSView { ChromeView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? ChromeView else { return }
        // 只在标题或底色变了时重配：窗口根视图每次重算都会走到这里（拖栏宽、拖分屏手柄时每个指针事件一次），
        // `apply()` 要遍历整棵 NSView 树去玻璃、改 styleMask、排红绿灯，每秒做几十遍拖动就卡。
        // 换窗口时 `viewDidMoveToWindow` 自己会 apply；AppKit 复位红绿灯由通知观察者处理。
        guard view.serverName != serverName || view.background != background else { return }
        view.serverName = serverName
        view.background = background
        view.apply()
    }

    final class ChromeView: NSView {
        var serverName: String
        var background: NSColor

        /// - Parameter serverName: 写进窗口标题；空的表示标题另有来源。
        init(serverName: String = "", background: NSColor = WS.bgNSColor) {
            self.serverName = serverName
            self.background = background
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        /// 当前窗口和它三个红绿灯上的通知观察者（换窗口时摘掉重挂，视图释放时摘掉）。
        /// 关窗时视图常常不经 `viewDidMoveToWindow(nil)` 就随窗口释放，不在 deinit 里摘，
        /// 每关一个窗口就在通知中心里留下 11 个观察者。`nonisolated(unsafe)`：只在主线程读写，deinit 里要摘。
        nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []
        nonisolated(unsafe) private var styleMaskObservation: NSKeyValueObservation?
        private var layoutHook: TitlebarLayoutHookView?
        /// 最近一次挂上 `frameDidChangeNotification` 观察者的三颗标准红绿灯实例。
        /// 用弱引用记下实例身份：`styleMask` 移除 `.closable` 再恢复（例如退出独占全屏）时 AppKit 会销毁旧按钮并新建
        /// 三颗 `_NSThemeWidget`，旧引用自动失效，据此可零开销检测并自动重绑观察者与居中。
        private weak var observedCloseButton: NSButton?
        private weak var observedMiniaturizeButton: NSButton?
        private weak var observedZoomButton: NSButton?

        /// 挂在系统 `NSTitlebarView`（红绿灯的直接父视图）里的零尺寸哨兵视图。
        /// AppKit 在改高度、改标题、重排标题栏时走 `-[_NSThemeWidget setFrameOrigin:ignoreRentry:]` 复位红绿灯，
        /// 期间重入锁生效，同步通知回调里改不回去；把本视图标脏后，AppKit 会在**同一帧上屏前**的布局阶段（父标题栏布局刚结束、
        /// 重入锁已释放）立即回调 `layout()` 把红绿灯归位，消除跨帧异步修正造成的 3pt 上下浮动。
        private final class TitlebarLayoutHookView: NSView {
            var onLayout: (() -> Void)?

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                setAccessibilityElement(false)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError() }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func layout() {
                super.layout()
                onLayout?()
            }
        }

        deinit {
            styleMaskObservation?.invalidate()
            windowObservers.forEach(NotificationCenter.default.removeObserver)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeStyleMask()
            observeTitlebarRelayout()
            apply()
            // 透明标题栏 / full-size content 有时首帧后才完全生效，补一刀。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        /// 监听 `NSWindow.styleMask` 变更：当独占全屏或外部控制器移除 `.closable` 再恢复时，
        /// AppKit 会销毁旧按钮并同步创建三颗全新 `_NSThemeWidget` 实例，KVO 在 `setStyleMask:` 落定当刻即可识别并重绑居中。
        private func observeStyleMask() {
            styleMaskObservation?.invalidate()
            styleMaskObservation = nil
            guard let window else { return }
            styleMaskObservation = window.observe(\.styleMask, options: [.new]) { [weak self, weak window] _, _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    if window.styleMask.contains(.fullScreen) {
                        self.layoutHook?.removeFromSuperview()
                        self.layoutHook = nil
                        return
                    }
                    guard self.hasTrafficLightIdentityChanged(in: window) else { return }
                    self.observeTitlebarRelayout()
                    window.standardWindowButton(.closeButton)?.superview?.superview?.layoutSubtreeIfNeeded()
                    Self.centerTrafficLights(window)
                    Self.scheduleTrafficLightCentering(in: window)
                }
            }
        }

        func apply() {
            guard let window else { return }
            // 禁用 AppKit 原生窗口 Tab：uTerm 已有自己的终端标签，系统 Tab 只会重复一层
            // chrome。先收起可能由窗口恢复带回来的 Tab Bar，再禁止本窗口参与后续合并。
            if window.tabbedWindows != nil {
                window.toggleTabBar(nil)
            }
            window.tabbingMode = .disallowed
            window.appearance = nil   // 跟随 NSApp.appearance（AppAppearanceSync 驱动）
            window.isOpaque = true
            window.backgroundColor = background
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            // 不让整窗背景可拖：否则 WorkspaceColumns 的列分隔条 / 分屏手柄的
            // 终端分屏手柄被 AppKit 抢成「拖窗口」，导致无法调宽。改由标题栏里的
            // WindowDragHandle 单独承担拖窗（见下）。
            window.isMovableByWindowBackground = false
            if !serverName.isEmpty { window.title = serverName }   // 供窗口菜单 / 调度中心
            if window.styleMask.contains(.fullScreen) {
                layoutHook?.removeFromSuperview()
                layoutHook = nil
            } else {
                syncTrafficLightObserversIfNeeded(in: window)
                Self.scheduleTrafficLightCentering(in: window)
            }
            // 兜底：清掉任何残留系统材质（正常情况下没有）。
            var root: NSView? = window.contentView
            while let parent = root?.superview { root = parent }
            if let root { Self.deglass(root) }
        }

        private func hasTrafficLightIdentityChanged(in window: NSWindow) -> Bool {
            observedCloseButton !== window.standardWindowButton(.closeButton)
                || observedMiniaturizeButton !== window.standardWindowButton(.miniaturizeButton)
                || observedZoomButton !== window.standardWindowButton(.zoomButton)
        }

        private func syncTrafficLightObserversIfNeeded(in window: NSWindow) {
            if hasTrafficLightIdentityChanged(in: window) {
                observeTitlebarRelayout()
            } else {
                ensureLayoutHook(in: window)
            }
        }

        /// AppKit 在窗口变成 / 失去 key、改尺寸、进出全屏、换屏时会重新布局标准按钮，把红绿灯
        /// 复位到系统默认的 ~32px 居中，比 38px 自绘栏里的图标高约 3pt（实测截图差 6.5px@2x，
        /// user 反馈「红绿灯往下一点，与 icon 一致」）。只在 apply() 时居中一次挡不住这些复位，
        /// 所以在这些时机都再排一次居中（幂等，异步到 AppKit 那轮布局之后）。
        ///
        /// 窗口通知列不全：改窗口标题走 `-[NSTitledFrame _titleDidChange]` → `_updateButtonPositions`，
        /// 当场把按钮放回默认位置，不发上面任何一个通知——终端窗口的标题跟着 shell 标题变
        /// （`WindowTitleBinding`），红绿灯就一直比标签高 3pt（2026-12-01 user 截图）。所以另外盯着
        /// 三个按钮自己的位置：谁把它挪开就挪回去。
        private func observeTitlebarRelayout() {
            windowObservers.forEach(NotificationCenter.default.removeObserver)
            windowObservers.removeAll()
            guard let window else {
                observedCloseButton = nil
                observedMiniaturizeButton = nil
                observedZoomButton = nil
                layoutHook?.removeFromSuperview()
                layoutHook = nil
                return
            }
            observedCloseButton = window.standardWindowButton(.closeButton)
            observedMiniaturizeButton = window.standardWindowButton(.miniaturizeButton)
            observedZoomButton = window.standardWindowButton(.zoomButton)
            ensureLayoutHook(in: window)
            for type in Self.trafficLightTypes {
                guard let button = window.standardWindowButton(type) else { continue }
                button.postsFrameChangedNotifications = true
                // queue: nil = 在改位置的那一下同步回调（主线程）。
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: button, queue: nil
                ) { [weak self, weak button] _ in
                    MainActor.assumeIsolated {
                        guard let self, let button else { return }
                        self.trafficLightMoved(button)
                    }
                })
            }
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                NSWindow.didExitFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
            ]
            // `+=` 保留上面三个按钮的 `frameDidChangeNotification` 观察者；`queue: nil` 让 `didResize`
            // 在 `setFrame(..., display: true)` 上屏之前同步完成标题栏局部布局与红绿灯居中，实时拖高度不闪 3pt。
            windowObservers += names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window else { return }
                        // 系统原生全屏期间红绿灯归系统下拉栏管理，严禁按 38pt 自绘公式压歪按钮。
                        if window.styleMask.contains(.fullScreen) {
                            self.layoutHook?.removeFromSuperview()
                            self.layoutHook = nil
                            return
                        }
                        if name == NSWindow.didExitFullScreenNotification || self.hasTrafficLightIdentityChanged(in: window) {
                            self.observeTitlebarRelayout()
                        } else {
                            self.ensureLayoutHook(in: window)
                        }
                        window.standardWindowButton(.closeButton)?.superview?.superview?.layoutSubtreeIfNeeded()
                        Self.centerTrafficLights(window)
                        Self.scheduleTrafficLightCentering(in: window)
                    }
                }
            }
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: .workspaceWindowChromeNeedsRebind, object: window, queue: nil
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, !window.styleMask.contains(.fullScreen) else { return }
                    self.observeTitlebarRelayout()
                    window.standardWindowButton(.closeButton)?.superview?.superview?.layoutSubtreeIfNeeded()
                    Self.centerTrafficLights(window)
                    Self.scheduleTrafficLightCentering(in: window)
                }
            })
        }

        private func ensureLayoutHook(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen),
                  let container = window.standardWindowButton(.closeButton)?.superview,
                  container.bounds.height < 60 else { return }
            if let layoutHook, layoutHook.superview === container { return }
            layoutHook?.removeFromSuperview()
            let hook = TitlebarLayoutHookView(frame: .zero)
            hook.onLayout = { [weak self, weak hook, weak window] in
                guard let self else {
                    hook?.removeFromSuperview()
                    return
                }
                guard let window, !window.styleMask.contains(.fullScreen) else { return }
                if self.hasTrafficLightIdentityChanged(in: window) {
                    self.observeTitlebarRelayout()
                }
                Self.centerTrafficLights(window)
            }
            container.addSubview(hook)
            layoutHook = hook
        }

        /// 已经排了一次「回头把红绿灯挪回去」，还没跑。
        private var recenterPending = false

        /// 红绿灯的位置变了（我们自己挪的也会进来：那时已经在位，什么都不做）。
        private func trafficLightMoved(_ button: NSView) {
            // 全屏时按钮在系统的浮层里，位置和进出场动画归系统。
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            // 先当场挪回去。AppKit 自己摆按钮的那一下（`-[_NSThemeWidget setFrameOrigin:ignoreRentry:]`）
            // 不认回调里再写的位置：标脏 `layoutHook` 让本帧上屏前的布局阶段立即归位，并兜底在 `.commonModes`
            //（含拖拽改尺寸时的 `.eventTracking`）排一次 run loop 块。
            guard !Self.centerTrafficLight(button) else { return }
            ensureLayoutHook(in: window)
            layoutHook?.needsLayout = true
            guard !recenterPending else { return }
            recenterPending = true
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.recenterPending = false
                    guard let window = self.window, !window.styleMask.contains(.fullScreen) else { return }
                    Self.centerTrafficLights(window)
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        /// 自绘标题栏统一高度——所有自绘标题栏（workspace / SFTP / welcome / keys / settings）
        /// 都用 38，红绿灯按此居中后与栏内自绘元素同处一条水平线。
        static let selfDrawnTitleBarHeight: CGFloat = 38

        /// 标题栏配置会让 AppKit 在下一轮 run loop 重新布局标准按钮；若在 `apply()` 里
        /// 立即改 frame，位置会被恢复成系统默认值。等该轮布局完成后再居中，并先 flush
        /// 尚未执行的布局，确保最终写入的 frame 不再被本轮配置覆盖。
        /// 系统原生全屏下绝不触碰标准按钮，以免压歪全屏下拉栏里的红绿灯。
        static func scheduleTrafficLightCentering(in window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            DispatchQueue.main.async { [weak window] in
                guard let window, !window.styleMask.contains(.fullScreen) else { return }
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                centerTrafficLights(window)
            }
        }

        private static let trafficLightTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

        /// 把窗口红绿灯垂直居中到自绘标题栏高度。系统默认把它们按标准 ~32px 标题栏居中，
        /// 比 38px 自绘栏里居中的图标 / 文字高约 3px，造成「红绿灯与自绘元素不在一条线」
        /// （user 反馈）。这里按 38px 重设其 `frame.origin.y`（幂等）；系统原生全屏下严格跳过。
        static func centerTrafficLights(_ window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            for type in trafficLightTypes {
                guard let button = window.standardWindowButton(type) else { continue }
                centerTrafficLight(button)
            }
        }

        /// 返回按钮现在在不在位（不归我们管的按钮算在位）。
        @discardableResult
        private static func centerTrafficLight(_ button: NSView) -> Bool {
            guard let container = button.superview,
                  button.window?.styleMask.contains(.fullScreen) != true else { return true }
            // 容错：superview 必须是标准标题栏视图（当前系统高约 32）。若不是（高度异常），
            // 不动按钮——避免把红绿灯算到窗口中间/外面。
            guard container.bounds.height < 60 else { return true }
            // AppKit 左下原点：container 顶边贴窗口顶，从顶往下 height/2 处放按钮中心。
            let y = container.bounds.height - selfDrawnTitleBarHeight / 2 - button.frame.height / 2
            guard abs(button.frame.origin.y - y) > 0.01 else { return true }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: y))
            CATransaction.commit()
            return abs(button.frame.origin.y - y) <= 0.01
        }

        private static func deglass(_ view: NSView) {
            if let effect = view as? NSVisualEffectView {
                effect.blendingMode = .withinWindow
                effect.state = .inactive
                effect.material = .windowBackground
            }
            for sub in view.subviews { deglass(sub) }
        }
    }
}

nonisolated extension Notification.Name {
    /// 窗口 `styleMask` 经外部控制器（如退出独占全屏）恢复并重建三颗标准红绿灯后，通知 `WorkspaceWindowChrome` 立即重绑观察者并居中。
    static let workspaceWindowChromeNeedsRebind = Notification.Name("com.uozi.uTerm.workspaceWindowChromeNeedsRebind")
}
