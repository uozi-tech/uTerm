import CoreGraphics
import CoreVideo
import Foundation

/// 一条桌面流的发送端：采集 → 节拍（背压 / 丢帧）→ 编码 → 发送，以及确认、输入、光标。
///
/// 除了构造与 `start`，所有状态只在连接队列（`link.queue`）上读写：确认与输入从连接队列直接进来，
/// 不经主线程；采集帧、编码完成都先跳回这条队列再处理。编码本身在硬件上，不占这条队列。
nonisolated final class RemoteDesktopStreamer: @unchecked Sendable {
    /// 画面静止多久之后精修一次。
    static let refineDelayNanos: UInt64 = 300_000_000
    /// 公网/4G：上一次大变化（≥ `microChangeThreshold`）之后至少再等这么久才精修，免得在两次操作的停顿里塞大精修帧。
    /// 只看大变化：光标闪烁这类微帧大约每 0.5 秒一张，要是按「任何一帧之后静止 1.2 秒」算，闪着光标的画面永远等不到。
    static let internetRefineDelayNanos: UInt64 = 1_200_000_000
    /// 公网/中继收到键盘输入后抑制旁路精修的窗口（1.5 s）：打字思考间隙绝不插队大关键帧，停打后自动补清。
    static let internetTypingRefineHoldNanos: UInt64 = 1_500_000_000
    /// 键盘输入后判定小变化画面为「击键回显帧」的时间窗口（400 ms）。
    static let interactiveKeyEchoWindowNanos: UInt64 = 400_000_000
    /// 主流里精修（老手机）时，码率低于这个值不精修。实测（1856×1206 HEVC，见调研 §9）：1 Mbps 下精修帧约
    /// 330 KB，码控为还这笔账会连丢约 0.5 s 的帧——用户此时一动，第一下就卡半秒。
    /// 旁路精修不经主流码控、没有这笔账，只在拥塞控制已压到下限（链路真的很差）时才不发。
    static let refineMinBitrate = 4_000_000
    /// 光标位置的轮询间隔（只在变化时发）。
    static let cursorIntervalNanos: UInt64 = 16_000_000
    /// 剪贴板的轮询间隔：macOS 没有剪贴板变化通知，只能看 `changeCount`。读它只是一次进程间查询，很便宜。
    static let clipboardIntervalNanos: UInt64 = 500_000_000

    let link: RemoteLink
    let channel: UInt32
    let codec: RemoteVideoCodec
    /// 视频的像素尺寸与采集目标。只看一个窗口时原地换尺寸会改（`retarget`），只在 `link.queue` 上改。
    var width: Int
    var height: Int
    var display: RemoteDesktopDisplay
    let path: RemoteLinkPath
    /// 10-bit 主流 + 旁路精修（手机声明能解旁路帧、且是 HEVC 时）。否则 8-bit 主流、主流里精修。
    let sidecarRefine: Bool
    /// 协商是否启用了 HEVC 4:4:4 全色度能力（有旁路精修时：主流走低延迟 10-bit 4:2:0 压低解码延迟与帧体积，静止由旁路补 10-bit 4:4:4）。
    let chroma444: Bool
    var streamChroma444: Bool { chroma444 && !sidecarRefine }
    var stillChroma444: Bool { chroma444 && sidecarRefine }
    /// 协商后的最高帧率（默认 60；ProMotion 设备且硬件吞吐允许时可达 120）。
    let fullFrameRate: Int
    /// 4:4:4 主流最近一帧平均 QP 不高于此值、且采集无需 Lanczos 重缩时，静止画面已足够锐利，跳过旁路精修省掉第二套编码会话。
    static let chroma444SharpQP = 20
    /// 主流帧平均 QP 达到此阈值（或经 `RemoteStreamScale` 降过编码分辨率）时打上 `.lowQuality`，提示客户端跳过激进锐化与二值化轮廓重建，保护弱网小字可读性与细网格细节。
    static let lowQualityQPThreshold = 28
    /// 区分真实画面滚动/翻页与光标闪烁、状态栏微动的面积阈值（0.5% 屏幕面积）。
    static let microChangeThreshold = 0.005
    /// 真实滚动/大面积变化停下来多久后，即便仍有 `< 0.5%` 的光标/状态栏微帧在跳，也允许补一张旁路精修清掉运动高 QP 模糊。
    static let microStillRefineDelayNanos: UInt64 = 900_000_000
    /// 微动状态下两次旁路精修的最短冷却间隔，避免动画间隙或光标长闪时反复发大帧抢占中继通道。
    static let microStillRefineCooldownNanos: UInt64 = 3_000_000_000
    static func qualityFloor(chroma444: Bool) -> Int {
        chroma444 ? RemoteQualityCap.chroma444Floor : RemoteQualityCap.floor
    }
    let stats = RemoteDesktopStreamerStats()

    /// 公网直连时视频走的不可靠通道；nil = 视频是 `link` 上的普通消息。
    let video: (any RemoteVideoDatagramChannel)?
    /// 同上，给声音用：视频走数据报时声音也走。
    var datagramChannel: (any RemoteVideoDatagramChannel)? { video }
    let source: any RemoteDesktopFrameSource
    /// 主控端会把伸出窗口的菜单另画一层。
    let sendsPopups: Bool
    /// 读窗口原生全屏状态与红绿灯位置（辅助功能接口，慢，放后台队列）。
    /// 读窗口原生全屏状态与红绿灯位置（辅助功能接口，慢，放后台队列）。
    let windowChrome: (@Sendable () -> RemoteDesktopWindows.ChromeState?)?
    /// 读不到时隔多久再读、最多读几次（约一分钟；之后只在几何变化时再读）。
    static let buttonRetryMillis = 500
    static let buttonRetryLimit = 120
    let injector: (any RemoteDesktopInputSink)?
    let cursorLocation: (@Sendable () -> CGPoint?)?
    /// 供主控端独立键鼠（`ownsPointer == true`）轮询当前虚拟光标坐标，线程安全无锁争用。
    var currentVirtualPointer: CGPoint? { cursorLocation?() }
    /// 供主控端独立键鼠后台 AX 命中测试锚定屏外停泊窗口自身坐标的归一化指针（0…1）。
    var currentVirtualPointerNormalized: CGPoint? { injector?.virtualPointerNormalized }
    /// 有它才把 Mac 上新拷贝的文字回传手机：手机认得 `desktopClipboard`、且这条流能控制时才给。
    let clipboard: (any RemoteDesktopClipboardSource)?
    /// 对端是认得互传的 Mac 时：剪贴板换了内容就调（剪贴板队列上），文件或图片给内容，别的给 nil。
    let onShareClipboard: (@Sendable (RemoteShareContent?, _ changeCount: Int, RemoteShareOffer.Origin) -> Void)?
    /// 本机的拷贝已经由跨屏那一路推给对端了：这里就不再回传一遍。
    let isClipboardPushed: @Sendable () -> Bool
    private let onFirstInput: @Sendable () -> Void
    private let onSourceStopped: @Sendable (Error?) -> Void
    /// 人每输入一下就记一笔：程序的屏幕会话（computer use）据此让着人。
    let humanInput: RemoteHumanInputClock?

    // 以下只在 link.queue 上。
    var encoder: RemoteVideoEncoder?
    var pacer = RemoteDesktopPacer<RemoteCapturedFrame>()
    var rate: RemoteRateController
    var quality: RemoteQualityCap

    struct EncoderState {
        /// 4:4:4 模式下不写 `MaxAllowedFrameQP`，这里单独记最近一帧回报的真实平均 QP 供日志与精修判断。
        var lastObservedAverageQP: Int?
        /// 主流自上次全屏高画质帧 / 精修帧以来是否编出过 `QP > chroma444SharpQP` 的运动帧。
        var hasUnrefinedHighQP = false
        /// 告诉编码器的帧率跟着实际采集帧率走（见 `RemoteEncoderFrameRate`）。
        var frameRateEstimate = RemoteEncoderFrameRate()
        var frameRate = 0
        /// 喂给 VideoToolbox 码控桶的单调虚拟 PTS 与上次提交墙钟。
        var lastWallNanos: UInt64 = 0
        var lastPTSNanos: UInt64 = 0
        /// 最近两张采集帧隔了多久（源自己的节奏，跟送不送得出去无关），见 `maxEncoderStepNanos`。
        var captureIntervalNanos: UInt64 = 0
        /// VideoToolbox 连续码控丢帧计数与临时降帧回退截止时刻。
        var consecutiveDrops = 0
        var dropBackoffUntilNanos: UInt64 = 0
        /// 被编码器丢掉、还没补发过的那一张：画面随后静止就补发一次（见 `resendIfStill`）。
        var droppedCapture: UInt64?
        var forceKeyframe = true
        var forceLTRRefresh = false
        /// 上一个恢复帧（关键帧 / LTR 刷新帧）被编码器丢了：下一个恢复帧临时按码控目标编（见 `encode`）。
        var recoveryDropped = false
        /// 手机在等主流的恢复帧（报了丢帧 / 解坏 / 要关键帧），还没确认收到。这期间不精修。
        var awaitingRecovery = false
        /// 已发出、还没确认的主流恢复帧（关键帧 / LTR 刷新帧）。确认了就不再等恢复。
        var recoverySequences: Set<UInt32> = []
        /// 最近发出的一个主流关键帧有多大：还没精修过时拿它估一张精修多大。
        var lastKeyframeBytes = 0
        var diagnostics = RemoteEncoderDiagnostics()
        var lastDiagnosticsLog: UInt64 = 0
    }

    struct RefineState {
        /// 旁路精修的编码器（`sidecarRefine` 时才有）：第一次精修时建，闲久了放掉。
        var stillEncoder: RemoteVideoEncoder?
        /// 排着的「放掉旁路精修编码器」。每次精修后重排。
        var stillEncoderRelease: DispatchWorkItem?
        var lastRefineNanos: UInt64 = 0
        /// 微动旁路精修正在硬件编码期间记录的 `lastMajorCaptureNanos`（约 20 ms）。
        var stillEncodingMajorNanos: UInt64?
        var refined = true
        /// 当前整屏场景自上次 `>= 0.5%` 变化以来是否已经完成过至少一次静止精修。
        var refinedScene = false
        /// 动态 `4:2:0 主流 + 4:4:4 静止精修` 模式下，当前静止场景是否已补上 `4:4:4` 全色度精修帧。
        var refinedChroma444 = false
        /// 正在后台异步拉取静止精修源图（如 `SCScreenshotManager` 单拍 `BGRA → xf44`）。
        var fetchInFlight = false
        /// 已发出、还没确认的精修帧（不进码控与往返读数）。
        var sequences: Set<UInt32> = []
        /// 旁路精修各档画质最近一次编出来多大（画质 → 字节）。
        var bytesByQuality: [Double: Int] = [:]
        /// 主流里精修（老手机）最近一次编出来多大。
        var inStreamBytes: Int?
        var retries = 0
    }

    struct PacingState {
        /// 无数据报节奏（公网中继 TCP）下的近 1 秒发送字节滑窗（10 × 100 ms）与下行往返抖动估计。
        var sentByteBuckets = [UInt64](repeating: 0, count: 10)
        var sentByteSlot: UInt64 = 0
        var lastMainAckLatency: UInt64?
        var mainAckLatencyDrop: Double = 0
        var mainAckCount = 0
        /// 公网无数据报中继的空载天花板与拥塞慢衰减状态，以及管道繁忙期实测送达速率均值。
        var unpacedCeiling = RemoteUnpacedRelayCeiling()
        var activeFlowRateEMA: Double = 0
        /// 公网无数据报中继自上一帧确认以来是否发生过真实背压。
        var unpacedBackpressuredSinceLastAck = false
        /// UDP 控制快道与可靠通道双路确认的最近序号环形去重表。
        var seenAckRing = [UInt32](repeating: 0, count: 128)
        var seenAckWrite = 0
        var seenAckSet: Set<UInt32> = []
        var linkState: RemoteLinkState?
        /// 码控上一次定的码率（不扣纠错、不看节奏），用来判断这次是不是在往下调。
        var appliedRate = 0
        /// 这条链路现在的纠错强度（见 `RemoteLossPolicy`）。
        var fecGroupSize = 0
        /// 码控日志：上一次打印时的读数。
        var lastRateLog: (nanos: UInt64, stats: RemoteDesktopStreamerStats.Snapshot)?
    }

    struct ScaleState {
        /// 窄链路降分辨率：主流按几分之一的尺寸编（见 `RemoteStreamScalePolicy`）。
        var selector = RemoteStreamScaleSelector()
        /// 内网上瓶颈常是编码器：跟不上时同样走降档（见 `updateLocalStreamScale`）。
        var encoderThroughput = RemoteEncoderThroughput()
        /// 最近的采集 / 送出帧数（每份链路状态记一次），判断主流是不是在挨饿。
        var frameCountSamples: [(nanos: UInt64, captured: Int, sent: Int)] = []
        var scaler: RemoteFastFrameScaler?
        var scalerFormat: OSType = 0
        /// 选好了、还没换成的档：在途还积着帧时先不换（见 `applyPendingScale`）。
        var pending: (scale: RemoteStreamScale, from: RemoteStreamScale)?
        /// 换尺寸时还没确认完的帧来自旧编码器：序号小于它的确认不传令牌。
        var ltrSequenceFloor: UInt32 = 0
    }

    enum RetargetHold {
        /// 窗口还没调成主控端要的大小（锁屏时调不动，等解锁再调，见 `holdUntilWindowFits`）：一张都不送，没有时限。
        case awaitingFit
        /// 正在改窗口大小：采集还是旧的那套，出来的是把新窗口缩在旧画面里的过渡帧。
        case resizing
        /// 采集和编码器已经换成新尺寸：等第一张新尺寸的画面。
        case awaitingFrame
    }

    struct WindowChromeState {
        /// 归一化坐标对应的范围（全局坐标）。整块显示器时不变；只看一个窗口时由画面来源报上来。
        var targetBounds: CGRect
        /// 只看一个窗口时最近告诉主控端的那份几何。
        var sentGeometry: RemoteDesktopFrameGeometry?
        var pendingGeometry: RemoteDesktopFrameGeometry?
        var knownButtons: [CGRect]?
        /// 经辅助功能读到的窗口原生全屏态（nil = 尚未读到或无权限，退回几何 `fillsScreen` 判定）。
        var knownAXFullScreen: Bool?
        var isReadingChrome = false
        var needsChromeRefresh = false
        var chromeRetries = 0
        var retargetHold: RetargetHold?
        var retargetHoldGeneration = 0
    }

    struct RDMAStreamState {
        var inFlight = false
        /// 在途那一次 RDMA 发送的编号：拆除后晚到的完成回调认得出不是现在这一次。
        var sendToken: UInt64 = 0
        var pendingFrame: RemoteCapturedFrame?
        var sequence: UInt32 = 0
        /// 有采集帧没经 RDMA 送到：对端 RDMA 画面里那几块已经旧了，下一张 RDMA 帧按整帧发。
        var needsFullFrame = false
        /// 最近送出的一帧是不是经 RDMA 无损直传的。
        var lastFrameViaRDMA = false
    }

    static let sentBucketCount = 10
    static let sentBucketNanos: UInt64 = 100_000_000
    /// 冻结最多这么久。窗口改不动、采集迟迟不出新尺寸的帧时到点放开，画面接着走。
    static let retargetHoldLimitMillis = 2500

    var encoderState = EncoderState()
    var refineState = RefineState()
    var pacingState = PacingState()
    var scaleState = ScaleState()
    var windowChromeState: WindowChromeState
    var rdmaState = RDMAStreamState()

    var isLive = false
    var isStopped = false
    /// 手机在后台（`desktopPause`）：照常采集（留着最新一张），但不编码、不发帧、不发光标。
    var isPaused = false
    var lastFrame: RemoteCapturedFrame?
    var lastCaptureNanos: UInt64 = 0
    /// 最近一次 `change >= microChangeThreshold`（或首帧/换区域）的时刻。
    var lastMajorCaptureNanos: UInt64 = 0
    /// 最近一次实质性画面运动（`change >= 2%`，不含冷启动首帧 `change == nil`）的时刻。
    var lastSubstantialMotionNanos: UInt64 = 0
    /// 采集回调里量画面变化（诊断用）。采集回调是串行的。
    private let changeProbe = RemoteFrameChangeProbe()
    /// 可靠通道按序到达的输入计数与已注入的最新输入序号。
    private var tcpInputSequence: UInt32 = 0
    private var latestAppliedInputSequence: UInt32 = 0
    private var latestAppliedDiscreteSequence: UInt32 = 0
    private var rdmaInputDedup = RemoteRDMAInputDeduplicator()
    private var lastUserInputNanos: UInt64 = 0
    var lastKeyboardInputNanos: UInt64 = 0
    /// 视频延迟分段（见 `RemoteLatencyBreakdown`）。
    var latency = RemoteLatencyBreakdown()
    private var pasteAssembler = RemoteDesktopPasteAssembler()
    /// 手机传来的文件（视频）边收边写到这里；流结束时没收完的那个随它一起扔掉。
    private let pastedFiles: RemotePastedFileReceiving = RemotePastedFileReceiver()
    var flushScheduled = false
    private var sawInput = false
    var cursorTimer: DispatchSourceTimer?
    var lastCursor: RemoteDesktopCursor?
    var clipboardTimer: DispatchSourceTimer?
    let clipboardQueue = DispatchQueue(label: "com.uozi.uTerm.remote.clipboard", qos: .utility)
    let clipboardState = RemoteClipboardWatchState()
    /// 拖放剪贴板看过的版本号。只在 `clipboardQueue` 上碰。
    var seenDragChange = 0
    /// 剪贴板 / 拖放剪贴板换了版本号却是空的，从什么时候起（见 `isBeingWritten`）。只在 `clipboardQueue` 上碰。
    var emptyClipboard: (change: Int, at: ContinuousClock.Instant)?
    /// 上一眼时剪贴板归跨屏那一路管。
    var clipboardWasPushed = false
    var emptyDrag: (change: Int, at: ContinuousClock.Instant)?
    /// 手机开流时要了画面往返读数：随码控日志每 2 s 发一条 `desktopLatency`。
    let sendsLatency: Bool
    /// 建出来的时刻与第一帧发没发（日志：开流到第一帧要多久）。
    let createdNanos = DispatchTime.now().uptimeNanoseconds
    var sentFirstFrame = false
    /// 开流后各步的时刻，第一帧发出时写进日志。只在连接队列上碰。
    var openTiming = RemoteDesktopOpenTiming()
    /// 雷电 RDMA 零编码发送通道。
    private let rdma: RemoteRDMASenderBox?
    var rdmaSender: RemoteRDMASenderChannel? { rdma?.current }

    init(link: RemoteLink, channel: UInt32, codec: RemoteVideoCodec, width: Int, height: Int,
         display: RemoteDesktopDisplay, sidecarRefine: Bool = false, chroma444: Bool = false,
         fullFrameRate: Int = 60, sendsLatency: Bool = false,
         path: RemoteLinkPath = .localNetwork,
         video: (any RemoteVideoDatagramChannel)? = nil,
         rdma: RemoteRDMASenderBox? = nil,
         source: any RemoteDesktopFrameSource,
         injector: (any RemoteDesktopInputSink)?, cursorLocation: (@Sendable () -> CGPoint?)?,
         clipboard: (any RemoteDesktopClipboardSource)? = nil,
         onShareClipboard: (@Sendable (RemoteShareContent?, _ changeCount: Int, RemoteShareOffer.Origin) -> Void)? = nil,
         isClipboardPushed: @escaping @Sendable () -> Bool = { false },
         humanInput: RemoteHumanInputClock? = nil, sendsPopups: Bool = false,
         windowChrome: (@Sendable () -> RemoteDesktopWindows.ChromeState?)? = nil,
         onFirstInput: @escaping @Sendable () -> Void, onSourceStopped: @escaping @Sendable (Error?) -> Void) {
        self.link = link
        self.channel = channel
        self.codec = codec
        self.width = width
        self.height = height
        self.display = display
        self.path = path
        windowChromeState = WindowChromeState(targetBounds: display.bounds)
        self.sidecarRefine = sidecarRefine
        self.chroma444 = chroma444
        self.fullFrameRate = max(30, fullFrameRate)
        self.sendsLatency = sendsLatency
        self.video = video
        self.rdma = rdma
        self.source = source
        self.sendsPopups = sendsPopups
        self.windowChrome = display.windowID != nil ? windowChrome : nil
        self.injector = injector
        self.cursorLocation = cursorLocation
        self.clipboard = clipboard
        self.onShareClipboard = onShareClipboard
        self.isClipboardPushed = isClipboardPushed
        self.onFirstInput = onFirstInput
        self.onSourceStopped = onSourceStopped
        self.humanInput = humanInput
        let now = DispatchTime.now().uptimeNanoseconds
        let initialRelayRTT: UInt64? = (video == nil && path.isInternet)
            ? link.linkFlowState?.roundTripNanos
            : nil
        rate = RemoteRateController(width: width, height: height, path: path, paced: video != nil,
                                    fullFrameRate: self.fullFrameRate, initialRTTNanos: initialRelayRTT, now: now)
        // 公网蜂窝/中继上限 60fps（单帧硬编 6–11ms < 16.6ms），编码并发槽锁为 1：保证第 1 帧编完量出真实字节与管道水位后才决定要不要编第 2 帧，杜绝双帧并编把两张上百 KB 动画帧同时塞进窄管道。
        pacer.maxEncoderInflight = path.isInternet ? 1 : RemoteDesktopPacer<RemoteCapturedFrame>.hardwareEncoderQueueLimit
        quality = RemoteQualityCap(now: now, floor: Self.qualityFloor(chroma444: chroma444 && !sidecarRefine))
        updateInflightLimits()
    }

    /// 建编码器、开采集。采集出的帧在 `activate` 之前只留最新一张，不编码不发送。
    func start() async throws {
        let encoder = try RemoteVideoEncoder(codec: codec, width: width, height: height, bitrate: rate.bitrate,
                                             frameRate: rate.frameRate, tenBit: sidecarRefine, chroma444: streamChroma444,
                                             ltr: video != nil)
        if encoder.isLowLatency, !encoder.chroma444 { encoder.setMaxQP(quality.maxQP) }
        // 旁路精修的编码器不在这里建：第一次精修时才建，闲 `stillEncoderIdleNanos` 就放掉（见 `stillEncoderForUse`）。
        // 异步挂上即可：`activate` 排在它后面，之前采到的帧只留着不编。
        let encoderReadyNanos = DispatchTime.now().uptimeNanoseconds
        link.queue.async {
            self.encoder = encoder
            self.openTiming.mark("编码器", at: encoderReadyNanos)
        }
        pacingState.appliedRate = rate.bitrate
        encoderState.frameRate = rate.frameRate
        stats.setBitrate(rate.bitrate)
        if display.windowID != nil {
            source.observeGeometry { [weak self] geometry in
                guard let self else { return }
                self.link.queue.async { self.geometryChanged(geometry) }
            }
            if sendsPopups {
                source.observePopups { [weak self] overlay in
                    // 压缩在截图那头的线程上做，不占连接队列。
                    let payload = overlay.encoded()
                    guard let self else { return }
                    self.link.queue.async { self.popupsChanged(overlay, payload: payload) }
                }
            }
        }
        try await source.start(
            onFrame: { [weak self] image, nanos in
                guard let self else { return }
                let region = RemoteFrameRegionTag.region(of: image)
                // RDMA 零编码热路径跳过 CPU 锁 59 MB IOSurface 扫缓存行的 changeProbe，节省 ~0.5–1.5 ms/帧。
                let skipProbe = region == nil && self.rdma?.current?.canSend(pixelBuffer: image) == true
                let frame = RemoteCapturedFrame(image: image, captureNanos: nanos,
                                                change: skipProbe ? nil : self.changeProbe.measure(image),
                                                region: region,
                                                dirtyRects: RemoteFrameDirtyRectsTag.rects(of: image))
                self.link.queue.async { self.captured(frame) }
            },
            onStop: { [weak self] error in
                guard let self else { return }
                self.link.queue.async {
                    guard !self.isStopped else { return }
                    self.onSourceStopped(error)
                }
            })
        let captureStartedNanos = DispatchTime.now().uptimeNanoseconds
        link.queue.async { self.openTiming.mark("采集启动", at: captureStartedNanos) }
    }

    /// 在连接队列上发出「开流成功」并开始推流：保证手机先收到 `desktopStarted` 再收到第一帧。
    func activate(started: RemoteMessage) {
        link.queue.async { [self] in
            guard !self.isStopped else { return }
            self.link.sendOnQueue(started)
            self.link.setFlowDrainHandler(channel: self.channel) { [weak self] in self?.pump() }
            self.video?.setVideoDrainHandler { [weak self] in self?.pump() }
            self.video?.startVideoSending(channel: self.channel, callbackQueue: self.link.queue,
                                          onLinkState: { [weak self] in self?.linkChanged($0) },
                                          onExpired: { [weak self] in self?.framesLost($0) })
            self.video?.setDesktopControlHandlers(
                onAck: { [weak self] ack in self?.acknowledged(ack) },
                onPointerMove: { [weak self] sequence, barrier, x, y in
                    self?.fastPointerMoved(sequence: sequence, barrierSequence: barrier, x: x, y: y)
                },
                onDiscreteInputs: { [weak self] inputs in
                    self?.fastDiscreteInputsReceived(inputs)
                }
            )
            self.isLive = true
            self.openTiming.mark("开始推流")
            self.refreshWindowChrome()
            self.sendGeometryIfNeeded()
            self.startCursorTimer()
            if let frame = self.lastFrame {
                self.offer(frame)
                // 开流时屏幕往往是静止的：这张之后可能再没有新帧来触发精修，自己约一次。
                self.scheduleRefineCheck()
            }
        }
    }

    func stop() {
        link.queue.async {
            self.isStopped = true
            self.isLive = false
            self.rdmaState.inFlight = false
            self.rdmaState.sendToken &+= 1
            self.rdmaState.pendingFrame = nil
            self.rdmaSender?.resetChannel(self.channel)
            self.link.setFlowDrainHandler(channel: self.channel, nil)
            self.video?.stopVideoSending()
            self.injector?.releaseButtons()
            self.cursorTimer?.cancel()
            self.cursorTimer = nil
            self.clipboardTimer?.cancel()
            self.clipboardTimer = nil
            self.encoder = nil
            self.refineState.stillEncoder = nil
            self.refineState.stillEncoderRelease?.cancel()
            self.refineState.stillEncoderRelease = nil
            self.refineState.fetchInFlight = false
            self.lastFrame = nil
            _ = self.pacer.takePending()
        }
        source.stop()
    }

    // MARK: - 连接队列上的入口

    /// 确认 / 输入 / 关键帧请求。
    func handle(_ message: RemoteMessage) {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !isStopped else { return }
        switch message.kind {
        case .desktopAck:
            guard let ack = try? RemoteDesktopAck(decoding: message.payload) else { return }
            acknowledged(ack)
        case .desktopInput:
            guard let input = try? RemoteDesktopInput(decoding: message.payload), let injector else { return }
            tcpInputSequence &+= 1
            let isMove: Bool
            if case .move = input { isMove = true } else { isMove = false }
            if !isMove, Int32(bitPattern: tcpInputSequence &- latestAppliedDiscreteSequence) > 0 {
                latestAppliedDiscreteSequence = tcpInputSequence
            }
            guard rdmaInputDedup.shouldApplyTCP(sequence: tcpInputSequence) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if isMove, Int32(bitPattern: tcpInputSequence &- latestAppliedInputSequence) <= 0 {
                return
            }
            if Int32(bitPattern: tcpInputSequence &- latestAppliedInputSequence) > 0 {
                latestAppliedInputSequence = tcpInputSequence
            }
            registerUserInput(now: now, isKeyboard: Self.isKeyboardInput(input))
            if case .scroll = input {
                boostEncoderFrameRateForMotion(now: now)
            }
            injector.inject(input)
        case .desktopPaste:
            guard let content = try? RemoteDesktopPaste(decoding: message.payload), let injector else { return }
            humanInput?.touch()
            pasteWithoutEcho(injector) { $0.paste(content) }
        case .desktopPasteChunk:
            // 只能看时不攒：这些内容不会被用到，不能白占内存。
            guard let injector, let chunk = try? RemoteDesktopPasteChunk(decoding: message.payload),
                  let content = pasteAssembler.receive(chunk) else { return }
            pasteWithoutEcho(injector) { $0.paste(content) }
        case .desktopPasteFile:
            // 同上：只能看时不收，不白占磁盘。
            guard let injector, let chunk = try? RemoteDesktopPasteFileChunk(decoding: message.payload),
                  let url = pastedFiles.receive(chunk) else { return }
            pasteWithoutEcho(injector) { $0.pasteFile(at: url) }
        case .desktopKeyframe:
            encoderState.forceKeyframe = true
            encoderState.awaitingRecovery = true
            // 屏幕静止时不会有新帧来触发编码：把最后一帧重编成关键帧。
            if let lastFrame, pacer.pending == nil { offer(lastFrame) }
        case .desktopVideoLost:
            guard let lost = try? RemoteDesktopVideoLost(decoding: message.payload) else { return }
            // 手机说放弃了，就算编码序号已经被别的途径释放过（空列表），也要恢复：它在等。
            video?.videoLost(lost.videoSequences) { [weak self] in self?.framesLost($0, recoverEvenIfEmpty: true) }
        case .desktopPause:
            guard let request = try? RemoteJSON.decode(RemoteDesktopPauseRequest.self, from: message.payload) else { return }
            setPaused(request.paused)
        case .desktopRegion:
            // 主控端放大 / 拖动 / 缩回去了：交给来源决定取哪一块。画面换成另一块，之前的静止精修不算数了。
            guard let request = try? RemoteJSON.decode(RemoteDesktopRegionRequest.self, from: message.payload) else { return }
            lastMajorCaptureNanos = DispatchTime.now().uptimeNanoseconds
            refineState.stillEncodingMajorNanos = nil
            refineState.refinedScene = false
            refineState.refinedChroma444 = false
            source.setRegion(request.visible)
        default:
            break
        }
    }

    /// 经雷电 RDMA QP0 直达的输入事件（在 `link.queue` 上调用）：微秒级直接注入，避免 Wi-Fi TCP 抖动。
    /// TCP 兜底副本随后到达时由 `rdmaInputDedup` 与 `latestAppliedInputSequence` 自动去重，兼具微秒延迟与 100% 不丢按键/点击。
    func handleRDMAInput(sequence: UInt32, payload: Data) {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !isStopped, let injector, let input = try? RemoteDesktopInput(decoding: payload) else { return }
        if case .move = input {
            guard Int32(bitPattern: sequence &- latestAppliedInputSequence) > 0 else { return }
            latestAppliedInputSequence = sequence
            registerUserInput(now: DispatchTime.now().uptimeNanoseconds)
            injector.inject(input)
            return
        }
        guard rdmaInputDedup.shouldApplyRDMA(sequence: sequence, latestTCP: tcpInputSequence) else { return }
        if Int32(bitPattern: sequence &- latestAppliedDiscreteSequence) > 0 {
            latestAppliedDiscreteSequence = sequence
        }
        if Int32(bitPattern: sequence &- latestAppliedInputSequence) > 0 {
            latestAppliedInputSequence = sequence
        }
        let now = DispatchTime.now().uptimeNanoseconds
        registerUserInput(now: now, isKeyboard: Self.isKeyboardInput(input))
        if case .scroll = input {
            boostEncoderFrameRateForMotion(now: now)
        }
        injector.inject(input)
    }

    /// 经直连 UDP `.desktopControl` 到达的离散输入快道（带 1–3 条滚动冗余与严格因果屏障）：
    /// 绕开 KCP 重传与旁路精修排队，仅当前序离散输入均已按序落地时才提前注入，杜绝任何乱序打字；后到 KCP 副本由 `rdmaInputDedup` 幂等去重。
    private func fastDiscreteInputsReceived(_ inputs: [RemoteDesktopControlDatagram.FastDiscreteInput]) {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !isStopped, let injector else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        for item in inputs {
            // 严格因果屏障：前序离散输入尚未落地时绝不抢跑，避免丢前一个包导致后一键先打出来。
            guard item.barrierSequence == 0
                || Int32(bitPattern: item.barrierSequence &- latestAppliedDiscreteSequence) <= 0 else { continue }
            guard let input = try? RemoteDesktopInput(decoding: item.payload) else { continue }
            guard rdmaInputDedup.shouldApplyRDMA(sequence: item.sequence, latestTCP: tcpInputSequence) else { continue }
            if Int32(bitPattern: item.sequence &- latestAppliedDiscreteSequence) > 0 {
                latestAppliedDiscreteSequence = item.sequence
            }
            if Int32(bitPattern: item.sequence &- latestAppliedInputSequence) > 0 {
                latestAppliedInputSequence = item.sequence
            }
            registerUserInput(now: now, isKeyboard: Self.isKeyboardInput(input))
            if case .scroll = input {
                boostEncoderFrameRateForMotion(now: now)
            }
            injector.inject(input)
        }
    }

    private static func isKeyboardInput(_ input: RemoteDesktopInput) -> Bool {
        switch input {
        case .key, .text: return true
        default: return false
        }
    }

    private func registerUserInput(now: UInt64, isKeyboard: Bool = false) {
        lastUserInputNanos = now
        if isKeyboard { lastKeyboardInputNanos = now }
        humanInput?.touch()
        source.noteUserInput()
        if !sawInput {
            sawInput = true
            // 剪贴板的起点取在注入第一下之前：这一下本身可能就是 ⌘C。
            startClipboardWatch()
            onFirstInput()
        }
    }

    private func fastPointerMoved(sequence: UInt32, barrierSequence: UInt32, x: Float, y: Float) {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !isStopped, let injector else { return }
        let appliedBarrier = Int32(bitPattern: latestAppliedDiscreteSequence &- tcpInputSequence) > 0
            ? latestAppliedDiscreteSequence : tcpInputSequence
        guard sequence > 0,
              Int32(bitPattern: appliedBarrier &- barrierSequence) >= 0,
              Int32(bitPattern: sequence &- latestAppliedInputSequence) > 0 else { return }
        latestAppliedInputSequence = sequence
        registerUserInput(now: DispatchTime.now().uptimeNanoseconds)
        injector.inject(.move(x: x, y: y))
    }

    func captured(_ frame: RemoteCapturedFrame) {
        guard !isStopped else { return }
        if !sentFirstFrame { openTiming.mark("首张画面") }
        if let hold = windowChromeState.retargetHold {
            // 换尺寸途中的画面一张都不送（见 `holdForRetarget`）：过渡帧丢掉，等到第一张新尺寸的再接着走。
            guard hold == .awaitingFrame, CVPixelBufferGetWidth(frame.image) == width,
                  CVPixelBufferGetHeight(frame.image) == height else {
                rdmaState.needsFullFrame = true
                return
            }
            releaseRetargetHold()
        }
        encoderState.diagnostics.recordCapture(change: frame.change)
        let nowCapture = DispatchTime.now().uptimeNanoseconds
        logDiagnosticsIfDue(now: nowCapture)
        // 窄链路降分辨率（2/3 或 1/2）期间，整屏刚由旁路精修恢复了 100% 原生清晰度（`refinedScene == true`）：
        // 若此刻仅有 `< 0.2%` 的菜单栏时钟/光标微闪，直接送出半分辨率主流帧不仅会把整屏锐利文字冲回半分辨率糊态，还会每秒连发 100+ KB 旁路关键帧占满 4G 管道导致下次动画起步爆排；
        // 在 8 秒静默期内忽略这类微噪点，一旦出现打字/滚动/动画（`>= 0.2%`）立即零延迟放行。
        if refineState.refinedScene, scaleState.selector.current != .full, let c = frame.change, c < 0.002,
           !encoderState.forceKeyframe, !encoderState.forceLTRRefresh, !encoderState.awaitingRecovery,
           nowCapture &- refineState.lastRefineNanos < 8_000_000_000 {
            rdmaState.needsFullFrame = true
            return
        }
        // 直连 UDP 上旁路精修经 KCP 传输（约 80–300 ms），若期间出现 `< 0.2%` 的纯光标闪烁且无用户输入，
        // 暂缓 400 ms 内发出以免 1 KB UDP 光标帧超车到达导致接收端因序号更新丢弃整张精修帧；真实按键/运动立即零延迟放行。
        let recentInputCheck = lastUserInputNanos > 0 && nowCapture &- lastUserInputNanos <= 600_000_000
        if video != nil, sidecarRefine, !refineState.sequences.isEmpty, !recentInputCheck,
           let c = frame.change, c < 0.002,
           !encoderState.forceKeyframe, !encoderState.forceLTRRefresh, !encoderState.awaitingRecovery,
           nowCapture &- refineState.lastRefineNanos < 400_000_000 {
            rdmaState.needsFullFrame = true
            return
        }
        lastFrame = frame
        let previousCaptureNanos = lastCaptureNanos
        lastCaptureNanos = DispatchTime.now().uptimeNanoseconds
        encoderState.captureIntervalNanos = previousCaptureNanos > 0 ? lastCaptureNanos &- previousCaptureNanos : 0
        let rapidCapture = previousCaptureNanos > 0 && lastCaptureNanos &- previousCaptureNanos <= 55_000_000
        let changeAmount = frame.change ?? 0
        let isMajorChange = frame.change == nil || changeAmount >= Self.microChangeThreshold
        let recentInput = lastUserInputNanos > 0 && lastCaptureNanos &- lastUserInputNanos <= 600_000_000
        if isMajorChange {
            lastMajorCaptureNanos = lastCaptureNanos
            refineState.stillEncodingMajorNanos = nil
            refineState.refinedScene = false
            refineState.refinedChroma444 = false
        } else if changeAmount >= 0.0015 || recentInput {
            refineState.refinedChroma444 = false
        }
        if changeAmount >= 0.02 {
            lastSubstantialMotionNanos = lastCaptureNanos
        }
        if changeAmount >= 0.004 || (rapidCapture && changeAmount >= 0.002) {
            boostEncoderFrameRateForMotion(now: lastCaptureNanos)
            // 公网窄链路上从静止低 QP（如上限 24）切入连续动画或滚动时，必须在第 1 帧送编码前当场放开 QP 上限，杜绝编出 180 KB 巨帧。
            if path.isInternet, encoder?.isLowLatency == true, encoder?.chroma444 != true,
               changeAmount >= 0.015 || (rapidCapture && changeAmount >= 0.005),
               quality.releaseForMotion(now: lastCaptureNanos) {
                encoder?.setMaxQP(quality.maxQP)
            }
        } else {
            updateEncoderFrameRate(now: lastCaptureNanos)
        }
        refineState.refined = false
        refineState.retries = 0
        stats.recordCapture()
        latency.recordCaptureDelivery(DispatchTime.now().uptimeNanoseconds &- frame.captureNanos)
        guard isLive, !isPaused else {
            rdmaState.needsFullFrame = true
            return
        }
        offer(frame)
        scheduleRefineCheck()
        if isMajorChange { scheduleMicroStillRefineCheck() }
    }

    func syncTransportBacklog() {
        if let video {
            pacer.transportBacklogged = video.isVideoSendBacklogged
        } else {
            pacer.transportBacklogged = link.isFlowBacklogged(on: channel, strictInternet: path.isInternet)
        }
    }

    /// RDMA 数据面在开流后异步连通时调用：通知采集源原地切换为原生 4 BPP（`l10r`/`32BGRA`）零编码模式，
    /// 避免首连 80–250 ms 窗口内开流后整场被锁死在 HEVC 4:2:0。
    func rdmaDidActivate() {
        link.queue.async { [self] in
            guard !self.isStopped else { return }
            self.source.enableRawRDMA()
        }
    }

    /// RDMA 数据面中途拆除时调用：立即清掉 RDMA 在途状态，强制补发一帧 HEVC 关键帧实现无感热回退。
    /// 采集源同时切回编码用的格式与帧率：拆了之后还按 4 BPP、不限帧率采，HEVC 白吃几百 MB 表面和满刷新率的 CPU。
    func rdmaDidTeardown() {
        link.queue.async { [self] in
            guard !self.isStopped else { return }
            self.source.disableRawRDMA()
            self.rdmaState.inFlight = false
            self.rdmaState.sendToken &+= 1
            self.rdmaState.pendingFrame = nil
            self.rdmaState.needsFullFrame = true
            self.rdmaState.lastFrameViaRDMA = false
            self.encoderState.forceKeyframe = true
            self.encoderState.awaitingRecovery = true
            if self.isLive, !self.isPaused, let frame = self.lastFrame {
                self.offer(frame)
            }
        }
    }

    func offer(_ frame: RemoteCapturedFrame) {
        // 暂停期间所有「补一帧」的入口（关键帧请求、丢帧恢复、码控重送）都落到这里：一律不编，恢复时统一补关键帧。
        // 换尺寸途中也不编：手里留着的是旧尺寸的画面，放开时第一张就是新尺寸的关键帧。
        guard !isPaused, windowChromeState.retargetHold == nil else {
            rdmaState.needsFullFrame = true
            return
        }
        if let rdmaSender, frame.region == nil, rdmaSender.canSend(pixelBuffer: frame.image) {
            if rdmaState.inFlight {
                // 只留最新一张，但被它替掉的那张变过的地方也要带上：那块在新帧里可能没变，对端却还是更早的画面，
                // 屏幕一静止就再也没有帧来补（没有 Metal 差分、或跳过差分时）。
                rdmaState.pendingFrame = Self.coalesced(rdmaState.pendingFrame, with: frame)
                return
            }
            sendViaRDMA(frame, sender: rdmaSender)
            return
        }
        rdmaState.needsFullFrame = true
        rdmaState.lastFrameViaRDMA = false
        syncTransportBacklog()
        let now = DispatchTime.now().uptimeNanoseconds
        updateLocalStreamScale(frame, now: now)
        let echoFastTrack = isInteractiveKeyEcho(frame, now: now)
        let (submit, congested) = pacer.offer(frame, now: now, interactiveEcho: echoFastTrack)
        if video == nil, path.isInternet,
           pacer.transportBacklogged
            || (congested && pacer.inflightBytes >= pacer.maxInflightBytes
                && recentSentBitrate(now: now) >= Double(rate.bitrate) * 0.35) {
            pacingState.unpacedBackpressuredSinceLastAck = true
        }
        // 在途满了被替掉只记数，不降码率：往返比帧间隔长也会这样，带宽真不够时延迟会涨，由 `rate` 看延迟判。
        if congested {
            stats.recordDrop()
            updateUnpacedStreamScale(now: now)
            applyPendingScale()
        }
        if let (sequence, frame) = submit {
            encode(sequence, frame, refine: false)
        }
        pump()
    }

    /// 在途时又来一张：留新的那张，脏区取两张的并集（任一张是整帧就按整帧）。
    static func coalesced(_ older: RemoteCapturedFrame?, with newer: RemoteCapturedFrame) -> RemoteCapturedFrame {
        guard let older else { return newer }
        var merged = newer
        if let olderRects = older.dirtyRects, let newerRects = newer.dirtyRects {
            let union = olderRects + newerRects
            // 矩形太多时 RDMA 那头按条带算掩码也是整帧，直接整帧发。
            merged.dirtyRects = union.count <= Self.maxCoalescedDirtyRects ? union : nil
        } else {
            merged.dirtyRects = nil
        }
        return merged
    }

    static let maxCoalescedDirtyRects = 64

    private func sendViaRDMA(_ frame: RemoteCapturedFrame, sender: RemoteRDMASenderChannel) {
        rdmaState.inFlight = true
        rdmaState.sendToken &+= 1
        let token = rdmaState.sendToken
        rdmaState.sequence &+= 1
        let sequence = rdmaState.sequence
        let channel = self.channel
        let link = self.link
        let forceFull = rdmaState.needsFullFrame
        let dirtyRects = forceFull ? nil : frame.dirtyRects
        rdmaState.needsFullFrame = false
        sender.sendFrame(channel: channel, sequence: sequence, image: frame.image,
                         dirtyRects: dirtyRects, forceFullFrame: forceFull,
                         captureNanos: frame.captureNanos, link: link) { [weak self] result in
            guard let self else { return }
            self.link.queue.async {
                // 拆除、停流之后晚到的完成回调：在途状态已经清过，可能已经换了新通道在发，别去动它。
                guard token == self.rdmaState.sendToken else { return }
                self.rdmaState.inFlight = false
                guard !self.isStopped else { return }
                switch result {
                case .success(let sent):
                    let now = DispatchTime.now().uptimeNanoseconds
                    if !self.sentFirstFrame {
                        self.sentFirstFrame = true
                        AppLogger.notice("远程桌面：首帧经雷电 RDMA 零编码发出（开流后 \((now &- self.createdNanos) / 1_000_000) ms，"
                                         + "\(sent.transferredBytes / 1024) KB，对端收齐 \(sent.rxMicros) µs；"
                                         + "\(self.openTiming.summary)）",
                                         category: RemoteLog.category)
                    }
                    self.refineState.refined = true
                    self.rdmaState.lastFrameViaRDMA = true
                    if sent.transferredBytes > 0 {
                        self.stats.recordFrame(bytes: sent.transferredBytes, encodeNanos: 0, keyframe: false, refine: false)
                        self.stats.recordAck(latencyNanos: now &- frame.captureNanos, decodeMicros: sent.rxMicros)
                        self.logRateIfDue(now: now)
                    }
                    if let next = self.rdmaState.pendingFrame {
                        self.rdmaState.pendingFrame = nil
                        self.offer(next)
                    }
                case .failure:
                    // RDMA 失败：无缝热回退至 HEVC，重送当前或最新一帧关键帧，不关闭桌面窗口。
                    let fallback = self.rdmaState.pendingFrame ?? self.lastFrame ?? frame
                    self.rdmaState.pendingFrame = nil
                    self.rdmaState.needsFullFrame = true
                    self.rdmaState.lastFrameViaRDMA = false
                    self.encoderState.forceKeyframe = true
                    self.encoderState.awaitingRecovery = true
                    if self.isLive, !self.isPaused {
                        self.offer(fallback)
                    }
                }
            }
        }
    }

    /// 能编就把留着的帧编出去；卡在帧间隔上就到点再来。
}
