import SwiftUI
import SwiftData

/// 自适应外壳：**一棵**系统 `TabView`（`.sidebarAdaptable`）。紧凑宽度（iPhone、iPhone Duo
/// 外屏 / 内屏分屏）是标签栏；常规宽度（iPad、iPhone Duo 展开）默认是侧栏，可收成顶部标签条。
///
/// 改前是按 `horizontalSizeClass` 在 `TabView` 与 `NavigationSplitView` 两套外壳间二选一：
/// size class 一翻（Plus/Max 横屏、iPhone Duo 开合），整棵标签内容树换了身份、全部重建，
/// 各屏的 `@State`（筛选、滚动位置、正在填的表单抽屉、确认框……）随之丢失。终端 / SFTP 会话
/// 为此上移到了本视图，但其它屏没有。iPhone Duo 一天要开合很多次，这类丢失会被放大，
/// 所以改成同一棵 `TabView` 让系统自己在标签栏 ⇄ 侧栏之间变形，内容视图身份不变。
/// 会话状态仍留在根视图持有（不依赖外壳是否重建，属于兜底）。
struct MobileRootView: View {
    @State private var store = MobileStore()
    /// host-key 信任挑战桥：终端 / SFTP 控制器共用一份，根视图据此弹出信任弹层。
    @State private var hostKeyRelay = HostKeyChallengeRelay()
    /// 会话工作区（终端 + 文件浏览标签、分屏）在根视图持有（高于标签栏 ⇄ 侧栏外壳），
    /// 横屏切 size class 时不丢会话 / 不退回根目录。
    @State private var workspace = MobileWorkspace(
        awaitsRestore: true,
        // 测试宿主和正式版共用一份偏好，不碰（同 `MobileTerminalTabRestorer`）。
        takeoverMemory: TestHostEnvironment.isActive ? nil : MobileTakeoverMemory(defaults: .standard))
    /// 终端状态上灵动岛 / 锁屏、后台提醒、「离开后继续运行」。
    @State private var activityCenter = TerminalActivityCenter()
    @Environment(\.modelContext) private var modelContext
    /// 订阅门禁：交给 `MobileStore`，「开始用」的入口都经它（`MobileStore.admits`）。
    @Environment(SubscriptionStore.self) private var subscriptions: SubscriptionStore?

    var body: some View {
        @Bindable var store = store
        ZStack {
            MobileTabShellLayer()
            // 会话工作区：终端 / 文件标签与分屏，全屏盖住标签栏。常驻挂载（收起时移到屏外），
            // 这样会话、滚动位置与各格的视图状态都不随收起丢失；连接请求也随时有人消费。
            WorkspaceLayer()
            // App 被系统结束后重新打开：把上次的终端标签开回来，接回主机上还在跑的会话。
            MobileTerminalTabRestorer()
            #if DEBUG
            MLayoutDiagnosticsOverlay()
            #endif
        }
        // 灵动岛 / 锁屏 / 通知点进来：切到那个终端标签页。
        .modifier(TerminalActivityLinkHandler())
        // 配对的 Mac 上的控制台的通知点进来：打开那个控制台。
        .modifier(MobileConsoleLinkHandler())
        .onAppear { store.subscription = subscriptions }
        .task {
            activityCenter.start(workspace: workspace)
            #if DEBUG
            TerminalActivityDemo.open(in: workspace, store: store, container: modelContext.container,
                                      center: activityCenter)
            #endif
        }
        .environment(activityCenter)
        .environment(store)
        .environment(hostKeyRelay)
        .environment(workspace)
        .mobileLANSyncHost()
        .environment(\.mAccent, M.accentInk)
        .tint(M.accentInk)
        // ⌘K 硬件快捷键（iPad 外接键盘）：唤起命令面板。
        .background {
            Button("命令面板") { store.showPalette = true }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0)
        }
        #if DEBUG || UTERM_BENCH
        .task { await WorkspaceSlideBench.runIfRequested(store: store) }
        #endif
        // 命令面板 ⌘K：在所有标签之上以全屏覆盖呈现。
        .fullScreenCover(isPresented: $store.showPalette) {
            CommandPaletteView()
                .environment(store)
                .environment(\.mAccent, M.accentInk)
                .tint(M.accentInk)
        }
        // 并行执行：命令详情「运行」触发，全屏覆盖呈现真实多台广播。会话由 store 持有，
        // 关掉全屏页也继续跑；再次打开拿回同一个控制器（不会重跑）。
        .fullScreenCover(item: $store.presentedParallel) { session in
            ParallelRunView(request: session.request,
                            controller: session.controller,
                            onControllerReady: { session.controller = $0 },
                            onRerun: { store.parallelRerun(session) },
                            onClose: { store.closeParallel(session) })
                .environment(store)
                .environment(\.mAccent, M.accentInk)
                .tint(M.accentInk)
        }
        // 远程桌面：看 / 控制 Mac 的屏幕，全屏覆盖（横竖屏都可用）。
        .fullScreenCover(item: $store.remoteDesktop) { req in
            RemoteDesktopScreen(client: req.client, tappedAt: req.tappedAt, started: req.session,
                                initialWindow: req.windowID) {
                store.remoteDesktop = nil
            }
                .environment(\.mAccent, M.accentInk)
                .tint(M.accentInk)
        }
        // Provider 的目标：看 / 控制 Mac 桌面或 iOS 虚拟机，用的是同一个远程桌面全屏页。
        // 建好的会话交给它（`started:`），它不替外来的会话开流，这里在出现时开；关掉时由它停。
        .fullScreenCover(item: $store.providerViewer) { request in
            RemoteDesktopScreen(client: request.session.client, started: request.session) {
                store.providerViewer = nil
            }
                .task { await request.session.start() }
                .environment(\.mAccent, M.accentInk)
                .tint(M.accentInk)
        }
        // 添加 Provider 的链接：确认后切到 Provider 标签、在那里的管理页开始添加（要用到 `store`，所以挂在这一层）。
        .modifier(ProviderLinkHandler(store: store))
        // 主机密钥信任弹层：连接遇到首次 / 变化的密钥时，覆盖所有标签居中呈现。
        .overlay {
            if let challenge = hostKeyRelay.pendingChallenge {
                ZStack {
                    M.backdrop.ignoresSafeArea()
                    MCenterModalContainer(width: 400,
                                          onEscape: { hostKeyRelay.resolve(false, for: challenge.id, byUser: true) }) {
                        HostKeyTrustModal(challenge: challenge,
                                          onCancel: { hostKeyRelay.resolve(false, for: challenge.id, byUser: true) },
                                          onTrust: { hostKeyRelay.resolve(true, for: challenge.id, byUser: true) })
                    }
                }
                .environment(\.mAccent, M.accentInk)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: hostKeyRelay.pendingChallenge)
        // 根视图在就有人看得到这一问（`HostKeyChallengeRelay.isPresented`）。
        .onAppear { hostKeyRelay.presenterAppeared() }
        .onDisappear { hostKeyRelay.presenterDisappeared() }
        // 往主机上放东西（会话保持进程、状态栏转接）之前问一句。
        .modifier(RemoteInstallConsentPrompt())
    }
}

/// 往主机上放东西之前的确认框（`RemoteInstallConsentCenter`，全 App 一份）。挂在根视图上：根视图在就有人看得到。
///
/// 每一问一个新的弹框宿主（按问题的 id 重建）：几台主机同时在等时，一问结束（答了、或等它的标签关了）队首直接换成
/// 下一问，`pending` 从一问变成另一问、从不经过 nil。弹框若只靠 `pending != nil` 决定弹不弹，SwiftUI 看不到
/// 「收起再弹」，下一问永远不出来，等它的会话一直停在「正在连接」。
private struct RemoteInstallConsentPrompt: ViewModifier {
    private let center = RemoteInstallConsentCenter.shared

    func body(content: Content) -> some View {
        content
            .background {
                if let request = center.pending {
                    RemoteInstallConsentAlert(center: center, request: request).id(request.id)
                }
            }
            .onAppear { center.presenterAppeared() }
            .onDisappear { center.presenterDisappeared() }
    }
}

/// 一问的弹框。用户点了按钮由按钮回答；不是用户点掉的（系统收起）按「没问到」结束，下次再问。
private struct RemoteInstallConsentAlert: View {
    let center: RemoteInstallConsentCenter
    let request: RemoteInstallRequest
    @State private var isPresented = false

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(request.title, isPresented: $isPresented) {
                Button(request.allowTitle) { center.resolve(true, for: request) }
                Button(request.declineTitle, role: .cancel) { center.resolve(false, for: request) }
            } message: {
                Text(request.message)
            }
            // 前一问的弹框是跟着它的宿主一起撤掉的，收起动画还在走时马上弹，UIKit 不让弹（也不报错）：等它收完。
            .task {
                try? await Task.sleep(for: .milliseconds(450))
                isPresented = true
            }
            .onChange(of: isPresented) { _, shown in
                if !shown, center.pending?.id == request.id { center.dismiss(request.id) }
            }
    }
}

// MARK: - 外壳：标签栏 ⇄ 侧栏自适应（系统原生 TabView）

struct MobileTabShell: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.mChrome) private var chrome

    var body: some View {
        @Bindable var store = store
        let compactIcons = chrome.hasSideStatusColumn
        TabView(selection: $store.tab) {
            ForEach(MTab.allCases) { tab in
                Tab(value: tab) {
                    tabContent(tab)
                        // iOS 26.1 以前的「正在运行」条：贴在每个标签自己的底部安全区里，不再写死让开标签栏的高度。
                        .modifier(ParallelRunAccessoryTabInset())
                } label: {
                    Label {
                        Text(verbatim: tab.label)
                    } icon: {
                        if compactIcons { Image(uiImage: MTabGlyph.compact(tab.icon)) } else { Image(systemName: MGlyph.symbol(tab.icon)) }
                    }
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        // 后台运行中的并行执行：标签栏上方一条（iOS 26.1 起用系统的底部附件，与「音乐」正在播放同款）。
        .modifier(ParallelRunAccessoryHost())
        // 侧栏头：品牌名 + 命令面板入口（改前挂在 NavigationSplitView 侧栏的工具栏上）。
        .tabViewSidebarHeader {
            HStack(spacing: 8) {
                Text("uTerm").font(M.sans(22, weight: .bold)).foregroundStyle(M.text)
                Spacer(minLength: 0)
                Button { store.showPalette = true } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: M.minTarget, height: M.minTarget)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("命令面板"))
            }
        }
    }

    @ViewBuilder private func tabContent(_ tab: MTab) -> some View {
        switch tab {
        case .hosts:    HostsScreen()
        case .code:     CodeScreen()
        case .provider: ProviderScreen()
        case .commands: CommandsScreen()
        case .settings: SettingsScreen()
        }
    }
}

/// 标签栏竖在状态栏那一列里时（Duo 折叠、展开横屏）用的小一号图标。系统在那里照样按底部标签栏的大小画，
/// 和上面状态栏的时间、信号挤在一列里显得太大（2026-12-20 用户报）：改成和时间差不多的字号。
@MainActor
enum MTabGlyph {
    static let compactPointSize: CGFloat = 17

    /// 画成定了大小的模板图：系统对符号图会套它自己的字号，写在符号上的字号不管用。照标签栏的惯例用实心的那一款。
    static func compact(_ icon: String) -> UIImage {
        if let cached = cache[icon] { return cached }
        let name = MGlyph.symbol(icon)
        let configuration = UIImage.SymbolConfiguration(pointSize: compactPointSize, weight: .medium)
        guard let symbol = UIImage(systemName: name + ".fill", withConfiguration: configuration)
            ?? UIImage(systemName: name, withConfiguration: configuration) else { return UIImage() }
        let image = UIGraphicsImageRenderer(size: symbol.size).image { _ in symbol.draw(at: .zero) }
            .withRenderingMode(.alwaysTemplate)
        cache[icon] = image
        return image
    }

    private static var cache: [String: UIImage] = [:]
}

extension EnvironmentValues {
    /// 整份交给自己的 UIKit 宿主（标签页层、工作区层）时用它，不直接用 `context.environment`。
    ///
    /// SwiftUI 只在 `updateUIViewController` 读过的键变了时才再调它，整份转交一个键都不算读过：里面的页面就停在上一次更新时
    /// 的环境。App 冷启动时挂上那一刻还不是前台，之后变成前台传不进来，Code 里的控制台只在前台取聊天，于是一直转圈
    ///（2026-12-20 用户报）。所以交出去之前把运行中会变的键都读一遍；新加的键会变的也加在这里。
    var forHosting: EnvironmentValues {
        _ = (scenePhase, mChrome, colorScheme, colorSchemeContrast, horizontalSizeClass, verticalSizeClass)
        _ = (dynamicTypeSize, legibilityWeight, layoutDirection, locale, displayScale, mAccent, isEnabled)
        _ = (accessibilityReduceMotion, accessibilityReduceTransparency, accessibilityVoiceOverEnabled)
        return self
    }
}

// MARK: - 标签页层

/// 几个标签页放在自己的宿主里。工作区全屏展开、滑完停稳之后它们被整个盖住：定住，不跟着系统的 scene 变化重排、重画；
/// 一收起就放开（先于滑出），露出来的是此刻的布局。App 刚进后台的一小段时间也定住（见 `MFreezableHostController`）。
///
/// 系统改一次 scene（转向、换深浅色；离开 App 拍切换器快照时连着做好几遍），窗口里每一层都跟着重排一遍，被盖住的也一样。
/// 主机页的卡片是一次全排的，100 台主机一遍要几百毫秒，而这时一个像素也看不见。实机（iPhone Duo，2026-12-04 整机
/// Time Profiler）：每一遍主线程约 1.5 秒，连着五到八遍，其间切回来界面完全不动（`ScenePassProbeTests`）。
///
/// 为什么要自己的宿主、在 UIKit 这一层定：标签页是 UIKit 的标签控制器，每一页各有宿主，外观与尺寸类别经 trait 直接传进去，
/// 它自己又往安全区里伸——SwiftUI 那一层定尺寸、钉环境（`mFreezesWhenCovered`）都管不到。视图一直在窗口上、
/// 界面的图照常更新（数据变化、`onChange`、里面发起的弹层都照常），只是不收系统这三样变化：尺寸、trait、安全区。
/// 没有选「被盖住时把视图从窗口上摘下来」：那样开销是 0，但摘下期间 `onChange` 不触发、里面发不起弹层
/// （400 行文字的一层量过：留在窗口里定住，换一次外观 6 ms、变一次尺寸 2 ms；不定住是约 200 ms 与 90 ms）。
struct MobileTabShellLayer: View {
    @Environment(MobileStore.self) private var store
    @State private var covered = false

    var body: some View {
        MobileTabShellHost(covered: covered)
            // 整屏：标签页在自己的宿主里按窗口算安全区与键盘，外层不再替它让一次（同工作区层）。
            .ignoresSafeArea()
            .onChange(of: store.showWorkspace) { _, shown in
                if !shown { covered = false }
            }
            .task(id: store.showWorkspace) {
                guard store.showWorkspace else { return }
                try? await Task.sleep(for: WorkspaceLayer.slideSettle)
                guard !Task.isCancelled, store.showWorkspace else { return }
                covered = true
            }
    }
}

/// 外层的环境整份交给里面（`\.self`），同 `WorkspaceSlideHost`。被盖住期间新的环境先记着，露出来再给。
private struct MobileTabShellHost: UIViewControllerRepresentable {
    let covered: Bool

    func makeUIViewController(context: Context) -> MobileTabShellController {
        MobileTabShellController(rootView: MobileTabShellRoot(environment: context.environment.forHosting))
    }

    func updateUIViewController(_ controller: MobileTabShellController, context: Context) {
        controller.update(rootView: MobileTabShellRoot(environment: context.environment.forHosting), covered: covered)
    }
}

/// 宿主里的根视图：各个标签页 + 外层整份环境，外观除外：用宿主自己此刻的（定住期间就是定住的那个）。
///
/// 换主题时外层的环境先到（已经是深色），宿主的 trait 后到。外观也照外层的写，里面的标签控制器在第一步就更新，
/// 从宿主读到的还是浅色；等 trait 变了，环境里的值没再变，它不会更新第二次，几个标签页就一直停在旧外观，
/// 要被工作区盖住一次再露出来才跟上（用户反馈，iPad，2026-12-15 录屏）。用宿主自己的，两样同时变。
struct MobileTabShellRoot: View {
    let environment: EnvironmentValues
    @Environment(\.colorScheme) private var hostScheme

    var body: some View {
        MobileTabShell()
            .environment(\.self, shellEnvironment)
    }

    private var shellEnvironment: EnvironmentValues {
        var values = environment
        values.colorScheme = hostScheme
        return values
    }
}

/// 定住 / 放开都在 `MFreezableHostController` 里。
final class MobileTabShellController: MFreezableHostController<MobileTabShellRoot> {}

// MARK: - 工作区层

/// 收起时整层平移到屏幕右侧之外、不可点、读屏跳过；展开时从右侧推入（与下钻同向）。
struct WorkspaceLayer: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        let visible = store.showWorkspace
        WorkspaceSlideHost(visible: visible)
            // 整屏：工作区在自己的宿主里按窗口算安全区与键盘，外层不再替它让一次（否则键盘让两遍）。
            .ignoresSafeArea()
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }

    /// 展开 / 收起滑动的时长。
    static let slideSeconds = 0.28
    /// 多久算滑完、停稳（动画时长再留一点余量）。重活等到这之后：收起时主机页的工具栏按钮、真关标签、
    /// 收键盘，展开时新开的终端拿键盘（见 `WorkspaceScreen`）。
    static let slideSettleSeconds = slideSeconds + 0.06
    static let slideSettle: Duration = .seconds(slideSettleSeconds)
}

/// 工作区放进自己的 `UIHostingController`，滑动交给 Core Animation：动画在系统的渲染进程里插值，
/// 主线程这时候忙（终端上下屏、盖旧帧、键盘交接、SwiftUI 重算）也不掉帧——和系统导航推入同一种做法。
///
/// 改前是 SwiftUI 的 `.offset` + `.opacity` 动画，每一帧都由主线程算一遍再提交，主线程一卡就掉帧
/// （vphone 120 Hz：滑进来 10 次掉 35–38 帧，其中 15–17 帧在滑的过程中）。
///
/// 外层的环境整份交给里面（`\.self`）：工作区下面用到的环境对象很多（主机目录、订阅、工作区、模型上下文……），
/// 逐个转交容易漏，漏一个就是运行时崩溃。
private struct WorkspaceSlideHost: UIViewControllerRepresentable {
    let visible: Bool

    func makeUIViewController(context: Context) -> WorkspaceSlideController {
        WorkspaceSlideController(rootView: WorkspaceSlideRoot(environment: context.environment.forHosting), visible: visible)
    }

    func updateUIViewController(_ controller: WorkspaceSlideController, context: Context) {
        controller.update(rootView: WorkspaceSlideRoot(environment: context.environment.forHosting))
        controller.setVisible(visible)
    }
}

/// 宿主里的根视图：工作区 + 外层整份环境。具名类型，宿主不用 `AnyView` 擦类型。
struct WorkspaceSlideRoot: View {
    let environment: EnvironmentValues

    var body: some View {
        WorkspaceScreen()
            .background { M.surface.ignoresSafeArea() }
            .environment(\.self, environment)
    }
}

/// 宿主里的工作区只在呈现层上平移：模型层的位置始终贴着屏幕（收起 = 透明），安全区、键盘避让、
/// 尺寸都不随滑动变，SwiftUI 里面也就不会因为滑动重新布局。
///
/// App 刚进后台的一小段时间整个定住（`MFreezableHostController`）：系统拍快照时把窗口转向再转回来，
/// 里面的终端、会话记录不跟着排两遍。
final class WorkspaceSlideController: MFreezableHostController<WorkspaceSlideRoot> {
    private(set) var visible: Bool

    init(rootView: WorkspaceSlideRoot, visible: Bool) {
        self.visible = visible
        super.init(rootView: rootView)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyResting()
    }

    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        guard isViewLoaded else { return }
        guard view.window != nil, UIView.areAnimationsEnabled else { return applyResting() }
        slide(in: visible)
    }

    private static let slideKey = "uterm.workspace.slide"
    private static let fadeKey = "uterm.workspace.fade"

    /// 没有动画时直接落到终点。
    private func applyResting() {
        let layer = hosting.view.layer
        layer.removeAnimation(forKey: Self.slideKey)
        layer.removeAnimation(forKey: Self.fadeKey)
        hosting.view.alpha = visible ? 1 : 0
    }

    /// 收起时移到屏幕右缘之外：按窗口算，不按安全区算。iPhone Duo 横屏 / 折叠时状态栏那一列在右侧安全区，
    /// 只移「宽 + 安全区」会让工作区最左那一截（返回钮、第一个标签）留在那一列里。
    private var offscreenX: CGFloat {
        let width = hosting.view.bounds.width
        guard let window = view.window else { return width }
        let minX = hosting.view.convert(CGPoint.zero, to: window).x
        return max(width, window.bounds.maxX - minX)
    }

    /// 从当前呈现位置滑到终点。半路反向时接着当前的位置和透明度走，按剩下的路程折算时长。
    private func slide(in visible: Bool) {
        let layer = hosting.view.layer
        let distance = offscreenX
        // 停着的时候呈现层的平移也是 0（收起 = 原地透明），要从屏外进来；正在滑就从它此刻的位置接着走。
        let inFlight = layer.animation(forKey: Self.slideKey) != nil ? layer.presentation() : nil
        let currentX = (inFlight?.value(forKeyPath: "transform.translation.x") as? CGFloat)
            ?? (visible ? distance : 0)
        let currentAlpha = inFlight.map { CGFloat($0.opacity) } ?? (visible ? 0 : 1)
        let targetX: CGFloat = visible ? 0 : distance
        let remaining = distance > 0 ? min(1, abs(targetX - currentX) / distance) : 1
        let duration = WorkspaceLayer.slideSeconds * max(remaining, 0.2)
        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        // 模型层：平移始终为 0（不动布局），透明度直接是终点；动画只改呈现层。
        layer.removeAnimation(forKey: Self.slideKey)
        layer.removeAnimation(forKey: Self.fadeKey)
        hosting.view.alpha = visible ? 1 : 0

        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = currentX
        slide.toValue = targetX
        slide.duration = duration
        slide.timingFunction = timing
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = currentAlpha
        fade.toValue = visible ? 1 : 0
        fade.duration = duration
        fade.timingFunction = timing
        layer.add(slide, forKey: Self.slideKey)
        layer.add(fade, forKey: Self.fadeKey)
    }
}
