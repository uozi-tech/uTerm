import CoreVideo
import Foundation
import Observation

/// 手机这一侧的一条桌面流：开流、解码、确认、关键帧请求、断线重连、发输入。
///
/// 放在共享目录是为了让 Mac 单测能端到端驱动它（与 `RemoteTerminalBackend` 同理）。
///
/// 线程：视频帧在连接队列上到达，转到专用解码队列同步硬解，解完立刻回确认、交给渲染回调；
/// 整条路不经主线程。主线程只管状态（连接中 / 播放中 / 重连中 / 结束）与输入的发出。
@MainActor
@Observable
final class RemoteDesktopSession {
    enum State: Equatable {
        case idle
        case connecting
        case streaming
        /// 连接断了，正在退避重连（附带原因）。
        case reconnecting(String)
        /// 开不起来（Mac 拒绝、没授权、连不上）。可以手动重试。
        case failed(String)
        /// Mac 结束了这条流（在 Mac 上断开、被别的设备接管、关了开关）。
        case ended(String)
        /// Mac 上的 uTerm 太旧，不认桌面消息。
        case unsupported

        /// 停在这里不会自己变了（要用户点重试 / 关闭）。
        var isTerminal: Bool {
            switch self {
            case .failed, .ended, .unsupported: return true
            case .idle, .connecting, .streaming, .reconnecting: return false
            }
        }
    }

    var state: State = .idle
    /// 开流成功了、第一帧还没解出来（界面上显示「正在等待画面」，不是一片黑）。
    var awaitingFirstFrame = false
    /// 第一次打开失败后正在自动重试：界面显示「正在重试」与上次的原因，而不是失败页。
    private(set) var retryReason: String?
    /// 连接中界面上的一行进度：还在建连时用连接的进度，连上之后是开流的进度。
    var progress: String? {
        if let stage = client.connectStage { return stage.progress }
        if state == .connecting { return RemoteConnectStage.desktopStart.progress }
        if awaitingFirstFrame { return RemoteConnectStage.firstFrame.progress }
        return nil
    }
    /// 正在开的这一路流的时间线（请求、回复、第一帧）。
    @ObservationIgnored var openTrace: RemoteConnectTrace?
    @ObservationIgnored private var openAttempt = 0
    /// 第几次 `start()`。连着换窗口、换显示器时上一次的还没走完，醒来发现不是自己这一次了就什么都别再动。
    @ObservationIgnored private var startRun = 0
    /// 等着 Mac 回话的那次开流。停流、再开一次都先取消它：等一个没人要的回话，等满时限会把整条连接断开。
    @ObservationIgnored private var openRequest: Task<(attachment: RemoteAttachment, info: RemoteDesktopInfo), Error>?
    /// 最近一次开流成功时 Mac 报的信息（显示器尺寸、能不能控制）。
    var info: RemoteDesktopInfo?
    /// 每秒刷新一次的读数（帧率、码率、解码耗时），给界面上的小字用。
    private(set) var stats = RemoteDesktopReceiverStats.Snapshot()
    /// 最近 60 秒的性能探针采样历史（每秒一拍，性能 HUD 的曲线与最高值用）。
    private(set) var performanceHistory: [RemoteDesktopPerformanceSample] = []
    /// 当前是否正在经雷电 RDMA 零编码原始像素直收画面（热回退 HEVC 后自动复位为 false）。
    private(set) var isUsingRDMA = false
    /// 窗口模式当前投影 App 的顶部系统菜单栏快照（由 `desktopMenuSnapshot` 推送，供主控端原生菜单栏镜像）。
    private(set) var menuSnapshot: RemoteDesktopMenuSnapshot?
    /// 顶层系统菜单栏快照送达回调（供独立 Dock 代理进程即时同步，零轮询延迟）。
    @ObservationIgnored var onMenuRootUpdate: (@MainActor (RemoteDesktopMenuSnapshot) -> Void)?
    /// 懒加载的深层子菜单回填回调。
    @ObservationIgnored var onMenuSubmenuUpdate: (@MainActor (_ path: [Int], _ items: [RemoteDesktopMenuItem]) -> Void)?
    /// 剪贴板并提示；共享目录里不碰 `UIPasteboard`，Mac 单测才能端到端驱动。
    @ObservationIgnored var onClipboard: (@MainActor (RemoteDesktopClipboard) -> Void)?
    /// 用户点开屏幕的时刻。第一次开流时记进时间线：「点按钮 → 开流」这段界面上的等待不在开屏时间线里。
    @ObservationIgnored var openRequestedAt: ContinuousClock.Instant?
    /// Mac 报来的画面往返（≈ 一次操作到看见结果）；老 Mac 不报，一直是 nil。
    var latency: RemoteDesktopLatency?
    /// Mac 的锁屏 / 帘幕状态（支持远程解锁的 Mac 才发）。
    private(set) var screen = RemoteDesktopScreenState(locked: false, curtained: false, unlockAvailable: false)
    /// 这台 Mac 支持远程解锁（能收到锁屏状态、能发解锁请求）。
    var supportsUnlock: Bool { client.supportsUnlock }
    /// 这台 Mac 会报屏上的系统验证框、能代填密码或取消（`desktop-auth-prompt`）。
    var supportsAuthPrompt: Bool { client.supportsAuthPrompt }

    /// Mac 正在收原生触摸（`openNativeTouch` 成功之后，到这条流结束为止）。
    var nativeTouchReady = false
    /// 手指此刻该原样送给 Mac。锁屏、帘幕盖着这块屏时退回模拟鼠标的触摸屏模式。
    var usesNativeTouch: Bool {
        nativeTouchReady && canControl && state == .streaming && windowID == nil && !screen.locked && !screen.curtainBlocksTouch
    }
    @ObservationIgnored var nativeTouchWaiters: [UUID: CheckedContinuation<RemoteNativeTouchResult.Outcome?, Never>] = [:]

    /// 声音（调研 §17）。
    enum AudioState: Equatable {
        case off
        /// 已经请求，等 Mac 回格式。
        case starting
        case playing
        /// Mac 没开开关、采集停了、耳机拔了……附带原因。按钮复位为关。
        case unavailable(String)
    }
    var audioState: AudioState = .off
    /// 这台 Mac 能传声音。
    var supportsAudio: Bool { client.supportsDesktopAudio }
    /// 每秒刷新一次的声音读数（调试信息用）。
    private(set) var audioStats = RemoteAudioReceiver.Snapshot()
    @ObservationIgnored var wantsAudio = false
    @ObservationIgnored let audioOutput: (any RemoteAudioOutput)?
    @ObservationIgnored var audioPlaying = false
    nonisolated let audioReceiver: RemoteAudioReceiver
    @ObservationIgnored var unlockWaiters: [UUID: CheckedContinuation<RemoteDesktopUnlockResult.Outcome, Never>] = [:]
    @ObservationIgnored var authPromptWaiters:
        [UUID: CheckedContinuation<RemoteDesktopAuthPromptResult.Outcome, Never>] = [:]

    nonisolated let receiver: RemoteDesktopReceiver
    let client: RemoteMacClient
    private let codec: RemoteVideoCodec
    var maxWidth: Int
    var maxHeight: Int
    /// 本机每个点几个像素（见 `RemoteDesktopStartRequest.pointScale`）。
    private(set) var pointScale: Double?
    /// 整屏桌面的原生 HiDPI 界面文字缩放倍率（1.0 = 标准 100%，1.25 = 大 125%，1.5 = 特大 150%）。
    private(set) var displayTextScale: Double
    /// 本机屏幕支持的最高刷新率（ProMotion 为 120，未指定时不特报）。
    let maxFrameRate: Int?
    /// 要看的显示器（nil = 那台 Mac 的主显示器）。`switchDisplay` 改它再重开流。
    private(set) var displayID: UInt32?
    /// 是否请求被控 Mac 按需建一块独立 2× HiDPI 虚拟扩展屏（`RemoteExtendedVirtualDisplay`）。
    private(set) var usesVirtualDisplay = false
    /// 只看这一个窗口（nil = 整块显示器）。`switchWindow` 改它再重开流。
    var windowID: UInt32?
    /// 只看一个窗口时，请 Mac 先把窗口调成这么大（点）。nil = 不动窗口。
    private(set) var windowFit: CGSize?
    /// 看着一个窗口时请 Mac 把它保持在最前。
    private(set) var windowKeepFront = false
    /// 只看一个窗口时：它在那台 Mac 上全屏了。
    private(set) var windowFillsScreen = false
    /// 只看一个窗口时：它自己的红绿灯在哪儿（点，相对窗口左上角；空 = 不知道）。
    private(set) var windowButtons: [CGRect] = []
    /// 看着一个窗口时请 Mac 把输入直接投给窗口所在的进程（不动 Mac 上的指针）。
    private(set) var windowIndependentInput = true
    /// 只看一个窗口时，内容占视频帧的比例（从 `contentOrigin` 起算）：窗口改了大小、菜单伸出窗口后，视频帧的右边或下边会空出来，
    /// 画布把空的那截裁掉。整块显示器时恒为 1。
    var contentFraction = CGSize(width: 1, height: 1)
    /// 同上，但差几行像素也照实记（`contentFraction` 把不到千分之二的差当成没有：为它缩放整幅画面会发虚）。
    /// 独立窗口据此裁掉边上补的黑，见 `ProxyCanvasView.syncMetalLayout`。
    @ObservationIgnored var exactContentFraction = CGSize(width: 1, height: 1)
    /// 内容在视频帧内的左上角起点比例（0…1，通常为 0）。
    var contentOrigin = CGPoint.zero
    /// 正在原地换窗口尺寸或切换同窗口尺寸：画布可挂上一张旧画面的微模糊快照，新尺寸首帧到位后交叉淡入（参考 Apple `SSFrameBufferView`）。
    private(set) var isTransitioningSize = false
    /// 每次新尺寸画面就绪时递增，驱动画布结束交叉淡入动画。
    private(set) var transitionToken = 0
    /// 要不要光标形状（Mac 主控端要，拿它当本机光标；手机自己画箭头，不要）。
    private let wantsCursorImages: Bool
    /// Mac 报来的光标此刻的样子（开流时要了才有）。
    private(set) var cursorImage: RemoteDesktopCursorImage?
    @ObservationIgnored var attachment: RemoteAttachment?
    /// 画面不经 `client` 的连接来（见文件末尾「外部画面源」）。有它时起停、输入、暂停、粘贴都交给它。
    @ObservationIgnored let external: (any RemoteDesktopExternalSource)?
    /// 外部画面源自己量出来的网络往返（毫秒），读数里的「网络」一项用它。nil = 没量，或不是外部画面源。
    var externalRoundTripMillis: Int?
    /// 外部画面源走的哪条路（读数条上显示，「局域网」「中继」「网关」）。
    var externalPathLabel: String?
    /// 外部画面源报来的宿主/虚拟机系统指标（CPU、内存、磁盘）。
    var externalSystemStats: RemoteSystemStats?
    /// 原生 Provider 会话（`uterm-native-v1`）的租约与连接生命周期托管对象；窗口关闭时由 `endLifecycle()` 释放。
    @ObservationIgnored var nativeLifecycle: (any RemoteDesktopLifecycleOwner)?
    /// 原生 Provider 会话的免密解锁回调：握手完成瞬间并发触发（避免采到锁屏帧），锁屏兜底时亦可重试。
    @ObservationIgnored var providerUnlock: (@MainActor () async -> (outcome: String, note: String?)?)?
    /// 正在向 Provider 请求免密解锁期间为 true，暂不闪出输密码遮罩。
    private(set) var isProviderUnlocking = false
    @ObservationIgnored private var providerUnlockAttemptedGeneration: Int?
    @ObservationIgnored private var providerUnlockTask: Task<Void, Never>?

    func endLifecycle() {
        providerUnlockTask?.cancel()
        providerUnlockTask = nil
        isProviderUnlocking = false
        nativeLifecycle?.close()
        nativeLifecycle = nil
    }
    /// 外部画面源要告诉人的一句话（没能自动解锁、这样东西贴不过去）。界面接上后用自己的提示条显示。
    @ObservationIgnored var onNote: (@MainActor (String) -> Void)?
    /// 远端光标形状即时变更回调（供独立代理窗口零延迟同步指针形态，无需轮询）。
    @ObservationIgnored var onCursorImageUpdate: (@MainActor (RemoteDesktopCursorImage) -> Void)?
    /// 远端窗口几何与有效内容裁切比例即时变更回调（供独立代理窗口零延迟同步宽高比与裁切）。
    @ObservationIgnored var onGeometryUpdate: (@MainActor (CGSize, CGPoint, CGSize) -> Void)?
    @ObservationIgnored private weak var attachedUpscaler: RemoteDesktopUpscaler?
    @ObservationIgnored var pasteUploader: RemoteDesktopPasteUploader?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored var isStopped = false
    @ObservationIgnored var generation = 0
    @ObservationIgnored private var channelCloses = 0
    @ObservationIgnored var nextInputSequence: UInt32 = 0
    @ObservationIgnored var lastBarrierInputSequence: UInt32 = 0
    /// 直连 UDP 离散输入快道的最近 1–3 条滑动冗余窗口，丢单包时下一键自带补发而不必等 KCP 重传。
    @ObservationIgnored var recentFastDiscreteInputs: [RemoteDesktopControlDatagram.FastDiscreteInput] = []
    /// App 在后台。重连开出的新流在 Mac 那边从不暂停起步，开好后要按它再暂停一次。
    @ObservationIgnored var backgrounded = false
    /// 本会话在共享连接上登记快判据（`expectSteadyTraffic`）与 UDP 视频数据报通道所有权时用的唯一令牌。
    @ObservationIgnored let steadyTrafficToken = UUID()
    @ObservationIgnored private let datagramOwnerID = UUID()
    @ObservationIgnored private let autoRestoreAudio: Bool
    /// 以下两项给独立窗口用，`start()` 之前设。伸出窗口外的菜单单独送来（在连接队列上调，负载见 `RemotePopupOverlay`）；
    /// 声音只要这个窗口所属 App 的。
    @ObservationIgnored var onPopupOverlay: (@Sendable (Data) -> Void)?
    @ObservationIgnored var audioFollowsWindowApp = false
    /// 跨屏借出的窗口全程使用 `desktopIndependentWindow` 独立窗口采集（杜绝屏边裁切黑块与 filter 切换卡顿）。
    @ObservationIgnored var preferFollowWindowCapture = false

    /// - Parameters:
    ///   - maxWidth/maxHeight: 想要的视频最大像素（与方向无关，Mac 按显示器的横竖套）。
    ///   - pointScale: 本机每个点几个像素；无显示器的 Mac 据此定虚拟屏的点数。nil = 不报（被控端按老规则）。
    ///   - outputPixelFormat: 解出来的像素格式。nil = 按码流位深出 4:2:0（Main10 出 10-bit）；测试比对用 BGRA。
    ///   - audioOutput: 声音放到哪里。nil = 系统扬声器（`RemoteAudioEnginePlayer`）；Mac 单测传一个不出声的。
    init(client: RemoteMacClient, maxWidth: Int, maxHeight: Int, pointScale: Double? = nil,
         displayTextScale: Double = RemoteDesktopTextScale.stored(),
         maxFrameRate: Int? = nil, codec: RemoteVideoCodec = .hevc, outputPixelFormat: OSType? = nil,
         displayID: UInt32? = nil, virtualDisplay: Bool = false, windowID: UInt32? = nil, windowFit: CGSize? = nil,
         windowKeepFront: Bool = false, windowIndependentInput: Bool = true,
         autoRestoreAudio: Bool = true, cursorImages: Bool = false, audioOutput: (any RemoteAudioOutput)? = nil,
         source: (any RemoteDesktopExternalSource)? = nil) {
        self.client = client
        external = source
        self.pointScale = pointScale
        self.displayTextScale = RemoteDesktopTextScale.normalized(displayTextScale)
        self.maxFrameRate = maxFrameRate
        self.displayID = displayID
        self.usesVirtualDisplay = virtualDisplay && windowID == nil
        self.windowID = windowID
        self.windowFit = windowFit
        self.windowKeepFront = windowKeepFront
        self.windowIndependentInput = windowIndependentInput
        self.autoRestoreAudio = autoRestoreAudio
        self.wantsCursorImages = cursorImages
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.codec = codec
        receiver = RemoteDesktopReceiver(outputPixelFormat: outputPixelFormat)
        // 直连的抖动小；TCP 中继上关键帧前后包会成串晚到，起步缓深一些。
        audioReceiver = RemoteAudioReceiver(config: client.path == .relay ? .relay : .direct)
        self.audioOutput = audioOutput ?? RemoteAudioEnginePlayer()
    }

    var supportsMultiStream: Bool { !isExternal && client.supportsDesktopMultiStream }
    var supportsVirtualDisplay: Bool { !isExternal && client.supportsDesktopVirtualDisplay }
    var isVirtualDisplay: Bool { info?.isVirtualDisplay == true }

    /// 在那台 Mac 上做这件系统操作要按哪几下键：用它实际绑着的快捷键，老 Mac 没报就用系统默认的。
    /// 用户把那个快捷键关掉了是 nil。
    func strokes(for action: RemoteSystemAction) -> [RemoteKeyStroke]? {
        (screen.shortcuts?[action.rawValue] ?? action.defaultShortcut).strokes
    }

    /// 画面顶上此刻显示着的 Mac 菜单栏多高（显示器的点），0 = 没有：只看一个窗口、App 全屏、老 Mac 不报。
    var menuBarHeight: CGFloat {
        guard info != nil, info?.windowID == nil, let height = screen.menuBarHeight, height.isFinite, height > 0 else { return 0 }
        return height
    }

    /// 改要的尺寸：下一次开流（第一次、手动重试、重连）按它要，已经在放的流不动。手机要等顶栏和屏幕圆角
    /// 量出来才知道画布多大（`RemoteDesktopRequestSize`），会话可能已经在建连了。
    func setRequestedSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        maxWidth = width
        maxHeight = height
    }

    /// 动态调整整屏桌面的目标像素、每点像素倍数或原生 HiDPI 文字缩放倍率；
    /// 正在播放整屏画面时保留旧画面平滑切换（`beginRetarget`），不闪黑屏遮罩。
    func reconfigureDisplay(maxWidth: Int? = nil, maxHeight: Int? = nil,
                            pointScale: Double? = nil, displayTextScale: Double? = nil) async {
        let nextW = maxWidth.map { $0 > 0 ? $0 : self.maxWidth } ?? self.maxWidth
        let nextH = maxHeight.map { $0 > 0 ? $0 : self.maxHeight } ?? self.maxHeight
        let nextPointScale = pointScale ?? self.pointScale
        let nextTextScale = displayTextScale.map(RemoteDesktopTextScale.normalized) ?? self.displayTextScale
        let sizeChanged = abs(nextW - self.maxWidth) >= 8 || abs(nextH - self.maxHeight) >= 8
        let scaleChanged = nextPointScale != self.pointScale || abs(nextTextScale - self.displayTextScale) > 0.01
        guard sizeChanged || scaleChanged else { return }
        self.maxWidth = nextW
        self.maxHeight = nextH
        if let pointScale { self.pointScale = pointScale }
        self.displayTextScale = nextTextScale
        guard !isExternal, windowID == nil else { return }
        switch state {
        case .streaming:
            if !awaitingFirstFrame { beginRetarget() }
            stop()
            await start()
        case .reconnecting:
            stop()
            await start()
        case .idle, .connecting, .failed, .ended, .unsupported:
            break
        }
    }

    /// 能不能把本机的键鼠、粘贴发过去：Mac 给了控制权，且不是旁观。
    var canControl: Bool { !watchOnly && (info?.canControl ?? false) }

    // MARK: - 旁观

    /// 旁观：程序在操作那台 Mac 时，主控 Mac 前的人在一旁看（授权面板上的「允许并观看」）。只看画面：本机键鼠、
    /// 滚轮、粘贴、系统快捷键、剪贴板一律不发也不收，不要光标形状、不开帘幕。开流时告诉 Mac（`watchOnly`），
    /// Mac 那边同样不注入、指示条写「正在观看」；老 Mac 不认这个键，这一侧照样什么都不发。`takeOver` 后变成普通的远程桌面。
    private(set) var watchOnly = false
    /// 旁观被拒：别的设备正看着那台 Mac（开了会把它挤掉）。是它的设备名；人点「仍要旁观」或「接管」后清掉。
    private(set) var occupiedBy: String?
    /// 人选了「仍要旁观」：下一次开流把正在看的设备挤掉。
    @ObservationIgnored private var displacesViewer = false

    /// 开流前设好旁观（窗口按授权面板上点的按钮定）。已经在放的流不动。
    func setWatchOnly(_ watching: Bool) {
        watchOnly = watching
        if !watching { occupiedBy = nil }
    }

    /// 旁观时点了「接管」：变成普通的远程桌面。Mac 那边的流是按旁观开的（没有注入器），所以按可控制重开一次：
    /// 留着上一张画面不盖「正在连接」，几百毫秒后新流接上。
    func takeOver() async {
        guard watchOnly else { return }
        watchOnly = false
        occupiedBy = nil
        displacesViewer = false
        if state == .streaming, !awaitingFirstFrame { beginRetarget() }
        stop()
        await start()
    }

    /// 别的设备正看着那台 Mac、人还是要旁观：把它挤掉，开流。
    func watchAnyway() async {
        guard watchOnly else { return }
        occupiedBy = nil
        displacesViewer = true
        stop()
        await start()
    }

    // MARK: - 起停

    /// 屏幕开着期间不让 App Nap 压优先级：融合模式的窗口在代理进程里，uTerm 自己一直在后台。
    @ObservationIgnored private var workActivity: WorkActivity?

    /// 打开屏幕。网络原因失败时自动再试两次（间隔同 `RemoteMacClient.connectInteractively`），
    /// 期间停在「正在连接」并显示上次的原因；Mac 明确拒绝、版本太旧、配对被拒时不重试。
    func start() async {
        isStopped = false
        startRun &+= 1
        let run = startRun
        if workActivity == nil { workActivity = WorkActivity("uTerm 远程屏幕") }
        reconnectTask?.cancel()
        reconnectTask = nil
        state = .connecting
        retryReason = nil
        openAttempt = 0
        startStatsTicker()
        if let external {
            external.open(self)
            return
        }
        var delays = RemoteMacClient.interactiveRetryDelays[...]
        while !isStopped, run == startRun {
            do {
                try await open()
                guard run == startRun else { return }
                retryReason = nil
                return
            } catch {
                // 等的时候又开了一次：状态归那一次管。
                guard run == startRun else { return }
                if case RemoteDesktopError.macTooOld = error {
                    state = .unsupported
                    break
                }
                if case RemoteAttachError.rejected(let message) = error {
                    if !isStopped { state = .failed(message) }
                    break
                }
                guard !isStopped else { break }
                if client.canAutoReconnect, let delay = delays.popFirst() {
                    retryReason = error.localizedDescription
                    AppLogger.notice("打开 \(self.client.macName) 的屏幕失败（\(error.localizedDescription)），自动重试",
                                     category: RemoteLog.category)
                    _ = await client.retryGate.wait(delay)
                    continue
                }
                state = .failed(error.localizedDescription)
            }
            break
        }
        guard run == startRun else { return }
        // 没打开、停在错误页上时不用占着。中途关了又重开的不归这里管：那一份是新一次 start 的。
        switch state {
        case .failed, .unsupported: workActivity = nil
        default: break
        }
        retryReason = nil
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        workActivity = nil
        if let external {
            statsTask?.cancel()
            statsTask = nil
            external.close()
            receiver.forgetExternalImage()
            performanceHistory = []
            state = .idle
            return
        }
        finishOpenTrace(ok: false, outcome: String(localized: "已关闭"))
        attachment?.link.expectSteadyTraffic(false, token: steadyTrafficToken)
        reconnectTask?.cancel()
        reconnectTask = nil
        statsTask?.cancel()
        statsTask = nil
        providerUnlockTask?.cancel()
        providerUnlockTask = nil
        isProviderUnlocking = false
        generation += 1
        openRequest?.cancel()
        openRequest = nil
        if let attachment {
            client.stopDesktop(attachment)
        }
        attachment = nil
        resetNativeTouch()
        receiver.detach()
        client.releaseVideoDatagram(owner: datagramOwnerID)
        stopAudioPlayback()
        audioReceiver.reset()
        performanceHistory = []
        menuSnapshot = nil
        state = .idle
    }

    /// 原生触摸跟着流走：换了流要重新请求，还在等旧流回话的不再等。
    private func resetNativeTouch() {
        nativeTouchReady = false
        let waiters = nativeTouchWaiters.values
        nativeTouchWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    /// 换一块显示器看：停掉当前这路，按新的 id 重开（Mac 那边换采集源与注入坐标系）。
    func switchDisplay(to id: UInt32) async {
        guard id != info?.displayID || windowID != nil || usesVirtualDisplay else { return }
        displayID = id
        usesVirtualDisplay = false
        windowID = nil
        windowFit = nil
        stop()
        await start()
    }

    /// 切换到按需新建的独立 2× HiDPI 虚拟扩展屏（不干扰被控 Mac 的物理主屏）。
    func switchToVirtualDisplay() async {
        guard supportsVirtualDisplay else { return }
        guard !usesVirtualDisplay || windowID != nil || info?.isVirtualDisplay != true else { return }
        displayID = nil
        usesVirtualDisplay = true
        windowID = nil
        windowFit = nil
        stop()
        await start()
    }

    /// 只看一个窗口（`id` 取自 `client.desktopWindows()`），或回到整块显示器（nil）。和换显示器一样重开流。
    ///
    /// `fit`：请 Mac 先把窗口调成这么大（点，一般是本机画布的点尺寸），窗口里的内容按它重排；流结束后 Mac 把窗口
    /// 还原。nil = 不动窗口。
    ///
    /// `keepFront`：看着的时候请 Mac 把这个窗口保持在最前（见 `RemoteDesktopStartRequest.windowKeepFront`）。
    /// nil = 照现在的不变。
    ///
    /// `independentInput`：请 Mac 把输入直接投给窗口所在的进程（见 `RemoteDesktopStartRequest.windowIndependentInput`）。
    /// nil = 照现在的不变。
    func switchWindow(to id: UInt32?, fit: CGSize? = nil, keepFront: Bool? = nil, independentInput: Bool? = nil) async {
        let fit = id == nil ? nil : fit
        let keepFront = keepFront ?? windowKeepFront
        let independentInput = independentInput ?? windowIndependentInput
        guard id != windowID || fit != windowFit || keepFront != windowKeepFront
                || independentInput != windowIndependentInput else { return }
        // 还是这个窗口、画面正放着，只是换个大小（转屏、键盘弹出收起）：留着上一张画面，不盖「正在连接」。
        if id != nil, id == windowID, state == .streaming, !awaitingFirstFrame { beginRetarget() }
        windowID = id
        if id != nil { usesVirtualDisplay = false }
        windowFit = fit
        windowKeepFront = keepFront
        windowIndependentInput = independentInput
        stop()
        await start()
    }

    /// 正在给同一个窗口换大小（按新尺寸重开流）。这期间 `notice` 不盖「正在连接」，画布上留着上一张画面：
    /// 整个过程只有几百毫秒，盖一层黑再揭开比留着旧画面更显得慢、更晃眼。超过 `retargetGrace` 还没出画面
    /// （Mac 卡住了、连接断了）就照常盖。
    private(set) var isRetargeting = false
    @ObservationIgnored private var retargetTask: Task<Void, Never>?
    static let retargetGrace: Duration = .milliseconds(1500)

    private func beginRetarget() {
        isRetargeting = true
        beginSizeTransition()
        retargetTask?.cancel()
        retargetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.retargetGrace)
            guard !Task.isCancelled else { return }
            // 换尺寸的过渡由 `beginSizeTransition` 自己的同长计时收尾。
            self?.isRetargeting = false
        }
    }

    private func endRetarget() {
        retargetTask?.cancel()
        retargetTask = nil
        if isRetargeting {
            isRetargeting = false
            completeSizeTransition()
        }
    }

    private func beginSizeTransition() {
        isTransitioningSize = true
        sizeTransitionTimeout?.cancel()
        sizeTransitionTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.retargetGrace)
            guard !Task.isCancelled else { return }
            self?.completeSizeTransition()
        }
    }

    private func completeSizeTransition() {
        sizeTransitionTimeout?.cancel()
        sizeTransitionTimeout = nil
        guard isTransitioningSize else { return }
        isTransitioningSize = false
        transitionToken &+= 1
    }

    @ObservationIgnored private var sizeTransitionTimeout: Task<Void, Never>?
    @ObservationIgnored private var hadLiveRefit = false

    /// 那台 Mac 能不能把正在看的窗口保持在最前。
    var supportsWindowFront: Bool { client.supportsDesktopWindowFront }

    /// 那台 Mac 能不能把输入直接投给正在看的窗口（不动 Mac 上的指针）。
    var supportsWindowInput: Bool { client.supportsDesktopWindowInput }

    /// 画布大小变了（转屏、折叠屏开合、或 Mac 原生无边框单窗口拖拽改尺寸）：按新的画布原地调一次远端窗口大小。差不到 4 点不动。
    ///
    /// `allowInitialFit` 为 true（原生无边框单窗口模式）时，即使开流时未传 `windowFit`，拖动本地窗口四边也会直接
    /// 经 `desktopWindowRefit`（59 号）不断流热调远端窗口大小。
    func refitWindow(to size: CGSize, allowInitialFit: Bool = false, live: Bool = false) async {
        let baseline: CGSize? = windowFit ?? (allowInitialFit ? info.map { CGSize(width: $0.displayWidth, height: $0.displayHeight) } : nil)
        let threshold: CGFloat = live ? 2 : (allowInitialFit ? 4 : 8)
        let forceFinalRetune = !live && hadLiveRefit
        guard windowID != nil, let current = baseline, size.width >= 200, size.height >= 150,
              forceFinalRetune || abs(current.width - size.width) >= threshold || abs(current.height - size.height) >= threshold else { return }
        // 新的 Mac：不停流，请它原地换（拖拽进行中 live=true 走 1–2ms 零冻结快调；松手 live=false 触发一次 2× 原生 Retina retarget）。
        if client.supportsDesktopWindowRefit, state == .streaming, !awaitingFirstFrame, let attachment {
            windowFit = size
            if live {
                hadLiveRefit = true
            } else {
                hadLiveRefit = false
                beginSizeTransition()
            }
            attachment.link.send(RemoteMessage(.desktopWindowRefit, channel: attachment.channel, payload: RemoteJSON.encode(
                RemoteDesktopFit(width: size.width, height: size.height, live: live ? true : nil))))
            return
        }
        if !live {
            hadLiveRefit = false
            await switchWindow(to: windowID, fit: size)
        }
    }

    /// 那台 Mac 的 uTerm 支不支持只看一个窗口。
    var supportsWindows: Bool { client.supportsDesktopWindows }
    /// 那台 Mac 支不支持窗口级动作（如点击独立窗口绿灯切换远端原生全屏）。
    var supportsWindowAction: Bool { client.supportsDesktopWindowAction && windowID != nil && canControl }
    /// 那台 Mac 支不支持原生系统菜单栏实时镜像（`desktop-window-menu`）。
    var supportsWindowMenu: Bool { client.supportsDesktopWindowMenu && windowID != nil && canControl }

    /// 请求被控端切换当前投影窗口的原生全屏（老 Mac 不认 `desktopWindowAction`，不发）。
    @discardableResult
    func toggleWindowFullScreen() -> Bool {
        guard supportsWindowAction, state == .streaming, let attachment else { return false }
        attachment.link.send(RemoteMessage(.desktopWindowAction, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopWindowAction(action: .toggleFullScreen))))
        return true
    }

    /// 同步远端独立代理窗口在本机的焦点状态：获焦允许悬停预热，失焦立即撤销源进程假激活态避免快捷键劫持。
    func setRemoteWindowFocused(_ focused: Bool) {
        wantedRemoteWindowFocus = focused
        sendRemoteWindowFocusIfNeeded()
    }

    private func sendRemoteWindowFocusIfNeeded() {
        guard supportsWindowAction, state == .streaming, let attachment,
              sentRemoteWindowFocus != wantedRemoteWindowFocus else { return }
        if sentRemoteWindowFocus == nil && !wantedRemoteWindowFocus {
            sentRemoteWindowFocus = false
            return
        }
        sentRemoteWindowFocus = wantedRemoteWindowFocus
        attachment.link.send(RemoteMessage(
            .desktopWindowAction,
            channel: attachment.channel,
            payload: RemoteJSON.encode(RemoteDesktopWindowAction(action: wantedRemoteWindowFocus ? .focusGained : .focusLost))
        ))
    }

    /// 向被控端请求当前投影 App 的顶部菜单栏（`path == nil`）或按需懒加载某一级子菜单（`path != nil`）。
    func requestWindowMenu(path: [Int]? = nil) {
        guard supportsWindowMenu, state == .streaming, let attachment else { return }
        attachment.link.send(RemoteMessage(.desktopMenuRequest, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopMenuRequest(path: path))))
    }

    /// 在远端原地触发对应路径的菜单项（`AXPress`，不移动远端鼠标）。
    func invokeWindowMenu(path: [Int], expectedTitle: String) {
        guard supportsWindowMenu, state == .streaming, let attachment else { return }
        attachment.link.send(RemoteMessage(.desktopMenuInvoke, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopMenuInvoke(path: path, expectedTitle: expectedTitle))))
    }

    /// 能不能在那台 Mac 上打开别的 App：它认得这个请求，而且这边控制得了它（只能看时不行）。
    var supportsApps: Bool { client.supportsDesktopApps && supportsWindows && canControl }

    /// 画面放大了，此刻只看得见这一块（归一化，相对被看的那块显示器或窗口）；nil = 没放大。Mac 改成只取这一块、
    /// 按原生像素给，放大后的字才是锐的。和上次发的一样就不重发；流重开后自动补发。老 Mac 不支持，什么都不做。
    func requestRegion(_ visible: RemoteDesktopRegion?) {
        wantedRegion = visible
        sendWantedRegion()
    }

    /// 那台 Mac 的 uTerm 支不支持放大后按区域取画面。
    var supportsRegions: Bool { client.supportsDesktopRegion }

    private func sendWantedRegion() {
        guard client.supportsDesktopRegion, state == .streaming, let attachment, wantedRegion != sentRegion else { return }
        sentRegion = wantedRegion
        attachment.link.send(RemoteMessage(.desktopRegion, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopRegionRequest(visible: wantedRegion))))
    }

    /// 画面的四个角各被这台设备的屏幕圆角切掉多大：Mac 把落在里面的窗口挪开，结束后放回去。只在看整块屏时报；没切到
    ///（竖过来、角躲进黑边）不撤回，窗口先留着，免得来回转手机时跟着跳。和上次发的一样就不重发，流重开后自动补发。
    func reportCorners(_ cuts: RemoteDesktopCornerCuts) {
        guard client.supportsDesktopWindowCorners, state == .streaming, let attachment, let info, info.windowID == nil,
              canControl, !cuts.isEmpty, cuts != sentCorners else { return }
        sentCorners = cuts
        attachment.link.send(RemoteMessage(.desktopCorners, channel: attachment.channel, payload: RemoteJSON.encode(cuts)))
    }

    /// 开一条流。失败（Mac 拒绝）抛 `RemoteAttachError.rejected`。
    private func open() async throws {
        generation += 1
        let current = generation
        openRequest?.cancel()
        openAttempt += 1
        finishOpenTrace(ok: false, outcome: String(localized: "被新的请求取代"))
        let trace = RemoteConnectTrace(kind: .desktop, macName: client.macName, attempt: openAttempt)
        openTrace = trace
        trace.setNetwork(client.path?.label ?? String(localized: "未连接"))
        if let tapped = openRequestedAt {
            openRequestedAt = nil
            trace.event(String(localized: "点开屏幕之后 \(RemoteConnectTrace.millis(ContinuousClock.now - tapped)) ms 才开流"))
        }
        awaitingFirstFrame = false
        contentFraction = CGSize(width: 1, height: 1)
        exactContentFraction = contentFraction
        contentOrigin = .zero
        cursorImage = nil
        pendingGeometry = nil
        deferredGeometry = nil
        deferredGeometryTask?.cancel()
        deferredGeometryTask = nil
        sentRegion = nil
        sentCorners = nil
        resetNativeTouch()
        sentRemoteWindowFocus = nil
        nextInputSequence = 0
        lastBarrierInputSequence = 0
        recentFastDiscreteInputs.removeAll(keepingCapacity: true)
        receiver.expectFirstImage(trace: trace) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.firstImageArrived(generation: current) }
            }
        }
        let receiver = self.receiver
        receiver.reset(generation: current)
        let audioReceiver = self.audioReceiver
        let onPopupOverlay = self.onPopupOverlay
        let sink = RemoteChannelSink(
            onOutput: { _ in },
            onClosed: { [weak self] reason, ended in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.channelClosed(generation: current, reason: reason, ended: ended) }
                }
            },
            onMessage: { [weak self] message, link in
                switch message.kind {
                case .desktopClipboard:
                    guard let content = try? RemoteDesktopClipboard(decoding: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.clipboardArrived(content, generation: current) }
                    }
                case .desktopScreenState:
                    guard let state = try? RemoteJSON.decode(RemoteDesktopScreenState.self, from: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            if state.locked != self.screen.locked || state.curtained != self.screen.curtained {
                                AppLogger.notice("远程桌面：Mac 推来锁屏 \(state.locked) 帘幕 \(state.curtained)（通道 \(message.channel)，"
                                                 + "本路 generation \(current)/\(self.generation)）", category: RemoteLog.category)
                            }
                            self.screen = state
                            if current == self.generation {
                                self.triggerProviderUnlockIfNeeded(generation: current)
                            }
                        }
                    }
                case .desktopCursorImage:
                    guard let image = try? RemoteJSON.decode(RemoteDesktopCursorImage.self, from: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, current == self.generation else { return }
                            self.cursorImage = image
                            self.onCursorImageUpdate?(image)
                        }
                    }
                case .desktopUnlockResult:
                    guard let result = try? RemoteJSON.decode(RemoteDesktopUnlockResult.self, from: message.payload) else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.unlockResultArrived(result) } }
                case .desktopAuthPromptResult:
                    guard let result = try? RemoteJSON.decode(RemoteDesktopAuthPromptResult.self, from: message.payload)
                    else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.authPromptWaiters.removeValue(forKey: result.requestID)?.resume(returning: result.outcome)
                        }
                    }
                case .desktopNativeTouchResult:
                    guard let result = try? RemoteJSON.decode(RemoteNativeTouchResult.self, from: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, current == self.generation else { return }
                            self.nativeTouchReady = result.outcome == .ready
                            guard let id = result.requestID else { return }
                            self.nativeTouchWaiters.removeValue(forKey: id)?.resume(returning: result.outcome)
                        }
                    }
                case .desktopGeometry:
                    guard let update = try? RemoteJSON.decode(RemoteDesktopGeometryUpdate.self, from: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.geometryArrived(update, generation: current) }
                    }
                case .desktopMenuSnapshot:
                    guard let snapshot = try? RemoteJSON.decode(RemoteDesktopMenuSnapshot.self, from: message.payload) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, current == self.generation else { return }
                            if let path = snapshot.path {
                                self.onMenuSubmenuUpdate?(path, snapshot.items)
                            } else {
                                self.menuSnapshot = snapshot
                                self.onMenuRootUpdate?(snapshot)
                            }
                        }
                    }
                case .desktopPopupOverlay:
                    onPopupOverlay?(message.payload)
                case .desktopAudioFrame:
                    audioReceiver.receive(frame: message.payload)
                case .desktopAudioFormat:
                    guard let format = try? RemoteJSON.decode(RemoteDesktopAudioFormat.self, from: message.payload) else { return }
                    audioReceiver.receive(format: format)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.audioFormatArrived(format, generation: current) }
                    }
                default:
                    receiver.receive(message, from: link, generation: current)
                }
            },
            onRawFrame: { image, metadata in
                receiver.receiveRawRDMA(image, metadata: metadata, generation: current)
            }
        )
        let wantsChroma444 = codec == .hevc && RemoteVideoDecoder.supportsHEVC444TenBitHardwareDecode
        let watching = watchOnly
        let request = RemoteDesktopStartRequest(requestID: UUID(), maxWidth: maxWidth, maxHeight: maxHeight, codec: codec,
                                                displayID: displayID, sidecarRefine: true, latencyStats: true,
                                                cursorImages: wantsCursorImages && !watching ? true : nil,
                                                pointScale: pointScale,
                                                windowID: client.supportsDesktopWindows ? windowID : nil,
                                                windowFit: client.supportsDesktopWindows && windowID != nil
                                                    ? windowFit.map { RemoteDesktopFit(width: $0.width, height: $0.height) } : nil,
                                                windowKeepFront: client.supportsDesktopWindowFront && windowID != nil && windowKeepFront
                                                    ? true : nil,
                                                windowIndependentInput: client.supportsDesktopWindowInput && windowID != nil
                                                    && windowIndependentInput ? true : nil,
                                                chroma444: wantsChroma444 ? true : nil,
                                                maxFrameRate: maxFrameRate,
                                                watchOnly: watching ? true : nil,
                                                displaceViewer: watching && displacesViewer ? true : nil,
                                                virtualDisplay: usesVirtualDisplay && windowID == nil
                                                    && client.supportsDesktopVirtualDisplay ? true : nil,
                                                popupOverlay: onPopupOverlay != nil && windowID != nil ? true : nil,
                                                preferFollowWindowCapture: preferFollowWindowCapture && windowID != nil ? true : nil,
                                                awaitExternalUnlock: providerUnlock != nil && !watching ? true : nil,
                                                displayTextScale: displayTextScale > 1.01 ? displayTextScale : nil)
        let wasConnected = client.state == .connected
        let closesBefore = channelCloses
        let startStep = trace.begin(.desktopStart, detail: wasConnected ? nil : String(localized: "含建连"))
        let attached: RemoteAttachment
        let info: RemoteDesktopInfo
        let ownsDatagrams = client.claimVideoDatagram(owner: datagramOwnerID)
        let prepareVideo: ((any RemoteVideoDatagramChannel, RemoteLink) -> Void)? = ownsDatagrams ? { video, link in
            receiver.attachVideo(video, link: link, generation: current)
            // 视频走数据报时声音也走数据报（Mac 那边同样按这条路选）。
            video.startAudioReceiving { payload, _ in audioReceiver.receive(frame: payload) }
        } : nil
        let client = self.client
        let opening = Task { @MainActor [weak self] in
            try await client.startDesktop(request, sink: sink, onConnected: {
                self?.beginProviderUnlock(generation: current)
            }, prepareVideo: prepareVideo)
        }
        openRequest = opening
        do {
            (attached, info) = try await opening.value
        } catch {
            trace.end(startStep, ok: false, detail: error.localizedDescription)
            // 已经不是这一次了：接收端、数据报通道、时间线都归新的那次，碰了会把它正放着的画面停住。
            guard current == generation else { throw error }
            openRequest = nil
            receiver.detach()
            if ownsDatagrams { client.releaseVideoDatagram(owner: datagramOwnerID) }
            finishOpenTrace(ok: false, outcome: error.localizedDescription)
            throw error
        }
        trace.end(startStep, ok: info.failure == nil, detail: client.path?.label)
        guard current == generation, !isStopped else {
            if info.failure == nil { client.stopDesktop(attached) }
            return
        }
        openRequest = nil
        if info.failure != nil {
            receiver.detach()
            if ownsDatagrams { client.releaseVideoDatagram(owner: datagramOwnerID) }
            let message = info.message ?? String(localized: "Mac 拒绝了远程桌面请求")
            if info.failure == .occupied, watching {
                occupiedBy = info.occupiedBy ?? String(localized: "另一台设备")
            }
            finishOpenTrace(ok: false, outcome: message)
            throw RemoteAttachError.rejected(message)
        }
        // 同 `RemoteTerminalBackend.attach`：开流回复到达后紧接着连接断开，主线程可能先跑完关闭通知再交回这里的回复；
        // 拿到死连接不能落成 `.streaming` 并退出重连循环，抛出去接着重连。
        guard channelCloses == closesBefore, client.isCurrentConnectedLink(attached.link) else {
            receiver.detach()
            if ownsDatagrams { client.releaseVideoDatagram(owner: datagramOwnerID) }
            finishOpenTrace(ok: false, outcome: RemoteProtocolError.closed.localizedDescription)
            throw RemoteProtocolError.closed
        }
        if ownsDatagrams, info.videoDatagrams != true {
            receiver.detach()
            client.releaseVideoDatagram(owner: datagramOwnerID)
        }
        if firstImageGeneration == current {
            // 第一帧比开流回复先到（数据报视频）：画面已经有了。
            trace.end(trace.begin(.firstFrame), ok: true)
            finishOpenTrace(ok: true, outcome: client.path?.label ?? "")
        } else {
            firstFrameStep = trace.begin(.firstFrame)
            awaitingFirstFrame = true
        }
        self.info = info
        self.isUsingRDMA = info.rdmaRaw == true && client.isRDMAActive
        applyPendingGeometry()
        syncUpscalerNominalSize()
        attachment = attached
        receiver.attach(link: attached.link, channel: attached.channel, generation: current)
        // 流在走、有人在看：静默断开几秒内就要发现（见 `RemoteLink.expectSteadyTraffic`）。
        attached.link.expectSteadyTraffic(!backgrounded, token: steadyTrafficToken)
        occupiedBy = nil
        state = .streaming
        triggerProviderUnlockIfNeeded(generation: current)
        // 开流前画布就放大着（重连、换显示器）：新的流从整块起步，把想要的那一块补发过去。
        sendWantedRegion()
        sendRemoteWindowFocusIfNeeded()
        // 后台里重连上的（一般是回前台前最后那几秒）：新流照样请 Mac 停下，别在没人看时推满码率。
        if backgrounded { sendPause(true) }
        // 重连后重新要声音：Mac 那边的声音流随旧的桌面流一起结束了。第一次开流时，上次看这台 Mac 开着声音就照样打开。
        if wantsAudio { requestAudio(true) } else if autoRestoreAudio { restoreAudioIfWanted() }
    }

    func beginProviderUnlock(generation current: Int) {
        guard let providerUnlock, !isStopped, !watchOnly,
              current == generation, providerUnlockAttemptedGeneration != current else { return }
        providerUnlockAttemptedGeneration = current
        isProviderUnlocking = true
        providerUnlockTask?.cancel()
        providerUnlockTask = Task { [weak self] in
            defer {
                if let self, current == self.generation {
                    self.isProviderUnlocking = false
                }
            }
            var result = await providerUnlock()
            guard !Task.isCancelled, let self, !self.isStopped, current == self.generation else { return }
            let needsRetry = result?.outcome == "still_locked"
                || (result?.outcome != "ok" && self.screen.locked)
            if needsRetry {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, !self.isStopped, current == self.generation else { return }
                if self.screen.locked || self.state != .streaming {
                    result = await providerUnlock()
                }
            }
            guard !Task.isCancelled, !self.isStopped, current == self.generation else { return }
            if self.state == .streaming, self.screen.locked, let note = result?.note {
                self.onNote?(note)
            }
        }
    }

    func triggerProviderUnlockIfNeeded(generation current: Int) {
        guard state == .streaming, screen.locked else { return }
        beginProviderUnlock(generation: current)
    }

    /// 只看一个窗口时画面对应的范围变了：点尺寸换掉（画布的比例与「1 点多大」跟着变），占比交给画布裁切。
    /// 几何可能比开流回复先到（`info` 还没有）：先记着，`open` 收到回复后套上。
    private func geometryArrived(_ update: RemoteDesktopGeometryUpdate, generation arrived: Int) {
        guard arrived == generation, !isStopped, update.width > 0, update.height > 0,
              update.contentWidth > 0, update.contentHeight > 0 else { return }
        pendingGeometry = update
        applyPendingGeometry()
    }

    private func applyPendingGeometry() {
        guard let update = pendingGeometry, info != nil else { return }
        pendingGeometry = nil
        // 视频帧的形状要变了（原地换尺寸）而新形状的画面还没到：先不换排版，等那一帧（`frameShown`）。
        // 现在就换的话，画布拿新的比例去摆旧的画面，画面被拉变形一下才换成新的（2026-11-18 user：换尺寸时闪）。
        if let shown = shownFrameSize, let width = update.streamWidth, let height = update.streamHeight,
           width > 0, height > 0, !Self.sameShape(shown, (width, height)) {
            deferredGeometry = update
            deferredGeometryTask?.cancel()
            deferredGeometryTask = Task { [weak self] in
                try? await Task.sleep(for: Self.geometryFrameWait)
                guard !Task.isCancelled, let self, let late = self.deferredGeometry else { return }
                self.commitGeometry(late)
            }
            return
        }
        commitGeometry(update)
    }

    private func commitGeometry(_ update: RemoteDesktopGeometryUpdate) {
        deferredGeometry = nil
        deferredGeometryTask?.cancel()
        deferredGeometryTask = nil
        info?.displayWidth = update.width
        info?.displayHeight = update.height
        windowFillsScreen = update.fullScreen == true
        windowButtons = update.buttonFrames
        if let width = update.streamWidth, let height = update.streamHeight, width > 0, height > 0 {
            info?.streamWidth = width
            info?.streamHeight = height
        }
        syncUpscalerNominalSize()
        let ox = min(0.99, max(0, update.contentX ?? 0))
        let oy = min(0.99, max(0, update.contentY ?? 0))
        contentOrigin = CGPoint(x: ox, y: oy)
        exactContentFraction = CGSize(width: min(1 - ox, update.contentWidth), height: min(1 - oy, update.contentHeight))
        contentFraction = CGSize(width: exactContentFraction.width > 0.998 ? 1 : exactContentFraction.width,
                                 height: exactContentFraction.height > 0.998 ? 1 : exactContentFraction.height)
        onGeometryUpdate?(CGSize(width: update.width, height: update.height), contentOrigin, exactContentFraction)
        // 换尺寸告一段落：Mac 放开冻结时总会发一份几何，像素数没变（窗口改不动、本来就是这个大小）也发，
        // 所以不论尺寸变没变都收掉过渡；要变形状的那份已经等到新画面出来才走到这里。
        completeSizeTransition()
    }

    func bindAttachedUpscaler(_ upscaler: RemoteDesktopUpscaler?) {
        attachedUpscaler = upscaler
        syncUpscalerNominalSize()
    }

    func syncUpscalerNominalSize() {
        attachedUpscaler?.setNominalStreamSize(width: info?.streamWidth ?? 0, height: info?.streamHeight ?? 0)
    }

    /// 送显示的那一层报来：马上要显示的整块画面换了像素数（第一帧、原地换尺寸后的第一帧、Mac 换了编码分辨率）。
    /// 在它把这一帧送进显示层之前、主线程上调。等着这个形状的几何这时套上，排版和画面一起换。
    func frameShown(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        shownFrameSize = (width, height)
        if let deferred = deferredGeometry, let wanted = deferred.streamWidth, let tall = deferred.streamHeight,
           Self.sameShape((width, height), (wanted, tall)) {
            commitGeometry(deferred)
        }
    }

    /// 两个像素尺寸是不是同一个长宽比（差不到 1%）。Mac 降编码分辨率时是等比缩的，形状不变。
    nonisolated static func sameShape(_ first: (width: Int, height: Int), _ second: (width: Int, height: Int)) -> Bool {
        let cross = Double(first.width) * Double(second.height), other = Double(second.width) * Double(first.height)
        return abs(cross - other) <= 0.01 * max(cross, other)
    }

    /// 新形状的画面最多等这么久；一直不来（丢了、Mac 那头没换成）就照几何换，免得排版一直停在旧的上。
    static let geometryFrameWait: Duration = .milliseconds(1200)
    @ObservationIgnored private var deferredGeometry: RemoteDesktopGeometryUpdate?
    @ObservationIgnored private var deferredGeometryTask: Task<Void, Never>?
    /// 画布上此刻那张整块画面的像素数。没接画布、还没出过画面时是 nil（这时几何来了就套）。
    @ObservationIgnored private var shownFrameSize: (width: Int, height: Int)?
    @ObservationIgnored private var pendingGeometry: RemoteDesktopGeometryUpdate?
    /// 画布此刻想要的那一块，和已经告诉这条流的那一块（新开的流从整块起步）。
    @ObservationIgnored private var wantedRegion: RemoteDesktopRegion?
    @ObservationIgnored private var sentRegion: RemoteDesktopRegion?
    @ObservationIgnored private var sentCorners: RemoteDesktopCornerCuts?
    @ObservationIgnored private var wantedRemoteWindowFocus = false
    @ObservationIgnored private var sentRemoteWindowFocus: Bool?
    @ObservationIgnored private var firstFrameStep: Int?
    @ObservationIgnored private var firstImageGeneration: Int?

    private func firstImageArrived(generation arrived: Int) {
        guard arrived == generation, !isStopped else { return }
        firstImageGeneration = arrived
        awaitingFirstFrame = false
        endRetarget()
        guard firstFrameStep != nil else { return }
        if let trace = openTrace, let step = firstFrameStep {
            trace.end(step, ok: true)
        }
        firstFrameStep = nil
        finishOpenTrace(ok: true, outcome: client.path?.label ?? "")
    }

    private func finishOpenTrace(ok: Bool, outcome: String) {
        guard let trace = openTrace else { return }
        openTrace = nil
        firstFrameStep = nil
        trace.finish(ok: ok, outcome: outcome)
    }

    private func clipboardArrived(_ content: RemoteDesktopClipboard, generation arrived: Int) {
        // 旁观不收剪贴板（老 Mac 不认旁观，照样可能回传）。
        guard arrived == generation, !isStopped, !watchOnly else { return }
        onClipboard?(content)
    }

    private func channelClosed(generation closed: Int, reason: String, ended: Bool) {
        guard closed == generation, !isStopped else { return }
        channelCloses += 1
        finishOpenTrace(ok: false, outcome: reason)
        awaitingFirstFrame = false
        attachment?.link.expectSteadyTraffic(false, token: steadyTrafficToken)
        attachment = nil
        receiver.detach()
        client.releaseVideoDatagram(owner: datagramOwnerID)
        if ended {
            state = .ended(reason.isEmpty ? String(localized: "远程桌面已结束") : reason)
            return
        }
        state = .reconnecting(reason)
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in await self?.reconnectLoop() }
    }

    /// 连接断了：退避重连。重开的流第一帧就是关键帧，画面自然接上。App 在后台时任务被挂起，
    /// 回到前台自然继续。
    private func reconnectLoop() async {
        var delay: Duration = .milliseconds(300)
        while !Task.isCancelled && !isStopped {
            if await client.retryGate.wait(delay) { delay = .milliseconds(300) }
            guard !Task.isCancelled, !isStopped else { break }
            do {
                try await open()
                break
            } catch {
                // 取消了（人关了、又开了一次）：状态和 `reconnectTask` 都已经归别人。
                guard !Task.isCancelled else { return }
                if case RemoteAttachError.rejected(let message) = error {
                    state = .failed(message)
                    break
                }
                if case RemoteDesktopError.macTooOld = error {
                    state = .unsupported
                    break
                }
                state = .reconnecting(error.localizedDescription)
                delay = min(delay * 2, .seconds(4))
            }
        }
        guard !Task.isCancelled else { return }
        reconnectTask = nil
    }

    private func startStatsTicker() {
        statsTask?.cancel()
        let receiver = self.receiver
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                // 失败 / 结束 / Mac 太旧：没有流了，不再每秒醒一次。重试走 `start()`，会重新起这个计时。
                if self.state.isTerminal { return }
                let snapshot = receiver.stats.snapshot()
                let latency = receiver.latestLatency
                let usingRDMA = receiver.isReceivingRDMA || (self.awaitingFirstFrame && self.info?.rdmaRaw == true && self.client.isRDMAActive)
                // 读数没变（画面静止、连接中）就不写：`@Observable` 每次赋值都通知，读着它的界面会白白重算。
                if self.stats != snapshot { self.stats = snapshot }
                if self.isUsingRDMA != usingRDMA { self.isUsingRDMA = usingRDMA }
                let audio = self.audioReceiver.snapshot()
                if self.audioStats != audio { self.audioStats = audio }
                // 外部画面源的延迟由它自己量了推来（`externalMeasured`），接收端这里没有。
                if self.external == nil, self.latency != latency { self.latency = latency }
                if self.state == .streaming {
                    let netMicros: Double? = if usingRDMA, let us = self.client.rdmaRoundTripMicros, us > 0 {
                        Double(us)
                    } else if let ms = self.externalRoundTripMillis ?? self.client.roundTripMillis {
                        Double(ms) * 1000.0
                    } else {
                        nil
                    }
                    let sample = RemoteDesktopPerformanceSample(
                        fps: snapshot.framesPerSecond,
                        megabitsPerSecond: snapshot.megabitsPerSecond,
                        latencyP50Millis: Double(self.latency?.p50Millis ?? 0),
                        latencyP95Millis: Double(self.latency?.p95Millis ?? 0),
                        hasLatency: self.latency != nil,
                        transferMillis: snapshot.decodeMillis,
                        transferP95Millis: snapshot.decodeP95Millis,
                        networkMicros: netMicros,
                        isRDMA: usingRDMA
                    )
                    self.performanceHistory.append(sample)
                    if self.performanceHistory.count > RemoteDesktopPerformanceSample.maxHistoryCount {
                        self.performanceHistory.removeFirst(
                            self.performanceHistory.count - RemoteDesktopPerformanceSample.maxHistoryCount)
                    }
                }
            }
        }
    }
}
