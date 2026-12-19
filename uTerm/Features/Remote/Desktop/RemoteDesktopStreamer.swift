import CoreGraphics
import CoreVideo
import Foundation

/// 被看的那块显示器；只看一个窗口时是那个窗口（`windowID` 不为 nil）。
nonisolated struct RemoteDesktopDisplay: Equatable, Sendable {
    /// 显示器号；只看一个窗口时是窗口所在的那块显示器。
    var id: UInt32
    /// 全局坐标（左上角原点，点），`CGEvent` 用的那套。只看一个窗口时是窗口开流那一刻的位置，之后窗口挪动、
    /// 改大小由画面来源报上来（`RemoteDesktopFrameSource.observeGeometry`）。
    var bounds: CGRect
    var pixelWidth: Int
    var pixelHeight: Int
    var windowID: UInt32? = nil
}

/// 画面来源：生产是 ScreenCaptureKit，测试是合成画面。
nonisolated protocol RemoteDesktopFrameSource: AnyObject, Sendable {
    /// 开始采集。`onFrame` 在来源自己的队列上调用，带 Mac 单调时钟的采集时刻（纳秒）。
    /// 屏幕没变化时来源不出帧（ScreenCaptureKit 的 idle 帧不交出来）。
    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws
    func stop()
    /// 静止精修用的那张：`frame`（之前交出去的某一帧）的高画质版本，没有就是 nil（照用 `frame`）。
    /// 采集要再缩一截时，运动帧用快的缩法，这里换成 Lanczos 从原始采集重缩。
    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer?
    /// 异步取静止精修画面（如 1:1 零拷贝 `x420` 主流在静止触发精修时后台单拍一张 `BGRA → xf44`，不阻塞 `link.queue`）。
    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void)
    /// 只看一个窗口时：画面对应的范围变了（窗口挪动、改大小、菜单伸出窗口）就调 `handler`，在来源自己的队列上。
    /// `start` 之前调用。整块显示器的来源范围不变，不用管（默认实现什么都不做）。
    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void)
    /// 只看一个窗口时：伸出窗口外的菜单、面板单独交给 `handler`（在来源自己的线程上），画面不再为它们缩小。`start` 之前调用。
    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void)
    /// 主控端放大了，此刻只看得见这一块（nil = 没放大）。来源可以改成只取这一块、按原生像素出，出的帧上带着取的
    /// 是哪一块（`RemoteFrameRegionTag`）。取不取、取多大由来源定；默认实现不理会，照旧出整块。任何线程。
    func setRegion(_ visible: RemoteDesktopRegion?)
    /// 只看一个窗口时：窗口改了大小，采集目标和要出的画面尺寸跟着换，**不重开**。换好之前到的帧还是旧尺寸，
    /// 推流器会先缩到新的编码尺寸顶着。默认实现不理会（之后的帧尺寸不变，推流器一直缩着）。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int)
    /// 用户刚发来触控/键鼠输入：若采集源在微动省电低帧档，立即预唤醒回满帧率。
    func noteUserInput()
    /// 雷电 RDMA 数据面在开流后异步连通：不断流将采集源原地热切为原生 4 BPP 零编码格式（`l10r`/`32BGRA`）。
    func enableRawRDMA()
    /// 雷电 RDMA 数据面拆了：切回编码用的格式、帧率与降频调速，不断流。
    func disableRawRDMA()
}

nonisolated extension RemoteDesktopFrameSource {
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {}
    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? { nil }
    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        completion(refinedImage(of: frame))
    }
    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void) {}
    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void) {}
    func setRegion(_ visible: RemoteDesktopRegion?) {}
    func noteUserInput() {}
    func enableRawRDMA() {}
    func disableRawRDMA() {}
}

/// 输入落点：生产是 `CGEvent` 注入，测试是记录器。在连接队列上调用。
nonisolated protocol RemoteDesktopInputSink: AnyObject, Sendable {
    func inject(_ input: RemoteDesktopInput)
    /// 把手机发来的图片 / 文字放进 Mac 的剪贴板，再替用户按一下 ⌘V。
    func paste(_ content: RemoteDesktopPaste)
    /// 把手机传来、已经落在本机的文件（视频）放进剪贴板，再替用户按一下 ⌘V。
    func pasteFile(at url: URL)
    /// 松开还按着的鼠标键。停流时调用：手机断开后发不来抬起事件。
    func releaseButtons()
    /// 只看一个窗口时：归一化坐标对应的范围变了（窗口挪动、改大小、菜单伸出窗口）。
    func updateBounds(_ bounds: CGRect)
    /// 只看一个窗口时：伸出窗口外、主控端也画出来了的菜单（全局坐标），指针可以点到那儿。nil = 没有。
    func updateReach(_ reach: CGRect?)
    /// 输入不动 Mac 上的真实指针时（按进程投递，见 `RemoteWindowInputTarget`），主控端的指针该画在哪儿（全局坐标）。
    /// nil = 跟着 Mac 的真实指针走。在连接队列上读。
    var virtualPointer: CGPoint? { get }
}

nonisolated extension RemoteDesktopInputSink {
    func updateBounds(_ bounds: CGRect) {}
    func updateReach(_ reach: CGRect?) {}
    var virtualPointer: CGPoint? { nil }
}

/// Mac 的系统剪贴板（只读）：生产是 `NSPasteboard.general`，测试是内存里的假剪贴板。在连接队列上调用。
nonisolated protocol RemoteDesktopClipboardSource: AnyObject, Sendable {
    /// 每次有人写剪贴板就变（`NSPasteboard.changeCount`）。
    var changeCount: Int { get }
    /// 剪贴板里的纯文字；没有文字（图片、文件）时 nil。
    func text() -> String?
}

/// 采集到的一帧，在来源队列、连接队列、编码器之间传递。
nonisolated struct RemoteCapturedFrame: @unchecked Sendable {
    let image: CVPixelBuffer
    let captureNanos: UInt64
    /// 跟上一张采集帧比，抽样点里变了几成（0…1）；nil = 没量（第一张、格式不认）。只用于诊断日志。
    var change: Double? = nil
    /// 这一帧画的是哪一块（nil = 整块），写进视频帧头。
    var region: RemoteDesktopRegion? = nil
    /// 本帧变化矩形（像素坐标），供雷电 RDMA 零编码直传计算脏条带掩码；nil 表示全帧。
    var dirtyRects: [CGRect]? = nil
}

/// 量相邻两张采集帧变了多少：在亮度平面（单平面格式就是整张图）上按 100×100 的格子抽字节，数有几成不一样。
/// 复用双预分配缓冲原地交换（120Hz 下零堆内存分配），并在同一块未改动 `IOSurface`（`seed` 相同）上直接短路返回 0。
nonisolated final class RemoteFrameChangeProbe: @unchecked Sendable {
    static let grid = 100
    private static let sampleCount = grid * grid
    private var previous: [UInt8] = []
    private var scratch = [UInt8](repeating: 0, count: RemoteFrameChangeProbe.sampleCount)
    private var previousSize = (0, 0)
    private var previousSeed: (surfaceID: UInt32, seed: UInt32)?

    func measure(_ image: CVPixelBuffer) -> Double? {
        let planar = CVPixelBufferIsPlanar(image)
        let width = planar ? CVPixelBufferGetWidthOfPlane(image, 0) : CVPixelBufferGetWidth(image)
        let height = planar ? CVPixelBufferGetHeightOfPlane(image, 0) : CVPixelBufferGetHeight(image)
        guard width > 0, height > 0 else { return nil }

        let surfaceInfo: (surfaceID: UInt32, seed: UInt32)? = CVPixelBufferGetIOSurface(image).map { ref in
            let s = ref.takeUnretainedValue()
            return (IOSurfaceGetID(s), IOSurfaceGetSeed(s))
        }
        if previousSize == (width, height), previous.count == Self.sampleCount,
           let surfaceInfo, let prev = previousSeed, surfaceInfo == prev {
            return 0
        }

        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image)
        else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let bytesPerPixel = max(1, stride / width)
        if scratch.count != Self.sampleCount {
            scratch = [UInt8](repeating: 0, count: Self.sampleCount)
        }
        for row in 0..<Self.grid {
            let rowBase = (row * height / Self.grid) * stride
            let outBase = row * Self.grid
            for column in 0..<Self.grid {
                scratch[outBase + column] = bytes[rowBase + (column * width / Self.grid) * bytesPerPixel]
            }
        }
        let hadPrevious = previousSize == (width, height) && previous.count == Self.sampleCount
        var changed = 0
        if hadPrevious {
            for index in 0..<Self.sampleCount where scratch[index] != previous[index] { changed += 1 }
        } else {
            previous = [UInt8](repeating: 0, count: Self.sampleCount)
        }
        swap(&previous, &scratch)
        previousSize = (width, height)
        previousSeed = surfaceInfo
        guard hadPrevious else { return nil }
        return Double(changed) / Double(Self.sampleCount)
    }
}

/// 一条连接上「此刻的」雷电 RDMA 发送通道。连接拆除、重建通道时只换这里的那一个，已经在推的流下一帧就跟上，
/// 不会拿着开流那一刻的旧通道（拆了之后永远发不出去）不放。连接在主线程上换，推流在连接队列上读，所以加锁。
nonisolated final class RemoteRDMASenderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sender: RemoteRDMASenderChannel?

    var current: RemoteRDMASenderChannel? {
        get { lock.withLock { sender } }
        set { lock.withLock { sender = newValue } }
    }
}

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
    private(set) var width: Int
    private(set) var height: Int
    private(set) var display: RemoteDesktopDisplay
    private let path: RemoteLinkPath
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
    private let video: (any RemoteVideoDatagramChannel)?
    /// 同上，给声音用：视频走数据报时声音也走。
    var datagramChannel: (any RemoteVideoDatagramChannel)? { video }
    private let source: any RemoteDesktopFrameSource
    /// 主控端会把伸出窗口的菜单另画一层。
    private let sendsPopups: Bool
    /// 读窗口原生全屏状态与红绿灯位置（辅助功能接口，慢，放后台队列）。
    private let windowChrome: (@Sendable () -> RemoteDesktopWindows.ChromeState?)?
    private var knownButtons: [CGRect]?
    /// 经辅助功能读到的窗口原生全屏态（nil = 尚未读到或无权限，退回几何 `fillsScreen` 判定）。
    private var knownAXFullScreen: Bool?
    private var isReadingChrome = false
    private var needsChromeRefresh = false
    private var chromeRetries = 0
    /// 读不到时隔多久再读、最多读几次（约一分钟；之后只在几何变化时再读）。
    private static let buttonRetryMillis = 500
    private static let buttonRetryLimit = 120
    private let injector: (any RemoteDesktopInputSink)?
    private let cursorLocation: (@Sendable () -> CGPoint?)?
    /// 有它才把 Mac 上新拷贝的文字回传手机：手机认得 `desktopClipboard`、且这条流能控制时才给。
    private let clipboard: (any RemoteDesktopClipboardSource)?
    private let onFirstInput: @Sendable () -> Void
    private let onSourceStopped: @Sendable (Error?) -> Void
    /// 人每输入一下就记一笔：程序的屏幕会话（computer use）据此让着人。
    private let humanInput: RemoteHumanInputClock?

    // 以下只在 link.queue 上。
    private var encoder: RemoteVideoEncoder?
    /// 旁路精修的编码器（`sidecarRefine` 时才有）：第一次精修时建，闲久了放掉。
    private var stillEncoder: RemoteVideoEncoder?
    /// 排着的「放掉旁路精修编码器」。每次精修后重排。
    private var stillEncoderRelease: DispatchWorkItem?
    private var pacer = RemoteDesktopPacer<RemoteCapturedFrame>()
    private var rate: RemoteRateController
    private var quality: RemoteQualityCap
    /// 4:4:4 模式下不写 `MaxAllowedFrameQP`（AppleVideoEncoder 在 Main44410 下本身自然编在 QP 16–17 且 0 丢帧，
    /// 压低 `MaxAllowedFrameQP` 会触发 10-bit QP 偏移导致连续丢帧），这里单独记最近一帧回报的真实平均 QP 供日志与精修判断。
    private var lastObservedAverageQP: Int?
    /// 主流自上次全屏高画质帧 / 精修帧以来是否编出过 `QP > chroma444SharpQP` 的运动帧：
    /// 防止紧随滚动之后的 `0.0%` 光标闪烁微帧（`QP 16`）误导 `refineIfStill` 跳过静止精修。
    private var hasUnrefinedHighQP = false
    /// 告诉编码器的帧率跟着实际采集帧率走（见 `RemoteEncoderFrameRate`）。
    private var encoderFrameRateEstimate = RemoteEncoderFrameRate()
    private var encoderFrameRate = 0
    /// 喂给 VideoToolbox 码控桶的单调虚拟 PTS 与上次提交墙钟：在公网链路偶发在途停顿时封顶单帧 PTS 步长，
    /// 避免 VT 按 `AverageBitRate × 300ms` 吐出 200+ KB 巨型 P 帧再次塞满在途窗口陷入 3 fps 死循环。
    private var lastEncoderWallNanos: UInt64 = 0
    private var lastEncoderPTSNanos: UInt64 = 0
    /// 最近两张采集帧隔了多久（源自己的节奏，跟送不送得出去无关），见 `maxEncoderStepNanos`。
    private var captureIntervalNanos: UInt64 = 0
    private var isLive = false
    private var isStopped = false
    /// 手机在后台（`desktopPause`）：照常采集（留着最新一张），但不编码、不发帧、不发光标。只属于这一条流——
    /// 重连 / 重新开流是新的发送端，从不暂停起步，不会卡在暂停里。
    private var isPaused = false
    private var lastFrame: RemoteCapturedFrame?
    private var lastCaptureNanos: UInt64 = 0
    /// 最近一次 `change >= microChangeThreshold`（或首帧/换区域）的时刻：用于区分滚动真停了还是仅有光标/菜单栏微帧。
    private var lastMajorCaptureNanos: UInt64 = 0
    /// 最近一次实质性画面运动（`change >= 2%`，不含冷启动首帧 `change == nil`）的时刻：防止静止微帧被 VT 跳过时误降主流分辨率。
    private var lastSubstantialMotionNanos: UInt64 = 0
    private var lastRefineNanos: UInt64 = 0
    /// 微动旁路精修正在硬件编码期间记录的 `lastMajorCaptureNanos`（约 20 ms）：期间暂缓送出 `< 0.5%` 微帧以保证旁路精修序号在先，若出现大变化则当场抢占作废。
    private var stillEncodingMajorNanos: UInt64?
    /// 无数据报节奏（公网中继 TCP）下的近 1 秒发送字节滑窗（10 × 100 ms）与下行往返抖动估计，防止空载蜂窝空口抖动把码控误压到 1 Mbps。
    private static let sentBucketCount = 10
    private static let sentBucketNanos: UInt64 = 100_000_000
    private var sentByteBuckets = [UInt64](repeating: 0, count: 10)
    private var sentByteSlot: UInt64 = 0
    private var lastMainAckLatency: UInt64?
    private var mainAckLatencyDrop: Double = 0
    private var mainAckCount = 0
    /// 公网无数据报中继的空载天花板与拥塞慢衰减状态，以及管道繁忙期实测送达速率均值。
    private var unpacedCeiling = RemoteUnpacedRelayCeiling()
    private var activeFlowRateEMA: Double = 0
    /// VideoToolbox 连续码控丢帧计数与临时降帧回退截止时刻（防止 1 Mbps 漏桶透支引发连续数秒丢帧风暴）。
    private var consecutiveEncoderDrops = 0
    private var encoderDropBackoffUntilNanos: UInt64 = 0
    /// 公网无数据报中继自上一帧确认以来是否发生过真实背压（本地队列积压、在途丢帧或管道过载）：
    /// 窄链路上大帧发完到 `desktopAck` 回来时 `inPipe` 早已排空，靠它区分「真饱和排队」与「空载蜂窝抖动」。
    private var unpacedBackpressuredSinceLastAck = false
    /// 采集回调里量画面变化（诊断用）。采集回调是串行的。
    private let changeProbe = RemoteFrameChangeProbe()
    private var diagnostics = RemoteEncoderDiagnostics()
    private var lastDiagnosticsLog: UInt64 = 0
    /// 被编码器丢掉、还没补发过的那一张：画面随后静止就补发一次（见 `resendIfStill`）。
    private var droppedCapture: UInt64?
    private var refined = true
    /// 当前整屏场景自上次 `>= 0.5%` 变化以来是否已经完成过至少一次静止精修：
    /// 已精修且主流 QP 上限与实测 QP 都处于高画质地板时，后续每秒一次的 `0.0%` 光标闪烁只发 1 KB P 帧，不再每秒重发 150 KB 整屏旁路关键帧。
    private var refinedScene = false
    /// 动态 `4:2:0 主流 + 4:4:4 静止精修` 模式下，当前静止场景是否已补上 `4:4:4` 全色度精修帧（出现真实内容变化或用户输入后清零）。
    private var refinedChroma444 = false
    /// 正在后台异步拉取静止精修源图（如 `SCScreenshotManager` 单拍 `BGRA → xf44`），避免重复并发触发。
    private var refineFetchInFlight = false
    /// UDP 控制快道与可靠通道双路确认的最近序号环形去重表，保证先到的 UDP 确认生效、后到的重复确认 O(1) 忽略。
    private var seenAckRing = [UInt32](repeating: 0, count: 128)
    private var seenAckWrite = 0
    private var seenAckSet: Set<UInt32> = []
    /// 可靠通道按序到达的输入计数与已注入的最新输入序号（淘汰晚于 UDP / RDMA 快道到达的陈旧 `.move`）。
    private var tcpInputSequence: UInt32 = 0
    private var latestAppliedInputSequence: UInt32 = 0
    /// 已按序注入的最新离散（非 `.move`）输入序号：UDP 离散快道必须满足 `barrierSequence <= latestAppliedDiscreteSequence` 才抢跑，保证绝对不乱序打字。
    private var latestAppliedDiscreteSequence: UInt32 = 0
    /// 已通过 RDMA QP0 / UDP `.desktopControl` 提前注入的离散输入去重窗，防止后到的 TCP / KCP 兜底副本重复触发按键/点击。
    private var rdmaInputDedup = RemoteRDMAInputDeduplicator()
    private var lastUserInputNanos: UInt64 = 0
    private var lastKeyboardInputNanos: UInt64 = 0
    private var forceKeyframe = true
    private var forceLTRRefresh = false
    /// 上一个恢复帧（关键帧 / LTR 刷新帧）被编码器丢了：下一个恢复帧临时按码控目标编（见 `encode`）。
    private var recoveryDropped = false
    /// 手机在等主流的恢复帧（报了丢帧 / 解坏 / 要关键帧），还没确认收到。这期间不精修：精修帧（尤其是旁路那张
    /// 高画质关键帧）跟恢复帧抢窄链路，手机上只剩隔一阵来一张的精修在动（2026-11-08 mini）。
    private var awaitingRecovery = false
    /// 已发出、还没确认的主流恢复帧（关键帧 / LTR 刷新帧）。确认了就不再等恢复。
    private var recoverySequences: Set<UInt32> = []
    /// 已发出、还没确认的精修帧。它们的确认不进码控与往返读数：一张 4K 精修几百 KB，「采集 → 解码完」
    /// 量的是它自己发多久，不是链路排队。
    private var refineSequences: Set<UInt32> = []
    /// 这条链路现在的纠错强度（见 `RemoteLossPolicy`）。
    private var fecGroupSize = 0
    /// 最近发出的一个主流关键帧有多大：还没精修过时拿它估一张精修多大。
    private var lastKeyframeBytes = 0
    /// 旁路精修各档画质最近一次编出来多大（画质 → 字节）。精修按它自己的大小判断链路发不发得完，不按关键帧。
    private var refineBytes: [Double: Int] = [:]
    /// 主流里精修（老手机）最近一次编出来多大。
    private var inStreamRefineBytes: Int?
    /// 视频延迟分段（见 `RemoteLatencyBreakdown`）。
    private var latency = RemoteLatencyBreakdown()
    private var pasteAssembler = RemoteDesktopPasteAssembler()
    /// 手机传来的文件（视频）边收边写到这里；流结束时没收完的那个随它一起扔掉。
    private let pastedFiles: RemotePastedFileReceiving = RemotePastedFileReceiver()
    private var linkState: RemoteLinkState?
    /// 码控上一次定的码率（不扣纠错、不看节奏），用来判断这次是不是在往下调。
    private var appliedRate = 0
    private var flushScheduled = false
    private var sawInput = false
    private var cursorTimer: DispatchSourceTimer?
    private var lastCursor: RemoteDesktopCursor?
    /// 归一化坐标对应的范围（全局坐标）。整块显示器时不变；只看一个窗口时由画面来源报上来。连接队列上读写。
    private var targetBounds: CGRect
    /// 只看一个窗口时最近告诉主控端的那份几何。
    private var sentGeometry: RemoteDesktopFrameGeometry?
    private var pendingGeometry: RemoteDesktopFrameGeometry?
    /// 原地换尺寸进行到哪儿了（见 `holdForRetarget`）。
    private enum RetargetHold {
        /// 窗口还没调成主控端要的大小（锁屏时调不动，等解锁再调，见 `holdUntilWindowFits`）：一张都不送，没有时限。
        case awaitingFit
        /// 正在改窗口大小：采集还是旧的那套，出来的是把新窗口缩在旧画面里的过渡帧。
        case resizing
        /// 采集和编码器已经换成新尺寸：等第一张新尺寸的画面。
        case awaitingFrame
    }
    private var retargetHold: RetargetHold?
    private var retargetHoldGeneration = 0
    /// 冻结最多这么久。窗口改不动、采集迟迟不出新尺寸的帧时到点放开，画面接着走。取得宽：屏幕放不下、
    /// 要先建虚拟屏再把窗口挪过去时（`RemoteWindowStage`），光建屏就要一秒左右。
    static let retargetHoldLimitMillis = 2500
    private var clipboardTimer: DispatchSourceTimer?
    /// 已经处理过（发过、或不该发）的剪贴板版本。
    /// 读系统剪贴板可能卡很久（接力来的内容要等系统去别的设备取），所以不在连接队列上读：定时器和读取都在这条
    /// 队列上，读到了再回连接队列发。卡住时只是剪贴板回传晚到，画面、输入、心跳都不受影响。
    private let clipboardQueue = DispatchQueue(label: "com.uozi.uTerm.remote.clipboard", qos: .utility)
    private let clipboardState = RemoteClipboardWatchState()
    /// 码控日志：上一次打印时的读数（真机 Wi-Fi 上看码率为什么上不去，只有这一个来源）。
    private var lastRateLog: (nanos: UInt64, stats: RemoteDesktopStreamerStats.Snapshot)?
    /// 手机开流时要了画面往返读数：随码控日志每 2 s 发一条 `desktopLatency`。
    private let sendsLatency: Bool
    /// 窄链路降分辨率：主流按几分之一的尺寸编（见 `RemoteStreamScalePolicy`）。只在直连按发送节奏估容量时动；
    /// 采集尺寸不变，送编码前用 `scaler` 缩。旁路精修照旧全尺寸。
    private var scaleSelector = RemoteStreamScaleSelector()
    /// 内网上瓶颈常是编码器：跟不上时同样走降档（见 `updateLocalStreamScale`）。
    private var encoderThroughput = RemoteEncoderThroughput()
    /// 最近的采集 / 送出帧数（每份链路状态记一次），判断主流是不是在挨饿（见 `RemoteStreamScalePolicy.starved`）。
    private var frameCountSamples: [(nanos: UInt64, captured: Int, sent: Int)] = []
    private var scaler: RemoteFastFrameScaler?
    private var scalerFormat: OSType = 0
    /// 选好了、还没换成的档：在途还积着帧时先不换（见 `applyPendingScale`）。
    private var pendingScale: (scale: RemoteStreamScale, from: RemoteStreamScale)?
    /// 换尺寸时还没确认完的帧来自旧编码器：它们的长期参考帧令牌不能交给新编码器。序号小于它的确认不传令牌。
    private var ltrSequenceFloor: UInt32 = 0
    /// 建出来的时刻与第一帧发没发（日志：开流到第一帧要多久）。
    private let createdNanos = DispatchTime.now().uptimeNanoseconds
    private var sentFirstFrame = false
    /// 雷电 RDMA 零编码发送通道（就绪且帧格式/体积满足单 MR 时绕过硬编直传；失败自动热回退 HEVC）。
    /// 每帧现取连接当前的那一个（见 `RemoteRDMASenderBox`）。
    private let rdma: RemoteRDMASenderBox?
    private var rdmaSender: RemoteRDMASenderChannel? { rdma?.current }
    private var rdmaInFlight = false
    /// 在途那一次 RDMA 发送的编号：拆除后晚到的完成回调认得出不是现在这一次，不去动新通道的在途状态。
    private var rdmaSendToken: UInt64 = 0
    private var rdmaPendingFrame: RemoteCapturedFrame?
    private var rdmaSequence: UInt32 = 0
    /// 有采集帧没经 RDMA 送到（被丢、暂停、换尺寸、走了 HEVC）：对端 RDMA 画面里那几块已经旧了，下一张 RDMA 帧按整帧发。
    private var rdmaNeedsFullFrame = false
    /// 最近送出的一帧是不是经 RDMA 无损直传的：是的话不用精修；走了 HEVC（超出 MR 上限、按区域取的帧）照常精修。
    private var lastFrameViaRDMA = false

    init(link: RemoteLink, channel: UInt32, codec: RemoteVideoCodec, width: Int, height: Int,
         display: RemoteDesktopDisplay, sidecarRefine: Bool = false, chroma444: Bool = false,
         fullFrameRate: Int = 60, sendsLatency: Bool = false,
         path: RemoteLinkPath = .localNetwork,
         video: (any RemoteVideoDatagramChannel)? = nil,
         rdma: RemoteRDMASenderBox? = nil,
         source: any RemoteDesktopFrameSource,
         injector: (any RemoteDesktopInputSink)?, cursorLocation: (@Sendable () -> CGPoint?)?,
         clipboard: (any RemoteDesktopClipboardSource)? = nil,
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
        targetBounds = display.bounds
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
        link.queue.async {
            self.encoder = encoder
        }
        appliedRate = rate.bitrate
        encoderFrameRate = rate.frameRate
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
    }

    /// 在连接队列上发出「开流成功」并开始推流：保证手机先收到 `desktopStarted` 再收到第一帧。
    func activate(started: RemoteMessage) {
        link.queue.async { [self] in
            guard !self.isStopped else { return }
            self.link.sendOnQueue(started)
            self.link.setFlowDrainHandler { [weak self] in self?.pump() }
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
            self.rdmaInFlight = false
            self.rdmaSendToken &+= 1
            self.rdmaPendingFrame = nil
            self.rdmaSender?.resetChannel(self.channel)
            self.link.setFlowDrainHandler(nil)
            self.video?.stopVideoSending()
            self.injector?.releaseButtons()
            self.cursorTimer?.cancel()
            self.cursorTimer = nil
            self.clipboardTimer?.cancel()
            self.clipboardTimer = nil
            self.encoder = nil
            self.stillEncoder = nil
            self.stillEncoderRelease?.cancel()
            self.stillEncoderRelease = nil
            self.refineFetchInFlight = false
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
            forceKeyframe = true
            awaitingRecovery = true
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
            stillEncodingMajorNanos = nil
            refinedScene = false
            refinedChroma444 = false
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

    private func captured(_ frame: RemoteCapturedFrame) {
        guard !isStopped else { return }
        if let hold = retargetHold {
            // 换尺寸途中的画面一张都不送（见 `holdForRetarget`）：过渡帧丢掉，等到第一张新尺寸的再接着走。
            guard hold == .awaitingFrame, CVPixelBufferGetWidth(frame.image) == width,
                  CVPixelBufferGetHeight(frame.image) == height else {
                rdmaNeedsFullFrame = true
                return
            }
            releaseRetargetHold()
        }
        diagnostics.recordCapture(change: frame.change)
        let nowCapture = DispatchTime.now().uptimeNanoseconds
        logDiagnosticsIfDue(now: nowCapture)
        // 窄链路降分辨率（2/3 或 1/2）期间，整屏刚由旁路精修恢复了 100% 原生清晰度（`refinedScene == true`）：
        // 若此刻仅有 `< 0.2%` 的菜单栏时钟/光标微闪，直接送出半分辨率主流帧不仅会把整屏锐利文字冲回半分辨率糊态，还会每秒连发 100+ KB 旁路关键帧占满 4G 管道导致下次动画起步爆排；
        // 在 8 秒静默期内忽略这类微噪点，一旦出现打字/滚动/动画（`>= 0.2%`）立即零延迟放行。
        if refinedScene, scaleSelector.current != .full, let c = frame.change, c < 0.002,
           !forceKeyframe, !forceLTRRefresh, !awaitingRecovery,
           nowCapture &- lastRefineNanos < 8_000_000_000 {
            rdmaNeedsFullFrame = true
            return
        }
        // 直连 UDP 上旁路精修经 KCP 传输（约 80–300 ms），若期间出现 `< 0.2%` 的纯光标闪烁且无用户输入，
        // 暂缓 400 ms 内发出以免 1 KB UDP 光标帧超车到达导致接收端因序号更新丢弃整张精修帧；真实按键/运动立即零延迟放行。
        let recentInputCheck = lastUserInputNanos > 0 && nowCapture &- lastUserInputNanos <= 600_000_000
        if video != nil, sidecarRefine, !refineSequences.isEmpty, !recentInputCheck,
           let c = frame.change, c < 0.002,
           !forceKeyframe, !forceLTRRefresh, !awaitingRecovery,
           nowCapture &- lastRefineNanos < 400_000_000 {
            rdmaNeedsFullFrame = true
            return
        }
        lastFrame = frame
        let previousCaptureNanos = lastCaptureNanos
        lastCaptureNanos = DispatchTime.now().uptimeNanoseconds
        captureIntervalNanos = previousCaptureNanos > 0 ? lastCaptureNanos &- previousCaptureNanos : 0
        let rapidCapture = previousCaptureNanos > 0 && lastCaptureNanos &- previousCaptureNanos <= 55_000_000
        let changeAmount = frame.change ?? 0
        let isMajorChange = frame.change == nil || changeAmount >= Self.microChangeThreshold
        let recentInput = lastUserInputNanos > 0 && lastCaptureNanos &- lastUserInputNanos <= 600_000_000
        if isMajorChange {
            lastMajorCaptureNanos = lastCaptureNanos
            stillEncodingMajorNanos = nil
            refinedScene = false
            refinedChroma444 = false
        } else if changeAmount >= 0.0015 || recentInput {
            refinedChroma444 = false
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
        refined = false
        refineRetries = 0
        stats.recordCapture()
        latency.recordCaptureDelivery(DispatchTime.now().uptimeNanoseconds &- frame.captureNanos)
        guard isLive, !isPaused else {
            rdmaNeedsFullFrame = true
            return
        }
        offer(frame)
        scheduleRefineCheck()
        if isMajorChange { scheduleMicroStillRefineCheck() }
    }

    private func syncTransportBacklog() {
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
            self.rdmaInFlight = false
            self.rdmaSendToken &+= 1
            self.rdmaPendingFrame = nil
            self.rdmaNeedsFullFrame = true
            self.lastFrameViaRDMA = false
            self.forceKeyframe = true
            self.awaitingRecovery = true
            if self.isLive, !self.isPaused, let frame = self.lastFrame {
                self.offer(frame)
            }
        }
    }

    private func offer(_ frame: RemoteCapturedFrame) {
        // 暂停期间所有「补一帧」的入口（关键帧请求、丢帧恢复、码控重送）都落到这里：一律不编，恢复时统一补关键帧。
        // 换尺寸途中也不编：手里留着的是旧尺寸的画面，放开时第一张就是新尺寸的关键帧。
        guard !isPaused, retargetHold == nil else {
            rdmaNeedsFullFrame = true
            return
        }
        if let rdmaSender, frame.region == nil, rdmaSender.canSend(pixelBuffer: frame.image) {
            if rdmaInFlight {
                // 只留最新一张，但被它替掉的那张变过的地方也要带上：那块在新帧里可能没变，对端却还是更早的画面，
                // 屏幕一静止就再也没有帧来补（没有 Metal 差分、或跳过差分时）。
                rdmaPendingFrame = Self.coalesced(rdmaPendingFrame, with: frame)
                return
            }
            sendViaRDMA(frame, sender: rdmaSender)
            return
        }
        rdmaNeedsFullFrame = true
        lastFrameViaRDMA = false
        syncTransportBacklog()
        let now = DispatchTime.now().uptimeNanoseconds
        updateLocalStreamScale(frame, now: now)
        let echoFastTrack = isInteractiveKeyEcho(frame, now: now)
        let (submit, congested) = pacer.offer(frame, now: now, interactiveEcho: echoFastTrack)
        if video == nil, path.isInternet,
           pacer.transportBacklogged
            || (congested && pacer.inflightBytes >= pacer.maxInflightBytes
                && recentSentBitrate(now: now) >= Double(rate.bitrate) * 0.35) {
            unpacedBackpressuredSinceLastAck = true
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
        rdmaInFlight = true
        rdmaSendToken &+= 1
        let token = rdmaSendToken
        rdmaSequence &+= 1
        let sequence = rdmaSequence
        let channel = self.channel
        let link = self.link
        let dirtyRects = rdmaNeedsFullFrame ? nil : frame.dirtyRects
        rdmaNeedsFullFrame = false
        sender.sendFrame(channel: channel, sequence: sequence, image: frame.image,
                         dirtyRects: dirtyRects, captureNanos: frame.captureNanos, link: link) { [weak self] result in
            guard let self else { return }
            self.link.queue.async {
                // 拆除、停流之后晚到的完成回调：在途状态已经清过，可能已经换了新通道在发，别去动它。
                guard token == self.rdmaSendToken else { return }
                self.rdmaInFlight = false
                guard !self.isStopped else { return }
                switch result {
                case .success(let sent):
                    let now = DispatchTime.now().uptimeNanoseconds
                    if !self.sentFirstFrame {
                        self.sentFirstFrame = true
                        AppLogger.notice("远程桌面：首帧经雷电 RDMA 零编码发出（开流后 \((now &- self.createdNanos) / 1_000_000) ms，"
                                         + "\(sent.transferredBytes / 1024) KB，对端收齐 \(sent.rxMicros) µs）",
                                         category: RemoteLog.category)
                    }
                    self.refined = true
                    self.lastFrameViaRDMA = true
                    if sent.transferredBytes > 0 {
                        self.stats.recordFrame(bytes: sent.transferredBytes, encodeNanos: 0, keyframe: false, refine: false)
                        self.stats.recordAck(latencyNanos: now &- frame.captureNanos, decodeMicros: sent.rxMicros)
                        self.logRateIfDue(now: now)
                    }
                    if let next = self.rdmaPendingFrame {
                        self.rdmaPendingFrame = nil
                        self.offer(next)
                    }
                case .failure:
                    // RDMA 失败：无缝热回退至 HEVC，重送当前或最新一帧关键帧，不关闭桌面窗口。
                    let fallback = self.rdmaPendingFrame ?? self.lastFrame ?? frame
                    self.rdmaPendingFrame = nil
                    self.rdmaNeedsFullFrame = true
                    self.lastFrameViaRDMA = false
                    self.forceKeyframe = true
                    self.awaitingRecovery = true
                    if self.isLive, !self.isPaused {
                        self.offer(fallback)
                    }
                }
            }
        }
    }

    /// 能编就把留着的帧编出去；卡在帧间隔上就到点再来。
    private func pump() {
        guard !isPaused else { return }
        syncTransportBacklog()
        let now = DispatchTime.now().uptimeNanoseconds
        if stillEncodingMajorNanos == nil {
            while !pacer.transportBacklogged, let (sequence, frame) = pacer.next(now: now) {
                encode(sequence, frame, refine: false)
                syncTransportBacklog()
            }
        }
        let wait = pacer.waitNanos(now: now)
        if wait > 0, !flushScheduled {
            flushScheduled = true
            link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in
                guard let self else { return }
                self.flushScheduled = false
                guard !self.isStopped else { return }
                self.pump()
            }
        }
        refineIfStill(now: now)
    }

    /// 这些帧丢了：释放在途，发恢复帧。
    private func framesLost(_ sequences: [UInt32], recoverEvenIfEmpty: Bool = false) {
        guard !isStopped, !sequences.isEmpty || recoverEvenIfEmpty else { return }
        for sequence in sequences {
            pacer.abandon(sequence)
            refineSequences.remove(sequence)
            recoverySequences.remove(sequence)
            latency.forget(sequence: sequence)
        }
        stats.recordLostFrames(sequences.count)
        applyPendingScale()
        awaitingRecovery = true
        if encoder?.usesLTR == true {
            forceLTRRefresh = true
        } else {
            forceKeyframe = true
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if rate.observeLostFrames(count: sequences.count, now: now) { applyRate() }
        // 屏幕静止时不会有新帧来触发编码：把最后一帧重编成恢复帧。
        if let lastFrame, pacer.pending == nil {
            offer(lastFrame)
        } else {
            pump()
        }
    }

    /// 在途上限：码控按往返给的，直连上再不超过链路短期发得完的量（见 `RemoteLossPolicy.inflightByteCap`）。
    /// 注意：TCP/中继的 `RemoteLinkFlow.deliveryRate` 是实发速率而非链路容量上限（屏幕静止时掉到几 KB/s），
    /// 不能拿它封顶 `pacer.maxInflightBytes`，否则空闲期在途上限缩到 0–20 KB 会锁死流水线；TCP/中继由 `RemoteLinkFlow.budget` 与 `transportBacklogged` 按真实 BDP 背压。
    private func updateInflightLimits() {
        pacer.maxInflightFrames = rate.inflightFrameLimit
        var bytes = rate.inflightByteLimit
        if let linkState {
            bytes = min(bytes, RemoteLossPolicy.inflightByteCap(pacingRate: linkState.pacingRate,
                                                               roundTripNanos: linkState.roundTripNanos))
        } else if path.isInternet {
            // 公网无数据报中继不能沿用局域网 768 KB 保底（在 1.5 Mbps 4G 上相当于 4 秒视频缓冲），
            // 但固定 96 KB 也会把 15–50 Mbps 的 5G/Wi-Fi 中继卡死在 12 fps：按真实往返与目标码率动态计算飞行窗口。
            let rttNanos = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 60_000_000
            let rttSeconds = min(0.18, max(0.05, Double(rttNanos) / 1e9))
            let window = min(0.18, max(0.08, rttSeconds + 0.04))
            let capMax = rate.bitrate >= 12_000_000 ? 384 * 1024 : (rate.bitrate >= 6_000_000 ? 192 * 1024 : 96 * 1024)
            let internetCap = max(28 * 1024, min(capMax, Int(Double(rate.bitrate) / 8.0 * window)))
            bytes = min(bytes, internetCap)
        }
        pacer.maxInflightBytes = bytes
    }

    /// 链路现状变了：调纠错强度；丢得太多就降码率。
    private func linkChanged(_ state: RemoteLinkState) {
        guard !isStopped else { return }
        linkState = state
        // 目标跟着链路封顶：不算降码率（画质上限不收紧），编码器拿的 min(目标, 视频份额) 也不变。
        if rate.capToLink(videoShare: RemoteLossPolicy.videoShare(pacingRate: state.pacingRate)) {
            appliedRate = min(appliedRate, rate.bitrate)
        }
        updateInflightLimits()
        updateStreamScale(state)
        let groupSize = RemoteLossPolicy.fecGroupSize(lossRate: state.lossRate, roundTripNanos: state.roundTripNanos)
        let now = DispatchTime.now().uptimeNanoseconds
        let lowered = rate.observeLoss(lossRate: state.lossRate, now: now)
        let fecChanged = groupSize != fecGroupSize
        if fecChanged {
            fecGroupSize = groupSize
            video?.setVideoFEC(groupSize: groupSize)
            stats.recordFEC(groupSize)
        }
        // 节奏每 200 ms 都在小幅波动，变化大了才值得动编码器。
        let drifted = abs(mediaBitrate - stats.snapshot().bitrate) * 10 >= max(1, stats.snapshot().bitrate)
        guard fecChanged || lowered || drifted else { return }
        applyRate()
    }

    /// 给编码器的码率：不超过链路实测能发的，再扣掉纠错分片占的那部分。
    private var mediaBitrate: Int {
        var budget = Double(rate.bitrate)
        if let linkState { budget = min(budget, RemoteLossPolicy.videoShare(pacingRate: linkState.pacingRate)) }
        return Int(budget * RemoteLossPolicy.mediaBudgetFactor(fecGroupSize: fecGroupSize))
    }

    private func markAckSeen(_ sequence: UInt32) -> Bool {
        if seenAckSet.contains(sequence) { return false }
        if seenAckSet.count >= seenAckRing.count {
            seenAckSet.remove(seenAckRing[seenAckWrite])
        }
        seenAckRing[seenAckWrite] = sequence
        seenAckWrite = (seenAckWrite + 1) % seenAckRing.count
        seenAckSet.insert(sequence)
        return true
    }

    private func acknowledged(_ ack: RemoteDesktopAck) {
        guard markAckSeen(ack.sequence) else { return }
        video?.acknowledgeVideo(sequence: ack.sequence)
        if let token = ack.ltrToken, ack.sequence >= ltrSequenceFloor { encoder?.acknowledgeLTR(token) }
        let refine = refineSequences.remove(ack.sequence) != nil
        if recoverySequences.remove(ack.sequence) != nil, !ack.failed { awaitingRecovery = false }
        guard pacer.acknowledge(ack.sequence) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let latency = now &- ack.captureNanos
        if ack.failed {
            forceKeyframe = true
            awaitingRecovery = true
        }
        if refine || ack.failed {
            self.latency.forget(sequence: ack.sequence)
        } else {
            self.latency.recordAck(sequence: ack.sequence, decodeMicros: ack.decodeMicros, now: now)
        }
        let unpaced = video == nil && path.isInternet
        let hadUnpacedBackpressure = unpaced && (unpacedBackpressuredSinceLastAck
            || link.isFlowBacklogged(on: channel, strictInternet: true))
        if hadUnpacedBackpressure, let flowRate = link.linkFlowState?.rate, flowRate > 0 {
            activeFlowRateEMA = activeFlowRateEMA > 0 ? activeFlowRateEMA * 0.7 + flowRate * 0.3 : flowRate
        }
        if !refine {
            stats.recordAck(latencyNanos: latency, decodeMicros: ack.decodeMicros)
            recordMainAckJitter(latencyNanos: latency)
            let linkQueueing = linkState.map { $0.queueDelayNanos > rate.config.queueDelayThreshold }
                ?? (path.isInternet ? unpacedLinkQueueing(latencyNanos: latency, now: now,
                                                          hadBackpressure: hadUnpacedBackpressure) : nil)
            let growthCeiling = unpaced ? unpacedInternetGrowthCeiling(now: now) : nil
            let baselineHint: UInt64? = unpaced
                ? link.linkFlowState?.roundTripNanos.flatMap { $0 >= 15_000_000 ? ($0 &+ 45_000_000) : nil }
                : nil
            let deliveredBitrate: Int? = (unpaced && activeFlowRateEMA > 0) ? Int(activeFlowRateEMA * 8.0) : nil
            let beforeBitrate = rate.bitrate
            if rate.observe(latencyNanos: latency, now: now, linkQueueing: linkQueueing,
                            canGrowBitrate: true, growthCeiling: growthCeiling,
                            baselineHintNanos: baselineHint,
                            deliveredBitrate: deliveredBitrate) {
                if unpaced, rate.bitrate < beforeBitrate {
                    unpacedCeiling.recordCongestion(bitrate: rate.bitrate, now: now)
                }
                applyRate()
            }
        }
        if unpaced, !refine, !link.isFlowBacklogged(on: channel, strictInternet: true) {
            unpacedBackpressuredSinceLastAck = false
        }
        updateInflightLimits()
        updateUnpacedStreamScale(now: now)
        applyPendingScale()
        logRateIfDue(now: now)
        pump()
    }

    private func advanceSentBuckets(to now: UInt64) {
        let slot = now / Self.sentBucketNanos
        guard slot > sentByteSlot else { return }
        let steps = min(UInt64(Self.sentBucketCount), slot - sentByteSlot)
        for step in 1...steps {
            sentByteBuckets[Int((sentByteSlot + step) % UInt64(Self.sentBucketCount))] = 0
        }
        sentByteSlot = slot
    }

    private func recordSentVideoBytes(_ bytes: Int, now: UInt64) {
        advanceSentBuckets(to: now)
        sentByteBuckets[Int(sentByteSlot % UInt64(Self.sentBucketCount))] &+= UInt64(max(0, bytes))
    }

    /// 最近 `buckets` 个 100 ms 桶（默认 10 桶 = 1 秒）实际发出的视频比特率（bit/s）。
    private func recentSentBitrate(now: UInt64, buckets: Int = sentBucketCount) -> Double {
        advanceSentBuckets(to: now)
        let count = max(1, min(Self.sentBucketCount, buckets))
        var bytes: UInt64 = 0
        for offset in 0..<count {
            let slot = sentByteSlot >= UInt64(offset) ? sentByteSlot - UInt64(offset) : 0
            bytes &+= sentByteBuckets[Int(slot % UInt64(Self.sentBucketCount))]
        }
        let windowSeconds = Double(count) * Double(Self.sentBucketNanos) / 1e9
        return Double(bytes) * 8.0 / windowSeconds
    }

    /// 只从帧耗时变短的那一步估计对称空口抖动（与 `RemoteLinkEstimator.tripDrop` 同口径）：真排队单调上涨时不会抬高抖动余量。
    private func recordMainAckJitter(latencyNanos: UInt64) {
        if let previous = lastMainAckLatency {
            let drop = previous > latencyNanos ? Double(previous - latencyNanos) : 0
            mainAckLatencyDrop += (drop - mainAckLatencyDrop) / 16.0
        }
        lastMainAckLatency = latencyNanos
        mainAckCount += 1
    }

    /// 公网无数据报节奏路径（4G/跨网中继 TCP）的上行码率生长上限：
    /// 空载/微帧期封顶在按 RTT 分档的慢衰减拥塞天花板内（不空载膨胀回 6–7 Mbps）；
    /// 持续大面积画面变化且实发吃满目标（>= 65%）且稳定无拥塞时返回 `nil`，放开向高码率探测。
    private func unpacedInternetGrowthCeiling(now: UInt64) -> Int? {
        let rttNanos = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency
        let hasRecentMotion = now &- lastMajorCaptureNanos < 1_500_000_000
        return unpacedCeiling.growthCeiling(currentBitrate: rate.bitrate,
                                            recentSentBitrate: recentSentBitrate(now: now),
                                            hasRecentMotion: hasRecentMotion,
                                            rttNanos: rttNanos,
                                            now: now)
    }

    /// 公网无数据报节奏路径（4G/跨网中继 TCP）上，区分「自己发满管道造成排队」与「应用受限空载下的蜂窝 eDRX/HARQ 往返抖动」。
    private func unpacedLinkQueueing(latencyNanos: UInt64, now: UInt64, hadBackpressure: Bool) -> Bool {
        let pipeBusy = hadBackpressure
            || link.hasQueuedFlowBytes(on: channel)
            || (link.linkFlowState.map { $0.inPipe * 4 >= $0.budget * 3 } ?? false)
        if !pipeBusy, min(recentSentBitrate(now: now), recentSentBitrate(now: now, buckets: 4)) < Double(rate.bitrate) * 0.35 {
            return false
        }
        if hadBackpressure, let flowRTT = link.linkFlowState?.roundTripNanos,
           latencyNanos > flowRTT &+ rate.config.queueDelayThreshold * 3 {
            return true
        }
        if mainAckCount >= 8, let baseline = rate.baselineLatency {
            let jitterAllowance = min(150_000_000, UInt64(mainAckLatencyDrop * 4.0))
            if latencyNanos <= baseline &+ rate.config.queueDelayThreshold &+ jitterAllowance {
                return false
            }
        }
        return true
    }

    /// 有画面在走时每 2 s 记一行：目标码率、实发帧率与码率、往返、基线、丢帧。
    private func logRateIfDue(now: UInt64) {
        guard let last = lastRateLog else {
            lastRateLog = (now, stats.snapshot())
            return
        }
        guard now &- last.nanos >= 2_000_000_000 else { return }
        let current = stats.snapshot()
        lastRateLog = (now, current)
        let seconds = Double(now &- last.nanos) / 1e9
        let sent = current.sent - last.stats.sent
        // 精修帧的确认不计往返（见 `refineSequences`）。
        let acked = max(0, sent - (current.refines - last.stats.refines))
        let trips = current.roundTripNanos.suffix(min(acked, current.roundTripNanos.count)).sorted()
        func percentile(_ p: Double) -> Double {
            trips.isEmpty ? 0 : Double(trips[min(trips.count - 1, Int(Double(trips.count) * p))]) / 1e6
        }
        let avgQPText = lastObservedAverageQP.map(String.init) ?? "—"
        let chromaText = encoder?.chroma444 == true ? " 4:4:4" : (stillChroma444 ? " 4:2:0+4:4:4精修" : "")
        let encoderDropsDelta = current.encoderDrops - last.stats.encoderDrops
        let message = String(format: "桌面码控%@：目标 %.1f Mbps（编码器 %.1f）%d fps（编码器按 %d）｜采集 %.1f fps，实发 %.1f fps %.1f Mbps"
                             + "（关键帧 %d 精修 %d）｜往返 p50 %.0f p95 %.0f ms，"
                             + "基线 %.0f ms，在途上限 %d 帧 %d KB｜在途满丢 %d，码控丢 %d｜QP %@/上限 %d",
                             chromaText,
                             Double(rate.bitrate) / 1e6, Double(mediaBitrate) / 1e6, rate.frameRate, encoderFrameRate,
                             Double(current.captured - last.stats.captured) / seconds, Double(sent) / seconds,
                             Double(current.bytes - last.stats.bytes) * 8 / seconds / 1e6,
                             current.keyframes - last.stats.keyframes, current.refines - last.stats.refines,
                             percentile(0.5), percentile(0.95), Double(rate.baselineLatency ?? 0) / 1e6,
                             pacer.maxInflightFrames, pacer.maxInflightBytes / 1024,
                             current.congestionDrops - last.stats.congestionDrops,
                             encoderDropsDelta, avgQPText, quality.maxQP)
        let link = linkState.map { state in
            let ecn = state.ecnCERate > 0 ? String(format: " ECN %.1f%%", state.ecnCERate * 100) : ""
            return String(format: "｜链路 丢包 %.1f%%%@ 往返 %.0f ms 抖动 %.0f ms 排队 %.0f ms 节奏 %.1f Mbps 纠错 %d 丢帧 %d",
                          state.lossRate * 100, ecn, Double(state.roundTripNanos ?? 0) / 1e6, Double(state.jitterNanos) / 1e6,
                          Double(state.queueDelayNanos) / 1e6, state.pacingRate * 8 / 1e6, fecGroupSize, current.lostFrames)
        } ?? ""
        AppLogger.info(message + link, category: RemoteLog.category)
        if let breakdown = self.latency.drain() {
            AppLogger.info("桌面延迟分段：" + breakdown, category: RemoteLog.category)
        }
        if sendsLatency, !trips.isEmpty,
           let payload = try? JSONEncoder().encode(RemoteDesktopLatency(p50Millis: Int(percentile(0.5).rounded()),
                                                                        p95Millis: Int(percentile(0.95).rounded()))) {
            self.link.sendOnQueue(RemoteMessage(.desktopLatency, channel: channel, payload: payload))
        }
        // VideoToolbox 低延迟码控桶偶发在码率深跌恢复后残留赤字债（预算充裕 >= 15 Mbps 仍把过半帧当场丢成 ~10fps）：
        // 连续 2 秒丢超 30 帧且多于实发帧时原地重建会话清零码控桶，一帧之内恢复满帧。
        if encoderDropsDelta >= 30, encoderDropsDelta > max(1, sent), mediaBitrate >= 15_000_000 {
            resetWedgedEncoder(dropped: encoderDropsDelta, sent: sent)
        }
    }

    private func resetWedgedEncoder(dropped: Int, sent: Int) {
        guard let current = encoder else { return }
        guard let rebuilt = try? RemoteVideoEncoder(
            codec: codec, width: current.width, height: current.height, bitrate: mediaBitrate,
            frameRate: max(1, encoderFrameRate), tenBit: sidecarRefine, chroma444: streamChroma444,
            ltr: video != nil) else { return }
        if rebuilt.isLowLatency, !rebuilt.chroma444 { rebuilt.setMaxQP(quality.maxQP) }
        encoder = rebuilt
        lastEncoderWallNanos = 0
        lastEncoderPTSNanos = 0
        consecutiveEncoderDrops = 0
        encoderDropBackoffUntilNanos = 0
        ltrSequenceFloor = pacer.nextSequence
        forceKeyframe = true
        forceLTRRefresh = false
        recoveryDropped = false
        AppLogger.info("远程桌面：硬编码控桶恢复（2s 内码控丢 \(dropped) / 实发 \(sent)），已重置编码会话",
                       category: RemoteLog.category)
    }

    /// 主流的一帧编完（nil = 码控丢了）：按丢帧与预算用量调 QP 上限。
    /// 注意：`HEVC 4:4:4`（`Main44410`）下 `AppleVideoEncoder` 默认即编在 QP 16–17 且 120fps 零丢帧，
    /// 写 `MaxAllowedFrameQP` 会触发固件 10-bit QP 偏移导致大幅丢帧，因此仅在 4:2:0 低延迟流上驱动 `setMaxQP`。
    private func recordQuality(bytes: Int?, keyframe: Bool, averageQP: Int? = nil, change: Double? = nil) {
        if let averageQP { lastObservedAverageQP = averageQP }
        guard encoder?.isLowLatency == true, encoder?.chroma444 != true,
              quality.record(encodedBytes: bytes, keyframe: keyframe, averageQP: averageQP, change: change,
                             targetBitrate: mediaBitrate, frameRate: encoderFrameRate,
                             now: DispatchTime.now().uptimeNanoseconds) else { return }
        encoder?.setMaxQP(quality.maxQP)
    }

    private func isInteractiveKeyEcho(_ frame: RemoteCapturedFrame, now: UInt64) -> Bool {
        guard path.isInternet, lastKeyboardInputNanos > 0,
              now &- lastKeyboardInputNanos <= Self.interactiveKeyEchoWindowNanos else { return false }
        let change = frame.change ?? 0
        return change < 0.05
    }

    private func effectiveEncoderFrameRateLimit(now: UInt64) -> Int {
        guard path.isInternet, video == nil else { return rate.frameRate }
        return RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(
            bitrate: rate.bitrate,
            baseLimit: rate.frameRate,
            dropBackoffActive: encoderDropBackoffUntilNanos > now
        )
    }

    private func applyRate() {
        let now = DispatchTime.now().uptimeNanoseconds
        if rate.bitrate < appliedRate || rate.frameRate < rate.config.fullFrameRate,
           encoder?.isLowLatency == true, encoder?.chroma444 != true, quality.congestion() {
            encoder?.setMaxQP(quality.maxQP)
        }
        encoder?.setBitrate(mediaBitrate)
        updateEncoderFrameRate(now: now)
        let effectiveLimit = effectiveEncoderFrameRateLimit(now: now)
        var interval: UInt64 = rate.frameRate >= rate.config.fullFrameRate
            ? 0 : 1_000_000_000 / UInt64(max(1, rate.frameRate))
        // 公网中继弱网（<= 4 Mbps 或 VT 连续码控丢帧回退中）：按分档帧率同步收紧发送节拍与编码器预期帧率，
        // 避免 1.0–1.8 Mbps 仍以 30 fps 轰炸编码器把单帧预算压到 4 KB 触发漏桶透支（打字回显帧仍可经 interactiveEcho 免等）。
        if path.isInternet, video == nil, (rate.bitrate <= 4_000_000 || encoderDropBackoffUntilNanos > now) {
            interval = max(interval, 1_000_000_000 / UInt64(max(1, effectiveLimit)))
        }
        pacer.minimumIntervalNanos = interval
        appliedRate = rate.bitrate
        stats.setBitrate(mediaBitrate)
    }

    /// 编码器的预期帧率 = 平滑后的送编码帧率（见 `encode`），不超过有效帧率上限；变了才写给编码器。
    private func updateEncoderFrameRate(now: UInt64) {
        let frameRate = encoderFrameRateEstimate.expected(limit: effectiveEncoderFrameRateLimit(now: now), now: now)
        guard frameRate != encoderFrameRate else { return }
        encoderFrameRate = frameRate
        encoder?.setFrameRate(frameRate)
    }

    private func boostEncoderFrameRateForMotion(now: UInt64) {
        encoderFrameRateEstimate.boostForMotion(limit: effectiveEncoderFrameRateLimit(now: now), now: now)
        updateEncoderFrameRate(now: now)
    }

    // MARK: - 窄链路降分辨率

    /// 链路现状变了：按每像素每帧分到的比特数选尺寸档，换了档就按新尺寸重建主编码器。局域网、中继（没有
    /// 发送节奏）不动。
    private func updateStreamScale(_ state: RemoteLinkState) {
        guard video != nil, path.isInternet else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let byLink = RemoteStreamScalePolicy.wanted(
            videoShare: RemoteLossPolicy.videoShare(pacingRate: state.pacingRate), limited: state.limited,
            width: width, height: height, current: scaleSelector.current)
        let wanted = RemoteStreamScalePolicy.gated(byLink, current: scaleSelector.current, starved: mainStreamStarved(now: now))
        let previous = pendingScale?.from ?? scaleSelector.current
        if scaleSelector.update(wanted, now: now) { pendingScale = (scaleSelector.current, previous) }
        applyPendingScale()
    }

    /// 公网中继 TCP（`video == nil && path.isInternet`）在发生过拥塞降码率且满屏运动真正挨饿时，才允许降主流分辨率保帧率与抗块效应；
    /// 严禁在开流冷启动或 `0.0–0.2%` 静止画面上因微帧跳过而误降档，且在长时间静止无拥塞时允许平滑阶梯升回清晰档位。
    private func updateUnpacedStreamScale(now: UInt64) {
        guard video == nil, path.isInternet else { return }
        let rtt = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 0
        var byRate = RemoteStreamScalePolicy.wanted(
            videoShare: Double(rate.bitrate), limited: rate.hasCongested,
            width: width, height: height, current: scaleSelector.current)
        // 4G 空载天花板（3.0 / 2.5 Mbps）低于 2852×1604 的升档门槛（3.09 / 8.23 Mbps），
        // 画面静止且持续无拥塞时允许按 RemoteStreamScaleSelector 的 5 秒节拍一档一档恢复清晰度。
        if scaleSelector.current < .full,
           now &- lastMajorCaptureNanos >= 6_000_000_000,
           unpacedCeiling.isCalmForScaleRecovery(now: now, currentBitrate: rate.bitrate, rttNanos: rtt) {
            byRate = .full
        }
        let minWindow: UInt64 = (rate.hasCongested && rtt >= 90_000_000) ? 1_000_000_000 : RemoteStreamScalePolicy.starvationMinimumNanos
        let hasSubstantialMotion = lastSubstantialMotionNanos > 0
            && now &- lastSubstantialMotionNanos <= 1_500_000_000
        let starved = hasSubstantialMotion && mainStreamStarved(now: now, minimumNanos: minWindow)
        let wanted = RemoteStreamScalePolicy.gated(byRate, current: scaleSelector.current, starved: starved)
        let previous = pendingScale?.from ?? scaleSelector.current
        if scaleSelector.update(wanted, now: now) { pendingScale = (scaleSelector.current, previous) }
    }

    /// 内网（含没有雷电时的 Wi-Fi）：带宽够、编码器跟不上时降一档保 60 fps。画面停下来旁路精修补全尺寸，
    /// 停够 `RemoteStreamScaleSelector.upgradeHoldNanos` 主流也升回去。
    private func updateLocalStreamScale(_ frame: RemoteCapturedFrame, now: UInt64) {
        guard !path.isInternet else { return }
        encoderThroughput.noteCapture(now: now, change: frame.change)
        let wanted = encoderThroughput.wanted(frameRateLimit: effectiveEncoderFrameRateLimit(now: now))
        let previous = pendingScale?.from ?? scaleSelector.current
        if scaleSelector.update(wanted, now: now) {
            pendingScale = (scaleSelector.current, previous)
            if let nanos = encoderThroughput.fullSizeNanos {
                let chosen = Self.label(scaleSelector.current)
                AppLogger.info(String(format: "远程桌面：编码器全尺寸一帧约 %.0f ms，改按%@编", nanos / 1e6, chosen),
                               category: RemoteLog.category)
            }
        }
        applyPendingScale()
    }

    /// 选好的档等在途回到链路容得下的量再换：换尺寸的关键帧排在一堆没发完的旧帧后面，只会让看的那端干等（带宽
    /// 骤降那一刻在途还积着骤降前的约 768 KB，1 Mbps 上要发 6 秒，2026-11-09 A/B 满屏最长卡顿 7 s）。在途上限
    /// 按链路节奏算（见 `updateInflightLimits`），骤降后马上缩到零点几秒的量；超出的旧帧到点会被放弃，等不了太久。
    /// 挨着上限的稳态窄链路（3G）不用等。确认、丢帧、链路状态变化时都来看一眼。
    private func applyPendingScale() {
        guard let pending = pendingScale, pacer.inflightBytes <= pacer.maxInflightBytes else { return }
        pendingScale = nil
        let effectivePacing = linkState?.pacingRate ?? (Double(rate.bitrate) / 8.0)
        rebuildEncoder(scale: pending.scale, from: pending.from, pacingRate: effectivePacing)
    }

    /// 记一份采集 / 送出帧数，看最近 `starvationWindowNanos` 里主流是不是在挨饿。精修帧不算送出。
    private func mainStreamStarved(now: UInt64,
                                   minimumNanos: UInt64 = RemoteStreamScalePolicy.starvationMinimumNanos) -> Bool {
        let snapshot = stats.snapshot()
        frameCountSamples.append((now, snapshot.captured, snapshot.sent - snapshot.refines))
        frameCountSamples.removeAll { now &- $0.nanos > RemoteStreamScalePolicy.starvationWindowNanos }
        guard let oldest = frameCountSamples.first, let newest = frameCountSamples.last else { return false }
        return RemoteStreamScalePolicy.starved(captured: newest.captured - oldest.captured,
                                               sent: newest.sent - oldest.sent,
                                               seconds: Double(newest.nanos &- oldest.nanos) / 1e9,
                                               minimumNanos: minimumNanos)
    }

    /// 按新尺寸重建主编码器（VideoToolbox 的会话改不了尺寸），下一帧是关键帧。手机每个关键帧按参数集重建解码
    /// 会话、显示层按 Mac 屏幕的点尺寸拉伸，坐标也按屏幕归一化，新老手机都不用知道尺寸换了。建不了就留着旧的。
    private func rebuildEncoder(scale: RemoteStreamScale, from previous: RemoteStreamScale, pacingRate: Double) {
        let size = scale.size(width: width, height: height)
        guard encoder?.width != size.width || encoder?.height != size.height else { return }
        let rebuilt: RemoteVideoEncoder
        do {
            rebuilt = try RemoteVideoEncoder(codec: codec, width: size.width, height: size.height, bitrate: mediaBitrate,
                                             frameRate: max(1, encoderFrameRate), tenBit: sidecarRefine, chroma444: streamChroma444,
                                             ltr: video != nil)
        } catch {
            AppLogger.info("远程桌面：按 \(size.width)×\(size.height) 重建编码器失败（\(error)），照旧", category: RemoteLog.category)
            return
        }
        if rebuilt.isLowLatency, !rebuilt.chroma444 { rebuilt.setMaxQP(quality.maxQP) }
        encoder = rebuilt
        lastEncoderWallNanos = 0
        lastEncoderPTSNanos = 0
        consecutiveEncoderDrops = 0
        encoderDropBackoffUntilNanos = 0
        ltrSequenceFloor = pacer.nextSequence
        forceKeyframe = true
        forceLTRRefresh = false
        recoveryDropped = false
        AppLogger.info(String(format: "远程桌面：链路 %.2f Mbps，画面 %@ → %@，按 %d×%d 编码",
                              pacingRate * 8 / 1e6, Self.label(previous), Self.label(scale), size.width, size.height),
                       category: RemoteLog.category)
    }

    private static func label(_ scale: RemoteStreamScale) -> String {
        switch scale {
        case .full: "全尺寸"
        case .twoThirds: "2/3"
        case .half: "1/2"
        }
    }

    /// 送进 `encoder` 的那张：尺寸对得上就是原图，否则缩到编码尺寸（采集尺寸不变）。缩不出来返回 nil。
    private func streamImage(_ image: CVPixelBuffer, for encoder: RemoteVideoEncoder) -> CVPixelBuffer? {
        guard CVPixelBufferGetWidth(image) != encoder.width || CVPixelBufferGetHeight(image) != encoder.height else {
            return image
        }
        let format = CVPixelBufferGetPixelFormatType(image)
        if scaler?.width != encoder.width || scaler?.height != encoder.height || scalerFormat != format {
            scaler = RemoteFastFrameScaler(width: encoder.width, height: encoder.height, outputFormat: format)
            scalerFormat = format
        }
        return scaler?.scale(image)
    }

    // MARK: - 静止精修

    /// 精修帧被码控丢掉后重试的次数（每段静止重新计）。
    private var refineRetries = 0

    private func retryRefine() {
        guard refineRetries < 10 else { return }
        refineRetries += 1
        refined = false
        link.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private func scheduleRefineCheck(after delayNanos: UInt64? = nil) {
        let wait = delayNanos ?? Self.refineDelayNanos
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private func scheduleMicroStillRefineCheck() {
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.microStillRefineDelayNanos))) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// 这次精修用哪档画质：链路一秒内发得完的最高一档；哪档都发不完时 nil（不精修）。窄链路上不能放一张发好几秒
    /// 的精修：它走可靠通道，占着在途名额和链路，主流一帧都发不出去（2026-11-09 3G 直连打字卡 8 s；同日一张估成
    /// 61 KB、实际约 145 KB 的旁路精修在 3G 上卡了 2.9 s）。按精修自己的大小估：这档编过就用实测，没编过按主流
    /// 关键帧折算（`refineSizeFactor`）。旁路精修发不完时降一档画质换一张发得完的，静止后照样能补清楚。
    /// 局域网照旧最高档；公网中继按 `max(目标速率, 实测送达速率)` 选档（既不在 1–2 Mbps 中继上硬塞 500 KB 巨帧，也不在空载时误杀精修）。
    private var refineQuality: Double? {
        let top = Self.stillQualities[0]
        let budget: Double
        if let linkState {
            if path.isInternet {
                // 公网直连旁路精修走 KCP，开流尚未撞顶时 pacingRate 停在 8 Mbps 起步值，
                // 若按 1.0 s（1 MB）放行，4G 弱网上会塞进 500 KB 巨帧堵塞 KCP 打字与视频 2–4 秒；
                // 收紧到 0.50 s（未探顶时 0.30 s 且封顶 220 KB），既保清又不堵回显。
                let raw = linkState.pacingRate * (linkState.limited ? 0.50 : 0.30)
                budget = linkState.limited ? raw : min(raw, 220_000)
            } else {
                budget = linkState.pacingRate * Self.refineLinkSeconds
            }
        } else if path.isInternet {
            // 公网中继与主流及按键共用同一条 TCP 通道：常规公网按 0.35 s 预算（6 Mbps 约 262 KB，覆盖 0.3 档清晰精修），
            // 在实测拥塞或窄带宽（< 4 Mbps）时结合实测送达速率收紧到 0.28 s，避免停顿瞬间灌入 300+ KB 巨帧阻塞续打。
            let rateBytes = Double(rate.bitrate) / 8.0
            let effectiveBytes = (activeFlowRateEMA > 0 && rate.hasCongested)
                ? min(rateBytes, activeFlowRateEMA) : rateBytes
            let factor = (rate.hasCongested || rate.bitrate < 4_000_000) ? 0.28 : 0.35
            budget = effectiveBytes * factor
        } else {
            return top
        }
        guard budget > 0 else { return top }
        guard sidecarRefine else {
            // 主流里精修跟一个主流关键帧差不多大。
            return Double(inStreamRefineBytes ?? lastKeyframeBytes) <= budget ? top : nil
        }
        return Self.stillQualities.first { Double(estimatedRefineBytes(quality: $0)) <= budget }
    }

    /// 一张旁路精修大约多大：这档编过就用上次的；别的档编过就按画质折算；都没编过按主流关键帧折算；
    /// 什么都还没有（0）时不拦。
    private func estimatedRefineBytes(quality: Double) -> Int {
        if let measured = refineBytes[quality] { return measured }
        if let (known, bytes) = refineBytes.first {
            return Int(Double(bytes) * Self.refineSizeFactor(quality) / Self.refineSizeFactor(known))
        }
        return Int(Double(lastKeyframeBytes) * Self.refineSizeFactor(quality))
    }

    static let refineLinkSeconds = 1.0
    /// 旁路精修的画质档，从高到低（最高档即 `RemoteVideoEncoder.stillQuality`）。
    static let stillQualities: [Double] = [RemoteVideoEncoder.stillQuality, 0.5, 0.3]

    /// 各档旁路精修大约是一个主流关键帧的几倍。旁路编码器按画质编、不看码率，最高档比主流关键帧大一倍多
    /// （1856×1206 实测：主流关键帧 233 / 264 KB，0.75 档 501 / 561 KB，0.5 档 296 / 338 KB，0.3 档 139 / 155 KB；
    /// 打字画面 / 满屏细节）。只在这档没编过时粗估用，编过就按实测。
    static func refineSizeFactor(_ quality: Double) -> Double {
        switch quality {
        case 0.6...: return 2.2
        case 0.4..<0.6: return 1.3
        default: return 0.6
        }
    }

    /// 画面静止够久、链路空闲、还没精修过：把最后一帧用更高的画质重编一次。
    /// 此外，若主流曾因滚动出现高 QP 模糊或降过编码分辨率，即使屏幕仍有 `< 0.5%` 的光标/状态栏微帧在跳，
    /// 只要大面积运动已停止满 `microStillRefineDelayNanos`（500 ms），也允许补发一张旁路精修恢复全屏清晰文字。
    private func refineIfStill(now: UInt64) {
        // 最近一帧经 RDMA 无损送达：不用精修。走了 HEVC 的（超出 MR 上限、按区域取的帧）照常精修。
        if lastFrameViaRDMA, rdmaSender?.isActive == true { return }
        let bitrateAllowsRefine = sidecarRefine
            ? (rate.bitrate > rate.config.minBitrate || !rate.hasCongested)
            : (rate.bitrate >= Self.refineMinBitrate)
        guard isLive, !isPaused, retargetHold == nil, !refined, !refineFetchInFlight, !awaitingRecovery,
              bitrateAllowsRefine, let lastFrame, let quality = refineQuality else { return }
        if path.isInternet, lastKeyboardInputNanos > 0 {
            let sinceTyping = now &- lastKeyboardInputNanos
            if sinceTyping < Self.internetTypingRefineHoldNanos {
                // 公网打字活跃期延后精修，等用户停打满 1.5 s 后再补清，消除打字间隙 269–332 ms 编码前等待。
                scheduleRefineCheck(after: Self.internetTypingRefineHoldNanos - sinceTyping + 50_000_000)
                return
            }
        }
        if path.isInternet {
            // 公网：上一次大变化之后至少等 `internetRefineDelayNanos`；只有光标闪烁这类微帧时，离上次精修至少隔
            // `microStillRefineCooldownNanos`，免得每闪一下就补一张精修帧占着 4G 管道。没到点就约好到点再看：
            // 之后可能再也没有新帧来触发。
            let sinceMajor = now &- lastMajorCaptureNanos
            if sinceMajor < Self.internetRefineDelayNanos {
                scheduleRefineCheck(after: Self.internetRefineDelayNanos - sinceMajor + 20_000_000)
                return
            }
            let sinceRefine = now &- lastRefineNanos
            if lastRefineNanos > lastMajorCaptureNanos, sinceRefine < Self.microStillRefineCooldownNanos {
                scheduleRefineCheck(after: Self.microStillRefineCooldownNanos - sinceRefine + 20_000_000)
                return
            }
        }
        let fullStill = pacer.pending == nil && pacer.inflight.isEmpty && !pacer.transportBacklogged
            && now &- lastCaptureNanos >= Self.refineDelayNanos
        let needs444Upgrade = stillChroma444 && !refinedChroma444
        let needsPostMotionRefine = hasUnrefinedHighQP || scaleSelector.current != .full || needs444Upgrade
        let microStill = !fullStill && sidecarRefine && needsPostMotionRefine && stillEncodingMajorNanos == nil
            && !pacer.transportBacklogged && pacer.inflight.count <= 3 && pacer.inflightBytes <= 24 * 1024
            && now &- lastMajorCaptureNanos >= Self.microStillRefineDelayNanos
            && now &- lastRefineNanos >= Self.microStillRefineCooldownNanos
        guard fullStill || microStill else { return }
        let suppressPassive444Rescale = stillChroma444 && refinedChroma444 && !hasUnrefinedHighQP && scaleSelector.current == .full
        if suppressPassive444Rescale {
            commitRefine(baseFrame: lastFrame, rescaled: nil, quality: quality, microStill: microStill, now: now)
            return
        }
        let baseFrame = lastFrame
        let majorAtStart = lastMajorCaptureNanos
        let allowMicro = microStill
        refineFetchInFlight = true
        source.fetchRefinedImage(of: baseFrame.image) { [weak self] rescaled in
            guard let self else { return }
            // 这张图交过来之后采集那一头不再碰它，换到连接队列上只有这里用。
            nonisolated(unsafe) let rescaled = rescaled
            self.link.queue.async {
                self.refineFetchInFlight = false
                guard !self.isStopped, self.isLive, !self.isPaused, self.retargetHold == nil,
                      !self.refined, !self.awaitingRecovery else { return }
                let frameUnchanged = self.lastFrame?.captureNanos == baseFrame.captureNanos
                    || (allowMicro && self.lastMajorCaptureNanos == majorAtStart)
                guard frameUnchanged, let currentLast = self.lastFrame else { return }
                self.commitRefine(baseFrame: currentLast, rescaled: rescaled, quality: quality,
                                  microStill: allowMicro, now: DispatchTime.now().uptimeNanoseconds)
            }
        }
    }

    private func commitRefine(baseFrame: RemoteCapturedFrame, rescaled: CVPixelBuffer?, quality: Double,
                              microStill: Bool, now: UInt64) {
        let sharp444 = encoder?.chroma444 == true && (lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= Self.chroma444SharpQP
        let sharp420AfterRefine = refinedScene
            && (lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= RemoteQualityCap.floor
        // 公网打字活跃间隙（4 秒内敲过键盘）且当前主流画质已经清晰（常规 ≤ floor，4G 高 RTT 中继 ≤ 30）：
        // 跳过冗余的 140–300 KB 旁路关键帧，避免在 4G 弱网停顿 1.5 s 瞬间塞进大帧引发 1.3 s 打字回显尖峰。
        let highRTTRelay = video == nil && path.isInternet
            && (link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 0) >= 90_000_000
        let typingQPFloor = highRTTRelay ? 30 : RemoteQualityCap.floor
        let sharpDuringInternetTyping = path.isInternet && !stillChroma444 && lastKeyboardInputNanos > 0
            && now &- lastKeyboardInputNanos < 4_000_000_000
            && (lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= typingQPFloor
        if rescaled == nil, (!hasUnrefinedHighQP || sharpDuringInternetTyping),
           (scaleSelector.current == .full || (refinedScene && now &- lastRefineNanos < 8_000_000_000)),
           sharp444 || sharp420AfterRefine || sharpDuringInternetTyping {
            // 主流已达高画质地板（4:4:4，或当前整屏场景已精修过且 4:2:0 主流稳定在低 QP 仅剩光标微闪）：省掉每秒重发整屏旁路关键帧。
            refined = true
            return
        }
        guard let (sequence, frame) = pacer.submitDirect(baseFrame, now: now) else { return }
        refined = true
        // 采集要再缩一截时运动帧用的是快缩法，或 1:1 零拷贝 x420 主流在静止时单拍了一张无损 xf44：
        // 精修换成高画质全色度源图（采集时刻保持一致，供 `encodeStill` 校验期间画面是否变动）。
        let still = rescaled
            .map { RemoteCapturedFrame(image: $0, captureNanos: frame.captureNanos, change: frame.change,
                                       region: RemoteFrameRegionTag.region(of: $0)) } ?? frame
        if sidecarRefine {
            encodeStill(sequence, still, quality: quality, allowMicroDrift: microStill)
        } else {
            encode(sequence, still, refine: true)
        }
    }

    /// 旁路精修：另一个会话把这张静止画面编成高画质关键帧。编好时画面若已经变了（手机上已是更新的
    /// 主流画面），就不发：发了会把旧画面盖回去。
    private func encodeStill(_ sequence: UInt32, _ frame: RemoteCapturedFrame, quality: Double,
                             allowMicroDrift: Bool = false) {
        guard let stillEncoder = stillEncoderForUse() else {
            pacer.abandon(sequence)
            return
        }
        let majorAtStart = lastMajorCaptureNanos
        if allowMicroDrift { stillEncodingMajorNanos = majorAtStart }
        stillEncoder.setStillQuality(quality)
        let submitted = DispatchTime.now().uptimeNanoseconds
        stillEncoder.encode(frame.image, presentationNanos: submitted, forceKeyframe: true, refine: false) { [weak self] result in
            guard let self else { return }
            let encodeNanos = DispatchTime.now().uptimeNanoseconds &- submitted
            self.link.queue.async {
                guard !self.isStopped else { return }
                if allowMicroDrift, self.stillEncodingMajorNanos == majorAtStart {
                    self.stillEncodingMajorNanos = nil
                }
                let frameUnchanged = self.lastFrame?.captureNanos == frame.captureNanos
                    || (allowMicroDrift && self.lastMajorCaptureNanos == majorAtStart)
                guard case .success(let encoded) = result, encoded.isKeyframe, frameUnchanged else {
                    self.pacer.abandon(sequence)
                    self.pump()
                    return
                }
                self.refineBytes[quality] = encoded.data.count
                self.hasUnrefinedHighQP = false
                self.refinedScene = true
                if stillEncoder.chroma444 { self.refinedChroma444 = true }
                self.lastRefineNanos = DispatchTime.now().uptimeNanoseconds
                self.send(encoded, sequence: sequence, captureNanos: frame.captureNanos,
                          flags: [.keyframe, .refine, .sidecar], encodeNanos: encodeNanos, region: frame.region)
            }
        }
    }

    /// 旁路精修的编码器多久没用就放掉。精修只在画面静止时来一次，一直开着的话这块会话（5K 下几十 MB 的
    /// 表面与参考数据）大部分时间白占着（2026-11-09 mini：uTerm + VTEncoderXPCService 合计约 1 GB）。
    static let stillEncoderIdleNanos: UInt64 = 30_000_000_000

    /// 要精修了：没有编码器就现建一个（建不了就不精修），并把「闲久了放掉」往后推。
    private func stillEncoderForUse() -> RemoteVideoEncoder? {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard sidecarRefine, !isStopped else { return nil }
        if stillEncoder == nil {
            stillEncoder = try? RemoteVideoEncoder(codec: codec, width: width, height: height, bitrate: 0,
                                                   frameRate: rate.frameRate, tenBit: true, chroma444: chroma444,
                                                   purpose: .still)
        }
        stillEncoderRelease?.cancel()
        let release = DispatchWorkItem { [weak self] in
            self?.stillEncoder = nil
            self?.stillEncoderRelease = nil
        }
        stillEncoderRelease = release
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.stillEncoderIdleNanos)), execute: release)
        return stillEncoder
    }

    // MARK: - 编码与发送

    private func encode(_ sequence: UInt32, _ frame: RemoteCapturedFrame, refine: Bool) {
        guard let encoder else {
            pacer.abandon(sequence)
            return
        }
        let keyframe = forceKeyframe
        forceKeyframe = false
        let refresh = forceLTRRefresh && !keyframe
        forceLTRRefresh = false
        // 编码器的预期帧率按真正编出的主流帧率算（见 `.success`），送编前先刷新一次确保码率/丢帧回退上限立即生效。
        if !refine {
            updateEncoderFrameRate(now: DispatchTime.now().uptimeNanoseconds)
        }
        // 恢复帧被编码器丢过一次：这一帧放开到码控目标，不受「链路节奏 × linkShare」封顶，QP 上限也临时放开。
        // 恢复帧比普通帧大得多，4K 下预算被节奏压在几 Mbps、又按帧率分到每帧，QP 再被画质上限卡住时，编码器会把它
        // 整帧丢掉、再要、再丢，看的那端一直等恢复帧、普通帧全跳过（2026-11-08 mini：卡在刚连上的第一帧）。
        // 编完立刻回到封顶：多出来的只有这一帧，由发送节奏摊开。
        let boosted = (keyframe || refresh) && !refine && recoveryDropped
        if boosted {
            if rate.bitrate > mediaBitrate { encoder.setBitrate(rate.bitrate) }
            if encoder.isLowLatency, !encoder.chroma444 { encoder.setMaxQP(RemoteQualityCap.unrestricted) }
        }
        guard let image = streamImage(frame.image, for: encoder) else {
            // 缩不出来（缓冲池用尽之类）：这一帧跳过，参考链没动。
            pacer.abandon(sequence)
            if keyframe { forceKeyframe = true }
            if refresh { forceLTRRefresh = true }
            pump()
            return
        }
        let encodedSize = (width: encoder.width, height: encoder.height)
        let submitted = DispatchTime.now().uptimeNanoseconds
        let captureNanos = frame.captureNanos
        let presentationNanos = nextEncoderPresentationNanos(wallNow: submitted, keyframe: keyframe,
                                                             refresh: refresh, refine: refine)
        encoder.encode(image, presentationNanos: presentationNanos, forceKeyframe: keyframe, forceLTRRefresh: refresh,
                       refine: refine) { [weak self] result in
            guard let self else { return }
            let encodeNanos = DispatchTime.now().uptimeNanoseconds &- submitted
            self.link.queue.async {
                guard !self.isStopped else { return }
                if boosted {
                    self.encoder?.setBitrate(self.mediaBitrate)
                    if self.encoder?.isLowLatency == true, self.encoder?.chroma444 != true {
                        self.encoder?.setMaxQP(self.quality.maxQP)
                    }
                }
                if keyframe || refresh, !refine {
                    if case .failure(.dropped) = result { self.recoveryDropped = true } else { self.recoveryDropped = false }
                }
                switch result {
                case .failure(.dropped):
                    // 码控丢帧：参考链没断，不要关键帧（关键帧更大，只会丢得更多）。但这张画面没发出去，
                    // 屏幕若就此静止，手机会停在旧画面上——没有更新的帧在等时，隔一帧时间把它再送一次。
                    self.pacer.abandon(sequence)
                    if keyframe { self.forceKeyframe = true }
                    if refresh { self.forceLTRRefresh = true }
                    self.stats.recordEncoderDrop()
                    if !refine {
                        self.recordQuality(bytes: nil, keyframe: keyframe)
                        self.diagnostics.recordDrop(keyframe: keyframe, refresh: refresh, change: frame.change)
                        self.consecutiveEncoderDrops += 1
                        if self.path.isInternet, self.video == nil, self.consecutiveEncoderDrops >= 3 {
                            let dropNow = DispatchTime.now().uptimeNanoseconds
                            self.encoderDropBackoffUntilNanos = max(self.encoderDropBackoffUntilNanos,
                                                                    dropNow &+ 1_200_000_000)
                            self.applyRate()
                        }
                    }
                    if refine {
                        // 精修帧被丢：画面已经在手机上了，只是不够清楚。等码控缓过来再精修，别当普通帧重发。
                        self.retryRefine()
                    } else {
                        self.resendIfStill(frame, recovery: keyframe || refresh)
                    }
                    self.pump()
                case .failure:
                    self.pacer.abandon(sequence)
                    // 编码出错，参考链可能断了：下一帧必须是关键帧。
                    self.forceKeyframe = true
                    self.pump()
                case .success(let encoded):
                    if refine {
                        self.inStreamRefineBytes = encoded.data.count
                        self.hasUnrefinedHighQP = false
                        self.refinedScene = true
                        self.lastRefineNanos = DispatchTime.now().uptimeNanoseconds
                    }
                    if !refine {
                        let emittedNow = DispatchTime.now().uptimeNanoseconds
                        self.consecutiveEncoderDrops = 0
                        self.encoderThroughput.record(submitted: submitted, finished: submitted &+ encodeNanos, change: frame.change,
                                                      scale: RemoteStreamScale(encodedWidth: encodedSize.width, of: self.width))
                        self.encoderFrameRateEstimate.record(now: emittedNow)
                        if self.path.isInternet, self.video == nil,
                           self.encoderDropBackoffUntilNanos > 0, emittedNow >= self.encoderDropBackoffUntilNanos {
                            self.encoderDropBackoffUntilNanos = 0
                            self.applyRate()
                        } else {
                            self.updateEncoderFrameRate(now: emittedNow)
                        }
                        if (encoded.averageQP ?? RemoteQualityCap.unrestricted) > Self.chroma444SharpQP {
                            self.hasUnrefinedHighQP = true
                        } else if encoded.isKeyframe || (frame.change ?? 0) >= 0.5 {
                            self.hasUnrefinedHighQP = false
                        }
                        self.recordQuality(bytes: encoded.data.count, keyframe: encoded.isKeyframe,
                                           averageQP: encoded.averageQP, change: frame.change)
                        self.diagnostics.recordSent(change: frame.change)
                        if self.droppedCapture == frame.captureNanos { self.droppedCapture = nil }
                    }
                    var flags: RemoteDesktopFrame.Flags = []
                    if encoded.isKeyframe { flags.insert(.keyframe) }
                    if refine { flags.insert(.refine) }
                    if refresh, !encoded.isKeyframe { flags.insert(.ltrRefresh) }
                    let observedQP = encoded.averageQP ?? self.lastObservedAverageQP
                    if !refine, (observedQP ?? 0) >= Self.lowQualityQPThreshold
                        || encodedSize.width < self.width || encodedSize.height < self.height {
                        flags.insert(.lowQuality)
                    }
                    self.send(encoded, sequence: sequence, captureNanos: captureNanos, flags: flags,
                              encodeNanos: encodeNanos, size: encodedSize, region: frame.region)
                }
            }
        }
    }

    /// 公网上一帧的时间戳最多往前走多久（见 `lastEncoderPTSNanos`）：封顶是不让编码器在停顿里攒下余额、吐出巨帧。
    ///
    /// 画面本来就慢不是停顿：6 fps 的源每隔 167 ms 才来一帧，按 45 ms 封顶，编码器刚发过大关键帧欠下的预算要多花
    /// 近一倍的时间才还清，主流接着连丢（丢包恢复后 3 s 只剩 2 fps，2026-12-17）。所以上一帧刚被码控丢掉
    ///（`overdrawn`，欠着预算、没有余额可攒）时，放宽到采集自己的间隔，最多同恢复帧一样 200 ms。
    /// 只认采集间隔、不认送编码的间隔：源有 30 fps、帧隔几百毫秒才送得出去是在途占满，那时放宽，窄中继上
    /// 一帧就能塞住 4 s。
    static func maxEncoderStepNanos(frameRate: Int, recovery: Bool, overdrawn: Bool,
                                    captureInterval: UInt64) -> UInt64 {
        let recoveryStep: UInt64 = 200_000_000
        guard !recovery else { return recoveryStep }
        let usual = max(45_000_000, 1_000_000_000 / UInt64(max(1, frameRate)) * 3 / 2)
        // 多给一成：采集回调到送编码有几毫秒抖动。
        return overdrawn ? max(usual, min(recoveryStep, captureInterval * 11 / 10)) : usual
    }

    private func nextEncoderPresentationNanos(wallNow: UInt64, keyframe: Bool, refresh: Bool, refine: Bool) -> UInt64 {
        guard lastEncoderWallNanos > 0 else {
            lastEncoderWallNanos = wallNow
            lastEncoderPTSNanos = wallNow
            return wallNow
        }
        let wallDelta = max(1_000_000, wallNow &- lastEncoderWallNanos)
        lastEncoderWallNanos = wallNow
        let step: UInt64
        if path.isInternet {
            step = min(wallDelta, Self.maxEncoderStepNanos(frameRate: encoderFrameRate,
                                                           recovery: keyframe || refresh || refine,
                                                           overdrawn: consecutiveEncoderDrops > 0,
                                                           captureInterval: captureIntervalNanos))
        } else {
            step = wallDelta
        }
        lastEncoderPTSNanos &+= step
        return lastEncoderPTSNanos
    }

    /// 编好的一帧发出去，计入在途。在连接队列上调用。
    private func send(_ encoded: RemoteEncodedFrame, sequence: UInt32, captureNanos: UInt64,
                      flags: RemoteDesktopFrame.Flags, encodeNanos: UInt64, size: (width: Int, height: Int)? = nil,
                      region: RemoteDesktopRegion? = nil) {
        // 暂停那一刻还在编码器里的帧：编好也不发。手机不看了，恢复时反正从关键帧接上，参考链断了无所谓。
        guard !isPaused else {
            pacer.abandon(sequence)
            return
        }
        if !sentFirstFrame {
            sentFirstFrame = true
            let millis = (DispatchTime.now().uptimeNanoseconds &- createdNanos) / 1_000_000
            AppLogger.notice("远程桌面：第一帧已发出（\(flags.contains(.keyframe) ? "关键帧" : "非关键帧") "
                             + "\(encoded.data.count / 1024) KB，开流后 \(millis) ms）", category: RemoteLog.category)
        }
        let payload = RemoteDesktopFrame(flags: flags, codec: codec, sequence: sequence, captureNanos: captureNanos,
                                         width: UInt16(clamping: size?.width ?? width),
                                         height: UInt16(clamping: size?.height ?? height),
                                         parameterSets: encoded.parameterSets, data: encoded.data,
                                         ltrToken: encoded.ltrToken, region: region).encoded()
        // 单帧超过分帧上限（几乎不可能：码率上限下一帧远小于 4 MB）：不发，降码率、下一帧重来。
        guard payload.count + RemoteMessage.headerSize + 64 <= RemoteConstants.maxFrameBytes else {
            pacer.abandon(sequence)
            if !flags.contains(.sidecar) { forceKeyframe = true }
            if rate.congestion(now: DispatchTime.now().uptimeNanoseconds) { applyRate() }
            pump()
            return
        }
        // 直连 UDP 上旁路精修走独立 KCP 队列且 3:1 让位于实时视频：只记少量字节占位防并发精修，不以 200+ KB 锁死 2 KB 实时打字回显帧。
        let trackedBytes = (flags.contains(.sidecar) && video != nil) ? min(payload.count, 16 * 1024) : payload.count
        pacer.encoded(sequence, bytes: trackedBytes)
        let sentNow = DispatchTime.now().uptimeNanoseconds
        recordSentVideoBytes(payload.count, now: sentNow)
        if flags.contains(.keyframe), !flags.contains(.refine) { lastKeyframeBytes = payload.count }
        if !flags.contains(.refine) {
            latency.recordSent(sequence: sequence, captureNanos: captureNanos, encodeNanos: encodeNanos, now: sentNow)
        }
        if flags.contains(.refine) { refineSequences.insert(sequence) }
        if !flags.contains(.refine), flags.contains(.keyframe) || flags.contains(.ltrRefresh) {
            recoverySequences.insert(sequence)
        }
        // 旁路精修帧不在参考链里，丢了也不用恢复，体积又大：走可靠通道，慢一点无所谓。
        if let video, !flags.contains(.sidecar) {
            let kind: RemoteLossPolicy.FrameKind = flags.contains(.refine) ? .normal
                : flags.contains(.keyframe) ? .keyframe : flags.contains(.ltrRefresh) ? .refresh : .normal
            video.sendVideo(payload, sequence: sequence, kind: kind)
        } else if !flags.contains(.sidecar) {
            link.sendOnQueue(RemoteMessage(.desktopFrame, channel: channel, payload: payload),
                             countsTowardBackpressure: false) { [weak self] _ in
                self?.pump()
            }
        } else {
            link.sendOnQueue(RemoteMessage(.desktopFrame, channel: channel, payload: payload),
                             countsTowardBackpressure: false)
        }
        stats.recordFrame(bytes: payload.count, encodeNanos: encodeNanos,
                          keyframe: flags.contains(.keyframe) && !flags.contains(.sidecar),
                          refine: flags.contains(.refine))
        // 这一帧已编完释放硬编槽位：若双缓冲硬编上限刚腾出空位、且网络在途上限未满，立刻把等着编的最新采集帧接力送进硬编，不等 Wi-Fi 确认回程。
        pump()
    }

    /// 编码器丢掉的画面：不马上重送。以前 16 ms 后重送同一张，编码器（低延迟码控把变化太小的帧整帧跳过）
    /// 再跳、再重送，日志里的丢帧被放大成每 2 秒上百（2026-11-08 mini：采集 11 fps 时丢 92）。画面接着在变时
    /// 下一张新画面自然会来；只有画面随后静止下来（`resendDelay` 内没有新采集帧），手机会停在更旧的画面上，
    /// 这时把它补发一次。补发的那张再被丢就算了：静止够久还有精修。
    /// `recovery`：被丢的是恢复帧。看的那端在等它、普通帧全跳过，屏幕静止时没有别的帧会把它带出来——
    /// 不能像普通帧那样重送一次就算了，每隔 `resendDelayNanos` 再来一次，直到编出来。
    private func resendIfStill(_ frame: RemoteCapturedFrame, recovery: Bool = false) {
        guard recovery || droppedCapture != frame.captureNanos else {
            droppedCapture = nil
            return
        }
        let capture = frame.captureNanos
        droppedCapture = capture
        // 只记时间戳，不攥着这张图：采集的表面池只有 `queueDepth` 张，多扣一张半秒，采集就可能出不了新帧。
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.resendDelayNanos))) { [weak self] in
            guard let self, !self.isStopped, self.pacer.pending == nil, self.droppedCapture == capture,
                  let last = self.lastFrame, last.captureNanos == capture else { return }
            self.offer(last)
        }
    }

    static let resendDelayNanos: UInt64 = 500_000_000

    /// 每 2 秒一行：编码器丢的帧分类、采集帧变了多少（info 级，只在有画面时）。
    private func logDiagnosticsIfDue(now: UInt64) {
        guard now &- lastDiagnosticsLog >= 2_000_000_000 else { return }
        lastDiagnosticsLog = now
        guard let line = diagnostics.drain() else { return }
        AppLogger.info("桌面编码诊断：" + line, category: RemoteLog.category)
    }

    // MARK: - 暂停（手机在后台）

    /// 手机退到后台 / 回到前台（`desktopPause`）。
    ///
    /// 暂停只是不编不发：采集照旧（只留最新一张，恢复时有画面可编），码控、QP 上限、链路估计都不碰——对它们来说
    /// 跟屏幕静止一阵没有区别（静止时同样一帧不发），回前台不用重新爬码率。帘幕、锁屏、连接与心跳也都不受影响。
    /// 恢复一律从关键帧接上：暂停前后手机可能跳过了帧，iOS 也可能在后台收走了硬解会话。恢复本身就当关键帧请求，
    /// 手机不用再另发一条（否则同一张画面会编两遍关键帧）。
    private func setPaused(_ paused: Bool) {
        if paused {
            guard !isPaused else { return }
            isPaused = true
            // 等着编的那张不编了；在途的照常等手机确认（后台的手机照收照确认，见 `RemoteDesktopReceiver.setPaused`）。
            _ = pacer.takePending()
            return
        }
        let wasPaused = isPaused
        isPaused = false
        forceKeyframe = true
        forceLTRRefresh = false
        // 光标在暂停期间没发：清掉记录，下一拍按当前位置补发。
        lastCursor = nil
        guard isLive, let lastFrame else { return }
        if pacer.pending == nil {
            offer(lastFrame)
        } else {
            pump()
        }
        if wasPaused {
            // 恢复后若画面一直静止，关键帧之后照常补一次精修。
            refined = false
            refineRetries = 0
            scheduleRefineCheck()
        }
    }

    // MARK: - 只看一个窗口时的几何

    /// 窗口挪了、改了大小，或者菜单伸出了窗口：注入与光标回报立刻按新的范围算；尺寸或占比变了才告诉主控端
    ///（光挪位置主控端不用知道）。开流成功的消息发出去之前先记着，`activate` 里补发。
    private func geometryChanged(_ geometry: RemoteDesktopFrameGeometry) {
        guard !isStopped else { return }
        targetBounds = geometry.bounds
        injector?.updateBounds(geometry.bounds)
        pendingGeometry = geometry
        if isLive { sendGeometryIfNeeded() }
    }

    private func popupsChanged(_ overlay: RemotePopupOverlay, payload: Data) {
        guard !isStopped, isLive else { return }
        injector?.updateReach(overlay.isGone ? nil : overlay.frame.offsetBy(dx: targetBounds.minX, dy: targetBounds.minY))
        link.sendOnQueue(RemoteMessage(.desktopPopupOverlay, channel: channel, payload: payload))
    }

    private func sendGeometryIfNeeded() {
        // 换尺寸途中报来的是过渡状态的范围：不发，放开时发最终的。
        guard retargetHold == nil, let geometry = pendingGeometry else { return }
        pendingGeometry = nil
        let previous = sentGeometry ?? .whole(display.bounds)
        guard geometry.differsVisibly(from: previous) else { return }
        sendGeometry(geometry)
    }

    /// 外部事件（例如远程触发切换原生全屏）后立刻在连接队列触发一次窗口全屏态与红绿灯重查。可在任意线程调。
    func refreshWindowChromeNow() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            chromeRetries = 0
            refreshWindowChrome()
        }
    }

    /// 发一份几何，带上视频帧此刻的像素尺寸（原地换过尺寸之后主控端要靠它知道）。
    private func sendGeometry(_ geometry: RemoteDesktopFrameGeometry, refreshesChrome: Bool = true) {
        sentGeometry = geometry
        var update = geometry.update
        update.streamWidth = width
        update.streamHeight = height
        let isFullScreen = display.windowID != nil
            && (knownAXFullScreen == true
                || RemoteDesktopWindows.fillsScreen(geometry.bounds, screen: CGDisplayBounds(display.id)))
        if isFullScreen {
            update.fullScreen = true
        }
        if sendsPopups, !isFullScreen, let knownButtons, knownButtons.count == 3 {
            update.windowButtons = knownButtons.flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
        }
        link.sendOnQueue(RemoteMessage(.desktopGeometry, channel: channel, payload: RemoteJSON.encode(update)))
        if refreshesChrome { refreshWindowChrome() }
    }

    /// 重新读一次窗口原生全屏态与红绿灯位置，变了就补发一份几何。窗口换了大小、进出全屏时位置与状态都会变。在连接队列上。
    private func refreshWindowChrome() {
        guard let windowChrome, !isStopped else { return }
        if isReadingChrome {
            needsChromeRefresh = true
            return
        }
        isReadingChrome = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let state = windowChrome()
            guard let self else { return }
            self.link.queue.async {
                self.isReadingChrome = false
                guard !self.isStopped else { return }
                let shouldRetryOnNil = self.sendsPopups ? Self.buttonRetryLimit : 4
                // 刚开流或拖拽改尺寸途中，系统窗口表与辅助功能里的窗口尺寸常有瞬时偏差，按位置对不上时返回 nil：
                // 保留已有 `knownButtons`（别清空退回左上角兜底块导致红绿灯跳动），并稍后重试以捕获取消遮挡或样式变化后的最新状态。
                guard let state else {
                    if self.needsChromeRefresh {
                        self.needsChromeRefresh = false
                        self.refreshWindowChrome()
                        return
                    }
                    if self.chromeRetries < shouldRetryOnNil {
                        self.chromeRetries += 1
                        self.link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.buttonRetryMillis)) { [weak self] in
                            self?.refreshWindowChrome()
                        }
                    }
                    return
                }
                let previousFullScreen = self.knownAXFullScreen == true
                let previousButtons = self.knownButtons
                self.knownAXFullScreen = state.isFullScreen
                if state.isFullScreen != true, let frames = state.buttons {
                    self.knownButtons = frames
                }
                let currentFullScreen = self.knownAXFullScreen == true
                let fullScreenChanged = currentFullScreen != previousFullScreen
                let buttonsChanged = self.sendsPopups && !currentFullScreen && self.knownButtons != previousButtons
                if buttonsChanged, let frames = self.knownButtons {
                    AppLogger.info("远程桌面：窗口红绿灯位置 \(frames.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" }.joined(separator: " "))",
                                   category: RemoteLog.category)
                }
                if fullScreenChanged {
                    AppLogger.info("远程桌面：窗口原生全屏态变为 \(currentFullScreen)", category: RemoteLog.category)
                }
                if (fullScreenChanged || buttonsChanged), self.isLive {
                    self.sendGeometry(self.sentGeometry ?? .whole(self.targetBounds), refreshesChrome: false)
                }
                if self.sendsPopups, state.isFullScreen != true, state.buttons == nil {
                    if self.chromeRetries < Self.buttonRetryLimit {
                        self.chromeRetries += 1
                        self.link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.buttonRetryMillis)) { [weak self] in
                            self?.refreshWindowChrome()
                        }
                    }
                } else {
                    self.chromeRetries = 0
                }
                if self.needsChromeRefresh {
                    self.needsChromeRefresh = false
                    self.refreshWindowChrome()
                }
            }
        }
    }

    // MARK: - 原地换尺寸

    /// 要原地换尺寸了（马上去改窗口大小）：从现在起到第一张新尺寸的画面出来，一张都不送、几何也不发，
    /// 主控端停在上一张画面上。可在任意线程调；之后要么调 `retarget`，要么调 `cancelRetargetHold`。
    ///
    /// 为什么要冻结（2026-11-18 user：换尺寸时画面闪）：改窗口大小到采集换成新尺寸之间有两段过渡——
    /// 1. 窗口已经变了、采集还是旧的那套：系统把新窗口等比缩进旧尺寸的画面、靠左上角放，并报来新的范围。
    ///    照发的话主控端先按「内容只占画面一角」重排一次。
    /// 2. 采集参数已经改了、新尺寸的第一帧还没出来：这时发了新的像素数，主控端拿新的排版去摆旧的画面，又跳一次。
    /// 冻结之后主控端只换一次：新的几何紧挨着新尺寸的第一帧（关键帧）发，它等那一帧到了再一起换。
    func holdForRetarget() {
        link.queue.async { [self] in
            guard !isStopped, isLive else { return }
            retargetHold = .resizing
            armRetargetHoldLimit()
        }
    }

    /// 冻结最多 `retargetHoldLimitMillis`：到点还没出新尺寸的画面就放开。在连接队列上。
    private func armRetargetHoldLimit() {
        retargetHoldGeneration &+= 1
        let generation = retargetHoldGeneration
        link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.retargetHoldLimitMillis)) { [weak self] in
            guard let self, self.retargetHoldGeneration == generation, self.retargetHold != nil else { return }
            AppLogger.info("远程桌面：原地换尺寸等了 \(Self.retargetHoldLimitMillis) ms 还没出新画面，先放开",
                           category: RemoteLog.category)
            self.releaseRetargetHold()
        }
    }

    /// 开流时窗口没能调成主控端要的大小（Mac 锁着屏，辅助功能改不动别的 App 的窗口，2026-11-25 真机）：
    /// 从第一帧起就一张都不送、几何也不发，直到窗口调好后 `retarget`（或放弃时 `retarget` 回原来的大小）。
    /// 主控端看到的第一帧就是调好尺寸的画面，不会先看到一张原尺寸、上下留黑边的。
    /// 要在 `start` 之前调（之后采到的帧才一张都漏不出去）；不像 `holdForRetarget` 那样到点自己放开。
    func holdUntilWindowFits() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            retargetHold = .awaitingFit
            retargetHoldGeneration &+= 1
            lastFrame = nil
        }
    }

    /// 尺寸没换成（窗口没了、流换了）：放开冻结，画面照旧走。可在任意线程调。
    func cancelRetargetHold() {
        link.queue.async { [self] in
            guard retargetHold != nil else { return }
            releaseRetargetHold()
        }
    }

    /// 放开冻结：先把最终的几何（点尺寸、视频像素数）发出去，画面随后跟上。在连接队列上。
    private func releaseRetargetHold() {
        retargetHold = nil
        retargetHoldGeneration &+= 1
        pendingGeometry = nil
        guard !isStopped else { return }
        if isLive { sendGeometry(.whole(display.bounds)) } else { sentGeometry = nil }
    }

    /// 只看一个窗口时窗口改了大小：同一条流接着用，采集目标、视频尺寸、编码器换成新的，下一帧是关键帧。
    /// 比停流再开少掉重开采集（一百多毫秒）和主控端停流、开流的来回。可在任意线程调。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {
        link.queue.async { [self] in
            guard !isStopped, width > 0, height > 0 else { return }
            let resized = width != self.width || height != self.height
            self.display = display
            targetBounds = display.bounds
            injector?.updateBounds(display.bounds)
            if resized {
                self.width = width
                self.height = height
                // 码率上下限按像素数定：按新尺寸重来。旁路精修的编码器按旧尺寸建的，放掉，下次精修时再建。
                let retargetRelayRTT: UInt64? = (video == nil && path.isInternet)
                    ? (link.linkFlowState?.roundTripNanos ?? rate.baselineLatency)
                    : nil
                rate = RemoteRateController(width: width, height: height, path: path, paced: video != nil,
                                            fullFrameRate: fullFrameRate, initialRTTNanos: retargetRelayRTT,
                                            now: DispatchTime.now().uptimeNanoseconds)
                appliedRate = rate.bitrate
                stats.setBitrate(rate.bitrate)
                stillEncoderRelease?.cancel()
                stillEncoderRelease = nil
                stillEncoder = nil
                refineBytes = [:]
                inStreamRefineBytes = nil
                refined = false
                refinedScene = false
                refinedChroma444 = false
                stillEncodingMajorNanos = nil
                lastMajorCaptureNanos = DispatchTime.now().uptimeNanoseconds
                hasUnrefinedHighQP = false
                lastObservedAverageQP = nil
                quality = RemoteQualityCap(now: DispatchTime.now().uptimeNanoseconds,
                                           floor: Self.qualityFloor(chroma444: streamChroma444))
                pendingScale = nil
                rebuildEncoder(scale: scaleSelector.current, from: scaleSelector.current, pacingRate: linkState?.pacingRate ?? 0)
                source.retarget(display: display, width: width, height: height)
            }
            pendingGeometry = nil
            if resized, let hold = retargetHold {
                // 新的几何等第一张新尺寸的画面出来时紧挨着它发（`captured`），主控端一次换完。
                retargetHold = .awaitingFrame
                // 从「等窗口调好」过来的没有时限，这里补上：新尺寸的画面迟迟不来也不能一直黑着。
                if hold == .awaitingFit { armRetargetHoldLimit() }
            } else {
                // 像素数没变（只挪了位置、或窗口改不动），或者没经过冻结：马上告诉主控端。
                releaseRetargetHold()
            }
            AppLogger.info("远程桌面：原地换尺寸，画面 \(width)×\(height)（窗口 \(Int(display.bounds.width))×\(Int(display.bounds.height)) 点）",
                           category: RemoteLog.category)
        }
    }

    // MARK: - 光标

    private func startCursorTimer() {
        guard let cursorLocation, cursorTimer == nil else { return }
        let interval = fullFrameRate >= 90 ? Self.cursorIntervalNanos / 2 : Self.cursorIntervalNanos
        let timer = DispatchSource.makeTimerSource(queue: link.queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(interval)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.isLive, !self.isPaused, let location = cursorLocation() else { return }
            let bounds = self.targetBounds
            let point = RemoteDesktopGeometry.normalized(location, displayBounds: bounds)
            let visible = bounds.contains(location)
            let cursor = RemoteDesktopCursor(x: point.x, y: point.y, visible: visible)
            guard cursor != self.lastCursor else { return }
            self.lastCursor = cursor
            self.link.sendOnQueue(RemoteMessage(.desktopCursor, channel: self.channel, payload: cursor.encoded()))
        }
        timer.resume()
        cursorTimer = timer
    }
}

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 剪贴板回传

    /// 手机第一次操作时开始看剪贴板：只查看的手机拿不到 Mac 的剪贴板。起点是此刻的版本，开流前就在剪贴板里的
    /// 东西不发。
    ///
    /// 读剪贴板全在 `clipboardQueue` 上（见它的注释）：2026-11-17 之前在连接队列上读，手机上拷的图经接力出现在
    /// Mac 的剪贴板里时，这一读卡了几十秒，手机的心跳没人回，每 4 秒判一次连接已死、重连重开流。
    private func startClipboardWatch() {
        guard let clipboard, clipboardTimer == nil else { return }
        let state = clipboardState
        // 起点排在定时器第一拍之前（同一条串行队列）。
        clipboardQueue.async { state.setSeen(clipboard.changeCount) }
        let timer = DispatchSource.makeTimerSource(queue: clipboardQueue)
        let interval = Int(Self.clipboardIntervalNanos)
        timer.schedule(deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.pollClipboard(clipboard) }
        timer.resume()
        clipboardTimer = timer
    }

    /// 在 `clipboardQueue` 上。
    private func pollClipboard(_ clipboard: any RemoteDesktopClipboardSource) {
        guard clipboardState.shouldRead(change: clipboard.changeCount),
              let text = clipboard.text(), let content = RemoteDesktopClipboard.message(for: text) else { return }
        link.queue.async { [weak self] in
            guard let self, self.isLive else { return }
            self.link.sendOnQueue(RemoteMessage(.desktopClipboard, channel: self.channel, payload: content.encoded()))
        }
    }

    /// 粘贴手机送来的内容，并且不把它当成 Mac 上的新拷贝回传：写剪贴板期间监视先停一下，写完把新的版本号记成
    /// 已经看过。在连接队列上；版本号在 `clipboardQueue` 上读。
    private func pasteWithoutEcho(_ injector: any RemoteDesktopInputSink, _ paste: (any RemoteDesktopInputSink) -> Void) {
        guard let clipboard else { return paste(injector) }
        let state = clipboardState
        state.beginPaste()
        paste(injector)
        clipboardQueue.async { state.endPaste(seen: clipboard.changeCount) }
    }
}

/// 剪贴板回传记的账：看过的版本号、有没有粘贴正在写剪贴板。连接队列和剪贴板队列都会碰，带锁。
nonisolated final class RemoteClipboardWatchState: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    private var pastes = 0

    func setSeen(_ change: Int) {
        lock.lock(); defer { lock.unlock() }
        seen = change
    }

    /// 这个版本号是新的、而且不是我们自己粘贴写进去的：记成看过，返回 true（该去读了）。
    func shouldRead(change: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pastes == 0, change != seen else { return false }
        seen = change
        return true
    }

    func beginPaste() {
        lock.lock(); defer { lock.unlock() }
        pastes += 1
    }

    func endPaste(seen change: Int) {
        lock.lock(); defer { lock.unlock() }
        pastes = max(0, pastes - 1)
        seen = change
    }
}

/// 发送端读数（探针与设置页用）：编码耗时、采集到手机解码完的往返、码率、丢帧。
nonisolated final class RemoteDesktopStreamerStats: @unchecked Sendable {
    struct Snapshot: Sendable {
        var captured = 0
        var sent = 0
        var keyframes = 0
        var refines = 0
        var congestionDrops = 0
        /// 码控主动丢掉的帧（编码器为守住码率不出这一帧）。
        var encoderDrops = 0
        /// 等到时限也没收齐的帧（公网直连才有）。
        var lostFrames = 0
        var fecGroupSizes: [Int] = []
        var bytes = 0
        var bitrate = 0
        var bitrateHistory: [Int] = []
        /// 编码耗时（ns），最近 600 帧。
        var encodeNanos: [UInt64] = []
        /// 采集 → 手机解码完并确认回到 Mac（ns），最近 600 帧。
        var roundTripNanos: [UInt64] = []
        var decodeMicros: [UInt32] = []
    }

    private let lock = NSLock()
    private var value = Snapshot()
    private static let window = 600

    func recordCapture() { lock.lock(); value.captured += 1; lock.unlock() }
    func recordDrop() { lock.lock(); value.congestionDrops += 1; lock.unlock() }
    func recordEncoderDrop() { lock.lock(); value.encoderDrops += 1; lock.unlock() }
    func recordLostFrames(_ count: Int) { lock.lock(); value.lostFrames += count; lock.unlock() }
    func recordFEC(_ groupSize: Int) { lock.lock(); value.fecGroupSizes.append(groupSize); lock.unlock() }

    func setBitrate(_ bitrate: Int) {
        lock.lock(); defer { lock.unlock() }
        guard bitrate != value.bitrate else { return }
        value.bitrate = bitrate
        value.bitrateHistory.append(bitrate)
    }

    func recordFrame(bytes: Int, encodeNanos: UInt64, keyframe: Bool, refine: Bool) {
        lock.lock(); defer { lock.unlock() }
        value.sent += 1
        value.bytes += bytes
        if keyframe { value.keyframes += 1 }
        if refine { value.refines += 1 }
        Self.push(&value.encodeNanos, encodeNanos)
    }

    func recordAck(latencyNanos: UInt64, decodeMicros: UInt32) {
        lock.lock(); defer { lock.unlock() }
        Self.push(&value.roundTripNanos, latencyNanos)
        Self.push(&value.decodeMicros, decodeMicros)
    }

    private static func push<T>(_ array: inout [T], _ element: T) {
        array.append(element)
        if array.count > window { array.removeFirst(array.count - window) }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// 连接队列上的桌面消息分发：确认、输入、关键帧请求直接交给对应通道的发送端，不经主线程。
/// 发送端只在开流成功后挂上来，所以「没通过配对的连接发桌面输入」在这里自然落空。
nonisolated final class RemoteDesktopRoute: @unchecked Sendable {
    private let queue: DispatchQueue
    /// 只在 `queue` 上读写（按通道号支持同一连接上的多路并发桌面流）。
    private var streamers: [UInt32: RemoteDesktopStreamer] = [:]

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func add(_ streamer: RemoteDesktopStreamer) {
        queue.async { self.streamers[streamer.channel] = streamer }
    }

    func remove(channel: UInt32) {
        queue.async { self.streamers.removeValue(forKey: channel) }
    }

    /// 兼容旧单路调用：设置唯一发送端或清空。
    func set(_ streamer: RemoteDesktopStreamer?) {
        queue.async {
            self.streamers.removeAll()
            if let streamer { self.streamers[streamer.channel] = streamer }
        }
    }

    /// 在连接队列上处理经 RDMA QP0 直达的输入事件。
    func handleRDMAInput(channel: UInt32, sequence: UInt32, payload: Data) {
        queue.async {
            self.streamers[channel]?.handleRDMAInput(sequence: sequence, payload: payload)
        }
    }

    /// 在连接队列上调用。返回 true = 这是桌面流的消息，已处理（或已按通道不符丢弃）。
    func handle(_ message: RemoteMessage) -> Bool {
        switch message.kind {
        case .desktopAck, .desktopInput, .desktopKeyframe, .desktopPaste, .desktopPasteChunk, .desktopVideoLost,
             .desktopPause, .desktopRegion, .desktopPasteFile:
            streamers[message.channel]?.handle(message)
            return true
        default:
            return false
        }
    }
}

/// 编码器丢帧的诊断计数（连接队列上用）。区分「编码器把在变的画面当成没变跳过」与「画面本来就几乎没变」。
nonisolated struct RemoteEncoderDiagnostics {
    private var captured = 0
    private var identical = 0
    private var captureChanges: [Double] = []
    private var dropNormal = 0
    private var dropRefresh = 0
    private var dropKeyframe = 0
    private var dropChanges: [Double] = []
    private var sentChanges: [Double] = []

    mutating func recordCapture(change: Double?) {
        captured += 1
        guard let change else { return }
        if change == 0 { identical += 1 }
        captureChanges.append(change)
    }

    mutating func recordDrop(keyframe: Bool, refresh: Bool, change: Double?) {
        if keyframe { dropKeyframe += 1 } else if refresh { dropRefresh += 1 } else { dropNormal += 1 }
        if let change { dropChanges.append(change) }
    }

    mutating func recordSent(change: Double?) {
        if let change { sentChanges.append(change) }
    }

    /// 这一段的一行摘要并清零；什么都没发生时返回 nil。
    mutating func drain() -> String? {
        defer { self = RemoteEncoderDiagnostics() }
        guard captured > 0 || dropNormal + dropRefresh + dropKeyframe > 0 else { return nil }
        func spread(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "—" }
            let sorted = values.sorted()
            func pct(_ q: Double) -> String {
                String(format: "%.1f%%", sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] * 100)
            }
            return "p50 \(pct(0.5)) / p95 \(pct(0.95))"
        }
        return "编码器丢 普通 \(dropNormal) 刷新 \(dropRefresh) 关键帧 \(dropKeyframe)｜采集 \(captured) 帧，"
            + "与上一张完全相同 \(identical)，变化面积 \(spread(captureChanges))｜被丢的帧变化 \(spread(dropChanges))"
            + "｜发出的帧变化 \(spread(sentChanges))"
    }
}

/// 视频延迟分段（连接队列上用，随码控日志每 2 s 一行）：主流一帧从采集到手机确认，时间都花在哪。
///
/// 各段（Mac 单调时钟）：
/// - 采集交出：ScreenCaptureKit 给的采集时刻 → 帧到连接队列（含采集缩放）。
/// - 等编码：帧到连接队列 → 送进编码器（在途满、帧间隔）。这一段按「采集时刻 → 送编码」算，含上一段。
/// - 编码：送进编码器 → 编好回到连接队列。
/// - 发出到手机解码前：编好交给传输 → 确认回到 Mac，扣掉手机报的解码耗时。含发送节奏排队、链路去程、手机收齐与
///   排队、确认的回程；直连上要再分只能靠手机的钟，这里不分。
/// - 手机解码：手机确认里带的解码耗时。
/// 精修帧、解坏的帧不计（它们量的是自己多大，不是固定开销）。
nonisolated struct RemoteLatencyBreakdown {
    private struct Sent {
        var capture: UInt64
        var submitted: UInt64
        var encoded: UInt64
    }

    private var pending: [UInt32: Sent] = [:]
    private var captureDelivery: [UInt64] = []
    private var waits: [UInt64] = []
    private var encodes: [UInt64] = []
    private var transits: [UInt64] = []
    private var decodes: [UInt64] = []
    private var totals: [UInt64] = []
    private static let maxPending = 600

    mutating func recordCaptureDelivery(_ nanos: UInt64) {
        captureDelivery.append(nanos)
    }

    /// 主流一帧编好交给传输。`encodeNanos` = 送进编码器到编好。
    mutating func recordSent(sequence: UInt32, captureNanos: UInt64, encodeNanos: UInt64, now: UInt64) {
        if pending.count >= Self.maxPending, let oldest = pending.min(by: { $0.value.encoded < $1.value.encoded }) {
            pending.removeValue(forKey: oldest.key)
        }
        let submitted = now &- min(encodeNanos, now)
        pending[sequence] = Sent(capture: captureNanos, submitted: max(submitted, captureNanos), encoded: now)
    }

    mutating func recordAck(sequence: UInt32, decodeMicros: UInt32, now: UInt64) {
        guard let sent = pending.removeValue(forKey: sequence), now >= sent.encoded else { return }
        let decode = UInt64(decodeMicros) * 1000
        let transit = now - sent.encoded
        waits.append(sent.submitted &- sent.capture)
        encodes.append(sent.encoded &- sent.submitted)
        transits.append(transit > decode ? transit - decode : 0)
        decodes.append(decode)
        totals.append(now &- sent.capture)
    }

    mutating func forget(sequence: UInt32) {
        pending.removeValue(forKey: sequence)
    }

    /// 这一段的 p50 / p95（毫秒）一行并清零；这段没有确认过的主流帧时 nil。
    mutating func drain() -> String? {
        defer {
            captureDelivery = []
            waits = []
            encodes = []
            transits = []
            decodes = []
            totals = []
        }
        guard !totals.isEmpty else { return nil }
        func spread(_ values: [UInt64]) -> String {
            guard !values.isEmpty else { return "—" }
            let sorted = values.sorted()
            func pct(_ q: Double) -> Double { Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]) / 1e6 }
            return String(format: "%.0f/%.0f", pct(0.5), pct(0.95))
        }
        return "p50/p95 ms｜采集交出 \(spread(captureDelivery))｜采集→送编码 \(spread(waits))｜编码 \(spread(encodes))"
            + "｜发出→确认（扣手机解码，含节奏、链路往返、手机收齐）\(spread(transits))｜手机解码 \(spread(decodes))"
            + "｜合计 \(spread(totals))（\(totals.count) 帧）"
    }
}
