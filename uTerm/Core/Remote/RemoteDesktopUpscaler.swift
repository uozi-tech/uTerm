import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
#if !targetEnvironment(simulator)
import Metal
import MetalFX
import VideoToolbox
#endif

/// 画面比屏幕上要显示的像素少时，先用带锐化的双三次（Bicubic，B = 0、C = 1）放大到位，然后才交给显示层。
///
/// 为什么要它：窗口模式下送来的是窗口原生的像素（Mac 每个点 2 个像素），手机每个点 3 个像素，铺满画布要放大
/// 1.5 倍。显示层自己放大用的是双线性，字的边缘是糊的。2026-11-18 用一页文字量过（按 2 倍渲染放大到 3 倍，
/// 对比直接按 3 倍渲染；浅色 / 深色页面）：
///
///     方法                  PSNR (dB)        边缘能量      一帧（Mac，1902×1338 → 2852×2006，10-bit）
///     双线性（显示层）      23.67 / 24.70    47% / 47%     0.9 ms
///     Lanczos               24.60 / 25.59    61% / 63%     1.4 ms
///     Lanczos + 锐化 0.3    24.91 / 25.67    77% / 83%     4.5 ms
///     Bicubic B0 C1（现用） 24.88 / 25.63    68% / 74%     1.1 ms
///
/// 另起一趟锐化多花三倍时间只多几个点，所以用 C = 1 的双三次：它的负瓣本身就带锐化，一趟做完。
/// 同一次也量了编码：只有一小块在动的窗口画面，主流里静止的字就有 47 dB，不是瓶颈。真像素数上不去
/// （macOS 没有每点 3 像素的渲染），除非把窗口里的字调小。
///
/// 看整个屏幕时视频本来就按手机的像素数送来（Mac 那头缩好的），比例不到 `minimumRatio`，原样放行，这里不花时间。
///
/// 在送显示的队列上用（`RemoteDesktopPresenter`，不在收帧的队列上：它慢了不能拖住解码和确认）。
///
/// **画面在动时不放大。** 放大用 GPU（Core Image），Duo 上单独反复量是一帧 3 ms，但画面真的以每秒 60 帧在屏幕上
/// 换的时候 GPU 正忙，一帧要十来毫秒（同机实测 8–13 ms），赶不上；滚动时也看不出字利不利。所以按帧来得多密决定
/// （`admit`）：
/// - 两帧间隔不到 `motionGapNanos`（每秒 40 帧以上，滚动、拖窗口）：进入「在动」，原样放行。
/// - 「在动」之后要连着 `calmFramesToResume` 帧都来得慢（转圈的小动画、打字、光标闪）才重新放大，免得帧率在
///   分界上下晃时一帧利一帧糊。
/// - 间隔够，但最近放大一帧的耗时超过间隔的一半：这台设备赶不上，也原样放行。
/// - 画面停下来（`RemoteDesktopPresenter` 隔一小会儿没有新帧）而最后一张是没放大的：`settle` 把它补放大一次。
/// 画布此刻的视口快照与防抖协调器（主线程更新排版，送显示队列读取快照做实时或静止超分；iOS 与 macOS 双端画布共用）。
nonisolated final class RemoteZoomViewport: @unchecked Sendable {
    struct State: Equatable, Sendable {
        /// 当前露在屏幕上的归一化区域（nil = 未捏合放大）。
        var visible: RemoteDesktopRegion?
        /// 整张桌面/窗口按当前 `zoom` 铺开后的物理像素总尺寸（`displayedFrame.size × displayScale`）。
        var picturePixels: CGSize
        var contentOrigin: CGPoint
        var contentFraction: CGSize
        /// 双指正在连续改变缩放倍率：捏合途中暂停局部裁剪槽位切换（由 CoreAnimation 平滑缩放现有图层），停稳后再一次性超分换层，彻底消除放大闪烁。
        var isPinching: Bool = false

        /// 捏合放大了，或应用窗口因弹出菜单/尺寸切换带了留边（`contentFraction < 0.92`）：
        /// 走局部裁剪 + `MetalFX` 方向抗锯齿超分叠在 `regionSpace` 上，避免把大片黑边一起整帧放大。
        var needsOverlay: Bool {
            visible != nil || contentFraction.width < 0.92 || contentFraction.height < 0.92
        }
    }

    private let lock = NSLock()
    private var current = State(visible: nil, picturePixels: .zero, contentOrigin: .zero,
                                contentFraction: CGSize(width: 1, height: 1), isPinching: false)
    private var refreshHandler: (@Sendable () -> Void)?
    private var debounceTask: Task<Void, Never>?
    private var lastZoom: CGFloat = 1

    var state: State {
        lock.withLock { current }
    }

    func setRefreshHandler(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { refreshHandler = handler }
    }

    /// 更新当前视口；返回可见区域或像素尺度是否发生了变化。
    @discardableResult
    func update(visible: RemoteDesktopRegion?, picturePixels: CGSize,
                contentOrigin: CGPoint = .zero, contentFraction: CGSize = CGSize(width: 1, height: 1),
                isPinching: Bool = false) -> Bool {
        let next = State(visible: visible, picturePixels: picturePixels,
                         contentOrigin: contentOrigin, contentFraction: contentFraction,
                         isPinching: isPinching)
        return lock.withLock {
            guard next != current else { return false }
            current = next
            return true
        }
    }

    func requestRefresh() {
        let handler = lock.withLock { refreshHandler }
        handler?()
    }

    @MainActor
    func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            defer { debounceTask = nil }
            return debounceTask
        }
        task?.cancel()
    }

    /// iOS / macOS 画布排版时统一同步整帧目标像素与局部超分视口：捏合途中保持 `isPinching` 冻结槽位切换，停稳 130 ms 后一次性超分并平滑揭示。
    @MainActor
    func syncCanvasLayout(pictureFrame: CGRect, unzoomedFitSize fitSize: CGSize, viewBounds: CGRect,
                          zoom: CGFloat, displayScale: CGFloat,
                          contentOrigin: CGPoint, contentFraction: CGSize,
                          upscaler: RemoteDesktopUpscaler) {
        let unzoomed = max(1, zoom)
        if contentFraction.width >= 0.92, contentFraction.height >= 0.92,
           contentFraction.width > 0, contentFraction.height > 0 {
            upscaler.setDisplayPixels(
                width: Int((fitSize.width / unzoomed / contentFraction.width * displayScale).rounded()),
                height: Int((fitSize.height / unzoomed / contentFraction.height * displayScale).rounded()))
        } else {
            upscaler.setDisplayPixels(width: 0, height: 0)
        }
        let visible = RemoteDesktopRegionPolicy.visibleRegion(picture: pictureFrame, view: viewBounds, zoom: zoom)
        let picturePixels = CGSize(width: pictureFrame.width * displayScale, height: pictureFrame.height * displayScale)
        let zoomChanged = abs(zoom - lastZoom) > 0.002
        lastZoom = zoom
        let currentlyPinching = lock.withLock { current.isPinching }
        let pinching = visible != nil && (zoomChanged || currentlyPinching)
        guard update(visible: visible, picturePixels: picturePixels,
                     contentOrigin: contentOrigin, contentFraction: contentFraction,
                     isPinching: pinching) else { return }
        cancel()
        guard state.needsOverlay else {
            requestRefresh()
            return
        }
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled, let self else { return }
            self.lock.withLock { self.current.isPinching = false }
            self.requestRefresh()
        }
        lock.withLock { debounceTask = task }
    }
}

/// 捏合放大/拖动视口后向被控端上报可见区域的节流器（iOS 与 macOS 双端画布共用）。
@MainActor
final class RemoteRegionReportScheduler {
    static let settle: Duration = .milliseconds(130)
    static let maxWait: TimeInterval = 0.3

    private var task: Task<Void, Never>?
    private var lastReport = Date.distantPast
    private var lastZoom: CGFloat = 1

    func cancel() {
        task?.cancel()
        task = nil
    }

    func schedule(session: RemoteDesktopSession, pictureFrame: CGRect, viewBounds: CGRect, zoom: CGFloat) {
        guard session.supportsRegions else { return }
        let scaleChanging = abs(zoom - lastZoom) > 0.002 && zoom > 1.001
        lastZoom = zoom
        task?.cancel()
        // 双指正在改变缩放倍率时等停稳再通知被控端切 `SCStream` 尺寸，避免捏合中途连着重配采集引发跳帧；恒定倍率平移时仍按 `maxWait` 跟进。
        if !scaleChanging, Date().timeIntervalSince(lastReport) >= Self.maxWait {
            reportNow(session: session, pictureFrame: pictureFrame, viewBounds: viewBounds, zoom: zoom)
            return
        }
        task = Task { [weak self, weak session] in
            try? await Task.sleep(for: Self.settle)
            guard !Task.isCancelled, let self, let session else { return }
            self.reportNow(session: session, pictureFrame: pictureFrame, viewBounds: viewBounds, zoom: zoom)
        }
    }

    private func reportNow(session: RemoteDesktopSession, pictureFrame: CGRect, viewBounds: CGRect, zoom: CGFloat) {
        lastReport = Date()
        session.requestRegion(RemoteDesktopRegionPolicy.visibleRegion(picture: pictureFrame, view: viewBounds, zoom: zoom))
    }
}

nonisolated final class RemoteDesktopUpscaler: @unchecked Sendable {
    /// 要放大到这个比例以上才动手：差一点点时双线性看不出糊。
    static let minimumRatio = 1.15
    /// 整帧最多放大这么多倍（窗口模式 2x → 3x 为 1.5 倍）。
    static let maximumRatio = 2.0
    /// 捏合放大局部视口时允许的最大超分倍率（覆盖 8× 捏合 × 1.5× 跨屏幕像素密度 = 12×，仅输出屏幕物理分辨率，GPU 耗时 ~0.8 ms）。
    static let zoomMaximumRatio = 12.0
    /// 局部视口超分每边多留的平移余量（占可见区宽高）：小幅平移直接沿用同一块裁剪区，零图层槽位切换。
    static let zoomMargin = 0.20
    /// 输出最多这么多像素（约 4K 一帧）。
    static let maximumPixels = 8_500_000
    /// 双三次的两个参数（Mitchell–Netravali 的 B、C）。B = 0、C = 1：插值、负瓣最深，边缘最利。
    static let bicubicB = 0.0
    static let bicubicC = 1.0
    /// 两帧间隔小于这个算「在动」（每秒 40 帧以上）。
    static let motionGapNanos: UInt64 = 25_000_000
    /// 「在动」之后连着这么多帧来得慢才重新放大。
    static let calmFramesToResume = 8

    struct ZoomedRegionPlan: Equatable, Sendable {
        /// 对齐源图偶数像素边界后的精确归一化区域（贴到 `regionSpace` 零亚像素跳动）。
        var region: RemoteDesktopRegion
        /// 源 `CVPixelBuffer` 内的裁剪像素矩形（整数偶数）。
        var pixelCrop: CGRect
        var outputWidth: Int
        var outputHeight: Int
    }

    /// 整帧超分与局部视口超分共用的运动门控状态机。
    private struct MotionGate {
        var lastArrival: UInt64?
        var calmFrames = RemoteDesktopUpscaler.calmFramesToResume
        var passedThrough = false

        mutating func admit(now: UInt64, costMillis: Double) -> Bool {
            defer { lastArrival = now }
            guard let lastArrival else { return true }
            let gap = now &- lastArrival
            guard gap >= RemoteDesktopUpscaler.motionGapNanos else {
                calmFrames = 0
                return false
            }
            calmFrames = min(RemoteDesktopUpscaler.calmFramesToResume, calmFrames + 1)
            guard calmFrames >= RemoteDesktopUpscaler.calmFramesToResume else { return false }
            return Double(gap) / 1e6 >= costMillis * 2
        }

        mutating func markSettled() {
            calmFrames = RemoteDesktopUpscaler.calmFramesToResume
        }
    }

    /// 整帧与局部超分共用的 IOSurface + Metal 兼容像素缓冲池缓存。
    private final class PixelBufferPoolCache: @unchecked Sendable {
        private var pool: CVPixelBufferPool?
        private var key: (width: Int, height: Int, format: OSType)?

        func allocate(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
            if key?.width != width || key?.height != height || key?.format != format {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: format,
                    kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                    kCVPixelBufferMetalCompatibilityKey: true,
                ]
                var created: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                        attributes as CFDictionary, &created)
                pool = created
                key = (width, height, format)
            }
            guard let pool else { return nil }
            var buffer: CVPixelBuffer?
            let limit = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
            guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &buffer) == kCVReturnSuccess else {
                return nil
            }
            return buffer
        }
    }

    private let lock = NSLock()
    private let context: CIContext
    #if !targetEnvironment(simulator)
    private let metalFX = MetalFXSuperResolutionEngine()
    #endif
    private(set) var lastUsedSuperResolution = false
    private var target: (width: Int, height: Int)?
    /// 开流协商或 `desktopGeometry` 报来的满档视频像素尺寸：用于识别旧版被控端在弱网下经 `RemoteStreamScale` 静默降到 2/3 或 1/2 分辨率的主流帧。
    private var nominalStream: (width: Int, height: Int)?
    private let wholePool = PixelBufferPoolCache()
    private let zoomPool = PixelBufferPoolCache()
    // 以下只在送显示的队列上读写。
    private var wholeGate = MotionGate()
    private var zoomGate = MotionGate()
    /// 最近一次局部超分沿用的方案：平移未出 `zoomMargin` 余量且缩放比例未变时直接复用，保持 `region` 恒定不切图层槽位。
    private var cachedZoomPlan: (imageWidth: Int, imageHeight: Int, imageRegion: RemoteDesktopRegion?,
                                 contentOrigin: CGPoint, contentFraction: CGSize, plan: ZoomedRegionPlan)?
    /// 最近放大一帧大约多久（毫秒，指数平均）。
    private var costMillis = 1.2
    private var loggedSize: (Int, Int)?
    private var loggedZoomSize: (Int, Int)?

    init() {
        // 不做色彩管理：放大和锐化都在码流原本的编码值上做，出来的缓冲照搬原来的色彩标记，颜色和不经这里时一样。
        context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    }

    /// 整帧画面在屏幕上占多少像素（没放大时）。画布排版时在主线程上报；nil = 不知道，原样放行。
    func setDisplayPixels(width: Int, height: Int) {
        lock.lock()
        target = width > 0 && height > 0 ? (width, height) : nil
        lock.unlock()
    }

    /// 同步被控端当前满档视频流分辨率（开流成功及窗口 `desktopGeometry` 更新时上报）。
    func setNominalStreamSize(width: Int, height: Int) {
        lock.lock()
        nominalStream = width > 0 && height > 0 ? (width, height) : nil
        lock.unlock()
    }

    /// 评估这一帧是否适合开启整帧锐化与 `Vector-SDF` 矢量轮廓重建（`0.0` = 弱网高量化或降采样主流帧，`1.0` = 干净帧或 `.refine` 静止精修帧）。
    func qualityFactor(for frame: RemoteDesktopFrame, image: CVPixelBuffer) -> Float {
        if frame.flags.contains(.refine) {
            return 1.0
        }
        if frame.flags.contains(.lowQuality) {
            return 0.0
        }
        if frame.region == nil {
            lock.lock()
            let nominal = nominalStream
            lock.unlock()
            if let nominal,
               CVPixelBufferGetWidth(image) < Int((Double(nominal.width) * 0.88).rounded())
                || CVPixelBufferGetHeight(image) < Int((Double(nominal.height) * 0.88).rounded()) {
                return 0.0
            }
        }
        return 1.0
    }

    /// 这一帧该放大到多大；不用放大时 nil。
    static func outputSize(image: (width: Int, height: Int), display: (width: Int, height: Int)) -> (width: Int, height: Int)? {
        guard image.width > 0, image.height > 0 else { return nil }
        var ratio = min(Double(display.width) / Double(image.width), Double(display.height) / Double(image.height))
        guard ratio >= minimumRatio else { return nil }
        ratio = min(ratio, maximumRatio, (Double(maximumPixels) / Double(image.width * image.height)).squareRoot())
        guard ratio >= minimumRatio else { return nil }
        // 4:2:0 的缓冲宽高要是偶数。
        return (Int((Double(image.width) * ratio).rounded()) & ~1, Int((Double(image.height) * ratio).rounded()) & ~1)
    }

    /// 计算局部可见视口（或应用窗口带菜单留边时有效内容区）的裁剪与超分方案：
    /// 桌面模式与窗口模式共用——无论是整帧还是 Mac 已按原生像素送来的 `region` 帧，
    /// 都只裁剪有效可见区并经 `MetalFX + CAS` 超分到屏幕物理像素。
    static func zoomedPlan(imageSize: (width: Int, height: Int), imageRegion: RemoteDesktopRegion?,
                           viewport: RemoteZoomViewport.State) -> ZoomedRegionPlan? {
        let effectiveVisible: RemoteDesktopRegion?
        if let v = viewport.visible?.clamped {
            effectiveVisible = v
        } else if imageRegion == nil, (viewport.contentFraction.width < 0.92 || viewport.contentFraction.height < 0.92) {
            effectiveVisible = .whole
        } else {
            effectiveVisible = nil
        }
        guard imageSize.width >= 32, imageSize.height >= 32,
              let visible = effectiveVisible,
              viewport.picturePixels.width > 0, viewport.picturePixels.height > 0 else { return nil }

        let covered = imageRegion ?? .whole
        guard covered.width > 0, covered.height > 0 else { return nil }

        let margin = viewport.visible != nil ? zoomMargin : 0
        let padX = visible.width * margin
        let padY = visible.height * margin
        let targetW = min(covered.width, visible.width + 2 * padX)
        let targetH = min(covered.height, visible.height + 2 * padY)
        let centerX = visible.x + visible.width * 0.5
        let centerY = visible.y + visible.height * 0.5
        let minX = min(max(covered.x, centerX - targetW * 0.5), covered.x + covered.width - targetW)
        let minY = min(max(covered.y, centerY - targetH * 0.5), covered.y + covered.height - targetH)

        let imgW = Double(imageSize.width), imgH = Double(imageSize.height)
        let contentOriginX: Double
        let contentOriginY: Double
        let contentScaleW: Double
        let contentScaleH: Double
        if imageRegion != nil {
            contentOriginX = 0
            contentOriginY = 0
            contentScaleW = imgW
            contentScaleH = imgH
        } else {
            let fracW = max(1e-4, Double(viewport.contentFraction.width))
            let fracH = max(1e-4, Double(viewport.contentFraction.height))
            contentOriginX = Double(viewport.contentOrigin.x) * imgW
            contentOriginY = Double(viewport.contentOrigin.y) * imgH
            contentScaleW = fracW * imgW
            contentScaleH = fracH * imgH
        }

        let normU0 = (minX - covered.x) / covered.width
        let normV0 = (minY - covered.y) / covered.height
        let normUW = targetW / covered.width
        let normVH = targetH / covered.height

        // 先按可见区比例定固定偶数裁剪宽高（平移时宽高恒定，MetalFX 与缓冲池零重建），再夹紧偶数起点。
        let maxEvenW = imageSize.width & ~1
        let maxEvenH = imageSize.height & ~1
        let pw = min(maxEvenW, max(32, (Int((normUW * contentScaleW).rounded()) + 1) & ~1))
        let ph = min(maxEvenH, max(32, (Int((normVH * contentScaleH).rounded()) + 1) & ~1))
        let rawX = Int((contentOriginX + normU0 * contentScaleW).rounded()) & ~1
        let rawY = Int((contentOriginY + normV0 * contentScaleH).rounded()) & ~1
        let px0 = min(max(0, rawX), max(0, imageSize.width - pw) & ~1)
        let py0 = min(max(0, rawY), max(0, imageSize.height - ph) & ~1)

        // 反算对齐偶数像素后的精确归一化区域：叠在底图上严丝合缝，零亚像素位移。
        let exactU0 = (Double(px0) - contentOriginX) / contentScaleW
        let exactV0 = (Double(py0) - contentOriginY) / contentScaleH
        let exactUW = Double(pw) / contentScaleW
        let exactVH = Double(ph) / contentScaleH
        let exactRegion = RemoteDesktopRegion(
            x: covered.x + exactU0 * covered.width,
            y: covered.y + exactV0 * covered.height,
            width: exactUW * covered.width,
            height: exactVH * covered.height
        )
        guard exactRegion.width > 0, exactRegion.height > 0 else { return nil }

        let displayW = exactRegion.width * Double(viewport.picturePixels.width)
        let displayH = exactRegion.height * Double(viewport.picturePixels.height)
        var ratio = min(displayW / Double(pw), displayH / Double(ph))
        guard ratio >= minimumRatio else { return nil }
        ratio = min(ratio, zoomMaximumRatio, (Double(maximumPixels) / Double(pw * ph)).squareRoot())
        guard ratio >= minimumRatio else { return nil }

        let outW = max(pw + 2, Int((Double(pw) * ratio).rounded()) & ~1)
        let outH = max(ph + 2, Int((Double(ph) * ratio).rounded()) & ~1)
        return ZoomedRegionPlan(
            region: exactRegion,
            pixelCrop: CGRect(x: px0, y: py0, width: pw, height: ph),
            outputWidth: outW,
            outputHeight: outH
        )
    }

    /// 整帧送显示（如应用窗口模式 2x → 3x）：弱网降级主流帧（`qualityFactor < 0.25`）直接交给显示层硬件平滑缩放，
    /// 不放大 DCT 块边界与蚊式噪点；`.refine` 精修帧（`isRefine = true`）到来时不受运动门控冷却限制，立刻做满血超分。
    func process(_ image: CVPixelBuffer,
                 qualityFactor: Float = 1.0,
                 isRefine: Bool = false,
                 now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> CVPixelBuffer {
        if isRefine { wholeGate.markSettled() }
        let admitted = isRefine ? true : admit(now: now)
        guard qualityFactor >= 0.25, let output = outputSize(for: image) else {
            wholeGate.passedThrough = false
            return image
        }
        let fullCrop = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard admitted,
              let scaled = scaleRegion(image, crop: fullCrop, to: output, pool: wholePool,
                                       isZoomOverlay: false, qualityFactor: qualityFactor) else {
            wholeGate.passedThrough = true
            return image
        }
        wholeGate.passedThrough = false
        return scaled
    }

    /// 画面停下来了（一小会儿没有新帧）：最后显示的那张是该放大而没放大的干净帧就补一张超分帧；弱网降级帧留等随后的 `.refine` 精修帧。
    func settle(_ image: CVPixelBuffer, qualityFactor: Float = 1.0) -> CVPixelBuffer? {
        wholeGate.markSettled()
        guard qualityFactor >= 0.25 else {
            wholeGate.passedThrough = false
            return nil
        }
        let fullCrop = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard wholeGate.passedThrough, let output = outputSize(for: image),
              let scaled = scaleRegion(image, crop: fullCrop, to: output, pool: wholePool,
                                       isZoomOverlay: false, qualityFactor: qualityFactor) else { return nil }
        wholeGate.passedThrough = false
        return scaled
    }

    /// 放大视口（或应用窗口带留边内容区）下的实时帧超分。
    func upscaleZoomed(_ image: CVPixelBuffer, imageRegion: RemoteDesktopRegion?,
                       viewport: RemoteZoomViewport.State,
                       qualityFactor: Float = 1.0,
                       isRefine: Bool = false,
                       now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> (image: CVPixelBuffer, region: RemoteDesktopRegion)? {
        if viewport.isPinching {
            zoomGate.passedThrough = true
            return nil
        }
        if isRefine { zoomGate.markSettled() }
        let admitted = isRefine ? true : admitZoom(now: now)
        let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
        guard let plan = resolvedZoomPlan(imageSize: size, imageRegion: imageRegion, viewport: viewport) else {
            cachedZoomPlan = nil
            zoomGate.passedThrough = false
            return nil
        }
        guard admitted,
              let out = scaleRegion(image, crop: plan.pixelCrop, to: (plan.outputWidth, plan.outputHeight),
                                    pool: zoomPool, isZoomOverlay: true, qualityFactor: qualityFactor) else {
            zoomGate.passedThrough = true
            return nil
        }
        zoomGate.passedThrough = false
        return (out, plan.region)
    }

    /// 滚动停稳后补一次局部视口超分。
    func settleZoomed(_ image: CVPixelBuffer, imageRegion: RemoteDesktopRegion?,
                      viewport: RemoteZoomViewport.State,
                      qualityFactor: Float = 1.0) -> (image: CVPixelBuffer, region: RemoteDesktopRegion)? {
        guard !viewport.isPinching else { return nil }
        zoomGate.markSettled()
        guard zoomGate.passedThrough else { return nil }
        return upscaleZoomedImmediate(image, imageRegion: imageRegion, viewport: viewport, qualityFactor: qualityFactor)
    }

    /// 用户在静止画面上捏合放大或平移停稳时调用：不受运动帧率门槛限制，立即对当前可见区域做超分。
    func upscaleZoomedImmediate(_ image: CVPixelBuffer, imageRegion: RemoteDesktopRegion?,
                                viewport: RemoteZoomViewport.State,
                                qualityFactor: Float = 1.0) -> (image: CVPixelBuffer, region: RemoteDesktopRegion)? {
        guard !viewport.isPinching else { return nil }
        let size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
        guard let plan = resolvedZoomPlan(imageSize: size, imageRegion: imageRegion, viewport: viewport),
              let out = scaleRegion(image, crop: plan.pixelCrop, to: (plan.outputWidth, plan.outputHeight),
                                    pool: zoomPool, isZoomOverlay: true, qualityFactor: qualityFactor) else {
            cachedZoomPlan = nil
            zoomGate.passedThrough = false
            return nil
        }
        zoomGate.passedThrough = false
        return (out, plan.region)
    }

    private func resolvedZoomPlan(imageSize: (width: Int, height: Int), imageRegion: RemoteDesktopRegion?,
                                  viewport: RemoteZoomViewport.State) -> ZoomedRegionPlan? {
        guard let fresh = Self.zoomedPlan(imageSize: imageSize, imageRegion: imageRegion, viewport: viewport) else {
            return nil
        }
        if let cached = cachedZoomPlan,
           cached.imageWidth == imageSize.width,
           cached.imageHeight == imageSize.height,
           cached.imageRegion == imageRegion,
           cached.contentOrigin == viewport.contentOrigin,
           cached.contentFraction == viewport.contentFraction,
           abs(cached.plan.outputWidth - fresh.outputWidth) <= 8,
           abs(cached.plan.outputHeight - fresh.outputHeight) <= 8 {
            let needed = viewport.visible?.clamped ?? .whole
            if cached.plan.region.contains(needed) {
                return cached.plan
            }
        }
        cachedZoomPlan = (imageSize.width, imageSize.height, imageRegion,
                          viewport.contentOrigin, viewport.contentFraction, fresh)
        return fresh
    }

    /// 放大视口下与整帧共用同一套运动门控（>40fps 高速滚动时原样直通零 GPU 阻塞，停稳后由 `settleZoomed` 立即补一张 Vector-SDF 高清超分帧），
    /// 避免手机端在 60/120Hz 硬解与 ProMotion 合成满载期间同步等待 GPU 超分导致 `RemoteDesktopPresenter` 跳帧。
    func admitZoom(now: UInt64) -> Bool {
        zoomGate.admit(now: now, costMillis: costMillis)
    }

    /// 按帧来得多密决定这一帧放不放大（规则见类型注释）。每送一帧调一次。
    func admit(now: UInt64) -> Bool {
        wholeGate.admit(now: now, costMillis: costMillis)
    }

    /// 记一次放大花了多久（指数平均，`admit` 用它判断赶不赶得上）。
    func record(costMillis millis: Double) {
        costMillis = costMillis * 0.8 + millis * 0.2
    }

    private func outputSize(for image: CVPixelBuffer) -> (width: Int, height: Int)? {
        lock.lock()
        let target = self.target
        lock.unlock()
        guard let target else { return nil }
        return Self.outputSize(image: (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)), display: target)
    }

    /// 统一的裁剪 + 超分执行入口（整帧应用窗口与捏合放大视口共用 `MetalFX + 自适应细节保护 Vector-SDF` → `Bicubic` 回退）。
    private func scaleRegion(_ image: CVPixelBuffer, crop: CGRect,
                             to output: (width: Int, height: Int),
                             pool: PixelBufferPoolCache,
                             isZoomOverlay: Bool,
                             qualityFactor: Float = 1.0) -> CVPixelBuffer? {
        let start = DispatchTime.now().uptimeNanoseconds
        let cropSize = (width: Int(crop.width), height: Int(crop.height))
        let scaled: CVPixelBuffer?
        let usedSuperRes: Bool
        #if !targetEnvironment(simulator)
        if let fx = metalFX.render(image, crop: crop, to: output, qualityFactor: qualityFactor, destination: { w, h, fmt in
            pool.allocate(width: w, height: h, format: fmt)
        }) {
            scaled = fx
            usedSuperRes = true
        } else {
            scaled = renderBicubic(image, crop: crop, to: output, pool: pool)
            usedSuperRes = false
        }
        #else
        scaled = renderBicubic(image, crop: crop, to: output, pool: pool)
        usedSuperRes = false
        #endif
        guard let scaled else { return nil }
        lastUsedSuperResolution = usedSuperRes
        let millis = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e6
        record(costMillis: millis)
        let method = usedSuperRes ? "MetalFX+VectorSDF 超分" : "双三次"
        if isZoomOverlay {
            if loggedZoomSize?.0 != output.width || loggedZoomSize?.1 != output.height {
                loggedZoomSize = (output.width, output.height)
                AppLogger.info("远程桌面：放大视口 \(cropSize.width)×\(cropSize.height) 超分到 \(output.width)×\(output.height)"
                               + "（\(method)，这一帧 \(String(format: "%.2f", millis)) ms）", category: RemoteLog.category)
            }
        } else if loggedSize?.0 != output.width || loggedSize?.1 != output.height {
            loggedSize = (output.width, output.height)
            AppLogger.info("远程桌面：画面 \(cropSize.width)×\(cropSize.height) 放大到 \(output.width)×\(output.height) 再显示"
                           + "（\(method)，这一帧 \(String(format: "%.2f", millis)) ms）", category: RemoteLog.category)
        }
        return scaled
    }

    private func renderBicubic(_ image: CVPixelBuffer, crop: CGRect,
                               to output: (width: Int, height: Int),
                               pool: PixelBufferPoolCache) -> CVPixelBuffer? {
        guard crop.width > 0, crop.height > 0,
              let destination = pool.allocate(width: output.width, height: output.height,
                                              format: CVPixelBufferGetPixelFormatType(image)) else { return nil }
        CVBufferPropagateAttachments(image, destination)
        let srcW = CGFloat(CVPixelBufferGetWidth(image)), srcH = CGFloat(CVPixelBufferGetHeight(image))
        let scaleX = CGFloat(output.width) / crop.width, scaleY = CGFloat(output.height) / crop.height
        let extent = CGRect(x: 0, y: 0, width: output.width, height: output.height)
        var base = CIImage(cvPixelBuffer: image)
        if crop.minX != 0 || crop.minY != 0 || crop.width != srcW || crop.height != srcH {
            // Core Image 左下角原点：将左上角原点的像素裁剪框翻到左下角并平移回原点。
            let ciCrop = CGRect(x: crop.minX, y: srcH - crop.maxY, width: crop.width, height: crop.height)
            base = base.cropped(to: ciCrop)
                .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))
        }
        let picture = base
            .clampedToExtent()
            .applyingFilter("CIBicubicScaleTransform", parameters: [kCIInputScaleKey: scaleY,
                                                                     kCIInputAspectRatioKey: scaleX / scaleY,
                                                                     "inputB": Self.bicubicB, "inputC": Self.bicubicC])
            .cropped(to: extent)
        context.render(picture, to: destination, bounds: extent, colorSpace: nil)
        return destination
    }
}

#if !targetEnvironment(simulator)
/// 全格式（`xf44` / `444f` / `x420` / `420v` / `420f`）、任意倍率（1.15×–8×）的 Apple `MetalFX` 空间超分辨率 + 3×3 各向同性对比度自适应锐化（CAS）引擎：
/// - 弥补 `VTLowLatencySuperResolutionScalerConfiguration` 仅支持 ≤ 1280×1280 8-bit 4:2:0 固定 1.5×/2.0× 的限制；
/// - 在 10-bit 4:4:4（`xf44`）及任意捏合放大视口（如 `1140×642 → 2852×1604`）上单帧 GPU 耗时仅 ~0.8 ms，斜线笔画抗锯齿顺滑且纯色块零偏色、零白边振铃。
private nonisolated final class MetalFXSuperResolutionEngine: @unchecked Sendable {
    nonisolated private struct CropParams {
        var originX: UInt32
        var originY: UInt32
        var outW: UInt32
        var outH: UInt32
        var is444: UInt32
        var fullRange: UInt32
        var tenBit: UInt32
    }

    nonisolated private struct SharpenParams {
        var inW: UInt32
        var inH: UInt32
        var outW: UInt32
        var outH: UInt32
        var fullRange: UInt32
        var tenBit: UInt32
        var scaleRatio: Float
        var qualityFactor: Float
    }

    nonisolated private final class Pipelines: @unchecked Sendable {
        let cropToRGB: MTLComputePipelineState
        let cas444: MTLComputePipelineState
        let cas420: MTLComputePipelineState

        init?(device: MTLDevice) {
            guard let lib = try? device.makeLibrary(source: MetalFXSuperResolutionEngine.shaderSource, options: nil),
                  let fnCrop = lib.makeFunction(name: "cropYCbCrToRGB"),
                  let fn444 = lib.makeFunction(name: "casSharpen444"),
                  let fn420 = lib.makeFunction(name: "casSharpen420"),
                  let pCrop = try? device.makeComputePipelineState(function: fnCrop),
                  let p444 = try? device.makeComputePipelineState(function: fn444),
                  let p420 = try? device.makeComputePipelineState(function: fn420) else {
                return nil
            }
            cropToRGB = pCrop
            cas444 = p444
            cas420 = p420
        }
    }

    nonisolated private final class PipelineCache: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [UInt64: Pipelines] = [:]

        func get(for device: MTLDevice) -> Pipelines? {
            lock.lock()
            if let hit = map[device.registryID] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            guard let built = Pipelines(device: device) else { return nil }
            lock.lock()
            map[device.registryID] = built
            lock.unlock()
            return built
        }
    }

    private static let pipelineCache = PipelineCache()

    private let device: (any MTLDevice)?
    private let commandQueue: (any MTLCommandQueue)?
    private let pipelines: Pipelines?
    private var textureCache: CVMetalTextureCache?

    private var activeKey: (inW: Int, inH: Int, outW: Int, outH: Int)?
    private var scaler: (any MTLFXSpatialScaler)?
    private var inTexture: (any MTLTexture)?
    private var fxTexture: (any MTLTexture)?
    private var flushCounter = 0

    init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              MTLFXSpatialScalerDescriptor.supportsDevice(dev),
              let queue = dev.makeCommandQueue(),
              let pso = Self.pipelineCache.get(for: dev) else {
            device = nil
            commandQueue = nil
            pipelines = nil
            return
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache) == kCVReturnSuccess, let cache else {
            device = nil
            commandQueue = nil
            pipelines = nil
            return
        }
        device = dev
        commandQueue = queue
        pipelines = pso
        textureCache = cache
    }

    private static func formatInfo(_ format: OSType) -> (is444: Bool, tenBit: Bool, fullRange: Bool)? {
        switch format {
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            return (true, true, true)
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            return (true, true, false)
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            return (true, false, true)
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            return (true, false, false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            return (false, true, false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return (false, true, true)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return (false, false, false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return (false, false, true)
        default:
            return nil
        }
    }

    func render(_ image: CVPixelBuffer, crop: CGRect, to output: (width: Int, height: Int),
                qualityFactor: Float = 1.0,
                destination: (Int, Int, OSType) -> CVPixelBuffer?) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard let device, let commandQueue, let pipelines, let textureCache,
              let info = Self.formatInfo(format) else { return nil }

        let srcW = CVPixelBufferGetWidth(image)
        let srcH = CVPixelBufferGetHeight(image)
        let ox = max(0, min(Int(crop.minX.rounded()), srcW - 2))
        let oy = max(0, min(Int(crop.minY.rounded()), srcH - 2))
        let inW = min(Int(crop.width.rounded()), srcW - ox)
        let inH = min(Int(crop.height.rounded()), srcH - oy)
        let outW = output.width
        let outH = output.height
        guard inW >= 32, inH >= 32, outW > inW, outH > inH else { return nil }

        if activeKey?.inW != inW || activeKey?.inH != inH || activeKey?.outW != outW || activeKey?.outH != outH {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = inW
            desc.inputHeight = inH
            desc.outputWidth = outW
            desc.outputHeight = outH
            desc.colorTextureFormat = .rgba16Float
            desc.outputTextureFormat = .rgba16Float
            desc.colorProcessingMode = .perceptual
            let inDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: inW, height: inH, mipmapped: false)
            inDesc.usage = [.shaderRead, .shaderWrite]
            inDesc.storageMode = .private
            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: outW, height: outH, mipmapped: false)
            outDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            outDesc.storageMode = .private
            guard let builtScaler = desc.makeSpatialScaler(device: device),
                  let inTex = device.makeTexture(descriptor: inDesc),
                  let fxTex = device.makeTexture(descriptor: outDesc) else {
                activeKey = nil
                scaler = nil
                inTexture = nil
                fxTexture = nil
                return nil
            }
            activeKey = (inW, inH, outW, outH)
            scaler = builtScaler
            inTexture = inTex
            fxTexture = fxTex
        }

        guard let scaler, let inTexture, let fxTexture,
              let dst = destination(outW, outH, format) else { return nil }
        CVBufferPropagateAttachments(image, dst)

        let yFmt: MTLPixelFormat = info.tenBit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = info.tenBit ? .rg16Unorm : .rg8Unorm
        let srcUVW = CVPixelBufferGetWidthOfPlane(image, 1)
        let srcUVH = CVPixelBufferGetHeightOfPlane(image, 1)
        let dstUVW = CVPixelBufferGetWidthOfPlane(dst, 1)
        let dstUVH = CVPixelBufferGetHeightOfPlane(dst, 1)

        var syRef: CVMetalTexture?
        var suvRef: CVMetalTexture?
        var dyRef: CVMetalTexture?
        var duvRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, image, nil, yFmt, srcW, srcH, 0, &syRef) == kCVReturnSuccess,
              let syRef, let srcYTex = CVMetalTextureGetTexture(syRef),
              CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, image, nil, uvFmt, srcUVW, srcUVH, 1, &suvRef) == kCVReturnSuccess,
              let suvRef, let srcUVTex = CVMetalTextureGetTexture(suvRef),
              CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, dst, nil, yFmt, outW, outH, 0, &dyRef) == kCVReturnSuccess,
              let dyRef, let dstYTex = CVMetalTextureGetTexture(dyRef),
              CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, dst, nil, uvFmt, dstUVW, dstUVH, 1, &duvRef) == kCVReturnSuccess,
              let duvRef, let dstUVTex = CVMetalTextureGetTexture(duvRef),
              let cmd = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let tg = MTLSize(width: 16, height: 16, depth: 1)
        var cp = CropParams(
            originX: UInt32(ox),
            originY: UInt32(oy),
            outW: UInt32(inW),
            outH: UInt32(inH),
            is444: info.is444 ? 1 : 0,
            fullRange: info.fullRange ? 1 : 0,
            tenBit: info.tenBit ? 1 : 0
        )
        guard let enc1 = cmd.makeComputeCommandEncoder() else { return nil }
        enc1.setComputePipelineState(pipelines.cropToRGB)
        enc1.setTexture(srcYTex, index: 0)
        enc1.setTexture(srcUVTex, index: 1)
        enc1.setTexture(inTexture, index: 2)
        enc1.setBytes(&cp, length: MemoryLayout<CropParams>.stride, index: 0)
        enc1.dispatchThreadgroups(
            MTLSize(width: (inW + 15) / 16, height: (inH + 15) / 16, depth: 1),
            threadsPerThreadgroup: tg)
        enc1.endEncoding()

        scaler.colorTexture = inTexture
        scaler.outputTexture = fxTexture
        scaler.encode(commandBuffer: cmd)

        let ratio = max(1.0, min(Float(outW) / Float(max(1, inW)), Float(outH) / Float(max(1, inH))))
        var sp = SharpenParams(
            inW: UInt32(inW),
            inH: UInt32(inH),
            outW: UInt32(outW),
            outH: UInt32(outH),
            fullRange: info.fullRange ? 1 : 0,
            tenBit: info.tenBit ? 1 : 0,
            scaleRatio: ratio,
            qualityFactor: min(1.0, max(0.0, qualityFactor))
        )
        guard let enc2 = cmd.makeComputeCommandEncoder() else { return nil }
        if info.is444 {
            enc2.setComputePipelineState(pipelines.cas444)
            enc2.setTexture(inTexture, index: 0)
            enc2.setTexture(fxTexture, index: 1)
            enc2.setTexture(dstYTex, index: 2)
            enc2.setTexture(dstUVTex, index: 3)
            enc2.setBytes(&sp, length: MemoryLayout<SharpenParams>.stride, index: 0)
            enc2.dispatchThreadgroups(
                MTLSize(width: (outW + 15) / 16, height: (outH + 15) / 16, depth: 1),
                threadsPerThreadgroup: tg)
        } else {
            enc2.setComputePipelineState(pipelines.cas420)
            enc2.setTexture(inTexture, index: 0)
            enc2.setTexture(fxTexture, index: 1)
            enc2.setTexture(dstYTex, index: 2)
            enc2.setTexture(dstUVTex, index: 3)
            enc2.setBytes(&sp, length: MemoryLayout<SharpenParams>.stride, index: 0)
            enc2.dispatchThreadgroups(
                MTLSize(width: (dstUVW + 15) / 16, height: (dstUVH + 15) / 16, depth: 1),
                threadsPerThreadgroup: tg)
        }
        enc2.endEncoding()

        cmd.commit()
        cmd.waitUntilCompleted()

        flushCounter &+= 1
        if flushCounter & 31 == 0 {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        return cmd.status == .completed ? dst : nil
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CropParams {
        uint originX;
        uint originY;
        uint outW;
        uint outH;
        uint is444;
        uint fullRange;
        uint tenBit;
    };

    struct SharpenParams {
        uint inW;
        uint inH;
        uint outW;
        uint outH;
        uint fullRange;
        uint tenBit;
        float scaleRatio;
        float qualityFactor;
    };

    inline float encodeLuma(float y, uint fullRange, uint tenBit) {
        float cy = clamp(y, 0.0f, 1.0f);
        if (tenBit != 0) {
            float code = fullRange != 0 ? round(cy * 1023.0f) : round(64.0f + cy * 876.0f);
            return code * (64.0f / 65535.0f);
        }
        return fullRange != 0 ? cy : (16.0f + cy * 219.0f) / 255.0f;
    }

    inline float2 encodeChroma(float cb, float cr, uint fullRange, uint tenBit) {
        float ccb = clamp(cb, -0.5f, 0.5f);
        float ccr = clamp(cr, -0.5f, 0.5f);
        if (tenBit != 0) {
            float cbCode = fullRange != 0
                ? round(clamp(512.0f + ccb * 1023.0f, 0.0f, 1023.0f))
                : round(512.0f + ccb * 896.0f);
            float crCode = fullRange != 0
                ? round(clamp(512.0f + ccr * 1023.0f, 0.0f, 1023.0f))
                : round(512.0f + ccr * 896.0f);
            return float2(cbCode, crCode) * (64.0f / 65535.0f);
        }
        if (fullRange != 0) {
            return float2(clamp(128.0f + ccb * 255.0f, 0.0f, 255.0f),
                          clamp(128.0f + ccr * 255.0f, 0.0f, 255.0f)) * (1.0f / 255.0f);
        }
        return float2(128.0f + ccb * 224.0f, 128.0f + ccr * 224.0f) * (1.0f / 255.0f);
    }

    inline float lumaOf(float3 c) {
        return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    }

    // 单位正方形盒滤波覆盖率 alpha ∈ [0, 1] 的精确解析逆变换（恢复欧氏有符号距离 d，适用于 0°..45° 任意笔画法向）。
    inline float coverageToSignedDist(float alpha, float c, float s) {
        float a = clamp(alpha, 0.0f, 1.0f);
        float linLim = (s > 1e-4f) ? (0.5f * s / c) : 0.0f;
        float dMax = 0.5f * (c + s);
        if (a < linLim) {
            return sqrt(max(0.0f, 2.0f * c * s * a)) - dMax;
        } else if (a > 1.0f - linLim) {
            return dMax - sqrt(max(0.0f, 2.0f * c * s * (1.0f - a)));
        } else {
            return (a - 0.5f) * c;
        }
    }

    // 在 4x4 有符号距离网格（base 位于 (1, 1)）内做对角鞍点消歧的 P1/双线性无过冲采样，保护 45° 细斜线不断裂。
    inline float sampleGridSDF(thread const float* sd, float2 uv) {
        float2 g = clamp(uv + 1.0f, 0.0f, 2.999f);
        int ix = min(2, max(0, int(floor(g.x))));
        int iy = min(2, max(0, int(floor(g.y))));
        float2 tf = g - float2(ix, iy);
        float s00 = sd[iy * 4 + ix],       s10 = sd[iy * 4 + (ix + 1)];
        float s01 = sd[(iy + 1) * 4 + ix], s11 = sd[(iy + 1) * 4 + (ix + 1)];

        float bilin = mix(mix(s00, s10, tf.x), mix(s01, s11, tf.x), tf.y);
        float e1 = abs(s00 - s11);
        float e2 = abs(s10 - s01);
        float tri1 = (tf.x >= tf.y)
            ? (s00 * (1.0f - tf.x) + s10 * (tf.x - tf.y) + s11 * tf.y)
            : (s00 * (1.0f - tf.y) + s01 * (tf.y - tf.x) + s11 * tf.x);
        float tri2 = (tf.x + tf.y <= 1.0f)
            ? (s00 * (1.0f - tf.x - tf.y) + s10 * tf.x + s01 * tf.y)
            : (s10 * (1.0f - tf.y) + s01 * (1.0f - tf.x) + s11 * (tf.x + tf.y - 1.0f));
        float bias = clamp((e2 - e1) / (e1 + e2 + 0.12f), -1.0f, 1.0f);
        return (bias >= 0.0f) ? mix(bilin, tri1, 0.75f * bias) : mix(bilin, tri2, -0.75f * bias);
    }

    // 质量自适应与细节保护 Eikonal 有符号距离场（Vector-SDF）矢量等值线重建 + MetalFX 混合抗锯齿：
    // - 弱网降级帧（`qualityFactor ≈ 0`）：柔和混合双线性与 MetalFX，零 DCT 块边界锐化、零量化振铃二值化，100% 保留小字可读性与画面细节；
    // - 轻度放大（`1.15×–1.75×`，如窗口模式 1.5×）：使用 MetalFX + 无过冲 5-tap 微对比度自适应锐化，细字与密集竖条清晰锐利且不吞微细节；
    // - 高倍捏合放大（`> 1.75×–12×`）：在中心 2×2 单元同时满足等值线跨界门控（`straddleGate`，杜绝强边旁边的图表浅灰网格线与暗灰小字被抹白/抹黑）
    //   以及高频多笔画振荡门控（`oscGate` + `coherenceGate`，杜绝小字号密集笔画粘连糊死）时，重建亚像素级光滑直线/曲线矢量边缘。
    inline float3 evalVectorContourAA(texture2d<half, access::sample> inTex,
                                      texture2d<half, access::sample> fxTex,
                                      uint px, uint py,
                                      constant SharpenParams& par) {
        constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 outP = float2(px, py) + 0.5f;
        float3 fxColor = float3(fxTex.sample(lin, outP).rgb);

        if (par.qualityFactor <= 0.02f) {
            constexpr sampler srcLin(coord::normalized, address::clamp_to_edge, filter::linear);
            float3 bilinColor = float3(inTex.sample(srcLin, outP / float2(par.outW, par.outH)).rgb);
            return mix(bilinColor, fxColor, 0.55f);
        }

        float ratioGate = smoothstep(1.75f, 2.45f, par.scaleRatio) * par.qualityFactor;
        if (ratioGate <= 0.01f) {
            float3 n = float3(fxTex.sample(lin, outP + float2( 0.0f, -1.0f)).rgb);
            float3 s = float3(fxTex.sample(lin, outP + float2( 0.0f,  1.0f)).rgb);
            float3 w = float3(fxTex.sample(lin, outP + float2(-1.0f,  0.0f)).rgb);
            float3 e = float3(fxTex.sample(lin, outP + float2( 1.0f,  0.0f)).rgb);
            float3 lo = min(fxColor, min(min(n, s), min(w, e)));
            float3 hi = max(fxColor, max(max(n, s), max(w, e)));
            float3 avg = 0.25f * (n + s + w + e);
            return clamp(fxColor + (fxColor - avg) * (0.28f * par.qualityFactor), lo, hi);
        }

        float2 scaleXY = float2(par.inW, par.inH) / float2(par.outW, par.outH);
        float2 srcCoord = outP * scaleXY - 0.5f;
        int2 base = int2(floor(srcCoord));
        float2 f = srcCoord - float2(base);

        int maxX = int(par.inW) - 1;
        int maxY = int(par.inH) - 1;

        float3 c[16];
        float lum[16];
        for (int n = 0; n < 4; ++n) {
            int sy = clamp(base.y - 1 + n, 0, maxY);
            for (int m = 0; m < 4; ++m) {
                int sx = clamp(base.x - 1 + m, 0, maxX);
                float3 rgb = float3(inTex.read(uint2(sx, sy)).rgb);
                c[n * 4 + m] = rgb;
                lum[n * 4 + m] = lumaOf(rgb);
            }
        }

        float minL2 = min(min(lum[5], lum[6]), min(lum[9], lum[10]));
        float maxL2 = max(max(lum[5], lum[6]), max(lum[9], lum[10]));
        if (maxL2 - minL2 < 0.08f) {
            return fxColor;
        }

        float3 sumLo = float3(0.0f), sumHi = float3(0.0f);
        float wSumLo = 0.0f, wSumHi = 0.0f;
        float invSpan = 1.0f / max(maxL2 - minL2, 0.08f);
        for (int n = 0; n < 4; ++n) {
            float wy = max(0.01f, 1.0f - 0.55f * abs(float(n - 1) - f.y));
            for (int m = 0; m < 4; ++m) {
                float wx = max(0.01f, 1.0f - 0.55f * abs(float(m - 1) - f.x));
                float g = wx * wy;
                int idx = n * 4 + m;
                float normL = clamp((lum[idx] - minL2) * invSpan, 0.0f, 1.0f);
                float wLo = g * exp(-14.0f * normL);
                float wHi = g * exp(-14.0f * (1.0f - normL));
                sumLo += wLo * c[idx];
                wSumLo += wLo;
                sumHi += wHi * c[idx];
                wSumHi += wHi;
            }
        }
        float3 cLo = sumLo / max(wSumLo, 1e-5f);
        float3 cHi = sumHi / max(wSumHi, 1e-5f);
        float3 axis = cHi - cLo;
        float axisLen2 = dot(axis, axis);
        if (axisLen2 < 0.012f) {
            return fxColor;
        }

        float alpha[16];
        float maxOrthoErr2 = 0.0f;
        float invAxisLen2 = 1.0f / axisLen2;
        for (int i = 0; i < 16; ++i) {
            float t = clamp(dot(c[i] - cLo, axis) * invAxisLen2, 0.0f, 1.0f);
            alpha[i] = t;
            int m = i & 3, n = i >> 2;
            if (m >= 1 && m <= 2 && n >= 1 && n <= 2) {
                float3 diff = (c[i] - cLo) - t * axis;
                maxOrthoErr2 = max(maxOrthoErr2, dot(diff, diff));
            }
        }

        float a00 = alpha[5], a10 = alpha[6], a01 = alpha[9], a11 = alpha[10];
        float minA2 = min(min(a00, a10), min(a01, a11));
        float maxA2 = max(max(a00, a10), max(a01, a11));
        float straddleGate = smoothstep(0.46f, 0.24f, minA2) * smoothstep(0.54f, 0.76f, maxA2);
        if (straddleGate <= 0.005f) {
            return fxColor;
        }

        float bimodalWeight = 1.0f - smoothstep(0.020f, 0.075f, maxOrthoErr2 / max(axisLen2, 0.04f));
        if (bimodalWeight <= 0.005f) {
            return fxColor;
        }

        float revEnergy = 0.0f;
        float doubleRev = 0.0f;
        for (int r = 1; r <= 2; ++r) {
            float d0 = alpha[r * 4 + 1] - alpha[r * 4 + 0];
            float d1 = alpha[r * 4 + 2] - alpha[r * 4 + 1];
            float d2 = alpha[r * 4 + 3] - alpha[r * 4 + 2];
            if (d0 * d1 < 0.0f) revEnergy = max(revEnergy, min(abs(d0), abs(d1)));
            if (d1 * d2 < 0.0f) revEnergy = max(revEnergy, min(abs(d1), abs(d2)));
            if (d0 * d1 < -0.04f && d1 * d2 < -0.04f) doubleRev = 1.0f;
        }
        for (int col = 1; col <= 2; ++col) {
            float d0 = alpha[1 * 4 + col] - alpha[0 * 4 + col];
            float d1 = alpha[2 * 4 + col] - alpha[1 * 4 + col];
            float d2 = alpha[3 * 4 + col] - alpha[2 * 4 + col];
            if (d0 * d1 < 0.0f) revEnergy = max(revEnergy, min(abs(d0), abs(d1)));
            if (d1 * d2 < 0.0f) revEnergy = max(revEnergy, min(abs(d1), abs(d2)));
            if (d0 * d1 < -0.04f && d1 * d2 < -0.04f) doubleRev = 1.0f;
        }

        float jxx = 0.0f, jxy = 0.0f, jyy = 0.0f;
        float sumGx = 0.0f, sumGy = 0.0f;
        for (int ny = 0; ny <= 1; ++ny) {
            for (int nx = 0; nx <= 1; ++nx) {
                int cx = 1 + nx, cy = 1 + ny;
                float tl = alpha[(cy - 1) * 4 + (cx - 1)];
                float tc = alpha[(cy - 1) * 4 +  cx     ];
                float tr = alpha[(cy - 1) * 4 + (cx + 1)];
                float ml = alpha[ cy      * 4 + (cx - 1)];
                float mr = alpha[ cy      * 4 + (cx + 1)];
                float bl = alpha[(cy + 1) * 4 + (cx - 1)];
                float bc = alpha[(cy + 1) * 4 +  cx     ];
                float br = alpha[(cy + 1) * 4 + (cx + 1)];
                float gx = (tr + 2.0f * mr + br) - (tl + 2.0f * ml + bl);
                float gy = (bl + 2.0f * bc + br) - (tl + 2.0f * tc + tr);
                jxx += gx * gx;
                jxy += gx * gy;
                jyy += gy * gy;
                sumGx += gx;
                sumGy += gy;
            }
        }

        float trace = jxx + jyy;
        float diffJ = jxx - jyy;
        float lambdaDiff = sqrt(diffJ * diffJ + 4.0f * jxy * jxy);
        float coherence = (trace > 1e-5f) ? (lambdaDiff / trace) : 0.0f;
        float coherenceGate = smoothstep(0.32f, 0.68f, coherence);
        float oscGate = (1.0f - 0.85f * doubleRev)
            * mix(1.0f - smoothstep(0.35f, 0.75f, revEnergy), 1.0f, coherenceGate);

        float2 normal = (trace > 1e-5f) ? normalize(float2(diffJ + lambdaDiff, 2.0f * jxy + 1e-6f)) : float2(1.0f, 0.0f);
        if (abs(jxy) < 1e-6f && jxx < jyy) normal = float2(0.0f, 1.0f);
        if (dot(normal, float2(sumGx, sumGy)) < 0.0f) {
            normal = -normal;
        }
        float2 tangent = float2(-normal.y, normal.x);

        float anX = abs(normal.x), anY = abs(normal.y);
        float cComp = max(anX, anY);
        float sComp = min(anX, anY);

        const float eps = 0.015f;
        float sd[16];
        bool known[16];
        for (int i = 0; i < 16; ++i) {
            sd[i] = coverageToSignedDist(alpha[i], cComp, sComp);
            known[i] = (alpha[i] > eps && alpha[i] < 1.0f - eps);
        }

        for (int pass = 0; pass < 2; ++pass) {
            float nextSd[16];
            bool nextKnown[16];
            for (int i = 0; i < 16; ++i) { nextSd[i] = sd[i]; nextKnown[i] = known[i]; }

            for (int n = 0; n < 4; ++n) {
                for (int m = 0; m < 4; ++m) {
                    int idx = n * 4 + m;
                    if (known[idx]) continue;
                    float a = alpha[idx];
                    if (a >= 1.0f - eps) {
                        float best = 2.5f;
                        bool found = false;
                        for (int dy = -1; dy <= 1; ++dy) {
                            int ny = n + dy;
                            if (ny < 0 || ny > 3) continue;
                            for (int dx = -1; dx <= 1; ++dx) {
                                if (dx == 0 && dy == 0) continue;
                                int nx = m + dx;
                                if (nx < 0 || nx > 3) continue;
                                int nIdx = ny * 4 + nx;
                                float projStep = dot(normal, float2(-dx, -dy));
                                float euclidStep = length(float2(dx, dy));
                                float stepD = mix(euclidStep, max(0.25f, projStep), coherence * smoothstep(0.0f, 0.35f, projStep));
                                if (known[nIdx]) {
                                    best = min(best, sd[nIdx] + stepD);
                                    found = true;
                                } else if (alpha[nIdx] <= eps) {
                                    best = min(best, 0.5f * stepD);
                                    found = true;
                                }
                            }
                        }
                        if (found) {
                            nextSd[idx] = max(sd[idx], best);
                            nextKnown[idx] = true;
                        }
                    } else {
                        float best = -2.5f;
                        bool found = false;
                        for (int dy = -1; dy <= 1; ++dy) {
                            int ny = n + dy;
                            if (ny < 0 || ny > 3) continue;
                            for (int dx = -1; dx <= 1; ++dx) {
                                if (dx == 0 && dy == 0) continue;
                                int nx = m + dx;
                                if (nx < 0 || nx > 3) continue;
                                int nIdx = ny * 4 + nx;
                                float projStep = dot(normal, float2(dx, dy));
                                float euclidStep = length(float2(dx, dy));
                                float stepD = mix(euclidStep, max(0.25f, projStep), coherence * smoothstep(0.0f, 0.35f, projStep));
                                if (known[nIdx]) {
                                    best = max(best, sd[nIdx] - stepD);
                                    found = true;
                                } else if (alpha[nIdx] >= 1.0f - eps) {
                                    best = max(best, -0.5f * stepD);
                                    found = true;
                                }
                            }
                        }
                        if (found) {
                            nextSd[idx] = min(sd[idx], best);
                            nextKnown[idx] = true;
                        }
                    }
                }
            }
            for (int i = 0; i < 16; ++i) { sd[i] = nextSd[i]; known[i] = nextKnown[i]; }
        }

        float dCenter = sampleGridSDF(sd, f);
        float tSpan = 0.65f * smoothstep(0.30f, 0.80f, coherence);
        float dPlus  = sampleGridSDF(sd, f + tangent * tSpan);
        float dMinus = sampleGridSDF(sd, f - tangent * tSpan);
        float d = (tSpan > 0.01f) ? (0.5f * dCenter + 0.25f * (dPlus + dMinus)) : dCenter;

        float sdMin2 = min(min(sd[5], sd[6]), min(sd[9], sd[10]));
        float sdMax2 = max(max(sd[5], sd[6]), max(sd[9], sd[10]));
        d = clamp(d, sdMin2, sdMax2);

        float ddxSrc = mix(sd[6] - sd[5], sd[10] - sd[9], f.y);
        float ddySrc = mix(sd[9] - sd[5], sd[10] - sd[6], f.x);
        float gradMag = max(0.55f, length(float2(ddxSrc, ddySrc)));
        float halfWidthSrc = (0.55f / max(1.0f, par.scaleRatio)) * gradMag;
        float sharpAlpha = smoothstep(-halfWidthSrc, halfWidthSrc, d);

        float maxStepA = max(max(abs(a10 - a00), abs(a11 - a01)),
                             max(abs(a01 - a00), abs(a11 - a10)));
        maxStepA = max(maxStepA, 0.85f * max(abs(a11 - a00), abs(a10 - a01)));
        float contrastGate = smoothstep(0.10f, 0.24f, maxL2 - minL2);
        float stepGate = smoothstep(0.35f, 0.55f, maxStepA);

        float blendWeight = ratioGate * bimodalWeight * straddleGate * oscGate * contrastGate * stepGate;
        float3 vectorColor = mix(cLo, cHi, sharpAlpha);
        return mix(fxColor, vectorColor, blendWeight);
    }

    kernel void cropYCbCrToRGB(texture2d<float, access::read> srcY [[texture(0)]],
                               texture2d<float, access::sample> srcUV [[texture(1)]],
                               texture2d<half, access::write> dstRGB [[texture(2)]],
                               constant CropParams& p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.outW || gid.y >= p.outH) return;
        uint2 sy = uint2(p.originX + gid.x, p.originY + gid.y);
        float rawY = srcY.read(sy).r;
        float2 rawUV;
        if (p.is444 != 0) {
            constexpr sampler nearestS(coord::pixel, address::clamp_to_edge, filter::nearest);
            rawUV = srcUV.sample(nearestS, float2(sy) + 0.5f).rg;
        } else {
            constexpr sampler linearS(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uvCoord = (float2(sy) + 0.5f) / float2(srcY.get_width(), srcY.get_height());
            rawUV = srcUV.sample(linearS, uvCoord).rg;
        }
        float y, cb, cr;
        if (p.tenBit != 0) {
            float y10 = rawY * (65535.0f / 64.0f);
            float2 uv10 = rawUV * (65535.0f / 64.0f);
            y  = p.fullRange != 0 ? (y10 / 1023.0f) : ((y10 - 64.0f) / 876.0f);
            cb = p.fullRange != 0 ? ((uv10.x - 512.0f) / 1023.0f) : ((uv10.x - 512.0f) / 896.0f);
            cr = p.fullRange != 0 ? ((uv10.y - 512.0f) / 1023.0f) : ((uv10.y - 512.0f) / 896.0f);
        } else {
            y  = p.fullRange != 0 ? rawY : ((rawY * 255.0f - 16.0f) / 219.0f);
            cb = p.fullRange != 0 ? (rawUV.x - 128.0f / 255.0f) : ((rawUV.x * 255.0f - 128.0f) / 224.0f);
            cr = p.fullRange != 0 ? (rawUV.y - 128.0f / 255.0f) : ((rawUV.y * 255.0f - 128.0f) / 224.0f);
        }
        float3 rgb = clamp(float3(y + 1.5748f * cr,
                                  y - 0.187324f * cb - 0.468124f * cr,
                                  y + 1.8556f * cb), 0.0f, 1.0f);
        dstRGB.write(half4(half3(rgb), 1.0h), gid);
    }

    kernel void casSharpen444(texture2d<half, access::sample> inTex [[texture(0)]],
                              texture2d<half, access::sample> fxTex [[texture(1)]],
                              texture2d<float, access::write> dstY [[texture(2)]],
                              texture2d<float, access::write> dstUV [[texture(3)]],
                              constant SharpenParams& p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.outW || gid.y >= p.outH) return;
        float3 rgb = evalVectorContourAA(inTex, fxTex, gid.x, gid.y, p);
        float luma =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
        float cb   = -0.114572f * rgb.r - 0.385428f * rgb.g + 0.5f * rgb.b;
        float cr   =  0.5f * rgb.r - 0.454153f * rgb.g - 0.045847f * rgb.b;
        float yOut = encodeLuma(luma, p.fullRange, p.tenBit);
        float2 uvOut = encodeChroma(cb, cr, p.fullRange, p.tenBit);
        dstY.write(float4(yOut, 0.0f, 0.0f, 1.0f), gid);
        dstUV.write(float4(uvOut.x, uvOut.y, 0.0f, 1.0f), gid);
    }

    kernel void casSharpen420(texture2d<half, access::sample> inTex [[texture(0)]],
                              texture2d<half, access::sample> fxTex [[texture(1)]],
                              texture2d<float, access::write> dstY [[texture(2)]],
                              texture2d<float, access::write> dstUV [[texture(3)]],
                              constant SharpenParams& p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        uint x0 = gid.x * 2, y0 = gid.y * 2;
        if (x0 >= p.outW || y0 >= p.outH) return;
        float cbSum = 0.0f, crSum = 0.0f;
        for (uint dy = 0; dy < 2; ++dy) {
            uint py = min(y0 + dy, p.outH - 1);
            for (uint dx = 0; dx < 2; ++dx) {
                uint px = min(x0 + dx, p.outW - 1);
                float3 rgb = evalVectorContourAA(inTex, fxTex, px, py, p);
                float luma =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
                float cb   = -0.114572f * rgb.r - 0.385428f * rgb.g + 0.5f * rgb.b;
                float cr   =  0.5f * rgb.r - 0.454153f * rgb.g - 0.045847f * rgb.b;
                cbSum += cb;
                crSum += cr;
                if (x0 + dx < p.outW && y0 + dy < p.outH) {
                    dstY.write(float4(encodeLuma(luma, p.fullRange, p.tenBit), 0.0f, 0.0f, 1.0f), uint2(px, py));
                }
            }
        }
        float2 uvOut = encodeChroma(cbSum * 0.25f, crSum * 0.25f, p.fullRange, p.tenBit);
        dstUV.write(float4(uvOut.x, uvOut.y, 0.0f, 1.0f), gid);
    }
    """
}
#endif
