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
    let lanczos: RemoteLanczosMetalPipelines

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.lanczos = RemoteLanczosMetalPipelines(device: device)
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

    private let lock = NSLock()
    private var desiredTargetPixels = CGSize.zero
    private var layerReady = false
    private var configuredSize = CGSize.zero
    private var configuredFormat: MTLPixelFormat = .bgra8Unorm
    private var configuring = false
    private var hasPresentedFirstFrame = false
    private var onFirstFrameHandler: (@Sendable () -> Void)?
    private var onTitlebarColorHandler: (@Sendable (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) -> Void)?
    private var onFrameSizeHandler: (@Sendable (CGSize) -> Void)?
    private var onFrameConsumedHandler: (@Sendable (UInt32) -> Void)?
    private var onSurfaceMissingHandler: (@Sendable (UInt32) -> Void)?
    private var lastReportedFrameSize = CGSize.zero
    private var lastColorSampleNanos: UInt64 = 0
    private var lastSampledColors: (top: (Int, Int, Int), bottom: (Int, Int, Int))?
    /// 主线程批量提交到 `directLayer` 的最新表面句柄与隐藏请求（由 `lock` 保护，绝不在后台线程调 `CATransaction.flush()`）。
    private var pendingDirectHold: WindowProxySurfaceHold?
    private var directCommitScheduled = false
    private var directHideRequested = false
    /// 正显示的表面（只在主线程上用）。换下来的不马上放：提交之后还要等系统合成、扫描输出切过去，这段时间放掉「在用」计数，
    /// 接收端会往还在屏上的那块写，出黑块或撕裂。系统自己的计数靠不住：换下后多半再占 5–12 ms，也有当即放掉的
    ///（2026-12-22 探针，120 Hz 屏）。
    ///
    /// 按时间留、不按块数留：雷电接收端只有 4 个槽轮着写，一直留着最近 3 块、再加一块等着提交的就占满了，两帧挨着到或
    /// 主线程忙一下，下一帧就没有空槽，只能换备用表面并整块拷旧内容（5K 一次约 4 ms）。
    private var displayedHold: WindowProxySurfaceHold?
    /// 窗口所在屏幕的刷新间隔，由 `lock` 保护。
    private var refreshInterval: TimeInterval = 1.0 / 60
    private static let retireQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.retire", qos: .userInteractive)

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

    /// 定期采样远端窗口标题栏左上角上下渐变背景色（供自定义红绿灯跑道胶囊精准遮盖系统 `[📺👤]` 共享徽章）。
    func setTitlebarColorHandler(_ handler: (@Sendable (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) -> Void)?) {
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

    func setScreenRefreshRate(_ framesPerSecond: Int) {
        lock.withLock { refreshInterval = 1.0 / Double(max(framesPerSecond, 24)) }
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
            self.scheduleDirectHide()
            self.intermediateTex = nil
            self.fallbackUploadTex = nil
        }
    }

    private func replayLatestFrameOnQueue() {
        guard let frame = latestFrame else { return }
        switch frame {
        case .surface(let hold, let width, let height, let pixelFormat):
            renderSurfaceOnQueue(hold, width: width, height: height, pixelFormat: pixelFormat)
        case .bgra(let width, let height, let bytesPerRow, let data):
            renderBGRAOnQueue(width: width, height: height, bytesPerRow: bytesPerRow, data: data)
        }
    }

    private static func metalFormat(_ pixelFormat: OSType) -> MTLPixelFormat? {
        RemoteLanczosMetalPipelines.metalPixelFormat(for: pixelFormat)
    }

    private func renderSurfaceOnQueue(_ hold: WindowProxySurfaceHold, width: Int, height: Int, pixelFormat: OSType) {
        let surface = hold.surface
        guard width > 0, height > 0, let format = Self.metalFormat(pixelFormat) else {
            releaseUnackedOnQueue()
            return
        }
        sampleTitlebarColorIfNeeded(surface: surface, width: width, height: height, pixelFormat: pixelFormat)
        if let plan = outputPlan(width: width, height: height, format: format), !plan.usesLanczos {
            reportFrameSize(CGSize(width: width, height: height))
            showDirectly(hold)
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let srcTex = context.device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else {
            releaseUnackedOnQueue()
            return
        }
        renderTextureOnQueue(srcTex, pixelFormat: format)
    }

    /// 表面直接当图层内容：统一在主线程事务里提交（不从后台线程调用 `CATransaction.flush()`，避免与拖动期 `setFrameOrigin` 争抢 CA 锁导致卡顿闪烁）。
    /// 换下的表面过两次刷新才放（见 `displayedHold`），防止内核复用计数过早归零。
    private func showDirectly(_ hold: WindowProxySurfaceHold) {
        let shouldSchedule: Bool = lock.withLock {
            directHideRequested = false
            pendingDirectHold = hold
            if directCommitScheduled { return false }
            directCommitScheduled = true
            return true
        }
        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.drainDirectLayerOnMain()
            }
        }
        isDirect = true
        if needsReplay { noteDirectFrame() }
        needsReplay = false
        retryCount = 0
        releaseUnackedOnQueue()
        reportFirstFrame()
    }

    private func scheduleDirectHide() {
        let shouldSchedule: Bool = lock.withLock {
            pendingDirectHold = nil
            directHideRequested = true
            if directCommitScheduled { return false }
            directCommitScheduled = true
            return true
        }
        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.drainDirectLayerOnMain()
            }
        }
    }

    private func drainDirectLayerOnMain() {
        while true {
            let action: (hold: WindowProxySurfaceHold?, hide: Bool) = lock.withLock {
                if let hold = pendingDirectHold {
                    pendingDirectHold = nil
                    return (hold, false)
                }
                if directHideRequested {
                    directHideRequested = false
                    return (nil, true)
                }
                directCommitScheduled = false
                return (nil, false)
            }
            if let hold = action.hold {
                let surface = hold.surface
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                directLayer.contents = unsafeBitCast(surface, to: IOSurface.self)
                if directLayer.isHidden { directLayer.isHidden = false }
                CATransaction.commit()
                let replaced = displayedHold
                displayedHold = hold
                if let replaced, replaced.surface !== surface { retire(replaced) }
            } else if action.hide {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                directLayer.isHidden = true
                directLayer.contents = nil
                CATransaction.commit()
                if let replaced = displayedHold { retire(replaced) }
                displayedHold = nil
            } else {
                return
            }
        }
    }

    /// 换下来的表面再留两次刷新：一次等系统合成到新的，一次等扫描输出切过去。
    private func retire(_ hold: WindowProxySurfaceHold) {
        let interval = lock.withLock { refreshInterval }
        Self.retireQueue.asyncAfter(deadline: .now() + interval * 2) { withExtendedLifetime(hold) {} }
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

    /// 画多大、要不要缩小。窗口还没挂载或 layout 还没跑出有效尺寸时返回 nil（帧留在 `latestFrame`，等 `notifyReady()` 补绘）。
    private func outputPlan(width srcW: Int, height srcH: Int, format: MTLPixelFormat?) -> (width: Int, height: Int, usesLanczos: Bool)? {
        guard let format else { return nil }
        let (isReady, targetPixels) = lock.withLock { (layerReady, desiredTargetPixels) }
        guard isReady else { return nil }
        guard context.lanczos.canLanczos(for: format),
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
        guard lastColorSampleNanos == 0 || now &- lastColorSampleNanos >= 350_000_000 else { return }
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

        func median3(_ a: (Int, Int, Int), _ b: (Int, Int, Int), _ c: (Int, Int, Int)) -> (Int, Int, Int) {
            (
                [a.0, b.0, c.0].sorted()[1],
                [a.1, b.1, c.1].sorted()[1],
                [a.2, b.2, c.2].sorted()[1]
            )
        }

        // 在系统共享胶囊 `[📺👤]` 外围（左缘 x≈5、上缘 y≈3、右侧与紧凑标题文字之间的空白缝 x≈80）采 6 点分别取上下中位数，
        // 既避开胶囊本体，也避开紧凑标题栏 x>=88 处的标题文字（如「屏幕共享」的窗口标题）。
        let topRGB = median3(
            readRGB(px: Int(32 * scale), py: Int(3 * scale)),
            readRGB(px: Int(56 * scale), py: Int(3 * scale)),
            readRGB(px: Int(80 * scale), py: Int(9 * scale))
        )
        let bottomRGB = median3(
            readRGB(px: Int(5 * scale), py: Int(20 * scale)),
            readRGB(px: Int(80 * scale), py: Int(20 * scale)),
            readRGB(px: Int(80 * scale), py: Int(30 * scale))
        )
        if let prev = lastSampledColors,
           abs(prev.top.0 - topRGB.0) <= 3 && abs(prev.top.1 - topRGB.1) <= 3 && abs(prev.top.2 - topRGB.2) <= 3,
           abs(prev.bottom.0 - bottomRGB.0) <= 3 && abs(prev.bottom.1 - bottomRGB.1) <= 3 && abs(prev.bottom.2 - bottomRGB.2) <= 3 {
            return
        }
        lastSampledColors = (topRGB, bottomRGB)
        let tr = CGFloat(topRGB.0) / 255.0
        let tg = CGFloat(topRGB.1) / 255.0
        let tb = CGFloat(topRGB.2) / 255.0
        let br = CGFloat(bottomRGB.0) / 255.0
        let bg = CGFloat(bottomRGB.1) / 255.0
        let bb = CGFloat(bottomRGB.2) / 255.0
        DispatchQueue.main.async { handler(tr, tg, tb, br, bg, bb) }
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
        guard let cmd = context.commandQueue.makeCommandBuffer() else {
            releaseUnackedOnQueue()
            return
        }

        let encoded: Bool
        if usesLanczos {
            encoded = RemoteLanczosMetalPipelines.encodeLanczos3(
                commandBuffer: cmd, pipelines: context.lanczos, device: context.device,
                intermediateTex: &intermediateTex, srcTexture: srcTexture,
                dstTexture: drawable.texture, pixelFormat: pixelFormat
            )
        } else {
            encoded = RemoteLanczosMetalPipelines.encodeBlit(
                commandBuffer: cmd, srcTexture: srcTexture, dstTexture: drawable.texture
            )
        }
        guard encoded else {
            releaseUnackedOnQueue()
            return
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
        scheduleDirectHide()
    }
}
