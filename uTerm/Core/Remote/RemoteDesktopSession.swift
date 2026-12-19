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

    private(set) var state: State = .idle
    /// 开流成功了、第一帧还没解出来（界面上显示「正在等待画面」，不是一片黑）。
    private(set) var awaitingFirstFrame = false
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
    @ObservationIgnored private var openTrace: RemoteConnectTrace?
    @ObservationIgnored private var openAttempt = 0
    /// 最近一次开流成功时 Mac 报的信息（显示器尺寸、能不能控制）。
    private(set) var info: RemoteDesktopInfo?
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
    private(set) var latency: RemoteDesktopLatency?
    /// Mac 的锁屏 / 帘幕状态（支持远程解锁的 Mac 才发）。
    private(set) var screen = RemoteDesktopScreenState(locked: false, curtained: false, unlockAvailable: false)
    /// 这台 Mac 支持远程解锁（能收到锁屏状态、能发解锁请求）。
    var supportsUnlock: Bool { client.supportsUnlock }
    /// 这台 Mac 会报屏上的系统验证框、能代填密码或取消（`desktop-auth-prompt`）。
    var supportsAuthPrompt: Bool { client.supportsAuthPrompt }

    /// 声音（调研 §17）。
    enum AudioState: Equatable {
        case off
        /// 已经请求，等 Mac 回格式。
        case starting
        case playing
        /// Mac 没开开关、采集停了、耳机拔了……附带原因。按钮复位为关。
        case unavailable(String)
    }
    private(set) var audioState: AudioState = .off
    /// 这台 Mac 能传声音。
    var supportsAudio: Bool { client.supportsDesktopAudio }
    /// 每秒刷新一次的声音读数（调试信息用）。
    private(set) var audioStats = RemoteAudioReceiver.Snapshot()
    @ObservationIgnored private var wantsAudio = false
    @ObservationIgnored private let audioOutput: (any RemoteAudioOutput)?
    @ObservationIgnored private var audioPlaying = false
    nonisolated let audioReceiver: RemoteAudioReceiver
    @ObservationIgnored private var unlockWaiters: [UUID: CheckedContinuation<RemoteDesktopUnlockResult.Outcome, Never>] = [:]
    @ObservationIgnored private var authPromptWaiters:
        [UUID: CheckedContinuation<RemoteDesktopAuthPromptResult.Outcome, Never>] = [:]

    nonisolated let receiver: RemoteDesktopReceiver
    let client: RemoteMacClient
    private let codec: RemoteVideoCodec
    private var maxWidth: Int
    private var maxHeight: Int
    /// 本机每个点几个像素（见 `RemoteDesktopStartRequest.pointScale`）。
    private let pointScale: Double?
    /// 本机屏幕支持的最高刷新率（ProMotion 为 120，未指定时不特报）。
    private let maxFrameRate: Int?
    /// 要看的显示器（nil = 那台 Mac 的主显示器）。`switchDisplay` 改它再重开流。
    private(set) var displayID: UInt32?
    /// 是否请求被控 Mac 按需建一块独立 2× HiDPI 虚拟扩展屏（`RemoteExtendedVirtualDisplay`）。
    private(set) var usesVirtualDisplay = false
    /// 只看这一个窗口（nil = 整块显示器）。`switchWindow` 改它再重开流。
    private(set) var windowID: UInt32?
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
    private(set) var contentFraction = CGSize(width: 1, height: 1)
    /// 同上，但差几行像素也照实记（`contentFraction` 把不到千分之二的差当成没有：为它缩放整幅画面会发虚）。
    /// 独立窗口据此裁掉边上补的黑，见 `ProxyCanvasView.syncMetalLayout`。
    @ObservationIgnored private(set) var exactContentFraction = CGSize(width: 1, height: 1)
    /// 内容在视频帧内的左上角起点比例（0…1，通常为 0）。
    private(set) var contentOrigin = CGPoint.zero
    /// 正在原地换窗口尺寸或切换同窗口尺寸：画布可挂上一张旧画面的微模糊快照，新尺寸首帧到位后交叉淡入（参考 Apple `SSFrameBufferView`）。
    private(set) var isTransitioningSize = false
    /// 每次新尺寸画面就绪时递增，驱动画布结束交叉淡入动画。
    private(set) var transitionToken = 0
    /// 要不要光标形状（Mac 主控端要，拿它当本机光标；手机自己画箭头，不要）。
    private let wantsCursorImages: Bool
    /// Mac 报来的光标此刻的样子（开流时要了才有）。
    private(set) var cursorImage: RemoteDesktopCursorImage?
    @ObservationIgnored private var attachment: RemoteAttachment?
    /// 画面不经 `client` 的连接来（见文件末尾「外部画面源」）。有它时起停、输入、暂停、粘贴都交给它。
    @ObservationIgnored private let external: (any RemoteDesktopExternalSource)?
    /// 外部画面源自己量出来的网络往返（毫秒），读数里的「网络」一项用它。nil = 没量，或不是外部画面源。
    private(set) var externalRoundTripMillis: Int?
    /// 外部画面源走的哪条路（读数条上显示，「局域网」「中继」「网关」）。
    private(set) var externalPathLabel: String?
    /// 外部画面源要告诉人的一句话（没能自动解锁、这样东西贴不过去）。界面接上后用自己的提示条显示。
    @ObservationIgnored var onNote: (@MainActor (String) -> Void)?
    /// 远端光标形状即时变更回调（供独立代理窗口零延迟同步指针形态，无需轮询）。
    @ObservationIgnored var onCursorImageUpdate: (@MainActor (RemoteDesktopCursorImage) -> Void)?
    /// 远端窗口几何与有效内容裁切比例即时变更回调（供独立代理窗口零延迟同步宽高比与裁切）。
    @ObservationIgnored var onGeometryUpdate: (@MainActor (CGSize, CGPoint, CGSize) -> Void)?
    @ObservationIgnored private weak var attachedUpscaler: RemoteDesktopUpscaler?
    @ObservationIgnored private var pasteUploader: RemoteDesktopPasteUploader?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var channelCloses = 0
    @ObservationIgnored private var nextInputSequence: UInt32 = 0
    @ObservationIgnored private var lastBarrierInputSequence: UInt32 = 0
    /// 直连 UDP 离散输入快道的最近 1–3 条滑动冗余窗口，丢单包时下一键自带补发而不必等 KCP 重传。
    @ObservationIgnored private var recentFastDiscreteInputs: [RemoteDesktopControlDatagram.FastDiscreteInput] = []
    /// App 在后台。重连开出的新流在 Mac 那边从不暂停起步，开好后要按它再暂停一次。
    @ObservationIgnored private var backgrounded = false
    /// 本会话在共享连接上登记快判据（`expectSteadyTraffic`）与 UDP 视频数据报通道所有权时用的唯一令牌。
    @ObservationIgnored private let steadyTrafficToken = UUID()
    @ObservationIgnored private let datagramOwnerID = UUID()
    @ObservationIgnored private let autoRestoreAudio: Bool
    /// 以下两项给独立窗口用，`start()` 之前设。伸出窗口外的菜单单独送来（在连接队列上调，负载见 `RemotePopupOverlay`）；
    /// 声音只要这个窗口所属 App 的。
    @ObservationIgnored var onPopupOverlay: (@Sendable (Data) -> Void)?
    @ObservationIgnored var audioFollowsWindowApp = false

    /// - Parameters:
    ///   - maxWidth/maxHeight: 想要的视频最大像素（与方向无关，Mac 按显示器的横竖套）。
    ///   - pointScale: 本机每个点几个像素；无显示器的 Mac 据此定虚拟屏的点数。nil = 不报（被控端按老规则）。
    ///   - outputPixelFormat: 解出来的像素格式。nil = 按码流位深出 4:2:0（Main10 出 10-bit）；测试比对用 BGRA。
    ///   - audioOutput: 声音放到哪里。nil = 系统扬声器（`RemoteAudioEnginePlayer`）；Mac 单测传一个不出声的。
    init(client: RemoteMacClient, maxWidth: Int, maxHeight: Int, pointScale: Double? = nil,
         maxFrameRate: Int? = nil, codec: RemoteVideoCodec = .hevc, outputPixelFormat: OSType? = nil,
         displayID: UInt32? = nil, virtualDisplay: Bool = false, windowID: UInt32? = nil, windowFit: CGSize? = nil,
         windowKeepFront: Bool = false, windowIndependentInput: Bool = true,
         autoRestoreAudio: Bool = true, cursorImages: Bool = false, audioOutput: (any RemoteAudioOutput)? = nil,
         source: (any RemoteDesktopExternalSource)? = nil) {
        self.client = client
        external = source
        self.pointScale = pointScale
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

    /// 改要的尺寸：下一次开流（第一次、手动重试、重连）按它要，已经在放的流不动。手机要等顶栏和屏幕圆角
    /// 量出来才知道画布多大（`RemoteDesktopRequestSize`），会话可能已经在建连了。
    func setRequestedSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        maxWidth = width
        maxHeight = height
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
        while !isStopped {
            do {
                try await open()
                retryReason = nil
                return
            } catch RemoteDesktopError.macTooOld {
                state = .unsupported
            } catch RemoteAttachError.rejected(let message) {
                if !isStopped { state = .failed(message) }
            } catch {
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
        generation += 1
        if let attachment {
            client.stopDesktop(attachment)
        }
        attachment = nil
        receiver.detach()
        client.releaseVideoDatagram(owner: datagramOwnerID)
        stopAudioPlayback()
        audioReceiver.reset()
        performanceHistory = []
        menuSnapshot = nil
        state = .idle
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

    /// 开一条流。失败（Mac 拒绝）抛 `RemoteAttachError.rejected`。
    private func open() async throws {
        generation += 1
        let current = generation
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
                                                popupOverlay: onPopupOverlay != nil && windowID != nil ? true : nil)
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
        do {
            (attached, info) = try await client.startDesktop(request, sink: sink, prepareVideo: prepareVideo)
        } catch {
            receiver.detach()
            if ownsDatagrams { client.releaseVideoDatagram(owner: datagramOwnerID) }
            trace.end(startStep, ok: false, detail: error.localizedDescription)
            finishOpenTrace(ok: false, outcome: error.localizedDescription)
            throw error
        }
        trace.end(startStep, ok: info.failure == nil, detail: client.path?.label)
        guard current == generation, !isStopped else {
            receiver.detach()
            if ownsDatagrams { client.releaseVideoDatagram(owner: datagramOwnerID) }
            if info.failure == nil { client.stopDesktop(attached) }
            return
        }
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
        // 开流前画布就放大着（重连、换显示器）：新的流从整块起步，把想要的那一块补发过去。
        sendWantedRegion()
        // 后台里重连上的（一般是回前台前最后那几秒）：新流照样请 Mac 停下，别在没人看时推满码率。
        if backgrounded { sendPause(true) }
        // 重连后重新要声音：Mac 那边的声音流随旧的桌面流一起结束了。第一次开流时，上次看这台 Mac 开着声音就照样打开。
        if wantsAudio { requestAudio(true) } else if autoRestoreAudio { restoreAudioIfWanted() }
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

    private func syncUpscalerNominalSize() {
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
            } catch RemoteAttachError.rejected(let message) {
                state = .failed(message)
                break
            } catch RemoteDesktopError.macTooOld {
                state = .unsupported
                break
            } catch {
                state = .reconnecting(error.localizedDescription)
                delay = min(delay * 2, .seconds(4))
            }
        }
        reconnectTask = nil
    }

    // MARK: - 输入与控制

    /// 发一次输入（任意线程可调的连接发送，这里只取当前通道）。
    /// 指针移动同时经伴随 / 直连 UDP 快道发一份（带单调序号），避开局域网 Wi-Fi 上 TCP 偶发重传造成的移动粘滞。
    func send(_ input: RemoteDesktopInput) {
        if let external {
            if canControl { external.send(input) }
            return
        }
        guard let attachment, canControl else { return }
        nextInputSequence &+= 1
        let sequence = nextInputSequence
        let payload = input.encoded()
        #if os(macOS)
        if client.isRDMAActive {
            client.sendRDMAInput(channel: attachment.channel, sequence: sequence, payload: payload)
        }
        #endif
        if case let .move(x, y) = input {
            receiver.activeVideoChannel?.sendDesktopPointerMove(
                sequence: sequence, barrierSequence: lastBarrierInputSequence,
                x: x, y: y, channel: attachment.channel)
        } else {
            let barrier = lastBarrierInputSequence
            lastBarrierInputSequence = sequence
            if payload.count <= RemoteDesktopControlDatagram.maxDiscreteInputPayloadBytes,
               let fastChannel = receiver.activeVideoChannel {
                recentFastDiscreteInputs.append(RemoteDesktopControlDatagram.FastDiscreteInput(
                    sequence: sequence, barrierSequence: barrier, payload: payload))
                while recentFastDiscreteInputs.count > RemoteDesktopControlDatagram.maxDiscreteInputBatch
                    || recentFastDiscreteInputs.reduce(0, { $0 + $1.payload.count }) > RemoteDesktopControlDatagram.maxDiscreteInputBatchBytes {
                    recentFastDiscreteInputs.removeFirst()
                }
                fastChannel.sendDesktopDiscreteInputs(recentFastDiscreteInputs, channel: attachment.channel)
            } else {
                recentFastDiscreteInputs.removeAll(keepingCapacity: true)
            }
        }
        attachment.link.send(RemoteMessage(.desktopInput, channel: attachment.channel, payload: payload))
    }

    /// 能不能把手机上的图片 / 文字粘贴过去：有控制权，且 Mac 认得粘贴消息。
    var canPaste: Bool { canControl && (external?.acceptsPaste ?? client.supportsDesktopPaste) }

    /// 把一张图片或一段文字粘贴进 Mac 当前的前台 app（Mac 写剪贴板后按 ⌘V）。
    func paste(_ content: RemoteDesktopPaste) {
        if let external {
            guard canPaste else { return }
            do { try external.paste(content) } catch { onNote?(error.localizedDescription) }
            return
        }
        uploader()?.enqueue(content)
    }

    /// 同上，等内容全部交给链路才返回；发送的进度报给 `PasteProgressReporter`。不能粘贴、半路断开时抛错。
    func pasteAndWait(_ content: RemoteDesktopPaste) async throws {
        if let external {
            guard canPaste else { throw RemoteProtocolError.closed }
            try external.paste(content)
            return
        }
        guard let uploader = uploader() else { throw RemoteProtocolError.closed }
        let sink = PasteProgressReporter.sink
        let progress: (@Sendable (Int, Int) -> Void)? = sink.map { sink in
            { @Sendable sent, total in sink(PasteProgress.sending(sent, of: total)) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            uploader.enqueue(content, progress: progress) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// 能不能把文件（视频）贴过去：要有控制权，Mac 还得认得 `desktopPasteFile`。
    var canPasteFiles: Bool { canPaste && client.supportsDesktopPasteFiles }

    /// 粘贴一样东西并等它全部交给链路：图片 / 文字同 `pasteAndWait(_:)`；文件边读边传，Mac 收齐后放进剪贴板、按 ⌘V。
    func pasteAndWait(_ item: RemoteDesktopPasteItem) async throws {
        switch item {
        case .content(let content):
            try await pasteAndWait(content)
        case .file(let url, let name):
            guard let uploader = uploader() else { throw RemoteProtocolError.closed }
            guard client.supportsDesktopPasteFiles else { throw RemoteDesktopPasteFileError.macTooOld }
            let sink = PasteProgressReporter.sink
            let progress: (@Sendable (Int, Int) -> Void)? = sink.map { sink in
                { @Sendable sent, total in sink(PasteProgress.sending(sent, of: total)) }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                uploader.enqueueFile(at: url, name: name, progress: progress) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }
    }

    private func uploader() -> RemoteDesktopPasteUploader? {
        guard let attachment, canPaste else { return nil }
        if pasteUploader?.isFor(link: attachment.link, channel: attachment.channel) != true {
            pasteUploader = RemoteDesktopPasteUploader(link: attachment.link, channel: attachment.channel,
                                                       supportsChunks: client.supportsDesktopPasteChunks)
        }
        return pasteUploader
    }

    /// App 退到后台 / 回到前台。后台时画面没人看（显示层也不出图）。
    ///
    /// - 新 Mac（认得 `desktopPause`）：请它停止推流——iOS 给的约 30 s 后台时间里不再收满码率的帧，省电省射频；
    ///   回前台发「恢复」，Mac 恢复时自带关键帧。
    /// - 老 Mac：发了会被当未知消息断开整条连接，所以不发，Mac 照旧推流；接收端照收照确认、不解码不渲染，
    ///   回前台另要一个关键帧。见 `RemoteDesktopReceiver.setPaused`。
    ///
    /// 新 Mac 也同样让接收端暂停：暂停消息到达之前已在路上的帧照样只回确认、不解码。
    /// 回前台（包括从 inactive 回来）总会拿到一个关键帧，与改动前每次回前台都要关键帧的行为一致。
    func setBackgrounded(_ backgrounded: Bool) {
        if let external {
            self.backgrounded = backgrounded
            external.setPaused(backgrounded)
            return
        }
        self.backgrounded = backgrounded
        receiver.setPaused(backgrounded)
        attachment?.link.expectSteadyTraffic(!backgrounded, token: steadyTrafficToken)
        if backgrounded {
            sendPause(true)
        } else {
            client.retryGate.kick()
            if !sendPause(false) {
                requestKeyframe()
            }
        }
    }

    /// 发暂停 / 恢复。没有流（重连中）或 Mac 不认得时返回 false。
    @discardableResult
    private func sendPause(_ paused: Bool) -> Bool {
        guard let attachment, client.supportsDesktopPause else { return false }
        attachment.link.send(RemoteMessage(.desktopPause, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopPauseRequest(paused: paused))))
        return true
    }

    // MARK: - 声音

    /// 打开 / 关闭声音（远程桌面工具栏上的扬声器按钮，见 `toggleAudio`）。
    func setAudio(_ on: Bool) {
        guard supportsAudio else { return }
        wantsAudio = on
        if on {
            audioState = .starting
            startAudioPlayback()
        } else {
            audioState = .off
            stopAudioPlayback()
        }
        // 本机播放没能打开时 `startAudioPlayback` 已把 `wantsAudio` 复位：这时不能再叫 Mac 开声音，
        // 不然 Mac 一路采集、编码、发送，手机这头没人放。
        requestAudio(wantsAudio)
    }

    private func requestAudio(_ on: Bool) {
        guard let attachment else { return }
        let request = RemoteDesktopAudioRequest(
            enabled: on, codecs: RemoteDesktopAudioRequest.codecs(lossless: client.supportsDesktopAudioLossless),
            windowAppOnly: audioFollowsWindowApp ? true : nil)
        attachment.link.send(RemoteMessage(.desktopAudio, channel: attachment.channel, payload: RemoteJSON.encode(request)))
    }

    private func audioFormatArrived(_ format: RemoteDesktopAudioFormat, generation arrived: Int) {
        guard arrived == generation, !isStopped else { return }
        guard wantsAudio else {
            // 手机已经不要声音了，Mac 却开起了一条（开关交错到达）：叫它停下，免得白白采集、发送。
            if format.codec != nil { requestAudio(false) }
            return
        }
        if format.codec == nil {
            wantsAudio = false
            stopAudioPlayback()
            audioState = .unavailable(format.message ?? String(localized: "Mac 没有传来声音"))
        } else {
            audioState = .playing
        }
    }

    private func startAudioPlayback() {
        guard !audioPlaying, let audioOutput else { return }
        let receiver = audioReceiver
        audioOutput.onInterrupted = { [weak self] reason in self?.audioInterrupted(reason) }
        let clock = ContinuousClock()
        let started = clock.now
        // 开屏时间线还开着（首帧还没上屏）就记下开声音占了主线程多久：这段时间「正在连接」那层撤不掉。
        // 播放引擎在自己的队列上启动（`RemoteAudioEnginePlayer`），这里应当只有几毫秒。
        defer {
            openTrace?.event(String(localized: "开声音占主线程 \(RemoteConnectTrace.millis(clock.now - started)) ms"))
        }
        do {
            try audioOutput.start(pull: { receiver.pull(into: $0, frames: $1) })
            audioPlaying = true
        } catch {
            #if os(macOS)
            audioState = .unavailable(String(localized: "这台 Mac 上无法播放声音：\(error.localizedDescription)"))
            #else
            audioState = .unavailable(String(localized: "手机上无法播放声音：\(error.localizedDescription)"))
            #endif
            wantsAudio = false
        }
    }

    private func stopAudioPlayback() {
        guard audioPlaying else { return }
        audioPlaying = false
        audioOutput?.stop()
    }

    private func audioInterrupted(_ reason: String) {
        guard wantsAudio else { return }
        setAudio(false)
        audioState = .unavailable(reason)
    }

    /// 回到前台等场合主动要一个关键帧（解码出错时接收端会自己要）。
    func requestKeyframe() {
        receiver.requestKeyframe(force: true)
    }

    /// 用密码解锁 Mac 的锁屏。密码来自手机本机钥匙串（Face ID 取出），只经加密信道发一次。
    func unlock(password: String) async -> RemoteDesktopUnlockResult.Outcome {
        guard let attachment, supportsUnlock, !watchOnly else { return .notAllowed }
        let requestID = UUID()
        let request = RemoteDesktopUnlockRequest(requestID: requestID, password: password)
        attachment.link.send(RemoteMessage(.desktopUnlock, channel: attachment.channel, payload: RemoteJSON.encode(request)))
        return await withCheckedContinuation { continuation in
            unlockWaiters[requestID] = continuation
            // Mac 解锁要叫醒锁屏（约 2 秒）+ 输入 + 轮询 6 秒，再留出链路余量；超时当失败处理。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.unlockWaiters.removeValue(forKey: requestID)?.resume(returning: .timedOut)
            }
        }
    }

    /// 开 / 关帘幕（手机顶栏手动控制）。
    func setCurtain(_ on: Bool) {
        // 2026-12-11：解锁后帘幕关不掉、重连才关得上，Mac 那边一条请求都没收到；记下手机这头发没发、发在哪条通道上。
        guard let attachment, supportsUnlock, !watchOnly else {
            AppLogger.notice("远程桌面：没发\(on ? "开" : "关")帘幕请求（通道 \(self.attachment.map { String($0.channel) } ?? "无")，"
                             + "支持解锁 \(self.supportsUnlock)，旁观 \(self.watchOnly)）", category: RemoteLog.category)
            return
        }
        AppLogger.notice("远程桌面：发\(on ? "开" : "关")帘幕请求（通道 \(attachment.channel)，状态 \(String(describing: self.state))，"
                         + "上次推来的锁屏 \(self.screen.locked) 帘幕 \(self.screen.curtained)）", category: RemoteLog.category)
        let request = RemoteDesktopCurtainRequest(on: on)
        let link = attachment.link
        link.send(RemoteMessage(.desktopCurtain, channel: attachment.channel, payload: RemoteJSON.encode(request))) { error in
            // 链路接走这条请求时才回调（被链路排队的闸门拦着时一直不回）：两条日志之间隔多久，就是它在手机上排了多久。
            AppLogger.notice("远程桌面：\(on ? "开" : "关")帘幕请求已交给网络\(error.map { "（出错：\($0.localizedDescription)）" } ?? "")",
                             category: RemoteLog.category)
        }
        link.queue.async {
            guard let state = link.linkFlowState else { return }
            AppLogger.notice("远程桌面：帘幕请求排队时链路在途 \(state.inPipe) B / 预算 \(state.budget) B，排着 \(state.queued) B，"
                             + "最小往返 \(state.roundTripNanos.map { "\($0 / 1_000_000) ms" } ?? "—")", category: RemoteLog.category)
        }
    }

    /// 回应 Mac 屏上的系统验证框：`fill` 让 Mac 改用密码、填入登录密码并确认；`cancel` 取消那个框。
    /// 密码来自本机（钥匙串或刚输入的），只经加密信道发一次。
    func answerAuthPrompt(_ prompt: RemoteDesktopAuthPrompt, action: RemoteDesktopAuthPromptRequest.Action,
                          password: String? = nil) async -> RemoteDesktopAuthPromptResult.Outcome {
        guard let attachment, supportsAuthPrompt, !watchOnly else { return .notAllowed }
        let requestID = UUID()
        let request = RemoteDesktopAuthPromptRequest(requestID: requestID, promptID: prompt.id, action: action,
                                                     password: action == .fill ? password : nil)
        attachment.link.send(RemoteMessage(.desktopAuthPrompt, channel: attachment.channel,
                                           payload: RemoteJSON.encode(request)))
        return await withCheckedContinuation { continuation in
            authPromptWaiters[requestID] = continuation
            // Mac 要切前台、改用密码、打字，再等框关掉（约 4 秒），留出链路余量；超时当失败处理。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.authPromptWaiters.removeValue(forKey: requestID)?.resume(returning: .timedOut)
            }
        }
    }

    private func unlockResultArrived(_ result: RemoteDesktopUnlockResult) {
        unlockWaiters.removeValue(forKey: result.requestID)?.resume(returning: result.outcome)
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

/// 性能 HUD 每秒记录的一个采样点。
nonisolated struct RemoteDesktopPerformanceSample: Equatable, Sendable {
    static let maxHistoryCount = 60

    var fps: Double
    var megabitsPerSecond: Double
    var latencyP50Millis: Double
    var latencyP95Millis: Double
    var hasLatency: Bool
    var transferMillis: Double
    var transferP95Millis: Double
    var networkMicros: Double?
    var isRDMA: Bool
}

/// 接收端的读数（解码队列上累加，主线程每秒取一次）。
nonisolated final class RemoteDesktopReceiverStats: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var framesPerSecond: Double = 0
        var megabitsPerSecond: Double = 0
        var decodeMillis: Double = 0
        var decodeP95Millis: Double = 0
        var decodeMaxMillis: Double = 0
        var decodeFailures = 0
        var totalFrames = 0
        /// 等到时限也没收齐的帧。
        var lostFrames = 0
        /// 等恢复帧期间跳过的帧。
        var skippedFrames = 0
        /// 呈现队列因上一帧未画完跳过的帧。
        var presentSkippedFrames = 0
        /// 最近 1 秒平均单帧实传字节（RDMA 为差分+LZ4 后实际 wire 字节；HEVC 为压缩码流字节）。
        var avgWireBytesPerFrame: Int = 0
        /// 最近 1 秒平均单帧原始未压缩字节（RDMA 为全帧 IOSurface 字节数；非 RDMA 为 0）。
        var avgRawBytesPerFrame: Int = 0
        /// 最近一帧的像素格式（`OSType`：`l10r` / `BGRA` / `420v` 等）与像素宽高。
        var pixelFormat: OSType = 0
        var pixelWidth: Int = 0
        var pixelHeight: Int = 0
        /// 是否正在走 `CAMetalLayer` 零拷贝直出（而非 `AVSampleBufferDisplayLayer`）。
        var usingMetalDirect = false
        /// `usingMetalDirect` 为 true 时，是否经线性光 Metal Lanczos-3 缩小至窗口精确物理像素（false = 1:1 点对点直出）。
        var usingMetalLanczos = false

        /// RDMA 差分 + LZ4 相比原始未压缩像素节省的比例（0...1），无原始字节统计时为 nil。
        var wireSavingsRatio: Double? {
            guard avgRawBytesPerFrame > 0, avgWireBytesPerFrame > 0,
                  avgRawBytesPerFrame > avgWireBytesPerFrame else { return nil }
            return 1.0 - Double(avgWireBytesPerFrame) / Double(avgRawBytesPerFrame)
        }

        /// RDMA 有效压缩倍率（原始字节 / 实传字节，>= 1.0），无原始字节统计时为 nil。
        var effectiveReductionMultiple: Double? {
            guard avgRawBytesPerFrame > 0, avgWireBytesPerFrame > 0 else { return nil }
            return Double(avgRawBytesPerFrame) / Double(avgWireBytesPerFrame)
        }

        /// 像素格式简短描述（性能 HUD 显示，如 `10-bit P3` / `8-bit BGRA` / `10-bit 4:4:4`）。
        var pixelFormatLabel: String? {
            switch pixelFormat {
            case 0: return nil
            case kCVPixelFormatType_ARGB2101010LEPacked: return "10-bit P3"
            case kCVPixelFormatType_32BGRA: return "8-bit BGRA"
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return "10-bit 4:2:0"
            case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: return "10-bit 4:4:4"
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return "8-bit 4:2:0"
            case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: return "8-bit 4:4:4"
            default: return nil
            }
        }
    }

    private let lock = NSLock()
    private var frames = 0
    private var bytes = 0
    private var rawBytes = 0
    private var decodeNanos: UInt64 = 0
    private var decodeSamplesNanos: [UInt64] = []
    private var failures = 0
    private var total = 0
    private var lost = 0
    private var skipped = 0
    private var presentSkipped = 0
    private var lastPixelFormat: OSType = 0
    private var lastPixelWidth = 0
    private var lastPixelHeight = 0
    private var lastAvgWireBytes = 0
    private var lastAvgRawBytes = 0
    private var metalDirect = false
    private var metalLanczos = false
    private var windowStart = DispatchTime.now().uptimeNanoseconds

    func record(bytes count: Int, decodeNanos nanos: UInt64, failed: Bool,
                rawBytes raw: Int = 0, pixelFormat: OSType = 0, width: Int = 0, height: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        frames += 1
        total += 1
        bytes += count
        rawBytes += raw
        decodeNanos += nanos
        if decodeSamplesNanos.count < 240 {
            decodeSamplesNanos.append(nanos)
        }
        if failed { failures += 1 }
        if pixelFormat != 0 { lastPixelFormat = pixelFormat }
        if width > 0 && height > 0 {
            lastPixelWidth = width
            lastPixelHeight = height
        }
    }

    func recordLost(_ count: Int) { lock.lock(); lost += count; lock.unlock() }
    func recordSkipped() { lock.lock(); skipped += 1; lock.unlock() }
    func setPresentSkipped(_ count: Int) { lock.lock(); presentSkipped = count; lock.unlock() }
    func setMetalDirect(_ direct: Bool, lanczos: Bool = false) {
        lock.lock()
        metalDirect = direct
        metalLanczos = direct && lanczos
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let seconds = max(0.001, Double(now - windowStart) / 1e9)
        var p95Millis = 0.0
        var maxMillis = 0.0
        if !decodeSamplesNanos.isEmpty {
            let sorted = decodeSamplesNanos.sorted()
            let p95Index = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
            p95Millis = Double(sorted[p95Index]) / 1e6
            maxMillis = Double(sorted[sorted.count - 1]) / 1e6
        }
        if frames > 0 {
            lastAvgWireBytes = bytes / frames
            lastAvgRawBytes = rawBytes > 0 ? rawBytes / frames : 0
        }
        let result = Snapshot(framesPerSecond: Double(frames) / seconds,
                              megabitsPerSecond: Double(bytes) * 8 / seconds / 1e6,
                              decodeMillis: frames > 0 ? Double(decodeNanos) / Double(frames) / 1e6 : 0,
                              decodeP95Millis: p95Millis,
                              decodeMaxMillis: maxMillis,
                              decodeFailures: failures, totalFrames: total, lostFrames: lost, skippedFrames: skipped,
                              presentSkippedFrames: presentSkipped,
                              avgWireBytesPerFrame: lastAvgWireBytes,
                              avgRawBytesPerFrame: lastAvgRawBytes,
                              pixelFormat: lastPixelFormat,
                              pixelWidth: lastPixelWidth,
                              pixelHeight: lastPixelHeight,
                              usingMetalDirect: metalDirect,
                              usingMetalLanczos: metalLanczos)
        frames = 0
        bytes = 0
        rawBytes = 0
        decodeNanos = 0
        decodeSamplesNanos.removeAll(keepingCapacity: true)
        windowStart = now
        return result
    }
}

/// 视频帧的接收、解码与确认，全在后台队列上。
///
/// 每收到一帧都回确认（解码失败、等关键帧跳过的也回），Mac 的在途计数靠它释放。
/// 解码失败时向 Mac 要关键帧（限频），在关键帧到来之前的 P 帧直接跳过，不往屏幕上送花屏。
/// 旁路精修帧（`.sidecar`）走另一个解码器：它不在主流的参考链里，解坏了也只是少一次精修，不要关键帧。
nonisolated final class RemoteDesktopReceiver: @unchecked Sendable {
    /// 两次关键帧请求的最短间隔：解码错一次通常连着错到下一个关键帧，不必每帧都要。
    static let keyframeRequestSpacing: UInt64 = 500_000_000

    let stats = RemoteDesktopReceiverStats()
    private let decodeQueue = DispatchQueue(label: "com.uozi.uTerm.remote.desktop.decode", qos: .userInteractive)
    private let decoder: RemoteVideoDecoder
    private let stillDecoder: RemoteVideoDecoder
    private let lock = NSLock()
    private var link: RemoteLink?
    private var channel: UInt32 = 0
    private var generation = 0
    private var lastKeyframeRequest: UInt64 = 0
    private var onImage: (@Sendable (CVPixelBuffer, RemoteDesktopFrame) -> Void)?
    /// 下一帧解出来时调一次（开流后量第一帧要多久）。
    private var onFirstImage: (@Sendable () -> Void)?
    /// 开屏时间线：第一帧上屏之前的各段记在它上面（见 `FirstImageProgress`）。
    private var firstImageTrace: RemoteConnectTrace?
    /// 只在解码队列上。
    private var firstImageProgress = FirstImageProgress()
    /// 每 2 秒一行的接收诊断（只在解码队列上）。
    private var receiveCounts = ReceiveCounts()
    private var lastReceiveLog: UInt64 = 0

    /// 收到什么、解出什么、为什么没解：看「卡在第一帧」是不是一直在等恢复帧。
    private struct ReceiveCounts {
        var keyframes = 0
        var refreshes = 0
        var normal = 0
        var sidecar = 0
        var decoded = 0
        var skippedRecovering = 0
        var failed = 0
        var lost = 0
        var nudges = 0
        var isEmpty: Bool { keyframes + refreshes + normal + sidecar + lost == 0 }
    }

    private func logReceiveIfDue(now: UInt64) {
        guard now &- lastReceiveLog >= 2_000_000_000 else { return }
        lastReceiveLog = now
        let c = receiveCounts
        receiveCounts = ReceiveCounts()
        guard !c.isEmpty else { return }
        let waiting = recovering ? String(format: "，在等恢复帧 %.1f s", Double(now &- recoveringStarted) / 1e9) : ""
        AppLogger.info("桌面接收：收到 关键帧 \(c.keyframes) 刷新 \(c.refreshes) 普通 \(c.normal) 旁路 \(c.sidecar)｜"
                       + "解出 \(c.decoded)，等恢复跳过 \(c.skippedRecovering)，解码失败 \(c.failed)，没收齐 \(c.lost)，"
                       + "催恢复 \(c.nudges)\(waiting)", category: RemoteLog.category)
    }

    /// 开流到第一帧上屏之间发生了什么：各记一次，第一帧解出来时一并报数。
    private struct FirstImageProgress {
        var sawFrame = false
        var reportedLost = false
        var reportedFailure = false
        var lost = 0
        var skipped = 0
        var failed = 0
        var stale = 0
    }
    private var onCursor: (@Sendable (RemoteDesktopCursor) -> Void)?
    /// 外部画面源送来的最近一张（`showExternalImage`）：画布晚接上时补显示，不必等画面下一次变化。
    private var externalImage: CVPixelBuffer?
    private var latestLatencyValue: RemoteDesktopLatency?
    /// App 在后台：帧照收照确认，但不解码、不渲染（见 `setPaused`）。
    private var paused = false
    /// 最近一帧是否来自雷电 RDMA 零编码直传。
    private var receivingRDMA = false

    var isReceivingRDMA: Bool {
        lock.lock(); defer { lock.unlock() }
        return receivingRDMA
    }

    /// Mac 最近报的画面往返。
    var latestLatency: RemoteDesktopLatency? {
        lock.lock(); defer { lock.unlock() }
        return latestLatencyValue
    }
    var activeVideoChannel: (any RemoteVideoDatagramChannel)? {
        lock.lock(); defer { lock.unlock() }
        return video
    }
    private var video: (any RemoteVideoDatagramChannel)?
    // 以下只在解码队列上。
    private var recentAcks: [RemoteDesktopAck] = []
    /// 参考链断了，在等恢复帧（关键帧或 LTR 刷新帧）。
    private var recovering = false
    private var recoveringSince: UInt64 = 0
    /// 这一轮从什么时候开始等恢复帧（`recoveringSince` 每催一次会重置，日志看的是这个）。
    private var recoveringStarted: UInt64 = 0
    /// 暂停期间跳过过帧：解码器的参考链已经断了，恢复后要等关键帧。
    private var skippedWhilePaused = false
    /// 主流最近成功解出画面的序号（只在解码队列上）：直连上旁路精修走可靠 KCP、主流走不可靠数据报，
    /// 若用户已继续滚动使更新的主流帧先上屏，晚到的旧序号旁路精修只回确认不再覆盖新画面。
    private var latestDecodedMainSequence: UInt32?

    /// 等恢复帧这么久还没来，再催一次。恢复帧自己也可能丢。
    static let recoveryRetryNanos: UInt64 = 500_000_000

    init(outputPixelFormat: OSType?) {
        decoder = RemoteVideoDecoder(outputPixelFormat: outputPixelFormat)
        stillDecoder = RemoteVideoDecoder(outputPixelFormat: outputPixelFormat)
    }

    /// 渲染回调在解码队列上调用（`AVSampleBufferDisplayLayer` 可以在任意线程 enqueue）。
    func setHandlers(onImage: (@Sendable (CVPixelBuffer, RemoteDesktopFrame) -> Void)?,
                     onCursor: (@Sendable (RemoteDesktopCursor) -> Void)?) {
        lock.lock()
        self.onImage = onImage
        self.onCursor = onCursor
        let pending = externalImage
        lock.unlock()
        if let onImage, let pending { onImage(pending, Self.wholeFrame(of: pending)) }
    }

    /// App 退到后台时暂停解码，回前台恢复。
    ///
    /// 后台时屏幕上看不见画面，解码、往显示层送帧都是白耗电；iOS 还会在后台收走硬解会话，每帧解码失败 →
    /// 回「失败」确认 → Mac 每帧都补关键帧，链路上全是大帧。暂停期间每帧照常回确认（不报失败），Mac 的
    /// 在途计数与码控看到的是一条正常的流：不会因为「没确认 / 丢帧」降码率，回前台画质不用重新爬升。
    /// 恢复后第一帧前把解码器标成「参考断了」，P 帧跳过、等关键帧（调用方同时会要一个）。
    func setPaused(_ paused: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.paused = paused
    }

    /// 新开一条流之前：换代，旧流迟到的帧不再处理；解码器回到「等关键帧」。
    /// 下一次解出画面时调 `callback` 一次。
    func expectFirstImage(trace: RemoteConnectTrace? = nil, _ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        onFirstImage = callback
        firstImageTrace = trace
        lock.unlock()
        decodeQueue.async { self.firstImageProgress = FirstImageProgress() }
    }

    /// 第一帧上屏之前的事记到开屏时间线上。在解码队列上调用。
    private func noteBeforeFirstImage(_ text: String) {
        lock.lock()
        let trace = firstImageTrace
        lock.unlock()
        trace?.event(text)
    }

    private var awaitingFirstImage: Bool {
        lock.lock(); defer { lock.unlock() }
        return firstImageTrace != nil
    }

    func reset(generation: Int) {
        lock.lock()
        self.generation = generation
        link = nil
        receivingRDMA = false
        lock.unlock()
        decodeQueue.async {
            self.decoder.invalidate()
            self.stillDecoder.invalidate()
            self.recovering = false
            self.latestDecodedMainSequence = nil
            self.recentAcks.removeAll(keepingCapacity: true)
        }
    }

    /// 视频从数据报通道来。要在开流之前调用：第一帧可能比开流回复先到。
    func attachVideo(_ channel: any RemoteVideoDatagramChannel, link: RemoteLink, generation: Int) {
        lock.lock()
        video = channel
        lock.unlock()
        channel.startVideoReceiving(onFrame: { [weak self] payload, desktopChannel in
            guard let self else { return }
            self.decodeQueue.async {
                self.decode(payload, channel: desktopChannel, link: link, generation: generation)
            }
        }, onLost: { [weak self] videoSequences, desktopChannel in
            guard let self else { return }
            self.decodeQueue.async {
                self.videoLost(videoSequences, channel: desktopChannel, link: link, generation: generation)
            }
        })
    }

    /// 有帧放弃了：参考链断了。告诉 Mac，之后的帧都跳过，直到恢复帧来。
    private func videoLost(_ videoSequences: [UInt32], channel: UInt32, link: RemoteLink, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        lock.unlock()
        guard current else { return }
        if awaitingFirstImage {
            firstImageProgress.lost += videoSequences.count
            if !firstImageProgress.reportedLost {
                firstImageProgress.reportedLost = true
                noteBeforeFirstImage(String(localized: "首帧前有帧没收齐、放弃（\(videoSequences.count) 帧）"))
            }
        }
        decoder.markReferenceLost()
        if !recovering {
            recovering = true
            recoveringSince = DispatchTime.now().uptimeNanoseconds
            recoveringStarted = recoveringSince
        }
        receiveCounts.lost += videoSequences.count
        logReceiveIfDue(now: DispatchTime.now().uptimeNanoseconds)
        stats.recordLost(videoSequences.count)
        link.send(RemoteMessage(.desktopVideoLost, channel: channel,
                                payload: RemoteDesktopVideoLost(videoSequences: videoSequences).encoded()))
    }

    func attach(link: RemoteLink, channel: UInt32, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        guard generation == self.generation else { return }
        self.link = link
        self.channel = channel
    }

    func detach() {
        lock.lock(); defer { lock.unlock() }
        link = nil
        video?.stopVideoReceiving()
        video?.stopAudioReceiving()
        video = nil
    }

    /// 连接队列上调用。`link` 是消息来的那条连接：开流的第一帧（关键帧）可能先于 `attach` 到达，
    /// 确认照样要回，所以不依赖 `attach`。
    func receive(_ message: RemoteMessage, from link: RemoteLink, generation: Int) {
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return
        }
        if self.link == nil {
            self.link = link
            channel = message.channel
        }
        lock.unlock()
        switch message.kind {
        case .desktopCursor:
            guard let cursor = try? RemoteDesktopCursor(decoding: message.payload) else { return }
            lock.lock(); let handler = onCursor; lock.unlock()
            handler?(cursor)
        case .desktopFrame:
            let payload = message.payload
            let channel = message.channel
            decodeQueue.async { self.decode(payload, channel: channel, link: link, generation: generation) }
        case .desktopLatency:
            guard let latency = try? JSONDecoder().decode(RemoteDesktopLatency.self, from: message.payload) else { return }
            lock.lock(); latestLatencyValue = latency; lock.unlock()
        default:
            break
        }
    }

    private func emitAck(_ ack: RemoteDesktopAck, channel: UInt32, link: RemoteLink,
                         videoChannel: (any RemoteVideoDatagramChannel)?) {
        recentAcks.append(ack)
        if recentAcks.count > 3 {
            recentAcks.removeFirst(recentAcks.count - 3)
        }
        // 数据报通道就绪时先经无队头阻塞的 UDP 控制快道发回执（带最近 3 帧滚动冗余），避开 Wi-Fi 上伴随 TCP 重传/延迟确认拖出的 p95 尖峰；
        // 可靠通道照旧保底发送，Mac 侧按序号幂等去重，旧版本 Mac 与连续丢包场景下在途计数同样零泄漏。
        videoChannel?.sendDesktopAcks(recentAcks, channel: channel)
        link.send(RemoteMessage(.desktopAck, channel: channel, payload: ack.encoded()))
    }

    private func decode(_ payload: Data, channel: UInt32, link: RemoteLink, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        let handler = onImage
        let paused = self.paused
        let videoChannel = video
        let viaDatagram = videoChannel != nil
        lock.unlock()
        guard current else {
            if awaitingFirstImage { firstImageProgress.stale += 1 }
            return
        }
        guard let frame = try? RemoteDesktopFrame(decoding: payload) else { return }
        if frame.flags.contains(.sidecar) {
            receiveCounts.sidecar += 1
        } else if frame.isKeyframe {
            receiveCounts.keyframes += 1
        } else if frame.flags.contains(.ltrRefresh) {
            receiveCounts.refreshes += 1
        } else {
            receiveCounts.normal += 1
        }
        logReceiveIfDue(now: DispatchTime.now().uptimeNanoseconds)
        if awaitingFirstImage, !firstImageProgress.sawFrame {
            firstImageProgress.sawFrame = true
            let kind = frame.isKeyframe ? String(localized: "关键帧")
                : frame.flags.contains(.ltrRefresh) ? String(localized: "刷新帧") : String(localized: "普通帧")
            let route = viaDatagram ? String(localized: "直连数据报") : String(localized: "可靠通道")
            noteBeforeFirstImage(String(localized: "收到首个视频帧（\(kind) \(payload.count / 1024) KB，序号 \(String(frame.sequence))，\(route)）"))
        }
        // 后台暂停：只回确认（不报失败、不带 LTR 令牌——没解过），不解码不渲染。
        if paused {
            skippedWhilePaused = true
            emitAck(RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0),
                    channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            return
        }
        if skippedWhilePaused {
            skippedWhilePaused = false
            decoder.markReferenceLost()
        }
        let sidecar = frame.flags.contains(.sidecar)
        let start = DispatchTime.now().uptimeNanoseconds
        // 在等恢复帧：这一帧的参考没了，不能喂给解码器。确认照发，Mac 的在途计数靠它释放。
        if recovering, !sidecar, !frame.isKeyframe, !frame.flags.contains(.ltrRefresh) {
            emitAck(RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0),
                    channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            receiveCounts.skippedRecovering += 1
            if awaitingFirstImage { firstImageProgress.skipped += 1 }
            if start &- recoveringSince >= Self.recoveryRetryNanos {
                receiveCounts.nudges += 1
                recoveringSince = start
                link.send(RemoteMessage(.desktopVideoLost, channel: channel,
                                        payload: RemoteDesktopVideoLost(videoSequences: []).encoded()))
            }
            return
        }
        if sidecar, let latest = latestDecodedMainSequence, Int32(bitPattern: frame.sequence &- latest) < 0 {
            let ack = RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0)
            emitAck(ack, channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            return
        }
        let image = try? (sidecar ? stillDecoder : decoder).decode(frame)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        // 先确认再渲染：确认决定 Mac 什么时候编下一帧，越早发出去链路越满。
        // 旁路帧解坏了不报失败：Mac 收到失败会给主流补关键帧，而主流没出问题。
        let ack = RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos,
                                   decodeMicros: UInt32(min(UInt64(UInt32.max), elapsed / 1000)),
                                   failed: image == nil && !sidecar, ltrToken: image != nil ? frame.ltrToken : nil)
        if image != nil, !sidecar {
            recovering = false
            latestDecodedMainSequence = frame.sequence
        }
        // 确认发回帧来的那条连接（伴随/直连 UDP 就绪时双路并发、先到生效）。
        emitAck(ack, channel: channel, link: link, videoChannel: videoChannel)
        stats.record(bytes: payload.count, decodeNanos: elapsed, failed: image == nil,
                     pixelFormat: image.map { CVPixelBufferGetPixelFormatType($0) } ?? 0,
                     width: image.map { CVPixelBufferGetWidth($0) } ?? 0,
                     height: image.map { CVPixelBufferGetHeight($0) } ?? 0)
        if image != nil { receiveCounts.decoded += 1 } else { receiveCounts.failed += 1 }
        if let image {
            lock.lock(); receivingRDMA = false; lock.unlock()
            handler?(image, frame)
            lock.lock()
            let first = onFirstImage
            let trace = firstImageTrace
            onFirstImage = nil
            firstImageTrace = nil
            lock.unlock()
            if let trace {
                let p = firstImageProgress
                let kind = frame.isKeyframe ? String(localized: "关键帧") : String(localized: "非关键帧")
                trace.event(String(localized: "首帧解码完（\(kind)，解码 \(String(elapsed / 1_000_000)) ms；此前没收齐 \(p.lost)、等恢复帧跳过 \(p.skipped)、解码失败 \(p.failed)、旧流丢弃 \(p.stale)）"))
            }
            first?()
        } else if !sidecar {
            if awaitingFirstImage {
                firstImageProgress.failed += 1
                if !firstImageProgress.reportedFailure {
                    firstImageProgress.reportedFailure = true
                    let kind = frame.isKeyframe ? String(localized: "关键帧") : String(localized: "非关键帧")
                    noteBeforeFirstImage(String(localized: "首帧前解码失败（\(kind)，序号 \(String(frame.sequence))）"))
                }
            }
            requestKeyframe(force: false)
        }
    }

    /// 雷电 RDMA 零编码收到一张完整的原始 `IOSurface`（已零拷贝包装为 `CVPixelBuffer`）：
    /// 不经过 `VideoToolbox` 硬解，直接送入画布渲染回调并记录传输读数。
    func receiveRawRDMA(_ image: CVPixelBuffer, metadata: RemoteRDMAFrameMetadata, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        let handler = onImage
        let paused = self.paused
        if current && !paused { receivingRDMA = true }
        lock.unlock()
        guard current else { return }
        if paused {
            stats.recordSkipped()
            return
        }
        stats.record(bytes: metadata.transferredBytes,
                     decodeNanos: UInt64(metadata.rxMicros) * 1000,
                     failed: false,
                     rawBytes: metadata.totalBytes,
                     pixelFormat: metadata.pixelFormat,
                     width: metadata.width,
                     height: metadata.height)
        // RDMA 传的是原始无损像素，标记 `.refine` 让画布免去多余的静止精修/锐化重算。
        handler?(image, Self.wholeFrame(of: image, flags: .refine))
        lock.lock()
        let first = onFirstImage
        let trace = firstImageTrace
        onFirstImage = nil
        firstImageTrace = nil
        lock.unlock()
        if let trace {
            trace.event(String(localized: "首帧经雷电 RDMA 零编码收齐（\(metadata.transferredBytes / 1024) KB，传输 \(String(metadata.rxMicros)) µs）"))
        }
        first?()
    }

    /// 向 Mac 要关键帧。`force` = 不受限频约束（回到前台这类明确的时刻）。
    func requestKeyframe(force: Bool) {
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        guard let link, force || now &- lastKeyframeRequest >= Self.keyframeRequestSpacing else {
            lock.unlock()
            return
        }
        lastKeyframeRequest = now
        let channel = self.channel
        lock.unlock()
        link.send(RemoteMessage(.desktopKeyframe, channel: channel))
    }
}

// MARK: - 界面画廊

extension RemoteDesktopSession {
    /// 界面画廊（宣传截图）用：不连 Mac，把 `image` 当成 Mac 送来的画面，经画布的显示管线上屏。
    /// `windowID` 给了是「只看一个窗口」，nil 是整块屏幕。先让 `RemoteDesktopScreen` 带着这个会话（`started:`）
    /// 挂上画布，再调它。App 里不调。
    func showGalleryWindow(_ image: CVPixelBuffer, windowID: UInt32?, title: String?, pointSize: CGSize) {
        var shown = RemoteDesktopInfo(requestID: UUID())
        shown.displayWidth = pointSize.width
        shown.displayHeight = pointSize.height
        shown.streamWidth = CVPixelBufferGetWidth(image)
        shown.streamHeight = CVPixelBufferGetHeight(image)
        shown.canControl = true
        shown.windowID = windowID
        shown.windowTitle = title
        info = shown
        self.windowID = windowID
        contentFraction = CGSize(width: 1, height: 1)
        exactContentFraction = contentFraction
        contentOrigin = .zero
        awaitingFirstFrame = false
        state = .streaming
        receiver.showGalleryImage(image)
    }
}

extension RemoteDesktopReceiver {
    /// 画廊：把一张图当成解好的一帧整块画面，交给画布接上的显示回调。
    func showGalleryImage(_ image: CVPixelBuffer) {
        lock.lock()
        let handler = onImage
        lock.unlock()
        handler?(image, Self.wholeFrame(of: image))
    }

    /// 一张已经解好的整块画面，在显示回调眼里是什么样的一帧。
    fileprivate nonisolated static func wholeFrame(of image: CVPixelBuffer,
                                                   flags: RemoteDesktopFrame.Flags = [.keyframe]) -> RemoteDesktopFrame {
        RemoteDesktopFrame(flags: flags, codec: .hevc, sequence: 0, captureNanos: 0,
                           width: UInt16(clamping: CVPixelBufferGetWidth(image)),
                           height: UInt16(clamping: CVPixelBufferGetHeight(image)),
                           parameterSets: [], data: Data())
    }
}

// MARK: - 外部画面源

/// 画面与输入不走这个 App 自己的远程连接（Provider）。界面照旧只读 `RemoteDesktopSession`：起停、输入、暂停、
/// 粘贴由会话转给它，它把状态与解好的画面推回会话（`externalStateChanged`、`externalConfigured`、
/// `RemoteDesktopReceiver.showExternalImage`）。和上面的界面画廊一样不经 `RemoteMacClient`，
/// 所以这种会话的 `client` 只是个名字（`RemoteMacClient.standIn`）。
@MainActor
protocol RemoteDesktopExternalSource: AnyObject {
    /// 开始（或失败、结束后重新开始）供画面。
    func open(_ session: RemoteDesktopSession)
    func close()
    func send(_ input: RemoteDesktopInput)
    /// 画面没人看了（退到后台、窗口最小化）/ 又有人看了。
    func setPaused(_ paused: Bool)
    var acceptsPaste: Bool { get }
    /// 贴不过去的（它只收文字，来的是图片）抛一个带说明的错。
    func paste(_ content: RemoteDesktopPaste) throws
    /// 目标是触摸屏：点哪里就是哪里，手机的画布不用触控板式的指针。
    var prefersDirectTouch: Bool { get }
    /// 目标自己的指针已经画在画面里。界面这时不再显示本机的指针：两个指针大小、快慢都不一样，叠不到一起。
    var pictureCarriesPointer: Bool { get }
    /// 目标自己的实体键。Mac 的工具栏各画成一个按钮，iOS 排在悬浮的快捷操作面板里。
    var actions: [RemoteDesktopExternalAction] { get }
    /// 目标上要从屏幕边缘起手的系统手势（App 切换器、控制中心……）。只给 iOS：手指在那里起手会撞上本机自己的系统手势，
    /// Mac 上用鼠标拖没有这个问题。
    var gestures: [RemoteDesktopExternalAction] { get }
    func perform(_ action: RemoteDesktopExternalAction)
    /// 看画面的这台设备转成了横的 / 竖的，目标能转就跟着转。
    func follow(landscape: Bool)
}

nonisolated struct RemoteDesktopExternalAction: Identifiable, Equatable, Sendable {
    let id: String
    /// SF Symbol。
    let symbol: String
    let title: String
    /// 常要连着点几下的（音量、旋转）：点了之后面板不收起。
    var repeats = false
}

extension RemoteDesktopSession {
    var isExternal: Bool { external != nil }
    var prefersDirectTouch: Bool { external?.prefersDirectTouch ?? false }
    var pictureCarriesPointer: Bool { external?.pictureCarriesPointer ?? false }
    /// 此刻工具栏上该有的额外按钮；不能控制时一个也没有。
    var externalActions: [RemoteDesktopExternalAction] { canControl ? external?.actions ?? [] : [] }
    var externalGestures: [RemoteDesktopExternalAction] { canControl ? external?.gestures ?? [] : [] }
    /// 开流时要的最大像素与帧率，外部画面源照着向它那头要。
    var requestedPixels: (width: Int, height: Int) { (maxWidth, maxHeight) }
    var requestedFrameRate: Int? { maxFrameRate }

    func perform(_ action: RemoteDesktopExternalAction) {
        guard canControl else { return }
        external?.perform(action)
    }

    func followDevice(landscape: Bool) {
        external?.follow(landscape: landscape)
    }

    /// 外部画面源的状态变了。关掉之后迟到的不理。
    func externalStateChanged(_ new: State) {
        guard !isStopped, state != new else { return }
        awaitingFirstFrame = false
        state = new
    }

    /// 外部画面源报来画面的尺寸与能不能控制。`controlNote`：只能看时底部的那句说明。
    func externalConfigured(displaySize: CGSize, streamWidth: Int, streamHeight: Int, canControl: Bool,
                            controlNote: String?) {
        guard !isStopped else { return }
        var shown = info ?? RemoteDesktopInfo(requestID: UUID())
        shown.displayWidth = displaySize.width
        shown.displayHeight = displaySize.height
        shown.streamWidth = streamWidth
        shown.streamHeight = streamHeight
        shown.canControl = canControl
        shown.controlNote = controlNote
        guard info != shown else { return }
        info = shown
        syncUpscalerNominalSize()
    }

    /// 外部画面源量到的延迟与网络往返。没变就不写，免得读着它的界面白白重算。
    func externalMeasured(latency measured: RemoteDesktopLatency?, roundTripMillis: Int?) {
        guard !isStopped else { return }
        if latency != measured { latency = measured }
        if externalRoundTripMillis != roundTripMillis { externalRoundTripMillis = roundTripMillis }
    }

    /// 外部画面源走的路变了。
    func externalRouted(_ label: String?) {
        guard !isStopped, externalPathLabel != label else { return }
        externalPathLabel = label
    }

    func externalNote(_ text: String) {
        guard !isStopped else { return }
        onNote?(text)
    }
}

extension RemoteDesktopReceiver {
    /// 外部画面源解好的一帧：记读数，交给画布接上的显示回调。可以在任意线程调。
    nonisolated func showExternalImage(_ image: CVPixelBuffer, bytes: Int, decodeNanos: UInt64) {
        stats.record(bytes: bytes, decodeNanos: decodeNanos, failed: false)
        lock.lock()
        externalImage = image
        let handler = onImage
        lock.unlock()
        handler?(image, Self.wholeFrame(of: image))
    }

    nonisolated func forgetExternalImage() {
        lock.lock(); defer { lock.unlock() }
        externalImage = nil
    }
}
