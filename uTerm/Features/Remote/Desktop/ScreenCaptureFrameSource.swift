import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit 采集一块显示器（调研 §3.2），或只采一个窗口（`display.windowID` 不为 nil）。
///
/// 只采一个窗口时（2026-11-17 探针，macOS 27.2.1）：
/// - 窗口被别的窗口挡住、一半在屏幕外都照采；面板、子窗口、弹出的菜单也在画面里。只有一种情形一帧都不出：
///   开流那一刻它正被同一个 App 的另一个窗口整个盖住（被别的 App 的窗口盖住、或者流已经在跑时才被盖住，都照出）。
///   没完全摸清，而且点击只会落到最上面的窗口上，所以开流前一律先把窗口提到最前（`RemoteDesktopWindows.raise`）。
/// - 输出尺寸开流后不变。窗口改大小、菜单伸出窗口时，系统把新的范围等比缩进同一帧、靠左上角放；每帧附带的几何
///   解成 `RemoteDesktopFrameGeometry` 报给 `observeGeometry` 的回调。
/// - 画面不变时系统照样一帧帧地出（`dirtyRects` 恒为整帧，不出 `idle`）：这里逐字节和上一张比，一样就不交出去，
///   否则静止精修永远轮不到、编码器也一直空转。
///
/// - 输出 4:2:0（`420v`，或 10-bit 的 `x420`）IOSurface，交给编码器。
/// - 缩放：SCK 只做整数倍缩小（`RemoteDesktopGeometry.captureSize`）；还要再缩时采 BGRA，运动帧由
///   `RemoteFastFrameScaler`（VideoToolbox，专用缩放硬件）缩到视频尺寸并转 4:2:0；静止精修时
///   `refinedImage(of:)` 拿最后一张原始采集用 `RemoteFrameScaler` 的 Lanczos 重缩（SCK 自己缩非整数倍会让字
///   发软、滚动时闪烁）。
///   采集尺寸正好等于视频尺寸时 SCK 直接出 4:2:0，零拷贝。
/// - 屏幕静止时 SCK 只出 `idle` 状态的帧，这里不交出去 → 不编码不发送，空闲带宽≈0。
/// - 一直只有一小块在变时把采集降到 30 fps，大面积变化立刻回满帧（`RemoteCaptureRateGovernor`，看每帧的
///   `dirtyRects`）。编码器的期望帧率由发送端按实际到达间隔自己跟上，这里不管。
/// - `showsCursor = false`：光标位置单独发，手机本地画（光标移动不触发编码）。
/// - 只在有人看的时候存在：桌面流结束即 `stopCapture`，不在后台空转。
nonisolated final class ScreenCaptureFrameSource: NSObject, RemoteDesktopFrameSource, SCStreamOutput, SCStreamDelegate,
    @unchecked Sendable {
    /// 采集目标与要出的画面尺寸。只看一个窗口时原地换尺寸会改（`retarget`，在 `queue` 上改）。
    private var display: RemoteDesktopDisplay
    private var width: Int
    private var height: Int
    private let frameRate: Int
    private let tenBit: Bool
    private let chroma444: Bool
    /// 主流输出 10-bit 4:2:0 时，静止精修是否从保留的最新原始 BGRA 采集重出 10-bit 4:4:4（`xf44`）。
    private let stillChroma444: Bool
    /// 雷电 RDMA 零编码数据面活跃时，尺寸在单 MR 上限内直接让 SCStream 零拷贝输出 `32BGRA`/`l10r` `IOSurface`。
    private var preferRawBGRA: Bool
    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.capture", qos: .userInteractive)
    private let refineWorkQueue = DispatchQueue(label: "com.uozi.uTerm.remote.refine", qos: .userInitiated)
    private let lock = NSLock()
    private let refineScaleLock = NSLock()
    private var stream: SCStream?
    private var contentFilter: SCContentFilter?
    /// 整屏采集监听幕帘窗口变化，动态刷新 `SCContentFilter(display:excludingWindows:)`。受 `lock` 保护。
    private var curtainObserver: NSObjectProtocol?
    private var curtainRefreshTask: Task<Void, Never>?
    private var curtainFilterGeneration: UInt64 = 0
    /// 和 `contentFilter` 配套的 `sourceRect`：静止精修单独截图时要一样地取。
    private var contentSourceRect = CGRect.zero
    private var currentContentFraction = CGSize(width: 1, height: 1)
    /// 采集尺寸比视频大或需 4:4:4 转换时挂上。非整数倍缩小 / 区域裁剪优先走 `metalScaler`（实时线性光 Lanczos-3，
    /// 约 1.6 ms）；1:1 格式转换走 `fastScaler`（专用像素转换硬件，GPU≈0）；两者都不可用时回退 `scaler`（Core Image）。
    private var scaler: RemoteFrameScaler?
    private var metalScaler: RemoteMetalLanczosScaler?
    private var fastScaler: RemoteFastFrameScaler?
    /// `scaler` 及 4:4:4 静止精修缩放器（`refinedImage` 在 `link.queue` 上调用，独立实例避免与采集队列争用）。
    private var refineScaler: RemoteFrameScaler?
    private var stillRefineMetalScaler: RemoteMetalLanczosScaler?
    private var stillRefineFastScaler: RemoteFastFrameScaler?
    private var stillRefineFallbackScaler: RemoteFrameScaler?
    /// 最后交出去的那帧（缩过的）与它的原始采集：精修时据此重缩。受 `lock` 保护。
    private var lastScaled: CVPixelBuffer?
    private var lastRaw: CVPixelBuffer?
    /// 以下只在 `queue` 上用：采集帧率的调速、当前配置（改帧率时整份交回 SCK）、采集尺寸。
    private var governor: RemoteCaptureRateGovernor
    private var configuration: SCStreamConfiguration?
    private var captureFrameSize = CGSize.zero
    /// 原地换尺寸之后在等的采集尺寸（像素）和开始等的时刻：到这个尺寸的帧出来之前，旧尺寸的帧不交出去。
    private var awaitedCaptureSize: (width: Int, height: Int, since: UInt64)?
    /// 最多等这么久，系统一直不出新尺寸的帧就不等了。
    static let retargetWaitNanos: UInt64 = 1_000_000_000
    private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
    private var onStop: (@Sendable (Error?) -> Void)?
    /// 以下只在按窗口采集时用。`onGeometry` 在 `start` 之前设好、之后不变；其余只在 `queue` 上用。
    private var onGeometry: (@Sendable (RemoteDesktopFrameGeometry) -> Void)?
    private var lastGeometry: RemoteDesktopFrameGeometry?
    private var windowOwnerPID: pid_t?
    /// 从什么时候起在系统的窗口表里查不到要看的窗口（nil = 查得到）。
    private var missingSince: UInt64?
    private var cachedUnionLookup: (screenRect: CGRect, capturedSize: CGSize, origin: CGPoint)?
    /// 两种采法（为什么要两种见 `RemoteWindowCapturePlanner`）：`isFixed` 时框住窗口在屏幕上的那一块、只采这扇窗；
    /// 否则跟着窗口采（系统把伸出去的菜单一起缩进画面）。
    private var capturePlanner = RemoteWindowCapturePlanner()
    /// 主控端会把伸出窗口的菜单另画一层时有：这时一直框住采，伸出去的那块由 `popupCapture` 单独截。
    private var onPopupOverlay: (@Sendable (RemotePopupOverlay) -> Void)?
    private var popupCapture: RemotePopupOverlayCapture?
    private var fixedCapture: FixedWindowCapture?
    private var followFilter: SCContentFilter?
    private var isFixed = false
    /// 看的窗口所属的 App 正拿几扇高层级的窗口拼成整屏（`RemoteDesktopWindows.OwnFullScreen`）：采它在这块屏上的全部窗口。
    /// 这是那块屏的范围，`isFixed` 这时也是 true（同样按屏幕上的范围采，只是 filter 不同）。退出的动画里那几扇已经不铺满、
    /// 主窗口还没回来，照旧这么采。
    private var ownFullScreen: CGRect?
    private var ownFullScreenCapture: OwnFullScreenCapture?
    /// 最近一次框住的范围（全局坐标）。窗口已经不在那儿了、还按它采的帧不交出去。
    private var fixedRegion: CGRect?
    private var fixedSourceRect = CGRect.zero
    private var pendingChanges: [(change: CaptureChange, stream: SCStream)] = []
    private var isApplyingChange = false
    private var layoutCheckedAt: UInt64 = 0
    /// 窗口的位置大小有多久没变了：正在动时跟着窗口采，停稳再框住。
    private var windowLayout: (bounds: CGRect, since: UInt64)?
    private static let layoutCheckNanos: UInt64 = 8_000_000
    private static let idleLayoutCheckNanos: UInt64 = 100_000_000
    private static let layoutSettleNanos: UInt64 = 150_000_000
    /// 上一张原始采集与它的 IOSurface seed：和新来的比，一样就丢。
    private var previousCapture: CVPixelBuffer?
    private var previousSurfaceSeed: UInt32?
    /// 主控端放大后只取这一块（nil = 整块）。只有采集比视频大（要缩）时才有意义：采集本来就是视频尺寸时已经是
    /// 原生像素，裁了也不会更清楚。只在 `queue` 上用。
    private var region: RemoteDesktopRegion?
    /// 最后一张原始采集：区域一换就拿它按新的一块重出一帧（屏幕静止时系统不会再送帧来）。只在 `queue` 上用。
    private var lastCapture: CVPixelBuffer?
    /// 开流时定的采集尺寸（按整数倍缩小的那一档）。按区域取时换成原生像素，回到整块再换回来。只在 `queue` 上用。
    private var baseCaptureSize = (width: 0, height: 0)
    /// 最后交出去那帧取的是哪一块、裁的像素矩形：精修重缩时照样裁。受 `lock` 保护。
    private var lastRegion: RemoteDesktopRegion?
    private var lastCrop: CGRect?

    /// 等可采集列表里出现这块屏最多多久、隔多久问一次。
    static let listingLimit: Duration = .seconds(2)
    static let listingRetry: Duration = .milliseconds(25)
    /// 幕帘窗口刚挂上时等它们全部出现在 `SCShareableContent` 列表里的上限与轮询间隔。
    static let curtainListingLimit: Duration = .milliseconds(250)
    static let curtainListingRetry: Duration = .milliseconds(25)

    init(display: RemoteDesktopDisplay, width: Int, height: Int, tenBit: Bool, chroma444: Bool = false,
         stillChroma444: Bool = false, frameRate: Int = 60, preferRawBGRA: Bool = false) {
        self.display = display
        self.width = width
        self.height = height
        self.tenBit = tenBit
        self.chroma444 = chroma444
        self.stillChroma444 = stillChroma444 && !chroma444
        self.frameRate = frameRate
        self.preferRawBGRA = preferRawBGRA
        governor = Self.makeGovernor(frameRate: frameRate)
    }

    /// 4K/5K 大屏上单栏终端滚动或挪小窗口往往只占整屏 1%–6%：原先 8% 阈值 + 1s 降 30fps 会让常规滚动与
    /// 带状态栏微动的桌面长期卡在 30–53fps。`< 0.4%` 小变化满 3s 先降到 60/30fps，若仅剩 `< 0.15%` 菜单栏/光标纯微闪
    /// 持续满 3s 再下探到 24/20fps 省电，一旦用户触控/按键（`noteUserInput`）或变化 `>= 0.4%` 立即回满帧。
    private static func makeGovernor(frameRate: Int) -> RemoteCaptureRateGovernor {
        RemoteCaptureRateGovernor(fullRate: frameRate,
                                  reducedRate: frameRate >= 90 ? 60 : RemoteCaptureRateGovernor.reducedRate,
                                  smallFraction: 0.004,
                                  reduceAfterNanos: 3_000_000_000,
                                  idleRate: frameRate >= 90 ? 24 : 20,
                                  idleFraction: 0.0015,
                                  idleAfterNanos: 3_000_000_000)
    }

    /// 整屏采集是否应跳过未真正变化的一帧：
    /// 1) 首帧绝不跳过；2) `dirtyRects` 明确为空时直接跳过；3) `< 0.4%` 微噪点帧若 `IOSurface` 种子或像素完全未变也直接跳过，
    /// 避免菜单栏读数/合成器空拍驱动 60fps 重复编码与手机硬解空转，同时让大面积滚动（`>= 0.4%`）零比对开销直通。
    static func shouldSkipWholeDisplayFrame(hasPreviousFrame: Bool, dirtyRects: [CGRect]?, dirtyFraction: Double?,
                                            identicalSurface: () -> Bool) -> Bool {
        guard hasPreviousFrame else { return false }
        if let dirtyRects, dirtyRects.isEmpty { return true }
        if (dirtyFraction ?? 1) < 0.004, identicalSurface() { return true }
        return false
    }

    static func outputPixelFormat(tenBit: Bool, chroma444: Bool) -> OSType {
        if chroma444 {
            return tenBit ? kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
                : kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        }
        return tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void) {
        queue.sync { onPopupOverlay = handler }
    }

    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void) {
        lock.lock(); defer { lock.unlock() }
        onGeometry = handler
    }

    private struct ScalerBundle {
        var capture: (width: Int, height: Int)
        var outputFormat: OSType
        var scaler: RemoteFrameScaler?
        var metalScaler: RemoteMetalLanczosScaler?
        var fastScaler: RemoteFastFrameScaler?
        var stillMetalScaler: RemoteMetalLanczosScaler?
        var stillFastScaler: RemoteFastFrameScaler?
        var stillFallbackScaler: RemoteFrameScaler?
    }

    private func makeScalers(displayPixels: CGSize, width: Int, height: Int) -> ScalerBundle {
        let useRawRDMA = preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height)
        // 雷电 RDMA 零编码模式：10-bit 通道用原生 `'l10r'`（10-bit Display P3，同为 4 BPP = 0 额外带宽），
        // 8-bit 通道用 `32BGRA`。1:1 采集时由 SCStream 硬件零拷贝直出。
        let outputFormat: OSType = if useRawRDMA {
            tenBit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
        } else {
            Self.outputPixelFormat(tenBit: tenBit, chroma444: chroma444)
        }
        let capture = RemoteDesktopGeometry.captureSize(displayPixels: displayPixels, stream: (width, height))
        let needsScaler = capture != (width, height) || (!useRawRDMA && chroma444)
        let scaler = needsScaler ? RemoteFrameScaler(width: width, height: height, outputFormat: outputFormat) : nil
        let metalScaler = scaler != nil ? RemoteMetalLanczosScaler(width: width, height: height, outputFormat: outputFormat) : nil
        let fastScaler = scaler != nil ? RemoteFastFrameScaler(width: width, height: height, outputFormat: outputFormat) : nil
        let stillFormat = Self.outputPixelFormat(tenBit: tenBit, chroma444: true)
        let stillMetal = (stillChroma444 && needsScaler)
            ? RemoteMetalLanczosScaler(width: width, height: height, outputFormat: stillFormat) : nil
        let stillFast = stillChroma444 ? RemoteFastFrameScaler(width: width, height: height, outputFormat: stillFormat) : nil
        let stillFallback = stillChroma444 ? RemoteFrameScaler(width: width, height: height, outputFormat: stillFormat) : nil
        return ScalerBundle(capture: capture, outputFormat: outputFormat,
                            scaler: scaler, metalScaler: metalScaler, fastScaler: fastScaler,
                            stillMetalScaler: stillMetal, stillFastScaler: stillFast, stillFallbackScaler: stillFallback)
    }

    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws {
        let filter: SCContentFilter
        var sourceRect = CGRect.zero
        if let windowID = display.windowID {
            let window = try await windowCapture(windowID)
            let full = window.ownFullScreen.flatMap { bounds in window.app?.capture(for: bounds).map { (capture: $0, bounds: bounds) } }
            let region = full?.bounds ?? window.frame
            let fixed = (full?.capture ?? window.fixed).flatMap { fixed in fixed.sourceRect(for: region).map { (fixed.filter, $0) } }
            filter = fixed?.0 ?? window.follow
            sourceRect = fixed?.1 ?? .zero
            queue.sync {
                windowOwnerPID = window.pid
                followFilter = window.follow
                fixedCapture = window.fixed
                isFixed = fixed != nil
                fixedSourceRect = sourceRect
                pendingChanges = []
                isApplyingChange = false
                fixedRegion = fixed != nil ? region : nil
                ownFullScreenCapture = window.app
                ownFullScreen = full?.bounds
                popupCapture = onPopupOverlay.flatMap { handler in
                    window.fixed.map {
                        RemotePopupOverlayCapture(windowID: windowID, displayFrame: $0.displayFrame,
                                                  pixelScale: RemoteDesktopWindows.pixelScale(of: display.id), onChange: handler)
                    }
                }
            }
        } else {
            filter = try await displayFilter()
        }
        let configuration = SCStreamConfiguration()
        let bundle = makeScalers(displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
                                 width: width, height: height)
        let scaler = bundle.scaler
        let metalScaler = bundle.metalScaler
        let fastScaler = bundle.fastScaler
        if scaler != nil {
            configuration.width = bundle.capture.width
            configuration.height = bundle.capture.height
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
        } else {
            configuration.width = width
            configuration.height = height
            configuration.pixelFormat = bundle.outputFormat
        }
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // 色域要显式给：不设时 SCK 跟着显示器自己的色域出码值（内建屏、Studio Display 都是 P3 级，
        // 外接 sRGB 屏又是 sRGB），而帧上的标注恒为 709，不随 `colorSpaceName` 变（调研 §14.3）。
        // 固定 Display P3，编码器才能标得对（见 `RemoteVideoEncoder`）。
        let useRawRDMA = preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height)
        configuration.colorSpaceName = CGColorSpace.displayP3
        // RDMA 零编码模式不人为限频：minimumFrameInterval = .zero 紧跟原生刷新率；
        // queueDepth = 6 留足余量，避免 previousCapture + lastFrame + rdmaPendingFrame + XPC 在途表面同时持有 3–4 张而饿死 120Hz 采集池。
        configuration.minimumFrameInterval = useRawRDMA ? .zero : CMTime(value: 1, timescale: CMTimeScale(frameRate))
        configuration.queueDepth = useRawRDMA ? 6 : Self.recommendedQueueDepth(frameRate: frameRate, hasScaler: scaler != nil)
        configuration.showsCursor = false
        configuration.scalesToFit = true
        configuration.capturesAudio = false
        if display.windowID != nil {
            // 单窗采集关闭远端窗口自带阴影并保持不透明，由主控端本地 NSWindow 渲染唯一一层原生阴影，彻底消除双层叠影。
            configuration.ignoreShadowsSingleWindow = true
            configuration.ignoreShadowsDisplay = true
            configuration.shouldBeOpaque = true
            configuration.sourceRect = sourceRect
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        let frameSize = CGSize(width: configuration.width, height: configuration.height)
        lock.withLock {
            refineScaler = scaler
            stillRefineMetalScaler = bundle.stillMetalScaler
            stillRefineFastScaler = bundle.stillFastScaler
            stillRefineFallbackScaler = bundle.stillFallbackScaler
        }
        queue.sync {
            self.scaler = scaler
            self.metalScaler = metalScaler
            self.fastScaler = fastScaler
            self.configuration = configuration
            self.captureFrameSize = frameSize
            self.baseCaptureSize = (configuration.width, configuration.height)
        }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let needsCurtainRefresh = install(stream: stream, filter: filter, sourceRect: configuration.sourceRect,
                                          onFrame: onFrame, onStop: onStop)
        do {
            try await stream.startCapture()
        } catch {
            stop()
            throw error
        }
        if needsCurtainRefresh {
            refreshDisplayFilterForCurtain()
        }
    }

    static func recommendedQueueDepth(frameRate: Int, hasScaler: Bool) -> Int {
        frameRate > 60 ? 10 : (hasScaler ? 8 : 7)
    }

    /// 只含这一个窗口的 filter。窗口刚被提到最前、刚换了桌面时列表里可能还没有它：同显示器一样等一会儿。
    private func windowCapture(_ windowID: UInt32) async throws
        -> (follow: SCContentFilter, fixed: FixedWindowCapture?, frame: CGRect, pid: pid_t?,
            app: OwnFullScreenCapture?, ownFullScreen: CGRect?) {
        let clock = ContinuousClock()
        let started = clock.now
        while true {
            let full = RemoteDesktopWindows.viewed(id: windowID)?.full
            // App 自己做的全屏：看的窗口藏着，只列屏幕上的就没有它。
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: full == nil)
            if let window = content.windows.first(where: { $0.windowID == windowID }) {
                let display = content.displays.first { $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) }
                let fixed = display.map {
                    FixedWindowCapture(filter: SCContentFilter(display: $0, including: [window]), displayFrame: $0.frame)
                }
                return (SCContentFilter(desktopIndependentWindow: window), fixed, window.frame, window.owningApplication?.processID,
                        window.owningApplication.map { OwnFullScreenCapture(app: $0, displays: content.displays) },
                        full?.backdrop.bounds)
            }
            if clock.now - started >= Self.listingLimit { throw RemoteDesktopCaptureError.windowNotFound }
            try? await Task.sleep(for: Self.listingRetry)
        }
    }

    private func displayFilter() async throws -> SCContentFilter {
        // 显示器刚醒来、虚拟屏刚建好时，可采集列表要过一会儿才有它：找不到就隔一会儿再问，最多约 2 秒。
        // 隔 25 ms 问一次（一次约 7 ms）：以前隔 200 ms，刚建好的虚拟屏第一次问不到，白等 200 ms
        //（2026-11-16 mini：建屏后的开屏「第一帧已发出」一组 89–140 ms、一组 325–375 ms）。
        var target: SCDisplay?
        var lastContent: SCShareableContent?
        let clock = ContinuousClock()
        let started = clock.now
        var attempts = 0
        while true {
            attempts += 1
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            lastContent = content
            target = content.displays.first(where: { $0.displayID == display.id })
            if target != nil || clock.now - started >= Self.listingLimit { break }
            try? await Task.sleep(for: Self.listingRetry)
        }
        if attempts > 1 {
            AppLogger.notice("远程桌面：采集列表第 \(attempts) 次才有这块屏（等了 \(RemoteConnectTrace.millis(clock.now - started)) ms）",
                             category: RemoteLog.category)
        }
        guard var resolvedTarget = target else {
            throw RemoteHeadlessDisplay.screenSharingHoldsDisplay()
                ? RemoteDesktopCaptureError.heldByScreenSharing : RemoteDesktopCaptureError.displayNotFound
        }
        var excludedIDs = RemoteCurtain.excludedWindowIDs
        var excluded = excludedIDs.isEmpty ? [] : (lastContent?.windows.filter { excludedIDs.contains($0.windowID) } ?? [])
        // 幕帘面板刚创建时进入 SCShareableContent 列表可能有数帧延迟，短轮询直至全部幕帘窗口入表再建 filter。
        if !excludedIDs.isEmpty, excluded.count < excludedIDs.count {
            let curtainDeadline = clock.now + Self.curtainListingLimit
            while !Task.isCancelled, clock.now < curtainDeadline {
                try? await Task.sleep(for: Self.curtainListingRetry)
                guard let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
                    continue
                }
                if let latestTarget = refreshed.displays.first(where: { $0.displayID == display.id }) {
                    resolvedTarget = latestTarget
                }
                excludedIDs = RemoteCurtain.excludedWindowIDs
                excluded = excludedIDs.isEmpty ? [] : refreshed.windows.filter { excludedIDs.contains($0.windowID) }
                if excludedIDs.isEmpty || excluded.count >= excludedIDs.count { break }
            }
        }
        return SCContentFilter(display: resolvedTarget, excludingWindows: excluded)
    }

    private func isCurrentCurtainGeneration(_ generation: UInt64) -> Bool {
        lock.withLock { stream != nil && curtainFilterGeneration == generation }
    }

    private func refreshDisplayFilterForCurtain() {
        let displayID = display.id
        let generation: UInt64? = lock.withLock {
            guard stream != nil else { return nil }
            curtainFilterGeneration &+= 1
            return curtainFilterGeneration
        }
        guard let generation else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let deadline = clock.now + Self.curtainListingLimit
            var target: SCDisplay?
            var excluded: [SCWindow] = []
            while true {
                guard !Task.isCancelled, self.isCurrentCurtainGeneration(generation) else { return }
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                   let found = content.displays.first(where: { $0.displayID == displayID }) {
                    target = found
                    let excludedIDs = RemoteCurtain.excludedWindowIDs
                    excluded = excludedIDs.isEmpty ? [] : content.windows.filter { excludedIDs.contains($0.windowID) }
                    if excludedIDs.isEmpty || excluded.count >= excludedIDs.count { break }
                }
                if clock.now >= deadline { break }
                try? await Task.sleep(for: Self.curtainListingRetry)
            }
            guard !Task.isCancelled, let target else { return }
            let filter = SCContentFilter(display: target, excludingWindows: excluded)
            let activeStream: SCStream? = self.lock.withLock {
                guard let s = self.stream, self.curtainFilterGeneration == generation else { return nil }
                return s
            }
            guard let activeStream else { return }
            nonisolated(unsafe) let updatedFilter = filter
            nonisolated(unsafe) let targetStream = activeStream
            self.queue.async { [weak self] in
                guard let self, self.isCurrentCurtainGeneration(generation) else { return }
                self.enqueue(.curtainFilter(updatedFilter, generation: generation), on: targetStream)
            }
        }
        lock.withLock {
            guard self.stream != nil, self.curtainFilterGeneration == generation else {
                task.cancel()
                return
            }
            curtainRefreshTask?.cancel()
            curtainRefreshTask = task
        }
    }

    private func install(stream: SCStream, filter: SCContentFilter, sourceRect: CGRect,
                         onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
                         onStop: @escaping @Sendable (Error?) -> Void) -> Bool {
        var needsCurtainRefresh = false
        lock.lock()
        self.onFrame = onFrame
        self.onStop = onStop
        self.stream = stream
        self.contentFilter = filter
        self.contentSourceRect = sourceRect
        self.currentContentFraction = CGSize(width: 1, height: 1)
        if display.windowID == nil, self.stream != nil {
            if let existing = self.curtainObserver {
                NotificationCenter.default.removeObserver(existing)
                self.curtainObserver = nil
            }
            self.curtainObserver = NotificationCenter.default.addObserver(
                forName: RemoteCurtain.windowsDidChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.refreshDisplayFilterForCurtain()
            }
            needsCurtainRefresh = !RemoteCurtain.excludedWindowIDs.isEmpty
        }
        lock.unlock()
        return needsCurtainRefresh
    }

    func stop() {
        lock.lock()
        let stream = self.stream
        let observer = self.curtainObserver
        let refreshTask = self.curtainRefreshTask
        self.curtainFilterGeneration &+= 1
        self.stream = nil
        self.contentFilter = nil
        self.curtainObserver = nil
        self.curtainRefreshTask = nil
        self.currentContentFraction = CGSize(width: 1, height: 1)
        onFrame = nil
        onStop = nil
        lastScaled = nil
        lastRaw = nil
        lock.unlock()
        refreshTask?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        queue.async {
            self.previousCapture = nil
            self.previousSurfaceSeed = nil
            self.lastCapture = nil
            self.cachedUnionLookup = nil
            self.pendingChanges = []
            self.isApplyingChange = false
            self.popupCapture?.stop()
            self.popupCapture = nil
        }
        guard let stream else { return }
        Task { try? await stream.stopCapture() }
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int else { return }
        let nanos = DispatchTime.now().uptimeNanoseconds
        let isComplete = SCFrameStatus(rawValue: rawStatus) == .complete
        // 没有新画面时也要看：框住采的时候窗口关了、最小化了系统不会说，要自己发现、换回跟着窗口采。
        if let windowID = display.windowID { updateWindowCapture(windowID, info: attachments.first, isIdle: !isComplete, now: nanos) }
        guard isComplete, let captured = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if let awaited = awaitedCaptureSize {
            // 刚原地换过尺寸：系统换好之前出来的还是旧尺寸的帧，交出去会被按新尺寸硬缩，比例是错的。丢掉。
            let arrived = CVPixelBufferGetWidth(captured) == awaited.width && CVPixelBufferGetHeight(captured) == awaited.height
            guard arrived || nanos &- awaited.since > Self.retargetWaitNanos else { return }
            awaitedCaptureSize = nil
        }
        if display.windowID != nil {
            guard showsWindowInPlace(attachments.first) else { return }
            reportGeometry(attachments.first, captured: captured)
            // 画面没变（系统照样出帧）：先看同一块 IOSurface 的 seed，不同表面先抽样再整张比，一样就不交出去。
            // 注意：未变化帧直接丢弃即可，不要把 SCStream 调成 30fps——否则静止阅读 1 秒后第一下滚动会被 updateConfiguration IPC 拖在 30fps。
            let currentSeed = CVPixelBufferGetIOSurface(captured).map { IOSurfaceGetSeed($0.takeUnretainedValue()) }
            let unchanged = previousCapture.map {
                RemoteFrameCompare.identical($0, previousSeed: previousSurfaceSeed, captured, currentSeed: currentSeed)
            } ?? false
            previousCapture = captured
            previousSurfaceSeed = currentSeed
            if unchanged {
                // 单窗非 RDMA 模式静止时同样通知调速器降频省电（键盘/点击输入到达时 noteUserInput 会立刻拉回满帧）。
                if !preferRawBGRA {
                    adjustRate(dirtyFraction: 0, stream: stream, now: nanos)
                }
                return
            }
            let winRects = (attachments.first?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
            adjustRate(dirtyFraction: 1, stream: stream, now: nanos)
            deliver(captured, nanos: nanos, dirtyRects: winRects?.isEmpty == false ? winRects : nil)
            return
        } else {
            let rects = (attachments.first?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
            let fraction = rects.map { RemoteCaptureRateGovernor.dirtyFraction($0, frameSize: captureFrameSize) }
            let currentSeed = CVPixelBufferGetIOSurface(captured).map { IOSurfaceGetSeed($0.takeUnretainedValue()) }
            let previous = previousCapture
            let prevSeed = previousSurfaceSeed
            if Self.shouldSkipWholeDisplayFrame(
                hasPreviousFrame: previous != nil,
                dirtyRects: rects,
                dirtyFraction: fraction,
                identicalSurface: {
                    guard let previous else { return false }
                    return RemoteFrameCompare.identical(previous, previousSeed: prevSeed,
                                                        captured, currentSeed: currentSeed)
                }
            ) {
                adjustRate(dirtyFraction: 0, stream: stream, now: nanos)
                return
            }
            previousCapture = captured
            previousSurfaceSeed = currentSeed
            adjustRate(dirtyFraction: fraction, stream: stream, now: nanos)
            deliver(captured, nanos: nanos, dirtyRects: rects)
            return
        }
    }

    /// 把一张原始采集缩成视频尺寸（按区域取时只取那一块）交出去。在 `queue` 上。
    private func deliver(_ captured: CVPixelBuffer, nanos: UInt64, dirtyRects: [CGRect]? = nil) {
        var image = captured
        var crop: CGRect?
        var usedFastDownscale = false
        if let scaler {
            crop = region.map {
                RemoteDesktopRegionPolicy.pixelRect(
                    $0, frameSize: CGSize(width: CVPixelBufferGetWidth(captured), height: CVPixelBufferGetHeight(captured)),
                    contentFraction: lastGeometry?.contentFraction ?? CGSize(width: 1, height: 1),
                    contentOrigin: lastGeometry?.contentOrigin ?? .zero)
            }
            let downscaled = CVPixelBufferGetWidth(captured) != width || CVPixelBufferGetHeight(captured) != height || crop != nil
            // 非整数倍缩小 / 裁剪直接用两趟分离式 Metal 线性光 Lanczos-3，运动帧与主流参考链一并保持满锐度；
            // 1:1 尺寸转换（如原生窗口 4:4:4）继续走 VideoToolbox 专用硬件转换（GPU≈0）。
            let scaled: CVPixelBuffer?
            if downscaled, let sharp = metalScaler?.scale(captured, crop: crop) {
                scaled = sharp
            } else if let fast = fastScaler?.scale(captured, crop: crop) {
                scaled = fast
                usedFastDownscale = downscaled
            } else {
                scaled = scaler.scale(captured, crop: crop)
            }
            guard let scaled else { return }
            // 池里的缓冲轮着用：整块的帧也要把上一轮的区域标记摘掉。
            RemoteFrameRegionTag.set(region, on: scaled)
            image = scaled
            lastCapture = captured
        }
        RemoteFrameDirtyRectsTag.set(scaler == nil ? dirtyRects : nil, on: image)
        lock.lock()
        let handler = onFrame
        if scaler != nil {
            // 退回快缩做缩小时，或主流跑 4:2:0、静止精修需要从最新原始 BGRA 重出 4:4:4 时，保留最新一张原始采集引用。
            let holdForStill = usedFastDownscale || stillChroma444
            lastScaled = holdForStill ? image : nil
            lastRaw = holdForStill ? captured : nil
            lastRegion = region
            lastCrop = crop
        }
        lock.unlock()
        handler?(image, nanos)
    }

    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? {
        lock.lock()
        let raw = lastScaled === frame ? lastRaw : nil
        let region = lastRegion, crop = lastCrop
        let scaler = refineScaler
        let wants444 = stillChroma444
        let targetW = width, targetH = height
        lock.unlock()
        guard let raw else { return nil }
        if wants444 {
            return convertStillBGRAto444(raw, targetW: targetW, targetH: targetH, region: region, crop: crop)
        }
        return refineScaleLock.withLock {
            guard let scaler, let refined = scaler.scale(raw, crop: crop) else { return nil }
            RemoteFrameRegionTag.set(region, on: refined)
            return refined
        }
    }

    func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        let state = lock.withLock {
            (hasHeldRaw: lastScaled === frame && lastRaw != nil,
             wants444: stillChroma444,
             hasScaler: refineScaler != nil,
             active: stream != nil,
             filter: contentFilter,
             sourceRect: contentSourceRect,
             isWindow: display.windowID != nil,
             contentFraction: currentContentFraction)
        }
        if state.hasHeldRaw {
            // 只读这张图来重新缩一份，不改它。
            nonisolated(unsafe) let frame = frame
            refineWorkQueue.async { [weak self] in
                completion(self?.refinedImage(of: frame))
            }
            return
        }
        guard state.wants444, !state.hasScaler, state.active, let filter = state.filter else {
            completion(nil)
            return
        }
        if state.isWindow,
           abs(state.contentFraction.width - 1) > 0.01 || abs(state.contentFraction.height - 1) > 0.01 {
            completion(nil)
            return
        }
        let targetW = CVPixelBufferGetWidth(frame)
        let targetH = CVPixelBufferGetHeight(frame)
        guard targetW > 0, targetH > 0 else {
            completion(nil)
            return
        }
        let shotConfig = SCStreamConfiguration()
        shotConfig.width = targetW
        shotConfig.height = targetH
        shotConfig.pixelFormat = kCVPixelFormatType_32BGRA
        shotConfig.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        shotConfig.colorSpaceName = CGColorSpace.displayP3
        shotConfig.showsCursor = false
        if display.windowID != nil {
            shotConfig.ignoreShadowsSingleWindow = true
            shotConfig.ignoreShadowsDisplay = true
            shotConfig.shouldBeOpaque = true
            shotConfig.sourceRect = state.sourceRect
        }
        shotConfig.scalesToFit = true
        shotConfig.capturesAudio = false
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: shotConfig) { [weak self] sampleBuffer, _ in
            guard let self,
                  let sampleBuffer, CMSampleBufferIsValid(sampleBuffer),
                  let bgra = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                completion(nil)
                return
            }
            // 截图回调交来的这一张只在下面这一处读。
            nonisolated(unsafe) let still = bgra
            self.refineWorkQueue.async {
                let isActive = self.lock.withLock { self.stream != nil }
                guard isActive else {
                    completion(nil)
                    return
                }
                completion(self.convertStillBGRAto444(still, targetW: targetW, targetH: targetH, region: nil, crop: nil))
            }
        }
    }

    private func convertStillBGRAto444(_ raw: CVPixelBuffer, targetW: Int, targetH: Int,
                                       region: RemoteDesktopRegion?, crop: CGRect?) -> CVPixelBuffer? {
        let (stillMetal, stillFast, stillFallback, tenBit) = lock.withLock {
            (stillRefineMetalScaler, stillRefineFastScaler, stillRefineFallbackScaler, self.tenBit)
        }
        return refineScaleLock.withLock {
            let downscaled = CVPixelBufferGetWidth(raw) != targetW || CVPixelBufferGetHeight(raw) != targetH || crop != nil
            let stillFormat = Self.outputPixelFormat(tenBit: tenBit, chroma444: true)
            let refined: CVPixelBuffer?
            if downscaled {
                let metal = (stillMetal?.width == targetW && stillMetal?.height == targetH)
                    ? stillMetal : RemoteMetalLanczosScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                refined = metal?.scale(raw, crop: crop)
            } else {
                let fast = (stillFast?.width == targetW && stillFast?.height == targetH)
                    ? stillFast : RemoteFastFrameScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                if let converted = fast?.scale(raw, crop: crop) {
                    refined = converted
                } else {
                    let fb = (stillFallback?.width == targetW && stillFallback?.height == targetH)
                        ? stillFallback : RemoteFrameScaler(width: targetW, height: targetH, outputFormat: stillFormat)
                    refined = fb?.scale(raw, crop: crop)
                }
            }
            guard let refined else { return nil }
            RemoteFrameRegionTag.set(region, on: refined)
            return refined
        }
    }

    func noteUserInput() {
        queue.async { [self] in
            if preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height) { return }
            guard let rate = governor.wakeToFullRate(), let configuration else { return }
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(rate))
            let stream = lock.withLock { self.stream }
            if let stream { enqueue(.configuration(nil, "帧率 \(rate) fps"), on: stream) }
        }
    }

    func enableRawRDMA() { setRawRDMA(true) }

    func disableRawRDMA() { setRawRDMA(false) }

    /// 原地切换「RDMA 原始像素」与「交给编码器」两种采集配置，不断流（`SCStream.updateConfiguration`）。
    /// 拆了 RDMA 还按原始像素采的话，编码器吃 4 BPP 大表面、采集不限帧率也不降频。
    private func setRawRDMA(_ on: Bool) {
        queue.async { [self] in
            guard preferRawBGRA != on else { return }
            preferRawBGRA = on
            guard let configuration,
                  RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height) else { return }
            let bundle = makeScalers(displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
                                     width: width, height: height)
            let scaler = bundle.scaler
            configuration.width = scaler != nil ? bundle.capture.width : width
            configuration.height = scaler != nil ? bundle.capture.height : height
            configuration.pixelFormat = scaler != nil ? kCVPixelFormatType_32BGRA : bundle.outputFormat
            configuration.minimumFrameInterval = on ? .zero : CMTime(value: 1, timescale: CMTimeScale(frameRate))
            configuration.queueDepth = on ? 6 : Self.recommendedQueueDepth(frameRate: frameRate, hasScaler: scaler != nil)
            if !on { governor = Self.makeGovernor(frameRate: frameRate) }
            self.scaler = scaler
            self.metalScaler = bundle.metalScaler
            self.fastScaler = bundle.fastScaler
            captureFrameSize = CGSize(width: configuration.width, height: configuration.height)
            baseCaptureSize = (configuration.width, configuration.height)
            previousCapture = nil
            previousSurfaceSeed = nil
            lock.lock()
            refineScaler = scaler
            stillRefineMetalScaler = bundle.stillMetalScaler
            stillRefineFastScaler = bundle.stillFastScaler
            stillRefineFallbackScaler = bundle.stillFallbackScaler
            lastScaled = nil
            lastRaw = nil
            let stream = self.stream
            lock.unlock()
            if let stream { enqueue(.configuration(nil, on ? "RDMA 原始像素" : "编码格式"), on: stream) }
        }
    }

    /// 窗口改了大小：同一条采集流接着用，只把目标和输出尺寸换掉（`SCStream.updateConfiguration`），不重开。
    /// 重开一条流到出第一帧要一百多毫秒；改配置是异步的，改完前到的帧还是旧尺寸，推流器先缩着用。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {
        queue.async { [self] in
            self.display = display
            self.width = width
            self.height = height
            guard let configuration else { return }
            let bundle = makeScalers(displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
                                     width: width, height: height)
            let scaler = bundle.scaler
            let useRawRDMA = preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height)
            configuration.width = scaler != nil ? bundle.capture.width : width
            configuration.height = scaler != nil ? bundle.capture.height : height
            configuration.pixelFormat = scaler != nil ? kCVPixelFormatType_32BGRA : bundle.outputFormat
            configuration.minimumFrameInterval = useRawRDMA ? .zero : CMTime(value: 1, timescale: CMTimeScale(frameRate))
            configuration.queueDepth = useRawRDMA ? 6 : Self.recommendedQueueDepth(frameRate: frameRate, hasScaler: scaler != nil)
            governor = Self.makeGovernor(frameRate: frameRate)
            self.scaler = scaler
            self.metalScaler = bundle.metalScaler
            self.fastScaler = bundle.fastScaler
            if CGSize(width: configuration.width, height: configuration.height) != captureFrameSize {
                awaitedCaptureSize = (configuration.width, configuration.height, DispatchTime.now().uptimeNanoseconds)
            }
            captureFrameSize = CGSize(width: configuration.width, height: configuration.height)
            baseCaptureSize = (configuration.width, configuration.height)
            // 按旧尺寸留着的东西都作废：比对用的上一张、按区域重出用的那张、几何（下一帧重新报）。
            region = nil
            lastCapture = nil
            previousCapture = nil
            previousSurfaceSeed = nil
            lastGeometry = nil
            cachedUnionLookup = nil
            windowLayout = nil
            lock.lock()
            refineScaler = scaler
            stillRefineMetalScaler = bundle.stillMetalScaler
            stillRefineFastScaler = bundle.stillFastScaler
            stillRefineFallbackScaler = bundle.stillFallbackScaler
            lastScaled = nil
            lastRaw = nil
            lastRegion = nil
            lastCrop = nil
            currentContentFraction = CGSize(width: 1, height: 1)
            let stream = self.stream
            lock.unlock()
            guard let stream else { return }
            if ownFullScreen != nil {
                // 采的是 App 的整屏，范围没变，只换像素尺寸。
                return enqueue(.configuration(nil, "尺寸 \(configuration.width)×\(configuration.height)"), on: stream)
            }
            // 窗口正要变大小：先跟着窗口采，停稳再框住。
            enqueue(.configuration(.zero, "尺寸 \(configuration.width)×\(configuration.height)"), on: stream)
            fixedSourceRect = .zero
            if isFixed, let followFilter {
                isFixed = false
                enqueue(.filter(followFilter, sourceRect: .zero), on: stream)
            }
        }
    }

    func setRegion(_ visible: RemoteDesktopRegion?) {
        queue.async { [self] in
            guard scaler != nil else { return }
            let next = visible.flatMap {
                RemoteDesktopRegionPolicy.captureRegion(
                    visible: $0, current: region,
                    targetPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight), stream: (width, height))
            }
            guard next != region else { return }
            region = next
            resizeCapture(native: next != nil)
            // 屏幕静止时不会有新帧来：拿最后一张按新的一块马上重出。
            if let lastCapture { deliver(lastCapture, nanos: DispatchTime.now().uptimeNanoseconds) }
        }
    }

    /// 按区域取时要原生像素：开流时采集可能按整数倍缩小了（5K 屏给手机时采一半），这时改回原生；回到整块再改回去。
    /// 改配置是异步的，改完前到的帧还是旧尺寸，裁的矩形按每帧自己的尺寸算，只是那几帧没那么清楚。在 `queue` 上。
    private func resizeCapture(native: Bool) {
        guard let configuration else { return }
        let size = native ? (width: display.pixelWidth & ~1, height: display.pixelHeight & ~1) : baseCaptureSize
        guard size.width > 0, size.height > 0,
              configuration.width != size.width || configuration.height != size.height else { return }
        lock.lock()
        let stream = self.stream
        lock.unlock()
        guard let stream else { return }
        configuration.width = size.width
        configuration.height = size.height
        captureFrameSize = CGSize(width: size.width, height: size.height)
        enqueue(.configuration(nil, "尺寸 \(size.width)×\(size.height)"), on: stream)
    }

    /// 按此刻的窗口列表决定怎么采，不一样就换（在 `queue` 上）。查一次窗口列表约 0.3 ms。
    private func updateWindowCapture(_ windowID: UInt32, info: [SCStreamFrameInfo: Any]?, isIdle: Bool, now: UInt64) {
        guard let pid = windowOwnerPID, let fixedCapture,
              now &- layoutCheckedAt >= (isIdle ? Self.idleLayoutCheckNanos : Self.layoutCheckNanos) else { return }
        layoutCheckedAt = now
        let windows = RemoteDesktopWindows.windows(ofPID: pid)
        guard let window = windows.first(where: { $0.id == windowID })?.bounds else {
            if followOwnFullScreen(windowID, siblings: windows) {
                missingSince = nil
                popupCapture?.stop()
                return
            }
            // 框住采的时候窗口关了、它的 App 退了，流不会自己停，这里替系统报。进、出全屏的过渡期间也查不到，等一等再认。
            if RemoteDesktopWindows.entry(id: windowID) == nil {
                let since = missingSince ?? now
                missingSince = since
                if RemoteDesktopWindows.isClosedForGood(missingNanos: now &- since, ownerAlive: kill(pid, 0) == 0 || errno == EPERM) {
                    return reportWindowGone()
                }
                // 这段时间系统可能不出帧，没人来触发检查：自己再看。
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                    guard let self, display.windowID == windowID, missingSince != nil else { return }
                    layoutCheckedAt = 0
                    updateWindowCapture(windowID, info: nil, isIdle: false, now: DispatchTime.now().uptimeNanoseconds)
                }
                return
            }
            missingSince = nil
            ownFullScreen = nil
            popupCapture?.stop()
            // 最小化了、换了桌面：跟着窗口采，照系统的来。
            return setFixed(nil)
        }
        missingSince = nil
        ownFullScreen = nil
        if let layout = windowLayout, layout.bounds != window {
            windowLayout = (window, now)
            recheckLayoutWhenSettled(windowID)
            return setFixed(nil)
        }
        if windowLayout == nil {
            windowLayout = (window, now)
            if !isFixed { recheckLayoutWhenSettled(windowID) }
        }
        let isSettled = now &- (windowLayout?.since ?? now) >= Self.layoutSettleNanos
        capturePlanner.forgetStale(window: window, id: windowID, windows: windows)
        if isSettled, !isFixed, let frame = Self.frameRects(info), frame.scale > 0,
           RemoteDesktopWindows.matches(frame.screen, window) {
            capturePlanner.learn(captured: CGSize(width: frame.content.width / frame.scale, height: frame.content.height / frame.scale),
                                 window: window, id: windowID, windows: windows)
        }
        let popups = capturePlanner.popups(window: window, id: windowID, windows: windows)
        let canFix = fixedCapture.sourceRect(for: window) != nil
        popupCapture?.update(window: window, popups: canFix ? popups.map(\.bounds) : [])
        guard canFix, popups.isEmpty || popupCapture != nil else { return setFixed(nil) }
        if isFixed || isSettled { setFixed(window) }
    }

    /// 看的窗口不在屏幕上时，它的 App 正拿别的窗口拼成整屏就改采那一整屏（画面和输入都接着走），返回 true。
    private func followOwnFullScreen(_ windowID: UInt32, siblings: [RemoteDesktopWindows.Entry]) -> Bool {
        guard let bounds = RemoteDesktopWindows.ownFullScreen(replacing: windowID, in: siblings,
                                                              screens: RemoteDesktopWindows.screens())?.backdrop.bounds,
              let capture = ownFullScreenCapture?.capture(for: bounds) else { return false }
        if ownFullScreen != bounds { setOwnFullScreen(capture, bounds: bounds) }
        ownFullScreen = bounds
        return true
    }

    private func setOwnFullScreen(_ capture: FixedWindowCapture, bounds: CGRect) {
        guard let stream = lock.withLock({ self.stream }), let sourceRect = capture.sourceRect(for: bounds) else { return }
        // `fixedRegion` 留着原来的：换的途中还按窗口那一小块出的帧由 `showsWindowInPlace` 拦掉。
        windowLayout = (bounds, DispatchTime.now().uptimeNanoseconds)
        isFixed = true
        fixedSourceRect = sourceRect
        enqueue(.filter(capture.filter, sourceRect: sourceRect), on: stream)
        enqueue(.configuration(sourceRect, "范围"), on: stream)
        AppLogger.notice("远程桌面：\(self.display.windowID ?? 0) 号窗口的 App 自己铺满了屏幕，改采它的整屏 "
                         + "\(Int(bounds.width))×\(Int(bounds.height))", category: RemoteLog.category)
    }

    /// 画面不动时系统不再出帧，没人来触发检查：停稳之后自己看一次，免得下一次悬停的第一帧还是老采法。
    private func recheckLayoutWhenSettled(_ windowID: UInt32) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.layoutSettleNanos) + 20_000_000)) { [weak self] in
            guard let self, display.windowID == windowID else { return }
            layoutCheckedAt = 0
            updateWindowCapture(windowID, info: nil, isIdle: false, now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// nil = 跟着窗口采。换的途中系统会按「整块屏」出一两帧，由 `showsWindowInPlace` 拦掉。
    private func setFixed(_ window: CGRect?) {
        let sourceRect = window.flatMap { fixedCapture?.sourceRect(for: $0) } ?? .zero
        let wantsFixed = !sourceRect.isEmpty
        lock.lock()
        let stream = self.stream
        lock.unlock()
        guard let stream, let followFilter, let fixedCapture, wantsFixed != isFixed || fixedSourceRect != sourceRect else { return }
        fixedSourceRect = sourceRect
        if wantsFixed { fixedRegion = window }
        let changesFilter = wantsFixed != isFixed
        isFixed = wantsFixed
        // 先后有讲究：中间态要是「整块屏」（认得出来），不能是「跟着窗口、却按屏幕坐标裁」（认不出来，画面是错位的）。
        if changesFilter, wantsFixed { enqueue(.filter(fixedCapture.filter, sourceRect: sourceRect), on: stream) }
        enqueue(.configuration(sourceRect, "范围"), on: stream)
        if changesFilter, !wantsFixed { enqueue(.filter(followFilter, sourceRect: sourceRect), on: stream) }
    }

    private enum CaptureChange {
        /// 把 `configuration` 整份交给系统；给了 `sourceRect` 就在交的那一刻改上。文字只用来记日志。
        case configuration(CGRect?, String)
        case filter(SCContentFilter, sourceRect: CGRect)
        /// 整屏采集刷新幕帘排除列表：带代数校验，串行执行且旧代数绝不覆盖新 filter。
        case curtainFilter(SCContentFilter, generation: UInt64)
    }

    /// 改采集的设置要一个生效了再发下一个：`updateConfiguration` 和 `updateContentFilter` 同时在途时，后到的会把先到的冲掉，
    /// 留下「跟着窗口、却按屏幕坐标裁」这种组合（2026-12-17 实测，画面只剩一条边）。在 `queue` 上。
    private func enqueue(_ change: CaptureChange, on stream: SCStream) {
        // 排着的最后一个也是整份交，执行时读到的就是最新的，不用再排。
        if case .configuration(nil, _) = change, case .configuration = pendingChanges.last?.change { return }
        if case .curtainFilter = change {
            pendingChanges.removeAll {
                if case .curtainFilter = $0.change { return true }
                return false
            }
        }
        pendingChanges.append((change, stream))
        applyNextChange()
    }

    private func applyNextChange() {
        guard !isApplyingChange, !pendingChanges.isEmpty else { return }
        let (change, stream) = pendingChanges.removeFirst()
        isApplyingChange = true
        let label = switch change {
        case .configuration(_, let what): what
        case .filter: "方式"
        case .curtainFilter: "帘幕排除"
        }
        let streamID = ObjectIdentifier(stream)
        let finish: @Sendable (Error?) -> Void = { [weak self] error in
            if let error {
                AppLogger.info("远程桌面：采集的\(label)没改成：\(error.localizedDescription)", category: RemoteLog.category)
            }
            guard let self else { return }
            queue.async { self.finishChange(streamID: streamID) }
        }
        switch change {
        case .configuration(let sourceRect, _):
            guard let configuration else { return finish(nil) }
            if let sourceRect { configuration.sourceRect = sourceRect }
            stream.updateConfiguration(configuration, completionHandler: finish)
        case .filter(let filter, let sourceRect):
            lock.withLock {
                contentFilter = filter
                contentSourceRect = sourceRect
            }
            stream.updateContentFilter(filter, completionHandler: finish)
        case .curtainFilter(let filter, let generation):
            guard isCurrentCurtainGeneration(generation) else { return finish(nil) }
            nonisolated(unsafe) let updatedFilter = filter
            stream.updateContentFilter(filter) { [weak self] error in
                if error == nil, let self {
                    self.lock.withLock {
                        if self.stream != nil, self.curtainFilterGeneration == generation {
                            self.contentFilter = updatedFilter
                        }
                    }
                }
                finish(error)
            }
        }
    }

    private func reportWindowGone() {
        let handler = lock.withLock {
            defer { onStop = nil }
            return onStop
        }
        handler?(RemoteDesktopCaptureError.windowNotFound)
    }

    private func finishChange(streamID: ObjectIdentifier) {
        guard let stream = lock.withLock({ self.stream }), ObjectIdentifier(stream) == streamID else { return }
        isApplyingChange = false
        applyNextChange()
    }

    private static func frameRects(_ info: [SCStreamFrameInfo: Any]?) -> (content: CGRect, screen: CGRect, scale: CGFloat)? {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? {
            (info?[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        guard let content = rect(.contentRect), let screen = rect(.screenRect),
              let scale = (info?[.contentScale] as? NSNumber)?.doubleValue else { return nil }
        return (content, screen, scale)
    }

    /// 这一帧里窗口在不在该在的位置：换采法途中的「整块屏」、窗口挪走之后还按旧范围采的，都不能交出去。
    private func showsWindowInPlace(_ info: [SCStreamFrameInfo: Any]?) -> Bool {
        guard let screen = Self.frameRects(info)?.screen, let window = windowLayout?.bounds,
              !RemoteDesktopWindows.matches(screen, window) else { return true }
        if let displayFrame = fixedCapture?.displayFrame, RemoteDesktopWindows.matches(screen, displayFrame) { return false }
        if let fixedRegion, RemoteDesktopWindows.matches(screen, fixedRegion) { return false }
        return true
    }

    /// 这一帧附带的几何和上一帧不一样就报出去（在 `queue` 上）。
    private func reportGeometry(_ info: [SCStreamFrameInfo: Any]?, captured: CVPixelBuffer) {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? {
            (info?[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        guard let contentRect = rect(.contentRect), let screenRect = rect(.screenRect),
              let contentScale = (info?[.contentScale] as? NSNumber)?.doubleValue,
              let scaleFactor = (info?[.scaleFactor] as? NSNumber)?.doubleValue,
              contentScale > 0 else { return }
        let capturedSize = CGSize(width: contentRect.width / contentScale, height: contentRect.height / contentScale)
        var unionOrigin = screenRect.origin
        if let windowID = display.windowID,
           capturedSize.width > screenRect.width + 1 || capturedSize.height > screenRect.height + 1 {
            if let cached = cachedUnionLookup,
               RemoteDesktopWindows.matches(cached.screenRect, screenRect),
               abs(cached.capturedSize.width - capturedSize.width) <= 1,
               abs(cached.capturedSize.height - capturedSize.height) <= 1 {
                unionOrigin = cached.origin
            } else {
                let pid = windowOwnerPID ?? RemoteDesktopWindows.entry(id: windowID)?.pid
                if let pid {
                    windowOwnerPID = pid
                    let siblings = RemoteDesktopWindows.windows(ofPID: pid)
                    unionOrigin = RemoteDesktopFrameGeometry.resolveUnionOrigin(
                        screenRect: screenRect, capturedSize: capturedSize, windowID: windowID, siblings: siblings)
                }
                cachedUnionLookup = (screenRect, capturedSize, unionOrigin)
            }
        } else {
            cachedUnionLookup = nil
        }
        guard let geometry = RemoteDesktopFrameGeometry.make(
                contentRect: contentRect, contentScale: contentScale, scaleFactor: scaleFactor, screenRect: screenRect,
                frameSize: CGSize(width: CVPixelBufferGetWidth(captured), height: CVPixelBufferGetHeight(captured)),
                unionOrigin: unionOrigin),
              geometry != lastGeometry else { return }
        lastGeometry = geometry
        // 应用窗口在 Mac 端被直接拉大/缩小时（非临时菜单弹出），同步更新 `display` 的原生像素尺寸，
        // 使窗口模式捏合放大（`setRegion`）与整屏模式一样能按最新原生像素切局部采集 + Metal 线性光 Lanczos 缩放。
        if abs(capturedSize.width - screenRect.width) <= 2, abs(capturedSize.height - screenRect.height) <= 2,
           geometry.bounds.width > 0, geometry.bounds.height > 0 {
            let backingScale = display.bounds.width > 0
                ? max(1, (CGFloat(display.pixelWidth) / display.bounds.width).rounded()) : max(1, CGFloat(scaleFactor.rounded()))
            display.bounds = geometry.bounds
            display.pixelWidth = max(2, Int((geometry.bounds.width * backingScale).rounded()) & ~1)
            display.pixelHeight = max(2, Int((geometry.bounds.height * backingScale).rounded()) & ~1)
        }
        lock.lock()
        currentContentFraction = geometry.contentFraction
        let handler = onGeometry
        lock.unlock()
        handler?(geometry)
    }

    /// 按这一帧的变化面积调采集帧率（在 `queue` 上）。改配置是异步的，改完前到的帧照常处理。
    private func adjustRate(_ info: [SCStreamFrameInfo: Any]?, stream: SCStream, now: UInt64) {
        let rects = (info?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
        let fraction = rects.map { RemoteCaptureRateGovernor.dirtyFraction($0, frameSize: captureFrameSize) }
        adjustRate(dirtyFraction: fraction, stream: stream, now: now)
    }

    private func adjustRate(dirtyFraction fraction: Double?, stream: SCStream, now: UInt64) {
        // RDMA 零编码直传不启用动态降频，避免局部变化时切 30fps 的异步 updateConfiguration 抖动。
        if preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height) { return }
        guard let rate = governor.frame(dirtyFraction: fraction, now: now), let configuration else { return }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(rate))
        AppLogger.debug("远程桌面：采集帧率 → \(rate) fps", category: RemoteLog.category)
        enqueue(.configuration(nil, "帧率 \(rate) fps"), on: stream)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let handler = onStop
        lock.unlock()
        handler?(error)
    }
}

/// 框住窗口在屏幕上的那一块、只采这扇窗要用的东西。
private nonisolated struct FixedWindowCapture: @unchecked Sendable {
    let filter: SCContentFilter
    /// 窗口所在显示器的范围（全局坐标）。
    let displayFrame: CGRect

    /// 给 `SCStreamConfiguration.sourceRect`（相对这块显示器）；窗口没有整个在这块屏上就框不全，返回 nil。
    func sourceRect(for window: CGRect) -> CGRect? {
        displayFrame.contains(window) ? window.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) : nil
    }
}

/// 采一个 App 在一块屏上的全部窗口要用的东西：开流时取好，中途铺满屏幕时当场就能换。
private nonisolated struct OwnFullScreenCapture: @unchecked Sendable {
    let app: SCRunningApplication
    let displays: [SCDisplay]

    /// `bounds` 是铺满的那块屏的范围；开流之后才接上的屏不在清单里，返回 nil。
    func capture(for bounds: CGRect) -> FixedWindowCapture? {
        displays.first { RemoteDesktopWindows.matches($0.frame, bounds) }.map {
            FixedWindowCapture(filter: SCContentFilter(display: $0, including: [app], exceptingWindows: []), displayFrame: $0.frame)
        }
    }
}

/// 两张采集帧是不是逐字节一样（同格式、同尺寸才比）。只比每行用到的字节，行尾的填充不算。
nonisolated enum RemoteFrameCompare {
    static func identical(_ first: CVPixelBuffer, previousSeed: UInt32? = nil,
                          _ second: CVPixelBuffer, currentSeed: UInt32? = nil) -> Bool {
        if first === second { return true }
        if let s1 = CVPixelBufferGetIOSurface(first)?.takeUnretainedValue(),
           let s2 = CVPixelBufferGetIOSurface(second)?.takeUnretainedValue(),
           CFEqual(s1, s2), let previousSeed, let currentSeed, previousSeed == currentSeed {
            return true
        }
        guard CVPixelBufferGetPixelFormatType(first) == CVPixelBufferGetPixelFormatType(second),
              CVPixelBufferGetWidth(first) == CVPixelBufferGetWidth(second),
              CVPixelBufferGetHeight(first) == CVPixelBufferGetHeight(second) else { return false }
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
        }
        let planar = CVPixelBufferIsPlanar(first)
        let planeCount = planar ? CVPixelBufferGetPlaneCount(first) : 1
        // 先在主平面上均匀抽查 16 行：窗口在滚动、底部终端出字时直接命中小跨度退出，不用先扫完上面几千行（几十 MB）。
        if let firstBase = planar ? CVPixelBufferGetBaseAddressOfPlane(first, 0) : CVPixelBufferGetBaseAddress(first),
           let secondBase = planar ? CVPixelBufferGetBaseAddressOfPlane(second, 0) : CVPixelBufferGetBaseAddress(second) {
            let width = planar ? CVPixelBufferGetWidthOfPlane(first, 0) : CVPixelBufferGetWidth(first)
            let height = planar ? CVPixelBufferGetHeightOfPlane(first, 0) : CVPixelBufferGetHeight(first)
            let firstStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(first, 0) : CVPixelBufferGetBytesPerRow(first)
            let secondStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(second, 0) : CVPixelBufferGetBytesPerRow(second)
            if width > 0, height > 16 {
                let rowBytes = min(firstStride, secondStride, width * max(1, min(firstStride, secondStride) / width))
                let samples = 16
                for i in 0..<samples {
                    let row = (i * (height - 1)) / (samples - 1)
                    if memcmp(firstBase + row * firstStride, secondBase + row * secondStride, rowBytes) != 0 {
                        return false
                    }
                }
            }
        }
        for plane in 0..<planeCount {
            let width = planar ? CVPixelBufferGetWidthOfPlane(first, plane) : CVPixelBufferGetWidth(first)
            let height = planar ? CVPixelBufferGetHeightOfPlane(first, plane) : CVPixelBufferGetHeight(first)
            let firstStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(first, plane) : CVPixelBufferGetBytesPerRow(first)
            let secondStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(second, plane) : CVPixelBufferGetBytesPerRow(second)
            guard width > 0, height > 0,
                  let firstBase = planar ? CVPixelBufferGetBaseAddressOfPlane(first, plane) : CVPixelBufferGetBaseAddress(first),
                  let secondBase = planar ? CVPixelBufferGetBaseAddressOfPlane(second, plane) : CVPixelBufferGetBaseAddress(second)
            else { return false }
            // 每个采样几个字节：行跨度除以宽（BGRA 是 4，4:2:0 的色度面是 2，10-bit 各翻倍）。
            let rowBytes = min(firstStride, secondStride, width * max(1, min(firstStride, secondStride) / width))
            for row in 0..<height where memcmp(firstBase + row * firstStride, secondBase + row * secondStride, rowBytes) != 0 {
                return false
            }
        }
        return true
    }
}

nonisolated enum RemoteDesktopCaptureError: LocalizedError {
    case displayNotFound
    /// 要看的那个窗口没了（关了、挪到别的桌面去了）。
    case windowNotFound
    /// 系统「屏幕共享」以高性能模式连着，它的独占虚拟屏把别的显示器都断开了，自己又采不到。
    case heldByScreenSharing

    var errorDescription: String? {
        switch self {
        case .displayNotFound: return String(localized: "找不到要采集的显示器")
        case .windowNotFound: return String(localized: "找不到要看的窗口，它可能已经关闭或挪到了别的桌面")
        case .heldByScreenSharing: return String(localized: "Mac 正被系统「屏幕共享」占用。断开屏幕共享后重试。")
        }
    }
}

/// 窗口的缩略图（主控端的「打开窗口」用）：按窗口截小图，被别的窗口盖着也截得到。
nonisolated enum RemoteWindowThumbnail {
    private struct Shot: @unchecked Sendable {
        let id: UInt32
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }

    /// 几个一起截：窗口清单只查一次，截图和编码各自并行、不占主线程（同一条线程上还有流控）。
    @concurrent
    static func capture(_ ids: [UInt32], pixels: Int) async -> [UInt32: Data] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return [:] }
        let listed = content.windows.filter { ids.contains($0.windowID) && $0.frame.width >= 1 && $0.frame.height >= 1 }
        var shots = listed.map { window in
            shot(window.windowID, filter: SCContentFilter(desktopIndependentWindow: window), size: window.frame.size, pixels: pixels)
        }
        // 主窗口藏着、App 自己铺满了屏幕的：截它的整屏。
        for id in Set(ids).subtracting(listed.map(\.windowID)) {
            guard let (entry, found) = RemoteDesktopWindows.viewed(id: id), let full = found,
                  let app = content.applications.first(where: { $0.processID == entry.pid }),
                  let capture = OwnFullScreenCapture(app: app, displays: content.displays).capture(for: full.backdrop.bounds) else { continue }
            shots.append(shot(id, filter: capture.filter, size: full.backdrop.bounds.size, pixels: pixels))
        }
        return await withTaskGroup(of: (UInt32, Data?).self) { group in
            for shot in shots {
                group.addTask {
                    let image = try? await SCScreenshotManager.captureImage(contentFilter: shot.filter, configuration: shot.configuration)
                    return (shot.id, image.flatMap { RemoteComputerUseCapture.encoded($0, type: .jpeg, quality: 0.72) })
                }
            }
            var found: [UInt32: Data] = [:]
            for await (id, data) in group { found[id] = data }
            return found
        }
    }

    private static func shot(_ id: UInt32, filter: SCContentFilter, size: CGSize, pixels: Int) -> Shot {
        let scale = CGFloat(pixels) / max(size.width, size.height)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int((size.width * scale).rounded()))
        configuration.height = max(2, Int((size.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        return Shot(id: id, filter: filter, configuration: configuration)
    }
}
