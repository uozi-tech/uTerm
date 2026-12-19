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

/// 自绘标题栏里标题文字的颜色，跟系统标题一致：窗口在前台（key 或 main）用主文字色，退到后台变灰。
/// 不用强调色：强调色只给选中态和可点的控件。
private struct WindowTitleForeground: ViewModifier {
    @Environment(\.controlActiveState) private var controlActiveState

    func body(content: Content) -> some View {
        content.foregroundStyle(controlActiveState == .inactive ? UD.text3 : UD.text)
    }
}

extension View {
    func windowTitleForeground() -> some View { modifier(WindowTitleForeground()) }
}

/// 只写窗口标题，给会随内容变化的标题用。不走 `WorkspaceWindowChrome`：它每次更新都要
/// 重排红绿灯、遍历视图树去玻璃，跟不上 shell 标题的变化频率。
struct WindowTitleBinding: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView { TitleView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? TitleView else { return }
        view.title = title
        view.apply()
    }

    final class TitleView: NSView {
        var title = ""

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window, !title.isEmpty, window.title != title else { return }
            window.title = title
        }
    }
}

/// 自绘工作区标题栏（替代系统 toolbar）——彻底脱离系统 Liquid Glass。
/// 38px 高，分区方案 v3：直接画在窗口画布（`UD.pageBg`）上，无底色、无分隔线。
/// 左侧让位窗口红绿灯后放「文件」开关，居中服务器名 + 连接状态胶囊，右侧 Agent 开关。
struct WorkspaceTitleBar: View {
    let serverName: String
    let session: TerminalSession?
    /// 当前服务器活跃隧道数（>0 时在端口转发按钮右上角叠计数徽章）。
    let activeForwardCount: Int
    /// Agent inspector 是否已展开；用于让标题栏开关呈现选中态。
    let inspectorPresented: Bool
    let onToggleSidebar: () -> Void
    let onToggleInspector: () -> Void
    /// 打开本服务器的端口转发管理窗口。
    let onOpenForwarding: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        ZStack {
            // 居中：服务器名 + 状态胶囊
            HStack(spacing: 10) {
                Text(serverName)
                    .font(.system(size: 13, weight: .medium))
                    .windowTitleForeground()
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let session {
                    WSStatusPill(state: session.connectionState)
                }
            }
            // 纯展示，不参与命中测试：否则会截走标题栏空白处的双击（缩放）/ 拖动（见 WindowDragHandle）。
            .allowsHitTesting(false)

            // 两侧图标簇（Cursor 式，叠在居中内容之上，各自靠边）。
            HStack(spacing: 2) {
                // 让位窗口红绿灯（标准位 ~x13–68）。
                Color.clear.frame(width: 68)
                WSIconButton(systemName: "sidebar.leading",
                             help: String(localized: "显示/隐藏文件（⌥⌘1）"),
                             action: onToggleSidebar)
                Spacer()
                // 右侧图标簇：Agent 聊天气泡 + 端口转发 + 设置齿轮（对齐 Cursor 右上）。
                WSIconButton(systemName: inspectorPresented ? "bubble.left.fill" : "bubble.left",
                             help: inspectorPresented ? String(localized: "隐藏 Agent（⌥⌘2）")
                                                      : String(localized: "显示 Agent（⌥⌘2）"),
                             selected: inspectorPresented,
                             action: onToggleInspector)
                // 端口转发：有活跃隧道时右上角叠计数徽章（ZStack .topTrailing + 小偏移，
                // 避免徽章溢出 38px 栏；clipping 关掉让徽章可探出按钮命中框外）。
                ZStack(alignment: .topTrailing) {
                    WSIconButton(systemName: "arrow.left.arrow.right",
                                 help: String(localized: "端口转发"),
                                 action: onOpenForwarding)
                    if activeForwardCount > 0 {
                        UDCountBadge(activeForwardCount, accent: true)
                            .scaleEffect(0.72)
                            .offset(x: 6, y: -5)
                            .allowsHitTesting(false)
                    }
                }
                WSIconButton(systemName: "gearshape",
                             help: String(localized: "设置（⌘,）"),
                             action: onOpenSettings)
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 38)
        .frame(maxWidth: .infinity)
        // WindowDragHandle 既画画布色实底，又充当窗口拖动手柄：标题栏空白处
        // 按下拖动 = 移动窗口（取代整窗 isMovableByWindowBackground）。其上的按钮 /
        // 红绿灯是更靠前的控件，点击/拖拽会被它们自身消费，不会落到手柄。
        .background { WindowDragHandle(fill: WS.canvasNSColor) }
    }
}

/// 标题栏 / 列头用的小图标按钮（WS 配色，hover 提亮 + 圆角底）。
struct WSIconButton: View {
    let systemName: String
    let help: String
    var selected = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13))
                .foregroundStyle(selected ? UD.accent : (hover ? UD.text : UD.text3))
                .frame(width: 28, height: 26)
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? UD.accentTint : (hover ? UD.rowHover : .clear))
                }
        }
        .buttonStyle(.udPlain)
        .onHover { hover = $0 }
        .help(help)
        // 纯图标按钮：用 help 文案兜底无障碍标签（去掉「（⌘…）」快捷键后缀更干净）。
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// help 文案去掉括号内快捷键提示，作为 VoiceOver 念读的用途标签。
    private var accessibilityLabel: String {
        if let range = help.range(of: "（") {
            return String(help[..<range.lowerBound])
        }
        return help
    }
}

/// 画布上的标签（分区方案 v3，SFTP 标签条与本机终端窗口共用）。激活 = `.udCard()` 同款的卡色胶囊
///（卡面 + 1pt 细轮廓 + 日间轻投影），表示「它就是下面那张卡」，所以底色传下面那张卡的颜色；未激活透明，
/// 悬停 `panelHover`；关闭按钮只在激活 / 悬停时出现。
///
/// 选中用 `.onTapGesture` 而不是外层 `Button`：macOS 上 `Button` 套 `Button` 时外层吞掉
/// 内层关闭按钮的点击（同 `UDPreviewTab` 的处理）。
struct WSCanvasTab<Leading: View>: View {
    let name: String
    let active: Bool
    /// 激活胶囊的底色 = 下面内容卡的颜色（SFTP 是 `UD.panel`，终端是终端底色）。
    var activeFill: Color = UD.panel
    var closeHelp = String(localized: "关闭标签页")
    let onSelect: () -> Void
    let onClose: () -> Void
    @ViewBuilder let leading: (_ active: Bool) -> Leading

    @State private var hovered = false
    @State private var closeHovered = false
    @Environment(\.colorScheme) private var scheme

    /// 与 `.udCard()` 的卡片细轮廓同值（暗夜白 6% / 日间黑 6%）。
    private static var cardRing: Color { UD.dyn(.white(0.06), .black(0.06)) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 8) {
            leading(active)
            Text(name)
                .font(UD.mono(12))
                .foregroundStyle(active ? UD.text : (hovered ? UD.text2 : UD.text3))
                .lineLimit(1)
                .frame(maxWidth: 180, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(closeHovered ? UD.text
                                     : (active || hovered ? UD.text3 : Color.clear))
                    .frame(width: 20, height: 20)
                    .background {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(closeHovered ? UD.panelHover : Color.clear)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.udPlain)
            .onHover { closeHovered = $0 }
            .help(closeHelp)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .background {
            if active {
                shape.fill(activeFill)
                    .overlay { shape.strokeBorder(Self.cardRing, lineWidth: 1) }
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.04), radius: 1, x: 0, y: 1)
            } else if hovered {
                shape.fill(UD.panelHover)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        // 选中走的是点按手势、关闭按钮被 `.combine` 并进了这一个元素：两样都要给读屏一个动作。
        .accessibilityAction { onSelect() }
        .accessibilityAction(named: Text(closeHelp), onClose)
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
/// `WorkspaceColumns` 的列分隔条、`SplitterHandle` 的终端分屏手柄都被 AppKit 抢成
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
        let view = DragView()
        view.fill = fill
        view.wantsLayer = true
        view.layer?.backgroundColor = fill.cgColor
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        var fill: NSColor = WS.panelNSColor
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
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = fill.cgColor
            }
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
        var serverName = ""
        var background: NSColor = WS.bgNSColor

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
            // 不让整窗背景可拖：否则 WorkspaceColumns 的列分隔条 / SplitterHandle 的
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
