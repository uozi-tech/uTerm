import PhotosUI
import SwiftUI
import UIKit

/// 远程桌面：全屏看 / 控制一台 Mac 的屏幕。从 Mac 面板的「屏幕」进入。
/// Provider 的目标也用这一页（首页上 Provider 的卡片，会话由外部画面源供画面，见 `RemoteDesktopExternalSource`）。
///
/// 画面与手势在 `RemoteDesktopCanvas`（UIKit）里；这里只管外壳：工具（浮动胶囊，见 `RemoteDesktopFloatingControls`）、
/// 连接状态的遮罩（连接中 / 重连中 / 失败 / 已结束 / Mac 版本太旧）、键盘条、前后台切换。
struct RemoteDesktopScreen: View {
    let client: RemoteMacClient
    /// 用户点开屏幕的时刻（交给开屏时间线，见 `RemoteDesktopSession.openRequestedAt`）。
    var tappedAt: ContinuousClock.Instant?
    let onClose: () -> Void

    @State private var session: RemoteDesktopSession?
    /// 等画面尺寸稳住再记下来（`rememberRequestedSizeWhenSettled`）。
    @State private var sizeMemoryTask: Task<Void, Never>?

    /// 这一屏用的是点按钮时就开了流的会话（按记下的尺寸开的）。
    private let startedEarly: Bool
    private let gestureIntro: Bool
    /// 一进来就只看这个窗口（nil = 整个屏幕）。
    private let initialWindow: UInt32?
    @AppStorage(DefaultsKey.remoteDesktopFitWindow) private var fitsWindow = true

    /// `started`：点按钮时就开了流的会话（`RemoteDesktopRequestSizeMemory`），这一屏接着用，不另开。
    ///
    /// `initialWindow`：一进来就只看这个窗口（在 Mac 的面板里直接点了它），不先开整个屏幕。
    ///
    /// `keyBar`：一进来键盘条和软键盘就开着；`hud`：一进来就显示性能 HUD；`toolbar`：一进来工具就展开着（测试用，App 里都是 false）；
    /// `gestureIntro`：没看过手势引导时放一遍（摆拍、量排版的测试关掉）。
    init(client: RemoteMacClient, tappedAt: ContinuousClock.Instant? = nil, started: RemoteDesktopSession? = nil,
         initialWindow: UInt32? = nil, keyBar: Bool = false, hud: Bool = false, toolbar: Bool = false,
         gestureIntro: Bool = true, vault: RemoteUnlockPasswordStore = KeychainRemoteUnlockStore(),
         onClose: @escaping () -> Void) {
        self.client = client
        self.tappedAt = tappedAt
        self.onClose = onClose
        self.initialWindow = initialWindow
        startedEarly = started != nil
        self.gestureIntro = gestureIntro
        _vault = State(initialValue: vault)
        _session = State(initialValue: started)
        _keyBarShown = State(initialValue: keyBar)
        _keyboardVisible = State(initialValue: keyBar)
        _showStats = State(initialValue: hud)
        _toolsShown = State(initialValue: toolbar)
    }
    @State private var keys = RemoteDesktopKeyState()
    /// 键盘条开着（胶囊上的键盘按钮）。软键盘另算：键盘条上可以收起 / 弹出，面板开着时也收起。
    @State private var keyBarShown = false
    @State private var keyboardVisible = false
    @State private var fitToken = 0
    /// 画面放大着：这时才有「适配屏幕」可点。
    @State private var zoomed = false
    @State private var showStats = false
    @AppStorage(DefaultsKey.remoteDesktopStatsExpanded) private var statsExpanded = false
    @State private var pickingPhoto = false
    /// 正在选「只看哪一个窗口」。
    @State private var pickingWindow = false
    @State private var showingGestures = false
    @AppStorage(DefaultsKey.remoteDesktopTrackpadIntroSeen) private var trackpadIntroSeen = false
    @AppStorage(DefaultsKey.remoteDesktopTouchIntroSeen) private var touchIntroSeen = false
    @AppStorage(DefaultsKey.remoteDesktopPanelIntroSeen) private var panelIntroSeen = false
    /// 从「手势…」那一页点了再看一遍。
    @State private var replayingIntro = false
    /// 浮动胶囊的框（全局坐标）。
    @State private var controlsFrame = CGRect.zero
    /// 快捷面板（按住胶囊呼出）；nil = 没开。
    @State private var quickPanel: RemoteDesktopQuickPanelState?
    /// 胶囊展开成一竖列功能图标没有；默认收着，点「…」展开。
    @State private var toolsShown = false
    /// 画布此刻的点尺寸：只看一个窗口时请 Mac 把窗口调成这么大。
    /// 画面那一格（全局坐标）与窗口底边：键盘条、软键盘弹起时画面按它们算出的高度适配（`RemoteDesktopKeyboardLift`）。
    @State private var canvasSlot = CGRect.zero
    /// 浮着的键盘条上沿（全局坐标），没开着时为 nil。
    @State private var keyBarFrame: CGRect?
    @State private var windowBottom: CGFloat = 0
    @State private var refitTask: Task<Void, Never>?
    @AppStorage(DefaultsKey.remoteDesktopWindowTextScale) private var windowTextScale = RemoteDesktopWindowFit.defaultTextScale
    @AppStorage(DefaultsKey.remoteDesktopTextScale) private var desktopTextScale = RemoteDesktopTextScale.standard
    /// 窗口模式下用触摸屏的方式操作（点哪里就是哪里），不用触控板式的指针。
    @AppStorage(DefaultsKey.remoteDesktopWindowTouchMode) private var windowTouchMode = false
    /// 看整个屏幕时用触摸屏的方式操作。和窗口模式分开记：整个屏幕上的东西小，有人只想在窗口里直接点。
    @AppStorage(DefaultsKey.remoteDesktopTouchMode) private var screenTouchMode = false
    /// 密码框是为原生触摸填的。关掉密码框时清掉。
    @State private var passwordSheetNativeTouch = false
    /// 正在登录：成了说一声。Mac 那边还登录着、一问就好的不说。
    @State private var nativeTouchOpening = false
    /// 正等着面容 ID 取密码，别同时再要一次。
    @State private var nativeTouchFetching = false
    /// 这次打开画面不再试了（没取到密码、Mac 不支持……），用模拟鼠标。
    @State private var nativeTouchGaveUp = false
    /// 要密码，等屏幕上没有别的东西时再弹密码框。
    @State private var nativeTouchWantsPassword = false
    @State private var nativeTouchCurtainTold = false
    /// 刚用来远程解锁的密码：接着打开原生触摸时直接用，不再要一次面容 ID。用掉或过一会儿就清。
    @State private var unlockedPassword: String?
    @AppStorage(DefaultsKey.remoteDesktopWindowIndependentInput) private var independentWindowInput = true
    /// 手机键盘的触控板（长按空格键滑动）移动文字光标还是鼠标指针。
    @AppStorage(DefaultsKey.remoteDesktopKeyboardTrackpad) private var keyboardTrackpadValue = RemoteKeyboardTrackpadMode.defaultValue.rawValue
    @State private var pickedPhoto: PhotosPickerItem?
    /// 粘贴的进度（读取 / 压缩 / 发送，带进度条）与结果（「已粘贴到 Mac」/「已复制到手机」/ 失败原因）；
    /// 结果几秒后自己消失。
    @State private var pasteNote: PasteNote?
    @State private var pasteNoteTask: Task<Void, Never>?
    /// 一次粘一份：上一份还在路上时再点不另起一次。
    @State private var pasting = false
    /// 远程解锁的进行态与密码输入。
    @State private var unlockPhase: UnlockPhase = .idle
    @State private var enteringPassword = false
    @State private var passwordDraft = ""
    @State private var vault: RemoteUnlockPasswordStore
    /// 这次锁屏里用户点了「自己输入」：先不再盖遮罩，Mac 解锁后（再锁时）重置。
    @State private var lockOverlayDismissed = false
    /// 密码框只保存（菜单里「设置解锁密码」）还是保存后立即解锁（锁屏遮罩）。
    @State private var passwordSheetSavesOnly = false
    /// 密码框是替 Mac 屏上的验证框填的（填完不解锁，只回应那个框）。关掉密码框时清掉。
    @State private var passwordSheetAuthPrompt: RemoteDesktopAuthPrompt?
    /// 回应 Mac 验证框的进行态（与锁屏解锁分开：两件事不会同时发生，但提示各管各的）。
    @State private var authPromptPhase: UnlockPhase = .idle
    /// 这台 Mac 存没存过解锁密码。查钥匙串有开销，不能每次重绘都查：
    /// 只在进页面、存、删之后刷新一次。
    @State private var hasSavedPassword = false
    /// 这一屏在显示中（控制屏幕常亮用，见 `keepsScreenAwake`）。
    @State private var onScreen = false
    /// 本机的生物识别名称（面容 ID / 触控 ID）。界面是中文时，以 ASCII 结尾的补一个空格，便于直接接中文；
    /// 别的语言不补，空格由译文自己写。
    private static let biometryLead: String = {
        let title = MobileBiometry.describe().title
        let chinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
        return chinese && title.last?.isASCII == true ? title + " " : title
    }()

    enum UnlockPhase: Equatable {
        case idle
        case working
        case failed(String)
    }
    /// 工具栏要让出的距离（按屏幕圆角与常驻物理开孔算，见 `ScreenCornerInsetsReader`）。
    @State private var topInsets = RemoteDesktopTopInsets.default
    private var barInsets: EdgeInsets { topInsets.bar }
    /// 整块屏幕的大小（和 `topInsets` 同一个探针读的）。
    @State private var screenSize: CGSize?
    /// 只看一个窗口时四边各让出多少（同一个探针读的）。
    @State private var windowInsets = RemoteDesktopEdgeInsets.zero
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            // 画面占满整块屏幕，浮动胶囊、键盘条都浮在上面（2026-12-25 user 定）。软键盘弹起时键盘条贴着键盘，画面不缩、
            // 整块往上挪到键盘条上面（见画面那一格）。
            VStack(spacing: 0) {
                // 画面那一格。键盘条、软键盘弹起时这一格变矮，画面却照旧按它们都收着时的大小排（这一格的上沿到窗口底边，
                // `fitHeight`）：不缩小，底边贴着键盘条、上面那截藏着，光标往上顶到边上时画面往下挪出来，同放大后
                // （2026-11-30 user 定；原先画面等比缩到键盘上面，只看一个窗口时还请 Mac 把窗口也缩小）。
                // 报给窗口重调的画布大小也按收着时算，弹键盘不再调 Mac 上的窗口。
                // 遮罩挂成画面的 overlay，不和画面并排放在 ZStack 里：并排时遮罩比画面宽（按钮排不下）就把这一格
                // 撑宽，窗口模式跟着请 Mac 改窗口大小、重开流（见 `RemoteDesktopNoticeCard`）。overlay 只拿得到画面的大小。
                ZStack {
                    if let session {
                        RemoteDesktopCanvas(session: session, keys: keys, keyboardVisible: $keyboardVisible,
                                            onSystemPaste: { Task { await pasteClipboard() } },
                                            onToggleKeyboard: toggleKeyBar, onZoomedChange: { zoomed = $0 }, fitToken: fitToken,
                                            displaySize: session.info.map { CGSize(width: $0.displayWidth, height: $0.displayHeight) },
                                            contentFraction: session.contentFraction,
                                            contentOrigin: session.contentOrigin, touchMode: touchMode,
                                            nativeTouch: session.usesNativeTouch,
                                            keyboardTrackpad: RemoteKeyboardTrackpadMode(stored: keyboardTrackpadValue),
                                            streamPixels: session.info.map { CGSize(width: $0.streamWidth, height: $0.streamHeight) },
                                            fitHeight: fitHeight, coveredBottom: keyBarCover,
                                            cursorImage: session.cursorImage,
                                            expectsPassword: session.screen.expectsPassword,
                                            menuBarHeight: session.menuBarHeight,
                                            windowInsets: windowMode ? windowInsets : .zero,
                                            streaming: session.state == .streaming)
                        .overlay {
                            ZStack {
                                statsHUD(session)
                                overlay(session)
                                lockOverlay(session)
                                authPromptOverlay(session)
                            }
                            .padding(.bottom, keyBarCover)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { canvasSlot = $0 }
                // 画面顶到屏幕上沿：提示让开灵动岛。
                .overlay(alignment: .top) { pasteToast.padding(.top, hudInsets.top) }
            }
            .overlay(alignment: .top) {
                // 引导开着时先收起来，不垫在它的玻璃底下。
                if introTouchMode == nil { floatingControls }
            }
            .overlay {
                if let quickPanel {
                    RemoteDesktopQuickPanel(state: quickPanel, perform: performQuick, close: closeQuickPanel)
                        .transition(.opacity)
                }
            }
            .onChange(of: windowMode) { _, _ in toolsShown = false }
            // 整列铺满屏幕，浮动控件的边距按离屏幕边缘的绝对距离给（`barInsets`），不与安全区混算。
            // 画面左右也就铺满：有的机型（Duo 外屏竖握）把一侧摄像头算成整条安全区，让出去就白白少两成宽度，
            // 开孔压住画面一角可以接受。只忽略容器安全区，软键盘弹起时整列照样排到键盘上方（键盘条贴着键盘），
            // 画面那一格跟着变矮，画面本身不缩、往上挪（见画面那一格）。
            .ignoresSafeArea(.container, edges: .all)
            .background {
                // 窗口底边（含键盘底下那一截）：画布按「这一格上沿到这里」排，见画面那一格。
                // 量的要在 `ignoresSafeArea` 里面：量在外面读到的是没伸出去之前的框（底边停在键盘上沿）。
                Color.black
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { windowBottom = $0 }
                    .ignoresSafeArea()
            }
            .background { ScreenCornerInsetsReader(insets: $topInsets, screen: $screenSize, window: $windowInsets).ignoresSafeArea() }
            .overlay {
                if let touch = introTouchMode {
                    RemoteDesktopGestureIntro(touchMode: touch, wholeScreen: !windowMode,
                                              seen: introSeen(touchMode: touch)) {
                        finishIntro(touchMode: touch)
                    }
                    .id(touch)
                    .transition(.opacity)
                }
            }
            // 挂在 `ignoresSafeArea` 外面：这里的底边是键盘上沿，没有键盘时在 Home 条上面。
            .overlay(alignment: .bottom) {
                if keyBarShown, let session, session.canControl {
                    RemoteDesktopKeyBar(keys: keys, keyboardShown: $keyboardVisible, paste: pasteActions(session),
                                        onIdle: { keyBarShown = false }) {
                        session.send($0)
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { keyBarFrame = $0 }
                    .onDisappear { keyBarFrame = nil }
                    .frame(maxWidth: Self.keyBarMaxWidth)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                }
            }
            // Mac 收得了文件时相册里也能选视频。
            .photosPicker(isPresented: $pickingPhoto, selection: $pickedPhoto,
                          matching: session?.canPasteFiles == true ? .any(of: [.images, .videos]) : .images)
            .sheet(isPresented: $enteringPassword, onDismiss: passwordSheetClosed) {
                if let session { passwordSheet(session) }
            }
            .sheet(isPresented: $pickingWindow) {
                // 画布占满整块屏幕：从整个屏幕换过去时，窗口一次就调成排版换完之后的大小，
                // 不用等排版变了再调第二次。
                if let session {
                    RemoteDesktopWindowPicker(session: session, canvasSize: windowRoom(in: screenSize ?? canvasSize))
                }
            }
            .sheet(isPresented: $showingGestures) {
                RemoteDesktopGestureGuide(touchMode: touchMode, wholeScreen: !windowMode) { replayingIntro = true }
            }
            .onChange(of: pickedPhoto) { _, item in
                guard let item else { return }
                pickedPhoto = nil
                Task { await pastePhoto(item) }
            }
            // 量出完整窗口大小就能开流，横屏时工具栏不占画布高度。
            .task(id: requestedSize != nil) {
                guard session == nil, let requestedSize else { return }
                let scenes = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                let maxFPS = scenes.first(where: { $0.activationState == .foregroundActive })?.screen.maximumFramesPerSecond
                    ?? scenes.map(\.screen.maximumFramesPerSecond).max() ?? 60
                let created = RemoteDesktopSession(client: client, maxWidth: requestedSize.width,
                                                   maxHeight: requestedSize.height,
                                                   pointScale: RemoteDesktopRequestSize.pointScale(displayScale: displayScale),
                                                   maxFrameRate: maxFPS, cursorImages: true)
                created.onClipboard = { content in copyFromMac(content) }
                created.openRequestedAt = tappedAt
                session = created
                refreshVault()
                // 开流不放在这个 task 里跑：它跟着「要多大量出来没有」重启，排版途中那个值一变，开到一半的流就被取消。
                Task { await openFirst(created) }
            }
        }
        .onChange(of: windowRoom) { _, size in refitWindowWhenSettled(size) }
        // 手机类的目标跟着这台设备转。
        .onChange(of: screenSize) { old, size in
            guard let size, let landscape = RemoteDesktopDeviceTurn.landscape(from: old, to: size) else { return }
            session?.followDevice(landscape: landscape)
        }
        .onChange(of: requestedSize) { _, size in
            // 外部画面源的会话不按这个尺寸开流，记下来反而会改掉下次看 Mac 时提前开流用的尺寸。
            if session?.isExternal != true { rememberRequestedSizeWhenSettled(size) }
            // 排版途中尺寸有变，只更新还没开流的新会话，避免 Mac 上的虚拟屏跟着换尺寸。
            guard let size, let session, !startedEarly else { return }
            switch session.state {
            case .idle, .connecting, .failed, .ended: session.setRequestedSize(width: size.width, height: size.height)
            case .streaming, .reconnecting, .unsupported: break
            }
        }
        .modifier(RemoteDesktopHidesStatusBar())
        .persistentSystemOverlays(.hidden)
        // 画布从屏幕边缘起手的操作优先：系统手势要再滑一次才触发。
        .defersSystemGestures(on: .all)
        // 这一屏永远是黑底：配色一律按深色解析。跟随系统时浅色模式下的次要按钮是深灰字，落在黑底上看不见。
        .environment(\.colorScheme, .dark)
        // 看画面时不自动锁屏；停在失败 / 已结束这类要人处理的页面上就交还系统，不然手机放着屏幕一直亮。
        // 重连中照样不锁：短暂断一下就恢复，静静看着的人不该在这几秒里被锁屏。
        .onChange(of: Self.keepsScreenAwake(session?.state)) { _, awake in
            // 离开后（`stop()` 把状态改回 idle 也会触发这里）不能再把常亮打开。
            guard onScreen else { return }
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .onAppear {
            onScreen = true
            UIApplication.shared.isIdleTimerDisabled = Self.keepsScreenAwake(session?.state)
            // 点按钮时就开了流的会话：补上这一屏的回调。
            if let session, session.onClipboard == nil {
                session.onClipboard = { content in copyFromMac(content) }
                refreshVault()
            }
            // 外部画面源要说的话（没能自动解锁、贴不过去）用粘贴那条提示显示，留得比粘贴结果久一点。
            session?.onNote = { note in showPasteNote(note, seconds: 6) }
        }
        .onDisappear {
            onScreen = false
            UIApplication.shared.isIdleTimerDisabled = false
            sizeMemoryTask?.cancel()
            session?.stop()
        }
        .onChange(of: session?.screen.locked ?? false) { _, locked in
            refreshVault()
            // Mac 解开了：清掉这次锁屏的「自己输入」与失败提示，下次锁屏重新显示解锁入口。
            if !locked {
                lockOverlayDismissed = false
                unlockPhase = .idle
            }
        }
        .onChange(of: session?.screen.authPrompt?.id) { _, _ in
            // 框换了 / 关了：上一个框的失败提示不再适用。
            if authPromptPhase != .working { authPromptPhase = .idle }
        }
        .onChange(of: needsNativeTouch, initial: true) { _, needed in
            if needed { Task { await openNativeTouch(password: nil) } }
        }
        .onChange(of: session?.usesNativeTouch == true) { _, inUse in
            guard inUse, nativeTouchOpening else { return }
            nativeTouchOpening = false
            showPasteNote(String(localized: "已打开原生触摸"))
        }
        .onChange(of: nativeTouchWantsPassword && nothingInTheWay) { _, ask in
            if ask { askNativeTouchPassword() }
        }
        .task(id: nativeTouchCurtained) { await explainCurtain() }
        .onChange(of: session?.audioState) { _, state in
            // Mac 上没开、采集停了、拔了耳机：按钮已经复位，这里说一声为什么。
            if case .unavailable(let reason) = state { showPasteNote(reason) }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // 看不见画面了（切走 / 锁屏）：请 Mac 暂停推流（老 Mac 不认得就照旧推流），本机停掉解码和渲染、只回确认。
                session?.setBackgrounded(true)
            case .active:
                // 回到前台：恢复推流并从关键帧接上（后台期间跳过了帧、硬解会话也可能被收走）——会话自己要关键帧，
                // 新 Mac 靠「恢复」、老 Mac 靠关键帧请求；断了的由会话自己重连。
                session?.setBackgrounded(false)
            default:
                // inactive（拉下控制中心、来电横幅）画面还看得见，照常解。
                break
            }
        }
    }

    /// 什么时候让屏幕常亮：还没开流、连接中、看画面中、重连中。
    static func keepsScreenAwake(_ state: RemoteDesktopSession.State?) -> Bool {
        guard let state else { return true }
        return !state.isTerminal
    }

    /// 新建的会话第一次开流：整个屏幕直接开；窗口模式先等画布停稳，按它的大小请 Mac 调窗口。
    private func openFirst(_ created: RemoteDesktopSession) async {
        guard let initialWindow else {
            await created.start()
            return
        }
        let canvas = await settledWindowRoom()
        // 等的时候页面已经关了：别再开流。
        guard onScreen, session === created else { return }
        let fit = fitsWindow
            ? RemoteDesktopWindowFit.size(canvas: canvas, textScale: windowTextScale, displayScale: displayScale) : nil
        await created.switchWindow(to: initialWindow, fit: fit,
                                   independentInput: independentWindowInput)
    }

    /// 等画布量出来并停稳（状态栏藏起来之后安全区会再变一次）：连续 160 ms 没变就算稳，最多等 1 秒。
    /// 不等的话窗口先按中间值调一次，几百毫秒后又按最终值调一次，流跟着重开。
    private func settledWindowRoom() async -> CGSize {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        var last = windowRoom
        var since = clock.now
        while clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(40))
            if windowRoom != last {
                last = windowRoom
                since = clock.now
            } else if last.width > 0, last.height > 0, clock.now - since >= .milliseconds(160) {
                break
            }
        }
        return windowRoom
    }

    /// 画布大小变了（转屏、折叠屏开合）：正在看一个调过大小的窗口时，等它稳住再请 Mac 按新的画布调一次。
    /// 键盘条、软键盘弹起收起不改画布大小（画面往上挪，见画面那一格；2026-11-30 user 定），窗口也就不跟着调。
    /// 之前（2026-11-18）是窗口跟着缩到键盘上面那块画布里。
    private func refitWindowWhenSettled(_ size: CGSize) {
        refitTask?.cancel()
        guard let session, session.windowID != nil, session.windowFit != nil else { return }
        refitTask = Task {
            // 画布停稳这么久就发（每变一次重新计）。原先固定等 600 ms，占了调一次大小的一半时间；键盘弹出、转屏时
            // 画布的大小只变一两次，停稳 250 ms 足够认出是最终的大小。Mac 那头还原窗口有 600 ms 的宽限，
            // 在它之内到的重调不会和还原撞上。
            try? await Task.sleep(for: Self.refitSettle)
            guard !Task.isCancelled, windowRoom == size,
                  let fit = RemoteDesktopWindowFit.size(canvas: size, textScale: windowTextScale,
                                                        displayScale: displayScale) else { return }
            await session.refitWindow(to: fit)
        }
    }

    /// 等转屏或开合后的尺寸稳住再记，下次点按钮时就能开流（见 RemoteDesktopRequestSizeMemory）。
    private func rememberRequestedSizeWhenSettled(_ size: RemoteDesktopRequestSize?) {
        sizeMemoryTask?.cancel()
        guard let size, let screenSize else { return }
        let scale = displayScale
        sizeMemoryTask = Task { @MainActor in
            try? await Task.sleep(for: Self.sizeMemorySettle)
            guard !Task.isCancelled, onScreen, requestedSize == size, self.screenSize == screenSize else { return }
            RemoteDesktopRequestSizeMemory.save(size, screen: screenSize, scale: scale)
        }
    }

    private static let sizeMemorySettle: Duration = .seconds(1)
    static let refitSettle: Duration = .milliseconds(250)

    /// 即使竖握开流，也按转到横屏后的画布要画面。横屏时工具栏浮在画面上，不扣高度。
    private var requestedSize: RemoteDesktopRequestSize? {
        guard let screenSize else { return nil }
        return .fitting(screen: screenSize, scale: displayScale, barHeight: 0, topInset: 0,
                        pixelExact: client.supportsDesktopRegion)
    }

    // MARK: - 浮动控件

    /// 正在（或正要）只看一个窗口：排版换成画面顶到上沿、工具栏收起来的那一种。
    private var windowMode: Bool {
        if let session, session.windowID != nil { return true }
        // 从 Mac 的面板直接点了某个窗口进来、流还没开起来的那一小会儿。
        return initialWindow != nil && session?.state != .streaming && session?.info == nil
    }

    /// 此刻是不是触摸屏模式：看整个屏幕和只看一个窗口各有一个开关。
    /// 外部画面源的目标本身是触摸屏（Provider 的 iOS 虚拟机）时一直是，没有触控板模式可切，也不算窗口模式。
    private var touchMode: Bool { session?.prefersDirectTouch == true || touchModeSwitch.wrappedValue }

    private var touchModeSwitch: Binding<Bool> { windowMode ? $windowTouchMode : $screenTouchMode }

    private var canPickTouchMode: Bool { session?.canControl == true && session?.prefersDirectTouch != true }

    /// 画面按多高适配：键盘条、软键盘收着时就是这一格（nil）。
    private var fitHeight: CGFloat? {
        RemoteDesktopKeyboardLift.canvasHeight(slot: canvasSlot, windowBottom: windowBottom)
            ?? (keyBarCover > 0 ? canvasSlot.height : nil)
    }

    /// 键盘条盖住画面底边多高（含它和画面之间留的缝）。
    private var keyBarCover: CGFloat {
        guard keyBarShown, let keyBarTop = keyBarFrame?.minY, canvasSlot.height > 0 else { return 0 }
        return min(canvasSlot.height, max(0, canvasSlot.maxY - keyBarTop + 6))
    }

    /// 宽屏上键盘条不拉满：键排完就到头，太宽了两端的键离拇指远。
    static let keyBarMaxWidth: CGFloat = 760

    /// 画布按多大算（窗口重调、窗口模式的初始大小）：键盘条、软键盘都收着时的那么大。
    private var canvasSize: CGSize {
        CGSize(width: canvasSlot.width, height: fitHeight ?? canvasSlot.height)
    }

    /// 只看一个窗口时窗口能占多大：画布去掉四周让给屏幕圆角和开孔的。请 Mac 调窗口都按它算。
    private var windowRoom: CGSize { windowRoom(in: canvasSize) }

    private func windowRoom(in canvas: CGSize) -> CGSize {
        RemoteDesktopWindowRoom.room(canvas, insets: windowInsets)
    }

    private var floatingControls: some View {
        let phoneTarget = session?.state == .streaming && session?.prefersDirectTouch == true && !keyBarShown
        return RemoteDesktopFloatingControls(
            actions: phoneTarget ? session.map(Self.assistActions) ?? [] : [], keyboardShown: keyBarShown,
            showsKeyboard: session?.canControl == true,
            // 这里不读每秒变的读数：读了它整列每秒重算，「更多」菜单的内容跟着重建，打开着的系统菜单每秒淡出淡入一次，
            // 像呼吸灯（2026-11-27 Duo）。
            tools: tools, menu: hasMoreActions ? { AnyView(moreActions) } : nil,
            cutouts: topInsets.cutouts,
            // 弹着键盘时底边是键盘条，不是屏幕圆角：不用再让，高度留给那一列图标。
            insets: (top: barInsets.top, bottom: keyBarCover > 0 ? keyBarCover : barInsets.top),
            spare: keyBarCover > 0 ? keyBarFrame.map {
                .beside(keyBar: $0, slot: canvasSlot, cover: keyBarCover, insets: topInsets)
            } ?? .init() : .init(),
            toolsShown: $toolsShown, onFrame: { controlsFrame = $0 },
            onHold: quickItems.isEmpty ? nil : { handleHold($0, at: $1) },
            perform: { session?.perform($0) }, toggleKeyboard: toggleKeyBar)
    }

    // MARK: - 快捷面板

    /// 从上到下。没有可做的是空的，也就呼不出来。
    private var quickItems: [RemoteDesktopQuickItem] {
        guard let session, session.state == .streaming, session.canControl, !session.prefersDirectTouch, !session.screen.locked,
              introTouchMode == nil else { return [] }
        let keyboard = RemoteDesktopQuickItem(id: "keyboard", symbol: keyBarShown ? "keyboard.chevron.compact.down" : "keyboard",
                                              title: keyBarShown ? "收起键盘" : "弹出键盘", hint: "三指点按", action: toggleKeyBar)
        let touch = RemoteDesktopQuickItem(id: "touch", symbol: "hand.tap", title: "触摸屏模式", active: touchMode) {
            toggleTouchMode()
        }
        guard !windowMode else {
            return [RemoteDesktopQuickItem(id: "window", symbol: "macwindow", title: "窗口模式…", active: true) { pickingWindow = true },
                    touch, keyboard]
        }
        // iPad 的四指手势归系统。
        let fourFingers = UIDevice.current.userInterfaceIdiom != .pad
        func press(_ strokes: [RemoteKeyStroke]) {
            for stroke in strokes { session.send(.key(code: stroke.code, down: stroke.down, modifiers: stroke.modifiers)) }
        }
        func system(_ action: RemoteSystemAction, _ symbol: String, _ title: LocalizedStringKey,
                    _ hint: LocalizedStringKey?) -> RemoteDesktopQuickItem {
            RemoteDesktopQuickItem(id: action.rawValue, symbol: symbol, title: title, hint: hint) {
                guard let strokes = session.strokes(for: action) else {
                    return showPasteNote(String(localized: "那台 Mac 关闭了这项操作的键盘快捷键，可以在它的系统设置里打开。"))
                }
                press(strokes)
            }
        }
        return [
            system(.missionControl, "rectangle.3.group", "调度中心", "三指上扫"),
            system(.desktopLeft, "arrow.left", "左边的桌面", "三指左右扫"),
            RemoteDesktopQuickItem(id: "last-app", symbol: "arrow.uturn.backward", title: "上一个 App",
                                   hint: fourFingers ? "四指左右扫" : nil) { press(RemoteSwipeDirection.appSwitchStrokes) },
            touch,
            system(.spotlight, "magnifyingglass", "聚焦搜索", fourFingers ? "四指上扫" : nil),
            system(.desktopRight, "arrow.right", "右边的桌面", "三指左右扫"),
            system(.showDesktop, "menubar.dock.rectangle", "显示桌面", fourFingers ? "四指下扫" : nil),
            keyboard,
        ]
    }

    /// 面板能放的范围（全局坐标）：让开屏幕圆角、灵动岛和键盘条。
    private var quickPanelBounds: CGRect {
        CGRect(x: canvasSlot.minX + 8, y: canvasSlot.minY + barInsets.top, width: canvasSlot.width - 16,
               height: canvasSlot.height - barInsets.top - (keyBarCover > 0 ? keyBarCover + 6 : max(barInsets.top, 16)))
    }

    private func handleHold(_ phase: RemoteDesktopHoldGesture.Phase, at point: CGPoint) {
        switch phase {
        case .began:
            let bounds = quickPanelBounds
            // 横握又弹着键盘时放不下全部，留前面几项。
            let items = Array(quickItems.prefix(RemoteQuickPanelLayout.capacity(height: bounds.height)))
            guard !items.isEmpty else { return }
            let layout = RemoteQuickPanelLayout(origin: point, direction: point.x > bounds.midX ? -1 : 1, count: items.count, in: bounds)
            MHaptics.emphasis()
            withAnimation(.snappy(duration: 0.18)) { quickPanel = RemoteDesktopQuickPanelState(layout: layout, items: items) }
        case .moved:
            if quickPanel?.move(to: point) == true { MHaptics.press(intensity: 0.8) }
        case .ended:
            switch quickPanel?.lift() {
            case .perform(let item): performQuick(item)
            case .close: closeQuickPanel()
            case .keep, nil: break
            }
        case .cancelled: closeQuickPanel()
        }
    }

    private func performQuick(_ item: RemoteDesktopQuickItem) {
        closeQuickPanel()
        MHaptics.emphasis()
        item.action()
    }

    private func closeQuickPanel() {
        // 淡出时它还接着触摸：短一点，不挡紧接着的下一个手势。
        withAnimation(.easeOut(duration: 0.1)) { quickPanel = nil }
    }

    /// 该放哪种操作方式的手势引导：能操作、没看过，也没有别的东西正等着人处理。nil = 不放。
    private var introTouchMode: Bool? {
        guard gestureIntro, let session, session.state == .streaming, session.canControl, !session.prefersDirectTouch,
              !session.screen.locked, session.screen.authPrompt == nil, !keyBarShown else { return nil }
        return RemoteDesktopGestureIntro.steps(touchMode: touchMode, seen: introSeen(touchMode: touchMode)).isEmpty ? nil : touchMode
    }

    private func introSeen(touchMode: Bool) -> RemoteDesktopGestureIntro.Seen {
        guard !replayingIntro else { return .init() }
        return .init(own: touchMode ? touchIntroSeen : trackpadIntroSeen, other: touchMode ? trackpadIntroSeen : touchIntroSeen,
                     panel: panelIntroSeen)
    }

    private func finishIntro(touchMode: Bool) {
        withAnimation(.easeOut(duration: 0.2)) {
            replayingIntro = false
            panelIntroSeen = true
            if touchMode { touchIntroSeen = true } else { trackpadIntroSeen = true }
        }
    }

    /// 展开后的功能图标，从上到下：关闭离「…」最远，免得误点；常用的靠下。
    private var tools: [RemoteDesktopFloatingControls.Tool] {
        // 全屏远程桌面唯一的出口。
        var tools = [RemoteDesktopFloatingControls.Tool(id: "close", symbol: "xmark", title: "关闭") {
            session?.stop()
            onClose()
        }]
        if canPickWindow {
            tools.append(.init(id: "window", symbol: "macwindow", title: "窗口模式…", active: windowMode) {
                toolsShown = false
                pickingWindow = true
            })
        }
        if canPickTouchMode {
            // 开着是触摸屏模式（点哪里就是哪里），关着是触控板模式。
            tools.append(.init(id: "touch", symbol: "hand.tap", title: "触摸屏模式", active: touchMode) {
                toggleTouchMode()
            })
        }
        if let session, session.supportsAudio, session.state == .streaming {
            tools.append(.init(id: "audio", symbol: audioOn ? "speaker.wave.2.fill" : "speaker.slash",
                               title: audioOn ? "关闭声音" : "打开声音", active: audioOn) { session.toggleAudio() })
        }
        // 没放大时点了什么都不会变，像是坏的（2026-12-25 user：「点了没用」），所以放大了才出现。
        if zoomed {
            tools.append(.init(id: "fit", symbol: "arrow.down.right.and.arrow.up.left", title: "适配屏幕") { fitToken += 1 })
        }
        return tools
    }

    /// 回主屏幕排第一，接着是边缘手势，再是其余的实体键与旋转。
    static func assistActions(_ session: RemoteDesktopSession) -> [RemoteDesktopExternalAction] {
        let keys = session.externalActions
        return Array(keys.prefix(1)) + session.externalGestures + Array(keys.dropFirst())
    }

    private func toggleKeyBar() {
        keyBarShown.toggle()
        keyboardVisible = keyBarShown
    }

    /// 性能 HUD（见 `RemoteDesktopHUD`），简单、完整两种都浮在画面上。外壳不读读数本身，理由见 `floatingControls`。
    @ViewBuilder private func statsHUD(_ session: RemoteDesktopSession) -> some View {
        if hudMode.wrappedValue != .off, session.state == .streaming {
            RemoteDesktopHUD(session: session, mode: hudMode, insets: hudInsets)
        }
    }

    private var hudMode: Binding<RemoteDesktopHUDMode> { .hud(shown: $showStats, expanded: $statsExpanded) }

    /// 顶上让开屏幕圆角和灵动岛；工具展开的那一列顶到读数旁边时（横握、弹着键盘），再往里让开它。
    private var hudInsets: EdgeInsets {
        var insets = EdgeInsets(top: barInsets.top, leading: barInsets.leading, bottom: 12, trailing: barInsets.trailing)
        guard toolsShown, controlsFrame.minY - canvasSlot.minY < Self.hudReach else { return insets }
        if controlsFrame.midX > canvasSlot.midX {
            insets.trailing = max(insets.trailing, canvasSlot.maxX - controlsFrame.minX + 8)
        } else {
            insets.leading = max(insets.leading, controlsFrame.maxX - canvasSlot.minX + 8)
        }
        return insets
    }

    /// 完整版的读数从画面上沿往下最多占这么高。
    private static let hudReach: CGFloat = 320

    /// 键盘条上的粘贴键（粘贴要能控制，键盘条也只在能控制时出现）。
    private func pasteActions(_ session: RemoteDesktopSession) -> RemoteDesktopKeyBar.PasteActions? {
        guard session.canPaste else { return nil }
        return .init(allowsFiles: session.canPasteFiles,
                     pasteClipboard: { Task { await pasteClipboard() } },
                     pickPhoto: { pickingPhoto = true })
    }

    private var canCurtain: Bool {
        guard let session else { return false }
        return session.screen.canToggleCurtain(supportsUnlock: session.supportsUnlock)
    }

    private var canManagePassword: Bool { session?.supportsUnlock == true && client.macDeviceID != nil }

    /// 那台 Mac 接着几块显示器时才有「切换显示器」（老 Mac 不报列表）。
    private var displays: [RemoteDesktopDisplaySummary] {
        guard let displays = session?.info?.displays, displays.count > 1 else { return [] }
        return displays
    }

    /// 那台 Mac 的 uTerm 能不能只看一个窗口（老版本不能）。
    private var canPickWindow: Bool { session?.supportsWindows == true }

    /// 触摸屏模式下没有指针，键盘触控板只能移动文字光标，不给选。
    private var canPickKeyboardTrackpad: Bool { session?.canControl == true && !touchMode }

    private var hasMoreActions: Bool {
        session?.state == .streaming || !displays.isEmpty || canPickKeyboardTrackpad || canCurtain || canManagePassword
    }

    /// 选中的是 Mac 报上来的当前显示器；选别的 = 请 Mac 切过去，切好了它再报回来。
    private func displaySelection(_ session: RemoteDesktopSession) -> Binding<UInt32> {
        Binding(get: { session.info?.displayID ?? 0 },
                set: { id in Task { await session.switchDisplay(to: id) } })
    }

    private func desktopTextScaleBinding(_ session: RemoteDesktopSession) -> Binding<Double> {
        Binding(
            get: { RemoteDesktopTextScale.normalized(desktopTextScale) },
            set: { value in
                let normalized = RemoteDesktopTextScale.normalized(value)
                desktopTextScale = normalized
                Task { await session.reconfigureDisplay(displayTextScale: normalized) }
            }
        )
    }

    /// 「更多」菜单。**要矮**：横握时屏幕只有六百多点高，以前十行（两块显示器各占两行、操作方式两行、密码两行）
    /// 比屏幕还高，系统把菜单顶出屏幕外，上下都点不全（2026-11-18 Duo 录屏）。所以成组的选项收进子菜单，
    /// 窗口模式、触摸屏模式在胶囊展开的那一列里，不重复放。
    @ViewBuilder private var moreActions: some View {
        Section {
            if let session, !displays.isEmpty {
                // 子菜单里用系统的选择器：勾单独占一列，几块屏的名字左边对齐。
                Picker(selection: displaySelection(session)) {
                    ForEach(displays, id: \.id) { display in
                        Button {} label: {
                            Text(display.name)
                            Text(display.menuDetail)
                        }
                        .tag(display.id)
                    }
                } label: {
                    Label("切换显示器", systemImage: "display.2")
                }
                .pickerStyle(.menu)
            }
            if let session, !windowMode, !session.isExternal {
                Picker(selection: desktopTextScaleBinding(session)) {
                    Text(verbatim: "\(String(localized: "标准", comment: "远程窗口的文字大小")) (100%)")
                        .tag(RemoteDesktopTextScale.standard)
                    Text(verbatim: "\(String(localized: "大", comment: "远程窗口的文字大小")) (125%)")
                        .tag(RemoteDesktopTextScale.large)
                    Text(verbatim: "\(String(localized: "特大", comment: "远程窗口的文字大小")) (150%)")
                        .tag(RemoteDesktopTextScale.extraLarge)
                } label: {
                    Label("文字大小", systemImage: "textformat.size")
                }
                .pickerStyle(.menu)
            }
            if canPickKeyboardTrackpad {
                // 两选一收进子菜单，菜单只多一行（见上面「要矮」）。
                Picker(selection: $keyboardTrackpadValue) {
                    Label("移动文字光标", systemImage: "character.cursor.ibeam")
                        .tag(RemoteKeyboardTrackpadMode.caret.rawValue)
                    Label("移动鼠标指针", systemImage: "cursorarrow")
                        .tag(RemoteKeyboardTrackpadMode.pointer.rawValue)
                } label: {
                    // 子菜单的副标题由系统显示当前选中的那一项。
                    Label("键盘触控板", systemImage: "keyboard")
                }
                .pickerStyle(.menu)
            }
            if canPickTouchMode {
                Button { showingGestures = true } label: {
                    Label("手势…", systemImage: "hand.draw")
                }
            }
            if session?.state == .streaming {
                RemoteDesktopHUDModePicker(mode: hudMode).pickerStyle(.menu)
            }
        } header: {
            Text(verbatim: statusLine.isEmpty ? client.macName : "\(client.macName) · \(statusLine)")
        }
        Section {
            if canCurtain, let session {
                let curtained = session.screen.curtained
                Button { session.setCurtain(!curtained) } label: {
                    Label(curtained ? "关闭帘幕" : "开启帘幕", systemImage: curtained ? "eye" : "eye.slash")
                }
            }
            if canManagePassword {
                if vaultHasPassword {
                    MMenu {
                        Button { editUnlockPassword() } label: {
                            Label("修改解锁密码…", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            if let macID = client.macDeviceID { vault.remove(forMac: macID) }
                            refreshVault()
                        } label: {
                            Label("删除已保存的密码", systemImage: "trash")
                        }
                    } label: {
                        Label("解锁密码", systemImage: "key")
                    }
                } else {
                    Button { editUnlockPassword() } label: {
                        Label("设置解锁密码…", systemImage: "key")
                    }
                }
            }
        }
    }

    private func editUnlockPassword() {
        passwordDraft = ""
        passwordSheetSavesOnly = true
        enteringPassword = true
    }

    // MARK: - 原生触摸

    /// 看整个屏幕的触摸屏模式一律用它，没有开关；那台 Mac 的 uTerm 太旧时没有。
    private var wantsNativeTouch: Bool {
        canPickTouchMode && touchMode && !windowMode && client.supportsNativeTouch && !nativeTouchGaveUp
    }

    /// 该用、那台 Mac 却还没准备好：刚连上、重连之后、解锁或关掉帘幕之后都会走到这里。
    private var needsNativeTouch: Bool {
        guard wantsNativeTouch, let session, session.state == .streaming, !session.nativeTouchReady else { return false }
        return !session.screen.locked && !session.screen.curtainBlocksTouch
    }

    /// 屏幕上没有别的东西等着人处理。
    private var nothingInTheWay: Bool {
        session?.screen.authPrompt == nil && introTouchMode == nil && !keyBarShown
            && !enteringPassword && !pickingWindow && !showingGestures && !pickingPhoto
    }

    private func toggleTouchMode() {
        touchModeSwitch.wrappedValue.toggle()
        // 自己又切到触摸屏模式：之前没成的再试一次。
        nativeTouchGaveUp = false
    }

    private func openNativeTouch(password: String?) async {
        guard let session, needsNativeTouch, !nativeTouchFetching else { return }
        let memory = RemoteNativeTouchMemory(), mac = client.macDeviceID
        let outcome = await session.openNativeTouch(password: password)
        switch RemoteNativeTouchStep.next(after: outcome, sentPassword: password != nil,
                                          hasSaved: unlockedPassword != nil || mac.map { vault.hasPassword(forMac: $0) } == true,
                                          declined: memory.declined(mac), toldSharingOff: memory.toldSharingOff(mac)) {
        case .done: break
        case .useSavedPassword:
            // 等回复时重连了，前一次已经在要面容 ID。
            guard !nativeTouchFetching else { return }
            guard let saved = await savedPassword() else { return giveUpNativeTouch(nil) }
            await logInForNativeTouch(saved)
        case .askPassword(let wrong):
            if wrong { showPasteNote(String(localized: "密码不对，或者这个账户不能使用屏幕共享。"), seconds: 6) }
            nativeTouchOpening = false
            nativeTouchWantsPassword = true
        case .giveUp(.sharingOff):
            memory.setToldSharingOff(mac)
            giveUpNativeTouch(String(localized: "在那台 Mac 的「系统设置 › 通用 › 共享」里打开「屏幕共享」，就能使用原生触摸。"))
        case .giveUp(.failed):
            giveUpNativeTouch(String(localized: "没能打开原生触摸，请重新连接后再试。"))
        case .giveUp(nil):
            giveUpNativeTouch(nil)
        }
    }

    private func savedPassword() async -> String? {
        if let unlockedPassword {
            self.unlockedPassword = nil
            return unlockedPassword
        }
        guard let mac = client.macDeviceID else { return nil }
        nativeTouchFetching = true
        defer { nativeTouchFetching = false }
        return try? await vault.password(forMac: mac, reason: String(localized: "在 \(client.macName) 上打开原生触摸"))
    }

    /// 登录和等系统就绪要几秒，这期间按下去还是模拟鼠标：开始和好了都说一声。
    private func logInForNativeTouch(_ password: String) async {
        guard needsNativeTouch else { return }
        nativeTouchOpening = true
        showPasteNote(String(localized: "正在打开原生触摸…"), seconds: 12)
        await openNativeTouch(password: password)
    }

    private func askNativeTouchPassword() {
        nativeTouchWantsPassword = false
        // 等着弹的这会儿锁屏了、换了操作方式：下次需要时会重新要。
        guard needsNativeTouch else { return }
        passwordDraft = ""
        passwordSheetSavesOnly = false
        passwordSheetNativeTouch = true
        enteringPassword = true
    }

    private func giveUpNativeTouch(_ reason: String?) {
        nativeTouchGaveUp = true
        if let reason {
            showPasteNote(reason, seconds: 6)
        } else if nativeTouchOpening {
            withAnimation(.easeIn(duration: 0.2)) { pasteNote = nil }
        }
        nativeTouchOpening = false
    }

    private func passwordSheetClosed() {
        passwordSheetAuthPrompt = nil
        // 没填就关掉了（填了的话提交时已经清掉）：这台 Mac 以后不再主动要。
        if passwordSheetNativeTouch {
            RemoteNativeTouchMemory().setDeclined(true, client.macDeviceID)
            giveUpNativeTouch(String(localized: "暂不使用原生触摸。想用时，在「更多」菜单里设置解锁密码。"))
        }
        passwordSheetNativeTouch = false
    }

    /// 帘幕正盖着那块屏，只能模拟鼠标。
    private var nativeTouchCurtained: Bool {
        guard wantsNativeTouch, nothingInTheWay, let session, session.state == .streaming, !session.screen.locked else { return false }
        return session.screen.curtainBlocksTouch
    }

    /// 每次打开画面说一次；那台 Mac 本来就用不了的不说。
    private func explainCurtain() async {
        guard nativeTouchCurtained, !nativeTouchCurtainTold, let session else { return }
        // 刚连上、刚解锁时锁屏和帘幕的状态还会再变一次。
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled, !RemoteNativeTouchMemory().declined(client.macDeviceID) else { return }
        // 不带密码只看能不能用，不会登录。
        let outcome = await session.openNativeTouch(password: nil)
        guard !Task.isCancelled, outcome == .needsPassword || outcome == .ready else { return }
        nativeTouchCurtainTold = true
        showPasteNote(String(localized: "帘幕开着，手指按鼠标操作；关闭帘幕后会用原生触摸。"), seconds: 5)
    }

    // MARK: - 声音

    private var audioOn: Bool { session?.isAudioOn == true }

    private var statusLine: String {
        guard let session else { return String(localized: "正在连接…") }
        let mode = touchMode && session.usesNativeTouch ? String(localized: "原生触摸")
            : touchMode ? String(localized: "触摸屏模式") : String(localized: "触控板模式")
        return session.statusText(controlling: mode) ?? ""
    }

    // MARK: - 粘贴到 Mac

    private func pasteClipboard() async {
        let files = session?.canPasteFiles == true
        await paste { try await RemoteDesktopPasteSource.clipboardItem(allowsFiles: files) }
    }

    private func pastePhoto(_ item: PhotosPickerItem) async {
        await paste { try await RemoteDesktopPasteSource.picked(item) }
    }

    /// 读出内容、发给 Mac，等全部交给链路后报结果。读取、压缩、打包都不在主线程上做，进度画在顶上的提示里。
    /// 视频是先拷到临时目录再边读边传的，发完（或没发成）把那份删掉。
    private func paste(_ load: @MainActor () async throws -> RemoteDesktopPasteItem) async {
        guard let session, session.canPaste, !pasting else { return }
        pasting = true
        defer { pasting = false }
        showPasteNote(PasteProgress(.reading).note)
        let relay = PasteProgressRelay { progress in
            guard let current = pasteNote?.progress, progress.overall >= current else { return }
            pasteNote = progress.note
        }
        do {
            let content = try await PasteProgressReporter.$sink.withValue(relay.sink) {
                let content = try await load()
                defer { RemoteDesktopPasteSource.discard(content) }
                try await session.pasteAndWait(content)
                return content
            }
            showPasteNote(RemoteDesktopPasteEncoding.sentNote(content))
        } catch {
            showPasteNote(error.localizedDescription)
        }
    }

    /// Mac 上拷贝的文字（⌘C / 右键「拷贝」）放进手机剪贴板。
    private func copyFromMac(_ content: RemoteDesktopClipboard) {
        if case .text(let text) = content { UIPasteboard.general.string = text }
        showPasteNote(RemoteDesktopPasteEncoding.receivedNote(content, source: "Mac", here: String(localized: "手机")))
    }

    private func showPasteNote(_ text: String, seconds: Double = 2.5) {
        showPasteNote(PasteNote(text: text), seconds: seconds)
    }

    /// 带进度的（进行中）一直留着，直到换成结果；结果几秒后自己消失。
    private func showPasteNote(_ note: PasteNote, seconds: Double = 2.5) {
        pasteNoteTask?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { pasteNote = note }
        guard note.progress == nil else { return }
        pasteNoteTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { pasteNote = nil }
        }
    }

    @ViewBuilder private var pasteToast: some View {
        if let pasteNote {
            VStack(spacing: 6) {
                Text(pasteNote.text)
                    .font(M.sans(13, weight: .medium))
                    .foregroundStyle(.white)
                if let progress = pasteNote.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: 180)
                        .accessibilityLabel(pasteNote.text)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: pasteNote.progress == nil ? 100 : 14, style: .continuous)
                    .fill(.black.opacity(0.75))
            }
            .padding(.top, 10)
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    // MARK: - 状态遮罩

    @ViewBuilder private func overlay(_ session: RemoteDesktopSession) -> some View {
        if let notice = session.notice(macName: client.macName, showsClose: true) {
            self.notice(spinner: notice.spinner, title: notice.title, message: notice.message, dim: notice.dim) {
                ForEach(Array(notice.actions.enumerated()), id: \.offset) { index, action in
                    MBtn(title: action.title, kind: index == 0 ? .primary : .secondary, height: 42) {
                        perform(action, session)
                    }.fixedSize()
                }
            }
        } else if let caption = session.controlCaption {
            bottomCaption(caption)
        }
    }

    private func perform(_ action: RemoteDesktopNotice.Action, _ session: RemoteDesktopSession) {
        switch action {
        case .retry, .reconnect: Task { await session.start() }
        case .close: onClose()
        }
    }

    /// 底部一句说明，不挡画面、不接触摸。
    private func bottomCaption(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(M.sans(12))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background { Capsule().fill(.black.opacity(0.6)) }
                .padding(.bottom, 24).padding(.horizontal, 20)
        }
        .allowsHitTesting(false)
    }

    // MARK: - 锁屏解锁

    /// Mac 停在锁屏、且这台 Mac 支持远程解锁时盖在画面上：一个「解锁 Mac」入口。解锁成功后 Mac 进入帘幕，
    /// 锁屏状态由 Mac 推来的 `desktopScreenState` 翻转，这层自然消失。什么时候显示见 `lockPrompt`。
    @ViewBuilder private func lockOverlay(_ session: RemoteDesktopSession) -> some View {
        switch session.lockPrompt(macName: client.macName) {
        case .none:
            EmptyView()
        case .caption(let text):
            bottomCaption(text)
        case .unlock where !lockOverlayDismissed:
            let working = unlockPhase == .working
            notice(spinner: working, title: String(localized: "Mac 已锁定"), message: lockMessage(session),
                   footnote: session.autoUnlockHint(macName: client.macName)) {
                if !working {
                    MBtn(title: vaultHasPassword ? String(localized: "解锁 Mac") : String(localized: "输入密码解锁"), kind: .primary, height: 42) {
                        beginUnlock(session)
                    }.fixedSize()
                    if vaultHasPassword {
                        MBtn(title: String(localized: "改用其他密码"), kind: .secondary, height: 42) {
                            passwordDraft = ""
                            passwordSheetSavesOnly = false
                            enteringPassword = true
                        }.fixedSize()
                    }
                    // 关掉这层，直接在锁屏画面上用键盘输密码（这样解开的不会进帘幕）。
                    MBtn(title: String(localized: "在锁屏上输入"), kind: .secondary, height: 42) { lockOverlayDismissed = true }.fixedSize()
                }
            }
        case .unlock:
            EmptyView()
        }
    }

    /// 只在 `unlockAvailable` 为真时由 `lockOverlay` 调用。
    private func lockMessage(_ session: RemoteDesktopSession) -> String {
        if case .failed(let reason) = unlockPhase { return reason }
        return vaultHasPassword
            ? String(localized: "用\(Self.biometryLead)解锁。解锁后 Mac 屏幕变黑，本机键盘和鼠标暂停使用。",
                     comment: "%@ 是面容 ID / 触控 ID 等名称（中文界面下末尾自带空格，其他语言不带，译文自己留空格）")
            : String(localized: "输入这台 Mac 的登录密码。解锁后 Mac 屏幕变黑，本机键盘和鼠标暂停使用。")
    }

    private var vaultHasPassword: Bool { hasSavedPassword }

    private func refreshVault() {
        hasSavedPassword = client.macDeviceID.map { vault.hasPassword(forMac: $0) } ?? false
    }

    private func passwordSheet(_ session: RemoteDesktopSession) -> some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("登录密码", text: $passwordDraft)
                        .textContentType(.password)
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if passwordSheetNativeTouch {
                            Text("原生触摸要登录那台 Mac 的「屏幕共享」才能用，按住红绿灯会放大，滑动带惯性。不填也能照常操作。")
                        }
                        Text("密码仅保存在这台手机，使用时需\(Self.biometryLead)验证。",
                             comment: "%@ 是面容 ID / 触控 ID 等名称（中文界面下末尾自带空格，其他语言不带，译文自己留空格）")
                    }
                }
                .listRowBackground(M.card)
            }
            // 盖在 Mac 的画面上：用不透明的底色，不让下面的画面透上来（同 `RemoteDesktopWindowPicker`）。
            .scrollContentBackground(.hidden)
            .background(M.canvas)
            .navigationTitle(passwordSheetNativeTouch ? "\(client.macName) 的登录密码"
                             : passwordSheetAuthPrompt != nil ? "替 \(client.macName) 填写密码"
                             : passwordSheetSavesOnly ? "\(client.macName) 的解锁密码" : "解锁 \(client.macName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // 同 `RemoteDesktopWindowPicker`：玻璃胶囊里的「取消」用正文色，不染强调色。
                    Button("取消") { enteringPassword = false }.tint(M.text)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(passwordSheetNativeTouch ? "打开" : passwordSheetAuthPrompt != nil ? "填入" : passwordSheetSavesOnly ? "保存" : "解锁") {
                        let password = passwordDraft
                        let authPrompt = passwordSheetAuthPrompt
                        let forNativeTouch = passwordSheetNativeTouch
                        passwordSheetNativeTouch = false
                        passwordDraft = ""
                        enteringPassword = false
                        if let macID = client.macDeviceID {
                            do {
                                try vault.save(password, forMac: macID)
                                RemoteNativeTouchMemory().setDeclined(false, macID)
                                nativeTouchGaveUp = false
                                if nativeTouchWantsPassword {
                                    // 正等着弹密码框时从「更多」里存好了。
                                    nativeTouchWantsPassword = false
                                    Task { await openNativeTouch(password: nil) }
                                }
                                if passwordSheetSavesOnly { showPasteNote(String(localized: "已保存解锁密码")) }
                            } catch {
                                showPasteNote(String(localized: "无法把密码保存到钥匙串：\(RemoteUnlockVaultError.describe(error))"))
                            }
                        }
                        refreshVault()
                        if forNativeTouch {
                            Task { await logInForNativeTouch(password) }
                        } else if let authPrompt {
                            Task { await submitAuthPrompt(session, prompt: authPrompt, action: .fill, password: password) }
                        } else if !passwordSheetSavesOnly {
                            // 只保存时不发解锁：Mac 可能根本没锁，用户只是先把密码存好。
                            Task { await submitUnlock(session, password: password) }
                        }
                    }.disabled(passwordDraft.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationBackground(M.canvas)
    }

    private func beginUnlock(_ session: RemoteDesktopSession) {
        guard let macID = client.macDeviceID, vault.hasPassword(forMac: macID) else {
            passwordDraft = ""
            passwordSheetSavesOnly = false
            enteringPassword = true
            return
        }
        unlockPhase = .working
        Task {
            do {
                guard let password = try await vault.password(forMac: macID, reason: String(localized: "解锁 \(client.macName)")) else {
                    unlockPhase = .idle
                    passwordSheetSavesOnly = false
                    enteringPassword = true
                    return
                }
                await submitUnlock(session, password: password)
            } catch {
                unlockPhase = .failed(String(localized: "\(Self.biometryLead)验证未通过。", comment: "%@ 是面容 ID / 触控 ID 等名称（中文界面下末尾自带空格，其他语言不带，译文自己留空格）"))
            }
        }
    }

    private func submitUnlock(_ session: RemoteDesktopSession, password: String) async {
        unlockPhase = .working
        unlockedPassword = password
        let outcome = await session.unlock(password: password)
        unlockPhase = outcome.failureMessage.map { .failed($0) } ?? .idle
        if outcome.failureMessage == nil { try? await Task.sleep(for: .seconds(15)) }
        if unlockedPassword == password { unlockedPassword = nil }
    }

    // MARK: - Mac 屏上的验证框

    /// Mac 屏上有要 Touch ID / 密码的系统框：底部一张卡片，用已存的解锁密码（面容 ID / 触控 ID 取出）或现输的密码替它填，
    /// 或取消那个请求。不盖住画面：框本身还要看得见。什么时候显示见 `authPromptBanner`。
    @ViewBuilder private func authPromptOverlay(_ session: RemoteDesktopSession) -> some View {
        switch session.authPromptBanner(macName: client.macName) {
        case .none:
            EmptyView()
        case .caption(let text):
            bottomCaption(text)
        case .actionable(let prompt, let title, let message):
            let working = authPromptPhase == .working
            VStack {
                Spacer()
                VStack(spacing: 10) {
                    Text(title)
                        .font(M.sans(15, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text(authPromptMessage(default: message))
                        .font(M.sans(12.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    if working {
                        ProgressView().tint(.white)
                    } else {
                        HStack(spacing: 8) {
                            MBtn(title: vaultHasPassword
                                    ? String(localized: "用\(Self.biometryLead)填入密码", comment: "%@ 是面容 ID / 触控 ID 等名称（中文界面下末尾自带空格，其他语言不带，译文自己留空格）")
                                    : String(localized: "输入密码"), kind: .primary,
                                 height: 40) {
                                beginAuthPromptFill(session, prompt: prompt)
                            }.fixedSize()
                            MBtn(title: String(localized: "取消请求"), kind: .secondary, height: 40) {
                                Task { await submitAuthPrompt(session, prompt: prompt, action: .cancel, password: nil) }
                            }.fixedSize()
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: 420)
                .background { RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.8)) }
                .padding(.bottom, 24).padding(.horizontal, 16)
            }
        }
    }

    private func authPromptMessage(default message: String) -> String {
        if case .failed(let reason) = authPromptPhase { return reason }
        return message
    }

    /// 有存过的解锁密码就用面容 ID / 触控 ID 取出来填；没有（或取不出）就弹密码框现输，现输的顺手存下来。
    private func beginAuthPromptFill(_ session: RemoteDesktopSession, prompt: RemoteDesktopAuthPrompt) {
        func askForPassword() {
            passwordDraft = ""
            passwordSheetSavesOnly = false
            passwordSheetAuthPrompt = prompt
            enteringPassword = true
        }
        guard let macID = client.macDeviceID, vault.hasPassword(forMac: macID) else { return askForPassword() }
        authPromptPhase = .working
        Task {
            do {
                guard let password = try await vault.password(forMac: macID, reason: String(localized: "替 \(client.macName) 填写密码")) else {
                    authPromptPhase = .idle
                    return askForPassword()
                }
                await submitAuthPrompt(session, prompt: prompt, action: .fill, password: password)
            } catch {
                authPromptPhase = .failed(String(localized: "\(Self.biometryLead)验证未通过。", comment: "%@ 是面容 ID / 触控 ID 等名称（中文界面下末尾自带空格，其他语言不带，译文自己留空格）"))
            }
        }
    }

    private func submitAuthPrompt(_ session: RemoteDesktopSession, prompt: RemoteDesktopAuthPrompt,
                                  action: RemoteDesktopAuthPromptRequest.Action, password: String?) async {
        authPromptPhase = .working
        let outcome = await session.answerAuthPrompt(prompt, action: action, password: password)
        authPromptPhase = outcome.failureMessage.map { .failed($0) } ?? .idle
    }

    private func notice(spinner: Bool, title: String, message: String?, dim: Bool = false) -> some View {
        notice(spinner: spinner, title: title, message: message, dim: dim) { EmptyView() }
    }

    private func notice<Buttons: View>(spinner: Bool, title: String, message: String?, footnote: String? = nil, dim: Bool = false,
                                       @ViewBuilder buttons: @escaping () -> Buttons) -> some View {
        RemoteDesktopNoticeCard(spinner: spinner, title: title, message: message, footnote: footnote, dim: dim, buttons: buttons)
    }
}

/// 盖在画面上的状态遮罩：转圈 / 标题 / 说明 / 一排按钮。
///
/// 宽度永远不超过给它的那么宽：按钮一行排不下就竖着排。2026-12-11 Pro Max 竖握、Mac 锁屏时开窗口模式：
/// 「Mac 已锁定」那一层三个按钮（各自 `fixedSize`）横排比画面宽，把画面那一格撑到约 597 点宽，
/// 窗口模式按新画布请 Mac 把窗口调成 895 点宽、流重开，重开期间换成「正在连接」（没按钮，又窄回 440 点），
/// 又按 660 点请一次……每 0.3–0.8 秒重开一次流，锁屏那一层一直出不来、解不了锁。
struct RemoteDesktopNoticeCard<Buttons: View>: View {
    var spinner: Bool
    var title: String
    var message: String?
    /// 按钮下面的一句小字，如为什么没有自动解锁。
    var footnote: String? = nil
    var dim = false
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        ZStack {
            Color.black.opacity(dim ? 0.45 : 0.75).ignoresSafeArea()
            VStack(spacing: 12) {
                if spinner { ProgressView().tint(.white) }
                Text(title)
                    .font(M.sans(16, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(M.sans(13))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { buttons() }
                    VStack(spacing: 10) { buttons() }
                }
                .padding(.top, 4)
                if let footnote {
                    Text(footnote)
                        .font(M.sans(12))
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                        .padding(.top, 4)
                }
            }
            .padding(24)
        }
    }
}

/// 远程桌面工具栏离屏幕边缘的距离。两端按钮避开圆角，普通 iPhone 竖握还要避开灵动岛或刘海。
/// 画布不使用这些边距。只看一个窗口时窗口要让多少另算（`RemoteDesktopWindowRoom`），灵动岛活动同样不会触发 Mac 窗口重调。
nonisolated struct RemoteDesktopTopInsets: Equatable, Sendable {
    var bar: EdgeInsets
    /// 只避开屏幕圆角、不避开顶边正中的灵动岛时的顶边距。
    var corner: CGFloat = cornerClearanceTop
    /// 摄像头开孔（全局坐标）。
    var cutouts: [CGRect] = []

    /// 灵动岛那一侧离屏幕边多深算被它占着：岛本身 37pt 宽、离边 11pt。
    static let islandDepth: CGFloat = 48

    /// 从系统报的遮挡区里挑出开孔。占着屏幕角的是状态栏（这一屏藏着它，不用让）。只贴一条边的是灵动岛：系统从屏幕边一直报到
    /// 安全区那么深（iPhone 18 Pro 横握 62 × 117），岛上有活动时更深，只算岛本身那么深。
    static func cutouts(among regions: [CGRect], screen: CGRect) -> [CGRect] {
        regions.compactMap { region in
            guard region.width > 0, region.height > 0 else { return nil }
            let left = region.minX <= screen.minX + 1, right = region.maxX >= screen.maxX - 1
            let top = region.minY <= screen.minY + 1, bottom = region.maxY >= screen.maxY - 1
            switch (left || right, top || bottom) {
            case (true, true): return nil
            case (false, _): return region
            case (true, false):
                guard left != right else { return nil }
                let depth = min(islandDepth, region.width)
                return CGRect(x: left ? region.minX : region.maxX - depth, y: region.minY, width: depth, height: region.height)
            }
        }
    }

    /// 系统不报开孔时（iOS 27.1 以前）：手机横握、两侧都有安全区，灵动岛在其中一侧的正中，分不清哪一侧就都算。
    static func assumedCutouts(screen: CGRect, safe: UIEdgeInsets) -> [CGRect] {
        guard safe.left > 0, safe.right > 0, screen.width > screen.height else { return [] }
        let size = CGSize(width: islandDepth, height: 140), y = screen.midY - size.height / 2
        return [CGRect(origin: CGPoint(x: screen.minX, y: y), size: size),
                CGRect(origin: CGPoint(x: screen.maxX - size.width, y: y), size: size)]
    }

    /// 顶栏两端按钮的圆角半径（与 `barIcon` 的 `RoundedRectangle(cornerRadius: 8)` 一致）。
    static let buttonCorner: CGFloat = 8
    /// 无圆角或小圆角屏幕上顶栏的最小顶边距（与底边距 6pt 对齐）。
    static let minCornerTop: CGFloat = 6
    /// 无圆角或小圆角屏幕上顶栏的最小侧边距。
    static let minCornerSide: CGFloat = 14
    /// 更早系统（读不到 `containerConcentric`）的固定让角距离：
    /// (R − 24)² + (R − 14)² ≤ R² 对 R ≤ 62pt（现有 iPhone 的上限）都成立。
    static let cornerClearanceTop: CGFloat = 14
    static let cornerClearanceSide: CGFloat = 24
    /// 普通 iPhone 竖握时顶边物理开孔安全区的上限（iPhone 16/17/18 Pro 为 62pt）：
    /// 灵动岛活动或横幅把安全区抬得更高时，不再继续下移工具栏。
    static let maxFixedTopCutout: CGFloat = 62
    /// 屏幕圆角沿 45° 对角线往里收的比例：1 − √2/2 ≈ 0.2929。
    /// R = 55pt（Duo）→ 顶 16pt、侧 24pt，与系统在无灵动岛时给的圆角适配一致。
    private static let cornerDiagonalFactor: CGFloat = 1 - sqrt(0.5)

    static let `default` = RemoteDesktopTopInsets(
        bar: EdgeInsets(top: cornerClearanceTop, leading: cornerClearanceSide, bottom: 0, trailing: cornerClearanceSide)
    )

    /// 避开半径为 `radius` 的屏幕顶角所需的顶边距。
    static func cornerTop(radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return minCornerTop }
        return max(minCornerTop, (radius * cornerDiagonalFactor).rounded())
    }

    /// 避开半径为 `radius` 的屏幕顶角所需的侧边距（含按钮自身圆角）。
    static func cornerSide(radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return minCornerSide }
        return max(minCornerSide, cornerTop(radius: radius) + buttonCorner)
    }

    /// 顶边正中是否有常驻的物理硬件开孔（普通灵动岛 / 刘海 iPhone 竖握）。
    ///
    /// 排除：非手机（iPad）、横屏（开孔在侧边）、展开的折叠屏（Duo 内屏，短边 ≥ 600pt）、
    /// 侧边有状态列或安全区的形态（Duo 外屏）、无圆角直角屏。
    static func hasFixedTopCutout(idiom: UIUserInterfaceIdiom, screen: CGSize, safe: UIEdgeInsets,
                                  topCornerRadius: CGFloat?, hasVerticalBar: Bool) -> Bool {
        guard idiom == .phone, screen.height > screen.width else { return false }
        guard !MChromeGeometry.isUnfoldedPhone(idiom: idiom, screenSize: screen) else { return false }
        guard !hasVerticalBar, safe.left == 0, safe.right == 0 else { return false }
        if let topCornerRadius {
            return topCornerRadius > 0
        }
        return safe.bottom > 0
    }

    static func compute(idiom: UIUserInterfaceIdiom, screen: CGSize, safe: UIEdgeInsets,
                        topCorners: (left: CGFloat, right: CGFloat)?, hasVerticalBar: Bool) -> RemoteDesktopTopInsets {
        let topClearance: CGFloat
        let leadingClearance: CGFloat
        let trailingClearance: CGFloat
        let maxTopCorner: CGFloat?
        if let topCorners {
            let maxRadius = max(topCorners.left, topCorners.right)
            maxTopCorner = maxRadius
            topClearance = cornerTop(radius: maxRadius)
            leadingClearance = cornerSide(radius: topCorners.left)
            trailingClearance = cornerSide(radius: topCorners.right)
        } else {
            maxTopCorner = nil
            topClearance = cornerClearanceTop
            leadingClearance = cornerClearanceSide
            trailingClearance = cornerClearanceSide
        }
        let fixedTop: CGFloat = hasFixedTopCutout(idiom: idiom, screen: screen, safe: safe,
                                                  topCornerRadius: maxTopCorner, hasVerticalBar: hasVerticalBar)
            ? min(safe.top, maxFixedTopCutout) : 0
        let bar = EdgeInsets(top: max(topClearance, fixedTop),
                             leading: max(safe.left, leadingClearance),
                             bottom: 0,
                             trailing: max(safe.right, trailingClearance))
        return RemoteDesktopTopInsets(bar: bar, corner: topClearance)
    }
}

/// 读出屏幕顶角圆角与侧边安全区，算出远程桌面工具栏的边距（见 `RemoteDesktopTopInsets`）。
///
/// 铺满全屏、不接触摸，只在布局 / 安全区 / 竖栏特征变化时回报；顺带报整块屏幕的大小
/// （向 Mac 要多大的画面要用，`RemoteDesktopRequestSize`），和只看一个窗口时四边要让多少（`RemoteDesktopWindowRoom`）。
struct ScreenCornerInsetsReader: UIViewRepresentable {
    @Binding var insets: RemoteDesktopTopInsets
    @Binding var screen: CGSize?
    @Binding var window: RemoteDesktopEdgeInsets

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.onChange = { insets = $0; screen = $1; window = $2 }
        return probe
    }

    func updateUIView(_ uiView: Probe, context: Context) {
        uiView.onChange = { insets = $0; screen = $1; window = $2 }
    }

    final class Probe: UIView {
        var onChange: ((RemoteDesktopTopInsets, CGSize, RemoteDesktopEdgeInsets) -> Void)?
        private var reported: (insets: RemoteDesktopTopInsets, screen: CGSize, window: RemoteDesktopEdgeInsets)?
        /// 铺满全屏、与容器同心的不可见视图：iOS 26 起用它直接读屏幕顶角的物理圆角半径，
        /// 不走会随灵动岛活动变大的 `safeArea(cornerAdaptation: .vertical)`。
        private let concentric = UIView()
        /// 横握转 180°：大小和安全区都不变，系统不会再排一次版，灵动岛却换到了另一头（2026-12-28 模拟器实测），要盯着场景的方向。
        private var geometryObservation: NSKeyValueObservation?
        private var followUp: Task<Void, Never>?

        override init(frame: CGRect) {
            super.init(frame: frame)
            if #available(iOS 26.0, *) {
                concentric.isUserInteractionEnabled = false
                concentric.alpha = 0
                concentric.cornerConfiguration = .corners(radius: .containerConcentric())
                addSubview(concentric)
            }
            if #available(iOS 27.1, *) {
                registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
                    (view: Probe, _: UITraitCollection) in view.report()
                }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            followUp?.cancel()
            geometryObservation = window?.windowScene?.observe(\.effectiveGeometry) { [weak self] _, _ in
                DispatchQueue.main.async { self?.reportWhenTurned() }
            }
            report()
        }

        /// 转向后开孔的位置要过一会儿才稳定，稳定那一下不一定触发布局：补量两次，没变就不再上报。
        private func reportWhenTurned() {
            followUp?.cancel()
            followUp = Task { @MainActor [weak self] in
                for delay in [400, 800] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    self.report()
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if #available(iOS 26.0, *) { concentric.frame = bounds }
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        private func report() {
            // 还没挂到窗口或还没排版时没有可靠的屏幕尺寸与圆角可报。
            guard let window, bounds.width > 0, bounds.height > 0 else { return }
            let topCorners: (left: CGFloat, right: CGFloat)?
            let corners: RemoteDesktopCornerRadii
            if #available(iOS 26.0, *) {
                concentric.frame = bounds
                concentric.layoutIfNeeded()
                topCorners = (concentric.effectiveRadius(corner: .topLeft),
                              concentric.effectiveRadius(corner: .topRight))
                corners = RemoteDesktopCornerRadii(topLeft: concentric.effectiveRadius(corner: .topLeft),
                                                   topRight: concentric.effectiveRadius(corner: .topRight),
                                                   bottomLeft: concentric.effectiveRadius(corner: .bottomLeft),
                                                   bottomRight: concentric.effectiveRadius(corner: .bottomRight))
            } else {
                topCorners = nil
                // 读不到圆角：有 Home 条的全面屏按画布那边同一个半径算。
                corners = safeAreaInsets.bottom > 0 && bounds.size == window.bounds.size
                    ? RemoteDesktopCornerRadii(all: RemoteDesktopCanvasView.legacyScreenCornerRadius) : .square
            }
            let hasVerticalBar: Bool
            if #available(iOS 27.1, *) {
                hasVerticalBar = traitCollection.verticalBarEdge != .unspecified
            } else {
                hasVerticalBar = false
            }
            // 用整块屏幕而不是窗口判是不是展开的折叠屏：Duo 内屏分屏时窗口只有约 330pt 宽。
            let physicalScreen = window.screen.bounds.size
            var value = RemoteDesktopTopInsets.compute(
                idiom: traitCollection.userInterfaceIdiom,
                screen: physicalScreen,
                safe: safeAreaInsets,
                topCorners: topCorners,
                hasVerticalBar: hasVerticalBar
            )
            if #available(iOS 27.1, *) {
                let regions = reservedRegions(kind: .occlusion, options: .includeInactive).map { convert($0.frame, to: window) }
                value.cutouts = RemoteDesktopTopInsets.cutouts(among: regions, screen: window.bounds)
            } else {
                value.cutouts = RemoteDesktopTopInsets.assumedCutouts(screen: window.bounds, safe: safeAreaInsets)
            }
            let screen = bounds.size
            let hasTopCutout = RemoteDesktopTopInsets.hasFixedTopCutout(
                idiom: traitCollection.userInterfaceIdiom, screen: physicalScreen, safe: safeAreaInsets,
                topCornerRadius: topCorners.map { max($0.left, $0.right) }, hasVerticalBar: hasVerticalBar)
            let room = RemoteDesktopWindowRoom.insets(
                screen: screen, corners: corners,
                cutouts: cutouts(screen: screen, physicalScreen: physicalScreen, hasTopCutout: hasTopCutout))
            guard reported?.insets != value || reported?.screen != screen || reported?.window != room else { return }
            reported = (value, screen, room)
            // 布局回调里不直接改 SwiftUI 状态。
            DispatchQueue.main.async { [weak self] in self?.onChange?(value, screen, room) }
        }

        /// 摄像头开孔从各条边伸进来多深。iPad 没有；Duo 内屏的在屏幕底下，看不见。
        private func cutouts(screen: CGSize, physicalScreen: CGSize, hasTopCutout: Bool) -> RemoteDesktopEdgeInsets {
            guard traitCollection.userInterfaceIdiom == .phone,
                  !MChromeGeometry.isUnfoldedPhone(idiom: .phone, screenSize: physicalScreen) else { return .zero }
            var holes: [CGRect] = []
            if #available(iOS 27.1, *) { holes = reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame) }
            let landscape = screen.width > screen.height
            let safe = RemoteDesktopEdgeInsets(left: landscape ? safeAreaInsets.left : 0, top: hasTopCutout ? safeAreaInsets.top : 0,
                                               right: landscape ? safeAreaInsets.right : 0, bottom: 0)
            return RemoteDesktopWindowRoom.cutouts(screen: screen, holes: holes, safe: safe)
        }
    }
}

/// 全屏远程桌面藏状态栏。iOS 27 起 `statusBarHidden` 换成了工具栏可见性的 `.statusBar` 位置，更早的系统照旧。
private struct RemoteDesktopHidesStatusBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            content.toolbarVisibility(.hidden, for: .statusBar)
        } else {
            content.statusBarHidden(true)
        }
    }
}

/// 键盘条、软键盘弹起时画面怎么排：不缩小，按它们都收着时的大小适配，底边贴着键盘条，上面那截藏着。
nonisolated enum RemoteDesktopKeyboardLift {
    /// 画面按多高适配：画面那一格（`slot`，全局坐标）的上沿到窗口底边（含键盘底下那一截）。这一格本来就到底
    /// （键盘条、软键盘都收着）时返回 nil，照这一格适配；量出来之前也是 nil。
    static func canvasHeight(slot: CGRect, windowBottom: CGFloat) -> CGFloat? {
        guard slot.height > 0 else { return nil }
        let full = windowBottom - slot.minY
        return full > slot.height + 0.5 ? full : nil
    }
}
