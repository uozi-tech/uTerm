import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import os
import Metal
import QuartzCore

/// 代理进程内多窗口共享的单例 Metal 上下文：
/// - 单个 `MTLDevice` + `MTLCommandQueue` + 编译期预编译 `default.metallib`（`WindowProxyShaders.metal`），
///   彻底消除此前每窗启动时 ~850 ms 的运行时着色器编译停顿；
/// - 同一远端 App 代理进程内多个 `NSWindow` 复用同一套 Lanczos-3 管线状态，零重复 GPU 内存开销。
nonisolated final class ProxyMetalContext: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let lanczosHState: MTLComputePipelineState?
    let lanczosVBGRAState: MTLRenderPipelineState?
    let lanczosV10BitState: MTLRenderPipelineState?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue

        if let lib = device.makeDefaultLibrary(),
           let hFn = lib.makeFunction(name: "proxyLanczos3H"),
           let vFn = lib.makeFunction(name: "proxyFullscreenVert"),
           let fFn = lib.makeFunction(name: "proxyLanczos3VFrag") {
            self.lanczosHState = try? device.makeComputePipelineState(function: hFn)
            func makeRender(format: MTLPixelFormat) -> MTLRenderPipelineState? {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = vFn
                d.fragmentFunction = fFn
                d.colorAttachments[0].pixelFormat = format
                return try? device.makeRenderPipelineState(descriptor: d)
            }
            self.lanczosVBGRAState = makeRender(format: .bgra8Unorm)
            self.lanczosV10BitState = makeRender(format: .bgr10a2Unorm)
        } else {
            self.lanczosHState = nil
            self.lanczosVBGRAState = nil
            self.lanczosV10BitState = nil
        }
    }
}

/// 单个代理窗口的画面：
/// - 1:1 显示时（绝大多数时候）把收画面的那块表面直接设成 `directLayer` 的内容，由系统合成，一次拷贝都没有；
///   2026-12-17 在 60 Hz 屏上喂每秒 85 帧，到达至上屏 p50 从 43 ms 降到 23 ms、没有漏刷新：系统每次刷新取最后设的那一帧，不排队。
/// - 窗口比画面小时走 `layer`（Metal），两趟分离式线性光 Lanczos-3 缩小，保持文字锐利；
/// - 表面由辅助程序经 mach port 交来（`WindowProxySurfaceInbox`），`latestFrame` 里那块一直记着「在用」；
/// - 首帧前或 `drawableSize` / 窗口挂载尚未就绪时缓冲最新一帧并在尺寸就绪、挂载或短退避后立即补绘，绝不丢弃首帧；
nonisolated final class ProxyMetalPresenter: @unchecked Sendable {
    let layer: CAMetalLayer
    /// 叠在 `layer` 上面，内容就是收画面的表面；走 Metal 时藏起来。
    let directLayer = CALayer()
    private let context: ProxyMetalContext
    private let renderQueue: DispatchQueue

    private enum PendingFrame {
        case surface(WindowProxySurfaceHold, width: Int, height: Int, pixelFormat: OSType)
        case bgra(width: Int, height: Int, bytesPerRow: Int, data: Data)
    }

    private struct LanczosParams {
        var srcW: UInt32
        var srcH: UInt32
        var dstW: UInt32
        var dstH: UInt32
    }

    private let lock = NSLock()
    private var desiredTargetPixels = CGSize.zero
    private var layerReady = false
    private var configuredSize = CGSize.zero
    private var configuredFormat: MTLPixelFormat = .bgra8Unorm
    private var configuring = false
    private var hasPresentedFirstFrame = false
    private var onFirstFrameHandler: (@Sendable () -> Void)?
    private var onTitlebarColorHandler: (@Sendable (CGFloat, CGFloat, CGFloat) -> Void)?
    private var onFrameSizeHandler: (@Sendable (CGSize) -> Void)?
    private var onFrameConsumedHandler: (@Sendable (UInt32) -> Void)?
    private var onSurfaceMissingHandler: (@Sendable (UInt32) -> Void)?
    private var lastReportedFrameSize = CGSize.zero
    private var lastColorSampleNanos: UInt64 = 0
    private var lastSampledRGB: (Int, Int, Int)?

    // 仅在 renderQueue 访问
    private var isDirect = false
    private var arrivals: [CFTimeInterval] = []
    private var latestFrame: PendingFrame?
    /// 最新那帧表面的帧号，还没回 `frameDone`。主程序在回执前不会改写那块表面；回执之后 `latestFrame`
    /// 仍可能被重放（改尺寸），那时读到的是同一窗口更新的画面，不会是别的东西。
    private var unackedGeneration: UInt32?
    private var needsReplay = false
    private var retryCount = 0

    // 跟屏幕刷新走：一次刷新最多画一帧，画的是那一刻最新的。远端按它自己屏幕的刷新率出帧（120 Hz 的 Mac 上每秒 60–100 帧
    // 不等），这边 60 Hz 时来一帧画一帧会把 drawable 用光、帧一直排着队，看到的画面比远端晚四次刷新。
    private var refreshRunning = false
    private var drewThisRefresh = false
    private var idleRefreshes = 0
    /// 没有新画面这么多次刷新后停下屏幕刷新回调。
    private static let idleRefreshLimit = 30
    private var onRefreshWantedHandler: (@Sendable (Bool) -> Void)?

    nonisolated static let log = Logger(subsystem: "com.uozi.uTerm", category: "window-proxy")
    private var receivedFrames = 0
    private var latestArrival: CFTimeInterval = 0
    /// 交出去、还没上屏的帧数。排得多了只会让看到的画面更旧，而且一旦排满就一直满着。
    private let queuedFrames = OSAllocatedUnfairLock<Int>(initialState: 0)
    /// 2026-12-17 在 60 Hz 屏上喂每秒约 85 帧的 4608×2400 画面：不限时到达至上屏 p50 65.7 ms；3 帧 39 ms、每次刷新都有新画面；
    /// 2 帧 28 ms 但约 8% 的刷新漏掉；1 帧帧率掉一半。
    private static let maxQueuedFrames = 3
    private let presentedTimes = OSAllocatedUnfairLock<[(shown: CFTimeInterval, arrived: CFTimeInterval)]>(initialState: [])
    private var intermediateTex: MTLTexture?
    private var fallbackUploadTex: MTLTexture?

    init(context: ProxyMetalContext, windowID: UInt32) {
        self.context = context
        self.renderQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.metal.\(windowID)", qos: .userInteractive)

        let metalLayer = CAMetalLayer()
        metalLayer.device = context.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalLayer.isOpaque = true
        // 1:1 直出用 blit 把源纹理拷进 drawable：blit 的目标纹理不能是 framebufferOnly（Metal 验证层直接断言，
        // 不开验证时是未定义行为，压缩格式的 drawable 可能花屏）。色彩空间、像素格式与 Lanczos 渲染通道都不受影响。
        metalLayer.framebufferOnly = false
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        metalLayer.minificationFilter = .trilinear
        metalLayer.magnificationFilter = .linear
        self.layer = metalLayer
        // 内容带着透明度一起合成：远端画面该全不透明，垫一层黑，万一有透明的像素也和 Metal 那条路画出来一样。
        directLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        directLayer.contentsGravity = .resize
        directLayer.minificationFilter = .linear
        directLayer.magnificationFilter = .linear
        directLayer.isHidden = true
    }

    func setFirstFrameHandler(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { onFirstFrameHandler = handler }
    }

    /// 定期采样远端窗口标题栏左上角背景色（供自定义红绿灯遮盖系统 `[📺👤]` 共享胶囊）。
    func setTitlebarColorHandler(_ handler: (@Sendable (CGFloat, CGFloat, CGFloat) -> Void)?) {
        lock.withLock { onTitlebarColorHandler = handler }
    }

    /// 源帧像素尺寸变化回调（供画布按真实帧宽高比排布，杜绝任何非等比拉伸变窄）。
    func setFrameSizeHandler(_ handler: (@Sendable (CGSize) -> Void)?) {
        lock.withLock { onFrameSizeHandler = handler }
    }

    /// 一帧表面用完（GPU 读完，或被更新的帧顶替、不会再读）时回调，参数是帧号。在任意线程上调用。
    func setFrameConsumedHandler(_ handler: (@Sendable (UInt32) -> Void)?) {
        lock.withLock { onFrameConsumedHandler = handler }
    }

    /// 这一帧的表面手里没有（参数是帧号）：请主程序重发。
    func setSurfaceMissingHandler(_ handler: (@Sendable (UInt32) -> Void)?) {
        lock.withLock { onSurfaceMissingHandler = handler }
    }

    /// 要不要屏幕刷新回调（视图据此开关 `CADisplayLink`）。
    func setRefreshWantedHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock { onRefreshWantedHandler = handler }
    }

    func refreshRunningChanged(_ running: Bool) {
        renderQueue.async { [self] in
            refreshRunning = running
            drewThisRefresh = false
            idleRefreshes = 0
            if needsReplay { replayLatestFrameOnQueue() }
        }
    }

    /// 屏幕刷新了一次。
    func refreshTick() {
        renderQueue.async { [self] in
            guard refreshRunning else { return }
            drewThisRefresh = false
            if needsReplay {
                idleRefreshes = 0
                guard queuedFrames.withLock({ $0 }) < Self.maxQueuedFrames else { return }
                drewThisRefresh = true
                replayLatestFrameOnQueue()
            } else {
                idleRefreshes += 1
                if idleRefreshes >= Self.idleRefreshLimit {
                    refreshRunning = false
                    logPacing()
                    lock.withLock { onRefreshWantedHandler }?(false)
                }
            }
        }
    }

    /// 来了新画面：这次刷新还没画过就马上画（打字不多等一拍），画过了就留给下一次刷新。
    private func presentWhenDueOnQueue() {
        receivedFrames += 1
        latestArrival = CACurrentMediaTime()
        guard refreshRunning else {
            replayLatestFrameOnQueue()
            lock.withLock { onRefreshWantedHandler }?(true)
            return
        }
        guard !drewThisRefresh, queuedFrames.withLock({ $0 }) < Self.maxQueuedFrames else { return }
        drewThisRefresh = true
        replayLatestFrameOnQueue()
    }

    /// 一段连续画面结束后记一行：收了多少帧、显示了多少、上屏间隔均不均匀。
    private func logPacing() {
        let times = presentedTimes.withLock { value in
            defer { value.removeAll() }
            return value.sorted { $0.shown < $1.shown }
        }
        let received = receivedFrames
        receivedFrames = 0
        guard times.count >= 20 else { return }
        let gaps = zip(times.dropFirst(), times).map { ($0.shown - $1.shown) * 1000 }.sorted()
        let waits = times.map { ($0.shown - $0.arrived) * 1000 }.sorted()
        Self.log.notice("窗口画面：收到 \(received) 帧，显示 \(times.count) 帧，上屏间隔 p50 \(gaps[gaps.count / 2], format: .fixed(precision: 1)) p95 \(gaps[gaps.count * 95 / 100], format: .fixed(precision: 1)) ms，到达至上屏 p5 \(waits[waits.count / 20], format: .fixed(precision: 1)) p50 \(waits[waits.count / 2], format: .fixed(precision: 1)) p95 \(waits[waits.count * 95 / 100], format: .fixed(precision: 1)) ms")
    }

    /// 仅在 renderQueue 上调用：把还没回执的那帧还回去。
    private func releaseUnackedOnQueue() {
        guard let generation = unackedGeneration else { return }
        unackedGeneration = nil
        lock.withLock { onFrameConsumedHandler }?(generation)
    }

    /// 视图已挂进可见 `NSWindow` 且完成首次布局时调用，立即补绘此前缓冲的首帧。
    func notifyReady(targetPixels: CGSize) {
        let rounded = CGSize(width: max(0, targetPixels.width.rounded()), height: max(0, targetPixels.height.rounded()))
        let shouldReplay: Bool = lock.withLock {
            let becameReady = !layerReady && rounded.width >= 16 && rounded.height >= 16
            if rounded.width >= 16 && rounded.height >= 16 {
                layerReady = true
            }
            let sizeChanged = abs(desiredTargetPixels.width - rounded.width) >= 2
                || abs(desiredTargetPixels.height - rounded.height) >= 2
            if sizeChanged {
                desiredTargetPixels = rounded
            }
            return becameReady || sizeChanged
        }
        if shouldReplay {
            renderQueue.async { [weak self] in
                self?.retryCount = 0
                self?.replayLatestFrameOnQueue()
            }
        }
    }

    func setTargetPixelSize(_ size: CGSize) {
        notifyReady(targetPixels: size)
    }

    func presentSurface(surfaceID: UInt32, width: Int, height: Int, pixelFormat: OSType, generation: UInt32) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            // 上一帧还没画就被顶替：它的表面不会再读，先还回去。
            self.releaseUnackedOnQueue()
            guard let surface = WindowProxySurfaceInbox.shared.surface(id: surfaceID) else {
                Self.log.error("窗口画面：手里没有表面 \(surfaceID)，请主程序重发")
                self.lock.withLock { self.onSurfaceMissingHandler }?(generation)
                return
            }
            self.unackedGeneration = generation
            self.latestFrame = .surface(WindowProxySurfaceHold(surface), width: width, height: height, pixelFormat: pixelFormat)
            self.needsReplay = true
            self.retryCount = 0
            if self.outputPlan(width: width, height: height, format: Self.metalFormat(pixelFormat))?.usesLanczos == false {
                self.replayLatestFrameOnQueue()
            } else {
                self.presentWhenDueOnQueue()
            }
        }
    }

    func presentBGRA(width: Int, height: Int, bytesPerRow: Int, data: Data) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.releaseUnackedOnQueue()
            self.latestFrame = .bgra(width: width, height: height, bytesPerRow: bytesPerRow, data: data)
            self.needsReplay = true
            self.retryCount = 0
            self.presentWhenDueOnQueue()
        }
    }

    func invalidate() {
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.releaseUnackedOnQueue()
            self.latestFrame = nil
            self.needsReplay = false
            self.isDirect = false
            CATransaction.begin()
            self.directLayer.contents = nil
            CATransaction.commit()
            CATransaction.flush()
            self.intermediateTex = nil
            self.fallbackUploadTex = nil
        }
    }

    private func replayLatestFrameOnQueue() {
        guard let frame = latestFrame else { return }
        switch frame {
        case .surface(let hold, let width, let height, let pixelFormat):
            renderSurfaceOnQueue(hold.surface, width: width, height: height, pixelFormat: pixelFormat)
        case .bgra(let width, let height, let bytesPerRow, let data):
            renderBGRAOnQueue(width: width, height: height, bytesPerRow: bytesPerRow, data: data)
        }
    }

    private static func metalFormat(_ pixelFormat: OSType) -> MTLPixelFormat? {
        switch pixelFormat {
        case kCVPixelFormatType_ARGB2101010LEPacked: .bgr10a2Unorm
        case kCVPixelFormatType_32BGRA: .bgra8Unorm
        default: nil
        }
    }

    private func renderSurfaceOnQueue(_ surface: IOSurfaceRef, width: Int, height: Int, pixelFormat: OSType) {
        guard width > 0, height > 0, let format = Self.metalFormat(pixelFormat) else {
            releaseUnackedOnQueue()
            return
        }
        sampleTitlebarColorIfNeeded(surface: surface, width: width, height: height, pixelFormat: pixelFormat)
        if let plan = outputPlan(width: width, height: height, format: format), !plan.usesLanczos {
            reportFrameSize(CGSize(width: width, height: height))
            showDirectly(surface)
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let srcTex = context.device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return }
        renderTextureOnQueue(srcTex, pixelFormat: format)
    }

    /// 表面直接当图层内容：系统下一次合成就用它。提交后系统自己记着「在用」，直到换上别的。
    private func showDirectly(_ surface: IOSurfaceRef) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        directLayer.contents = unsafeBitCast(surface, to: IOSurface.self)
        if !isDirect { directLayer.isHidden = false }
        CATransaction.commit()
        CATransaction.flush()
        isDirect = true
        if needsReplay { noteDirectFrame() }
        needsReplay = false
        retryCount = 0
        releaseUnackedOnQueue()
        reportFirstFrame()
    }

    /// 一段连续画面结束后记一行到达节奏。
    private func noteDirectFrame() {
        let now = CACurrentMediaTime()
        if arrivals.count < 20_000 { arrivals.append(now) }
        guard arrivals.count == 1 else { return }
        renderQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.logDirectFramesWhenIdle() }
    }

    private func logDirectFramesWhenIdle() {
        guard let last = arrivals.last else { return }
        guard arrivals.count >= 20_000 || CACurrentMediaTime() - last > 0.5 else {
            renderQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.logDirectFramesWhenIdle() }
            return
        }
        let times = arrivals
        arrivals.removeAll()
        guard times.count >= 20 else { return }
        let gaps = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        Self.log.notice("窗口画面：直接上屏 \(times.count) 帧，到达间隔 p50 \(gaps[gaps.count / 2], format: .fixed(precision: 1)) p95 \(gaps[gaps.count * 95 / 100], format: .fixed(precision: 1)) ms")
    }

    private func reportFirstFrame() {
        let firstCallback: (@Sendable () -> Void)? = lock.withLock {
            guard !hasPresentedFirstFrame else { return nil }
            hasPresentedFirstFrame = true
            return onFirstFrameHandler
        }
        if let firstCallback { DispatchQueue.main.async { firstCallback() } }
    }

    private func reportFrameSize(_ size: CGSize) {
        let callback: (@Sendable (CGSize) -> Void)? = lock.withLock {
            guard size != lastReportedFrameSize else { return nil }
            lastReportedFrameSize = size
            return onFrameSizeHandler
        }
        if let callback { DispatchQueue.main.async { callback(size) } }
    }

    private func lanczosPipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        format == .bgr10a2Unorm ? context.lanczosV10BitState : context.lanczosVBGRAState
    }

    /// 画多大、要不要缩小。窗口还没挂载或 layout 还没跑出有效尺寸时返回 nil（帧留在 `latestFrame`，等 `notifyReady()` 补绘）。
    private func outputPlan(width srcW: Int, height srcH: Int, format: MTLPixelFormat?) -> (width: Int, height: Int, usesLanczos: Bool)? {
        guard let format else { return nil }
        let (isReady, targetPixels) = lock.withLock { (layerReady, desiredTargetPixels) }
        guard isReady else { return nil }
        guard context.lanczosHState != nil, lanczosPipeline(for: format) != nil,
              targetPixels.width >= 64, targetPixels.height >= 64 else { return (srcW, srcH, false) }
        // 强制等比缩小，严禁分别夹紧宽/高导致画面被压窄或拉长。
        let uniformScale = min(1.0, min(targetPixels.width / CGFloat(srcW), targetPixels.height / CGFloat(srcH)))
        guard uniformScale < 0.998 else { return (srcW, srcH, false) }
        let width = max(64, Int((CGFloat(srcW) * uniformScale).rounded()))
        let height = max(64, Int((CGFloat(srcH) * uniformScale).rounded()))
        guard abs(width - srcW) > 1 || abs(height - srcH) > 1 else { return (srcW, srcH, false) }
        return (min(srcW, width), min(srcH, height), true)
    }

    private func sampleTitlebarColorIfNeeded(surface: IOSurfaceRef, width: Int, height: Int, pixelFormat: OSType) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastColorSampleNanos >= 350_000_000 else { return }
        guard let handler = lock.withLock({ onTitlebarColorHandler }) else { return }
        guard width >= 120, height >= 40 else { return }
        lastColorSampleNanos = now

        let scale = max(1.0, layer.contentsScale)
        let bpr = IOSurfaceGetBytesPerRow(surface)
        guard bpr >= width * 4 else { return }

        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface)

        func readRGB(px: Int, py: Int) -> (Int, Int, Int) {
            let cx = min(width - 1, max(0, px))
            let cy = min(height - 1, max(0, py))
            let ptr = base.advanced(by: cy * bpr + cx * 4)
            if pixelFormat == kCVPixelFormatType_ARGB2101010LEPacked {
                let word = ptr.loadUnaligned(as: UInt32.self)
                let b = Int(((word >> 0) & 0x3FF) >> 2)
                let g = Int(((word >> 10) & 0x3FF) >> 2)
                let r = Int(((word >> 20) & 0x3FF) >> 2)
                return (r, g, b)
            } else {
                let bytes = ptr.assumingMemoryBound(to: UInt8.self)
                return (Int(bytes[2]), Int(bytes[1]), Int(bytes[0]))
            }
        }

        // 在系统共享胶囊 `[📺👤]` 上方与右侧各采 1 点取分量中位数，避开文字/图标且自适应深浅色标题栏。
        let s1 = readRGB(px: Int(24 * scale), py: Int(4 * scale))
        let s2 = readRGB(px: Int(92 * scale), py: Int(10 * scale))
        let s3 = readRGB(px: Int(92 * scale), py: Int(26 * scale))
        func median(_ a: Int, _ b: Int, _ c: Int) -> Int {
            let sorted = [a, b, c].sorted()
            return sorted[1]
        }
        let rgb = (median(s1.0, s2.0, s3.0), median(s1.1, s2.1, s3.1), median(s1.2, s2.2, s3.2))
        if let prev = lastSampledRGB,
           abs(prev.0 - rgb.0) <= 3 && abs(prev.1 - rgb.1) <= 3 && abs(prev.2 - rgb.2) <= 3 {
            return
        }
        lastSampledRGB = rgb
        let r = CGFloat(rgb.0) / 255.0
        let g = CGFloat(rgb.1) / 255.0
        let b = CGFloat(rgb.2) / 255.0
        DispatchQueue.main.async { handler(r, g, b) }
    }

    private func renderBGRAOnQueue(width: Int, height: Int, bytesPerRow: Int, data: Data) {
        guard width > 0, height > 0, bytesPerRow >= width * 4, data.count >= bytesPerRow * height else { return }
        let tex: MTLTexture
        if let existing = fallbackUploadTex, existing.width == width, existing.height == height {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let created = context.device.makeTexture(descriptor: desc) else { return }
            fallbackUploadTex = created
            tex = created
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
        }
        renderTextureOnQueue(tex, pixelFormat: .bgra8Unorm)
    }

    private func scheduleDeferredReplayIfNeeded() {
        guard needsReplay, retryCount < 8 else { return }
        retryCount += 1
        renderQueue.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
            guard let self, self.needsReplay else { return }
            self.replayLatestFrameOnQueue()
        }
    }

    private func renderTextureOnQueue(_ srcTexture: MTLTexture, pixelFormat: MTLPixelFormat) {
        let srcW = srcTexture.width
        let srcH = srcTexture.height
        guard let plan = outputPlan(width: srcW, height: srcH, format: pixelFormat) else { return }
        let (outW, outH, usesLanczos) = plan
        reportFrameSize(CGSize(width: srcW, height: srcH))
        let renderPipe = lanczosPipeline(for: pixelFormat)
        let outSize = CGSize(width: outW, height: outH)

        // 若目标 drawableSize / pixelFormat 变了，切到主线程更新 CAMetalLayer 后立即补绘（绝不 main.sync 死锁，绝不丢首帧）。
        let needsMainConfig: Bool = lock.withLock {
            if configuredSize != outSize || configuredFormat != pixelFormat {
                if !configuring {
                    configuring = true
                    return true
                }
                return false
            }
            return false
        }
        if needsMainConfig {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if self.layer.pixelFormat != pixelFormat { self.layer.pixelFormat = pixelFormat }
                if self.layer.drawableSize != outSize { self.layer.drawableSize = outSize }
                CATransaction.commit()
                self.lock.withLock {
                    self.configuredSize = outSize
                    self.configuredFormat = pixelFormat
                    self.configuring = false
                }
                self.renderQueue.async { [weak self] in
                    self?.replayLatestFrameOnQueue()
                }
            }
            return
        }
        let stillConfiguring = lock.withLock { configuring }
        if stillConfiguring { return }

        guard let drawable = layer.nextDrawable() else {
            scheduleDeferredReplayIfNeeded()
            return
        }
        if drawable.texture.width != outW || drawable.texture.height != outH || drawable.texture.pixelFormat != pixelFormat {
            // drawableSize 刚在主线程变更、上一帧槽位尚未刷新：延迟 16ms 补绘一次，绝不丢失首帧。
            scheduleDeferredReplayIfNeeded()
            return
        }
        guard let cmd = context.commandQueue.makeCommandBuffer() else { return }

        if usesLanczos, let hState = context.lanczosHState, let vState = renderPipe {
            let mid: MTLTexture
            if let existing = intermediateTex, existing.width == outW, existing.height == srcH {
                mid = existing
            } else {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outW, height: srcH, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                guard let created = context.device.makeTexture(descriptor: d) else { return }
                intermediateTex = created
                mid = created
            }
            var params = LanczosParams(srcW: UInt32(srcW), srcH: UInt32(srcH), dstW: UInt32(outW), dstH: UInt32(outH))
            if let ce = cmd.makeComputeCommandEncoder() {
                ce.setComputePipelineState(hState)
                ce.setTexture(srcTexture, index: 0)
                ce.setTexture(mid, index: 1)
                ce.setBytes(&params, length: MemoryLayout<LanczosParams>.stride, index: 0)
                ce.dispatchThreadgroups(MTLSize(width: (outW + 15) / 16, height: (srcH + 15) / 16, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                ce.endEncoding()
            }
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = drawable.texture
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store
            if let re = cmd.makeRenderCommandEncoder(descriptor: rp) {
                re.setRenderPipelineState(vState)
                re.setFragmentTexture(mid, index: 0)
                re.setFragmentBytes(&params, length: MemoryLayout<LanczosParams>.stride, index: 0)
                re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                re.endEncoding()
            }
        } else if let blit = cmd.makeBlitCommandEncoder() {
            blit.copy(from: srcTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: srcW, height: srcH, depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        queuedFrames.withLock { $0 += 1 }
        drawable.addPresentedHandler { [presentedTimes, queuedFrames, arrived = latestArrival] shown in
            queuedFrames.withLock { $0 -= 1 }
            let time = shown.presentedTime
            if time > 0 { presentedTimes.withLock { if $0.count < 20_000 { $0.append((time, arrived)) } } }
        }
        if isDirect {
            // 从直接显示换回 Metal：新画面上屏了再藏，中间不闪。
            isDirect = false
            drawable.addPresentedHandler { [weak self] _ in
                guard let self else { return }
                renderQueue.async { self.hideDirectLayer() }
            }
        }
        cmd.present(drawable)
        if let generation = unackedGeneration {
            // GPU 读完源表面才回执：之后主程序可以往那块表面里写下一帧。
            unackedGeneration = nil
            let consumed = lock.withLock { onFrameConsumedHandler }
            cmd.addCompletedHandler { _ in consumed?(generation) }
        }
        cmd.commit()
        needsReplay = false
        retryCount = 0

        reportFirstFrame()
    }

    private func hideDirectLayer() {
        guard !isDirect else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        directLayer.isHidden = true
        directLayer.contents = nil
        CATransaction.commit()
        CATransaction.flush()
    }
}
