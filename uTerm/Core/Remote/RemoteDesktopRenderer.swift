import AVFoundation
import CoreGraphics
#if os(macOS)
import Metal
import QuartzCore
#endif

#if os(macOS)
/// 雷电 RDMA 原始像素零拷贝 Metal 直出层：
/// - 原生支持 8-bit `32BGRA`（`.bgra8Unorm`）与 10-bit Display P3 `'l10r'`（`.bgr10a2Unorm`），绑定 Display P3 色域。
/// - **1:1 点对点模式**：当目标物理像素等于源像素（例如全屏无遮挡匹配显示器）时，零拷贝 GPU Blit 直出，
///   保留 100% 原始像素并由 WindowServer 提升为 Direct-to-Display 硬件直扫。
/// - **线性光 Lanczos-3 锐利缩小模式**：当窗口模式或不同尺寸屏需要缩小显示（`target < src`）时，不再交给
///   CoreAnimation 做发糊的双线性 `.linear` 缩小，而是直接在 Metal 内用分离式线性光 Lanczos-3（中间 `.rgba16Float`
///   保留完整 10-bit 精度）重采样到窗口精确的物理像素尺寸，再 1:1 上屏，字缘锐度与原生显示器一致。
nonisolated final class RemoteDesktopMetalPresenter: @unchecked Sendable {
    enum PresentMode: Equatable, Sendable {
        case none
        case direct1to1
        case lanczos3
    }

    let layer: CAMetalLayer
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let lanczosHState: MTLComputePipelineState?
    private let lanczosVBGRAState: MTLRenderPipelineState?
    private let lanczosV10BitState: MTLRenderPipelineState?

    private let lock = NSLock()
    private var currentSize = CGSize.zero
    private var currentFormat: MTLPixelFormat = .bgra8Unorm
    private var desiredTargetPixels = CGSize.zero
    private var active = false
    private var lastMode: PresentMode = .none
    private var onTargetSizeChanged: (@Sendable () -> Void)?
    // 仅在渲染线程访问（由 RemoteDesktopPresenter 串行队列保护）
    private var intermediateTex: MTLTexture?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LanczosParams {
        uint srcW;
        uint srcH;
        uint dstW;
        uint dstH;
    };

    static inline float3 srgbToLinear(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        float3 low = c / 12.92f;
        float3 high = fast::powr((c + 0.055f) / 1.055f, 2.4f);
        return select(high, low, c <= 0.04045f);
    }

    static inline float3 linearToSrgb(float3 l) {
        l = clamp(l, 0.0f, 1.0f);
        float3 low = l * 12.92f;
        float3 high = 1.055f * fast::powr(l, 1.0f / 2.4f) - 0.055f;
        return select(high, low, l <= 0.0031308f);
    }

    static inline float lanczos3(float x) {
        float ax = fabs(x);
        if (ax < 1e-6f) return 1.0f;
        if (ax >= 3.0f) return 0.0f;
        float pix = 3.14159265359f * ax;
        float pix3 = pix / 3.0f;
        return (fast::sin(pix) / pix) * (fast::sin(pix3) / pix3);
    }

    kernel void rdmaLanczos3H(texture2d<float, access::read> src [[texture(0)]],
                              texture2d<half, access::write> dst [[texture(1)]],
                              constant LanczosParams &p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.dstW || gid.y >= p.srcH) return;
        float scale = max(1.0f, float(p.srcW) / float(p.dstW));
        float support = 3.0f * scale;
        float center = (float(gid.x) + 0.5f) * (float(p.srcW) / float(p.dstW)) - 0.5f;
        int startX = max(0, int(floor(center - support)));
        int endX = min(int(p.srcW) - 1, int(ceil(center + support)));
        float3 sum = float3(0.0f);
        float wsum = 0.0f;
        for (int ix = startX; ix <= endX; ix++) {
            float w = lanczos3((float(ix) - center) / scale);
            float3 lin = srgbToLinear(src.read(uint2(uint(ix), gid.y)).rgb);
            sum += lin * w;
            wsum += w;
        }
        float3 outLin = (wsum > 1e-6f) ? (sum / wsum) : float3(0.0f);
        dst.write(half4(half3(outLin), 1.0h), gid);
    }

    struct FullscreenOut {
        float4 pos [[position]];
    };

    vertex FullscreenOut rdmaFullscreenVert(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
        FullscreenOut out;
        out.pos = float4(pos[vid], 0.0f, 1.0f);
        return out;
    }

    fragment float4 rdmaLanczos3VFrag(FullscreenOut in [[stage_in]],
                                      texture2d<half, access::read> midTex [[texture(0)]],
                                      constant LanczosParams &p [[buffer(0)]]) {
        uint x = min(uint(in.pos.x), p.dstW - 1);
        uint y = min(uint(in.pos.y), p.dstH - 1);
        float scale = max(1.0f, float(p.srcH) / float(p.dstH));
        float support = 3.0f * scale;
        float center = (float(y) + 0.5f) * (float(p.srcH) / float(p.dstH)) - 0.5f;
        int startY = max(0, int(floor(center - support)));
        int endY = min(int(p.srcH) - 1, int(ceil(center + support)));
        float3 sum = float3(0.0f);
        float wsum = 0.0f;
        for (int iy = startY; iy <= endY; iy++) {
            float w = lanczos3((float(iy) - center) / scale);
            float3 lin = float3(midTex.read(uint2(x, uint(iy))).rgb);
            sum += lin * w;
            wsum += w;
        }
        float3 lin = (wsum > 1e-6f) ? (sum / wsum) : float3(0.0f);
        return float4(linearToSrgb(lin), 1.0f);
    }
    """

    private struct LanczosParams {
        var srcW: UInt32
        var srcH: UInt32
        var dstW: UInt32
        var dstH: UInt32
    }

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        if let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
           let hFn = lib.makeFunction(name: "rdmaLanczos3H"),
           let vFn = lib.makeFunction(name: "rdmaFullscreenVert"),
           let fFn = lib.makeFunction(name: "rdmaLanczos3VFrag") {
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

        let metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalLayer.isOpaque = true
        // 1:1 直出用 blit 把源纹理拷进 drawable：blit 的目标纹理不能是 framebufferOnly（Metal 验证层直接断言，
        // 不开验证时是未定义行为，压缩格式的 drawable 可能花屏）。色彩空间、像素格式与 Lanczos 渲染通道都不受影响。
        metalLayer.framebufferOnly = false
        // 三重缓冲：避免 120Hz 快速滚动时 nextDrawable() 等 VSync 扫描释放前缓冲而引发 presenter 跳帧。
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        metalLayer.minificationFilter = .trilinear
        metalLayer.magnificationFilter = .linear
        metalLayer.isHidden = true
        self.layer = metalLayer
    }

    var currentPresentMode: PresentMode {
        lock.withLock { lastMode }
    }

    func setTargetSizeChangedHandler(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { onTargetSizeChanged = handler }
    }

    /// 画布尺寸变化时上报精确物理像素尺寸（`bounds * backingScaleFactor`）；
    /// 缩小显示时切换线性光 Lanczos-3，并立刻触发静止帧重绘保持文字锐利。
    func setTargetPixelSize(_ size: CGSize) {
        let rounded = CGSize(width: max(0, size.width.rounded()), height: max(0, size.height.rounded()))
        let callback: (@Sendable () -> Void)? = lock.withLock {
            guard abs(desiredTargetPixels.width - rounded.width) >= 2
                || abs(desiredTargetPixels.height - rounded.height) >= 2 else { return nil }
            desiredTargetPixels = rounded
            return active ? onTargetSizeChanged : nil
        }
        callback?()
    }

    static func metalPixelFormat(for cvFormat: OSType) -> MTLPixelFormat? {
        switch cvFormat {
        case kCVPixelFormatType_32BGRA: return .bgra8Unorm
        case kCVPixelFormatType_ARGB2101010LEPacked: return .bgr10a2Unorm
        default: return nil
        }
    }

    /// 决定输出 drawable 的物理像素尺寸与是否启用线性光 Lanczos-3 缩小。
    static func resolveOutputSize(srcWidth: Int, srcHeight: Int, targetPixels: CGSize,
                                  canLanczos: Bool) -> (width: Int, height: Int, usesLanczos: Bool) {
        guard canLanczos, targetPixels.width >= 64, targetPixels.height >= 64 else {
            return (srcWidth, srcHeight, false)
        }
        let tw = min(srcWidth, Int(targetPixels.width.rounded()))
        let th = min(srcHeight, Int(targetPixels.height.rounded()))
        // 差距 <= 1 px 视为 1:1 点对点直出，不做重采样；只有明显缩小才走线性光 Lanczos-3。
        if abs(tw - srcWidth) <= 1 && abs(th - srcHeight) <= 1 {
            return (srcWidth, srcHeight, false)
        }
        return (max(64, tw), max(64, th), true)
    }

    /// 尝试经 Metal 零拷贝呈现原始 4 BPP RDMA 帧。成功返回 `true`；非原始格式或无 `IOSurface` 返回 `false` 回退显示层。
    @discardableResult
    func present(_ image: CVPixelBuffer) -> Bool {
        guard let pixelFormat = Self.metalPixelFormat(for: CVPixelBufferGetPixelFormatType(image)),
              let surface = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() else {
            setActive(false)
            return false
        }
        let srcWidth = CVPixelBufferGetWidth(image)
        let srcHeight = CVPixelBufferGetHeight(image)
        guard srcWidth > 0, srcHeight > 0 else { return false }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: srcWidth, height: srcHeight, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let srcTexture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else {
            return false
        }

        let renderPipe = pixelFormat == .bgr10a2Unorm ? lanczosV10BitState : lanczosVBGRAState
        let canLanczos = lanczosHState != nil && renderPipe != nil
        let targetPixels = lock.withLock { desiredTargetPixels }
        let plan = Self.resolveOutputSize(srcWidth: srcWidth, srcHeight: srcHeight,
                                          targetPixels: targetPixels, canLanczos: canLanczos)
        let outWidth = plan.width
        let outHeight = plan.height
        let outSize = CGSize(width: outWidth, height: outHeight)

        let needsConfig: Bool = lock.withLock {
            let changed = currentSize != outSize || currentFormat != pixelFormat || !active
            currentSize = outSize
            currentFormat = pixelFormat
            active = true
            lastMode = plan.usesLanczos ? .lanczos3 : .direct1to1
            return changed
        }
        if needsConfig {
            let configure = {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if self.layer.pixelFormat != pixelFormat { self.layer.pixelFormat = pixelFormat }
                if self.layer.drawableSize != outSize { self.layer.drawableSize = outSize }
                if self.layer.isHidden { self.layer.isHidden = false }
                CATransaction.commit()
            }
            if Thread.isMainThread { configure() } else { DispatchQueue.main.sync(execute: configure) }
        }
        guard let drawable = layer.nextDrawable() else { return true }
        guard drawable.texture.width == outWidth,
              drawable.texture.height == outHeight,
              drawable.texture.pixelFormat == pixelFormat else {
            return false
        }
        guard let cmd = commandQueue.makeCommandBuffer() else { return false }

        if plan.usesLanczos, let hState = lanczosHState, let vState = renderPipe {
            guard let mid = ensureIntermediateTexture(width: outWidth, height: srcHeight) else {
                return false
            }
            var params = LanczosParams(srcW: UInt32(srcWidth), srcH: UInt32(srcHeight),
                                       dstW: UInt32(outWidth), dstH: UInt32(outHeight))
            // Pass 1: 水平线性光 Lanczos-3 (srcW×srcH -> outW×srcH, rgba16Float)
            if let ce = cmd.makeComputeCommandEncoder() {
                ce.setComputePipelineState(hState)
                ce.setTexture(srcTexture, index: 0)
                ce.setTexture(mid, index: 1)
                ce.setBytes(&params, length: MemoryLayout<LanczosParams>.stride, index: 0)
                let tg = MTLSize(width: 16, height: 16, depth: 1)
                let grid = MTLSize(width: (outWidth + 15) / 16, height: (srcHeight + 15) / 16, depth: 1)
                ce.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
                ce.endEncoding()
            } else {
                return false
            }
            // Pass 2: 垂直线性光 Lanczos-3 + Display P3 TRC 编码直接写入 drawable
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
            } else {
                return false
            }
        } else {
            guard let blit = cmd.makeBlitCommandEncoder() else { return false }
            blit.copy(from: srcTexture,
                      sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: srcWidth, height: srcHeight, depth: 1),
                      to: drawable.texture,
                      destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        cmd.present(drawable)
        cmd.commit()
        return true
    }

    private func ensureIntermediateTexture(width: Int, height: Int) -> MTLTexture? {
        if let existing = intermediateTex, existing.width == width, existing.height == height {
            return existing
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        let created = device.makeTexture(descriptor: d)
        intermediateTex = created
        return created
    }

    func setActive(_ isActive: Bool) {
        let changed: Bool = lock.withLock {
            guard active != isActive else { return false }
            active = isActive
            if !isActive { lastMode = .none }
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer.isHidden = !isActive
            CATransaction.commit()
        }
    }
}
#endif

/// 把解好的画面送进显示层（手机与 Mac 主控端的画布共用）。
///
/// 在解码队列上用（`AVSampleBufferVideoRenderer` 可以在任意线程 enqueue）。渲染器出错、或系统要求 flush 才能
/// 继续解码（`requiresFlushToResumeDecoding`，App 切后台再回来、显示层换了窗口时会这样）时先记一笔原因，flush
/// 后把这一帧照常送进去：只看 `.failed` 会漏掉后一种，画面停在黑屏上等下一次变化。
nonisolated final class RemoteDesktopRenderer: @unchecked Sendable {
    let renderer: AVSampleBufferVideoRenderer
    private var failures = 0

    init(_ renderer: AVSampleBufferVideoRenderer) { self.renderer = renderer }

    func enqueue(_ image: CVPixelBuffer) {
        guard let sample = RemoteVideoDecoder.displaySample(image) else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            failures += 1
            if failures <= 20 || failures % 100 == 0 {
                let reason = renderer.error.map { "\($0)" } ?? "需要 flush"
                let count = failures
                AppLogger.info("远程桌面画布：渲染器出错，flush 后继续（第 \(count) 次）：\(reason)",
                               category: RemoteLog.category)
            }
            renderer.flush()
        }
        renderer.enqueue(sample)
    }
}

/// 盯着送去显示的整块画面的像素数，变了就报一声（第一帧也报）。只在送显示的队列上用。
nonisolated final class RemoteFrameShapeWatcher: @unchecked Sendable {
    private var width = 0
    private var height = 0
    private let changed: @Sendable (_ width: Int, _ height: Int) -> Void

    init(changed: @escaping @Sendable (_ width: Int, _ height: Int) -> Void) {
        self.changed = changed
    }

    func note(_ image: CVPixelBuffer) {
        let newWidth = CVPixelBufferGetWidth(image), newHeight = CVPixelBufferGetHeight(image)
        guard newWidth != width || newHeight != height else { return }
        width = newWidth
        height = newHeight
        changed(newWidth, newHeight)
    }
}

/// 把「解好的画面送去显示」挪出收帧的队列：收帧的队列只管解码和回确认，显示这一步在自己的队列上做，
/// 只留最新的一张——上一张还没显示完又来了新的，中间那张不显示了（每张解好的画面都是完整的，跳过不影响后面）。
///
/// 为什么：送显示之前可能要先放大（`RemoteDesktopUpscaler`，GPU 上几毫秒到几十毫秒）。它原先就在收帧的队列上
/// 同步做，画面一动（滚动，每秒五十来帧）后面的帧和它们的确认全排在它后面：Mac 看到确认迟迟不回，以为链路堵了，
/// 码率一路降、在途的帧占满名额，手机上延迟到 1.4 秒（2026-11-18 Duo 窗口模式滚动；同一时刻用大包压这条链路
/// 7.7 Mbps，延迟只有 9 ms，不是网络）。挪出来之后显示慢只会少显示几帧，不再拖住确认。
///
/// `settle`：显示完一张之后 `settleDelay` 里没有新的来，就拿最后那张调一次（给放大器补放大用）。
nonisolated final class RemoteDesktopPresenter: @unchecked Sendable {
    typealias Present = @Sendable (CVPixelBuffer, RemoteDesktopFrame) -> Void

    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.present", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: (image: CVPixelBuffer, frame: RemoteDesktopFrame)?
    private var draining = false
    private var skippedCount = 0
    private let present: Present
    private let settle: Present?
    private let settleDelay: TimeInterval
    // 以下三个只在 `queue` 上读写。
    private var last: (image: CVPixelBuffer, frame: RemoteDesktopFrame)?
    private var latest: (image: CVPixelBuffer, frame: RemoteDesktopFrame)?
    private var generation = 0

    static let settleDelay: TimeInterval = 0.08

    init(settleDelay: TimeInterval = RemoteDesktopPresenter.settleDelay, present: @escaping Present, settle: Present? = nil) {
        self.present = present
        self.settle = settle
        self.settleDelay = settleDelay
    }

    /// 因为来不及显示被跳过的帧数。
    var skipped: Int {
        lock.lock()
        defer { lock.unlock() }
        return skippedCount
    }

    /// 在收帧的队列上调，立刻返回。
    func submit(_ image: CVPixelBuffer, _ frame: RemoteDesktopFrame) {
        lock.lock()
        if pending != nil { skippedCount += 1 }
        pending = (image, frame)
        let start = !draining
        draining = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    /// 画面静止期间视口缩放/平移变了：在送显示队列上拿最近一帧重跑局部超分，没有待处理的新帧时立即刷新显示。
    func reprocessLatest(_ handler: @escaping Present) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let hasNewer = self.pending != nil
            self.lock.unlock()
            guard !hasNewer, let latest = self.latest else { return }
            handler(latest.image, latest.frame)
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let next = pending else {
                draining = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            latest = next
            present(next.image, next.frame)
            guard settle != nil else { continue }
            last = next
            generation &+= 1
            let shown = generation
            queue.asyncAfter(deadline: .now() + settleDelay) { [weak self] in self?.settleIfIdle(shown) }
        }
    }

    private func settleIfIdle(_ shown: Int) {
        guard shown == generation, let last else { return }
        self.last = nil
        settle?(last.image, last.frame)
    }
}

@MainActor
extension RemoteDesktopSession {
    /// 画布接上这一路流：画面直接送进 `layer`，光标位置回主线程交给 `onCursor`。
    /// 画布拆除时调 `detachCanvas()`。
    ///
    /// `regionSpace`：放大后 Mac 只送来其中一块的帧（`RemoteDesktopFrame.region`）或客户端对可见区做 MetalFX+CAS 超分后的局部帧画在它里面。
    /// 它是一个「单位坐标」的图层（见 `RemoteDesktopRegionPlacement`），盖在 `layer` 上面；`layer` 留着最后一张整块的画面垫底。
    /// 不给就只认整块的帧（不支持放大取区域的画布）。
    ///
    /// `upscaler`：整块的帧比屏幕上要显示的像素少时先经它放大；捏合放大超过源像素密度时，配合 `zoomViewport` 对可见区做实时/停稳超分。
    #if os(macOS)
    func attachCanvas(_ layer: AVSampleBufferDisplayLayer, regionSpace: CALayer? = nil,
                      metalPresenter: RemoteDesktopMetalPresenter? = nil,
                      upscaler: RemoteDesktopUpscaler? = nil,
                      zoomViewport: RemoteZoomViewport? = nil,
                      onPresent: (@Sendable () -> Void)? = nil,
                      onCursor: @escaping @MainActor (RemoteDesktopCursor) -> Void) {
        attachCanvasImpl(layer, regionSpace: regionSpace, metalPresenter: metalPresenter,
                         upscaler: upscaler, zoomViewport: zoomViewport, onPresent: onPresent, onCursor: onCursor)
    }
    #else
    func attachCanvas(_ layer: AVSampleBufferDisplayLayer, regionSpace: CALayer? = nil,
                      upscaler: RemoteDesktopUpscaler? = nil,
                      zoomViewport: RemoteZoomViewport? = nil,
                      onPresent: (@Sendable () -> Void)? = nil,
                      onCursor: @escaping @MainActor (RemoteDesktopCursor) -> Void) {
        attachCanvasImpl(layer, regionSpace: regionSpace,
                         upscaler: upscaler, zoomViewport: zoomViewport, onPresent: onPresent, onCursor: onCursor)
    }
    #endif

    private func attachCanvasImpl(_ layer: AVSampleBufferDisplayLayer, regionSpace: CALayer? = nil,
                                  metalPresenter: AnyObject? = nil,
                                  upscaler: RemoteDesktopUpscaler? = nil,
                                  zoomViewport: RemoteZoomViewport? = nil,
                                  onPresent: (@Sendable () -> Void)? = nil,
                                  onCursor: @escaping @MainActor (RemoteDesktopCursor) -> Void) {
        let renderer = RemoteDesktopRenderer(layer.sampleBufferRenderer)
        let stage = regionSpace.map { RemoteDesktopRegionStage(space: $0) }
        #if os(macOS)
        let metal = metalPresenter as? RemoteDesktopMetalPresenter
        #endif
        bindAttachedUpscaler(upscaler)
        // 送显示（连同放大）不在收帧的队列上做，见 `RemoteDesktopPresenter`。
        // 画面停下来了：滚动时原样显示的最后一张补放大一次（含放大视口下的局部超分）。
        var settle: RemoteDesktopPresenter.Present?
        if let upscaler {
            settle = { image, frame in
                let vp = zoomViewport?.state
                let q = upscaler.qualityFactor(for: frame, image: image)
                #if os(macOS)
                let isRawMetal = metal != nil && RemoteDesktopMetalPresenter.metalPixelFormat(for: CVPixelBufferGetPixelFormatType(image)) != nil
                #else
                let isRawMetal = false
                #endif
                if !isRawMetal, frame.region == nil, vp?.needsOverlay != true,
                   let sharp = upscaler.settle(image, qualityFactor: q) {
                    renderer.enqueue(sharp)
                }
                if let stage, let vp, vp.needsOverlay,
                   let zoomed = upscaler.settleZoomed(image, imageRegion: frame.region, viewport: vp, qualityFactor: q) {
                    stage.present(zoomed.image, region: zoomed.region)
                    onPresent?()
                }
            }
        }
        // 整块画面换了像素数（原地换尺寸后的第一帧）：先让主线程把等着它的几何套上，再把这一帧送进显示层，
        // 排版和画面前后差不出一帧（见 `RemoteDesktopSession.frameShown`）。
        let shape = RemoteFrameShapeWatcher { [weak self] width, height in
            DispatchQueue.main.sync { MainActor.assumeIsolated { self?.frameShown(width: width, height: height) } }
            // 再过一趟主线程：上面改的是数据，画布的排版要到主线程这一轮收尾时才真的提交。
            DispatchQueue.main.sync {}
        }
        let receiverStats = self.receiver.stats
        let presenter = RemoteDesktopPresenter(present: { image, frame in
            let vp = zoomViewport?.state
            let isRefine = frame.flags.contains(.refine)
            let q = upscaler?.qualityFactor(for: frame, image: image) ?? 1.0
            if let region = frame.region, let stage {
                #if os(macOS)
                metal?.setActive(false)
                #endif
                if let upscaler, let vp, vp.needsOverlay, !vp.isPinching,
                   let zoomed = upscaler.upscaleZoomed(image, imageRegion: region, viewport: vp,
                                                       qualityFactor: q, isRefine: isRefine) {
                    stage.present(zoomed.image, region: zoomed.region)
                } else {
                    stage.present(image, region: region)
                }
                onPresent?()
                return
            }
            shape.note(image)
            let wantsOverlay = stage != nil && vp?.needsOverlay == true
            #if os(macOS)
            if !wantsOverlay, let metal, metal.present(image) {
                receiverStats.setMetalDirect(true, lanczos: metal.currentPresentMode == .lanczos3)
                stage?.presentedWhole()
                onPresent?()
                return
            }
            metal?.setActive(false)
            receiverStats.setMetalDirect(false, lanczos: false)
            #endif
            renderer.enqueue(wantsOverlay ? image : (upscaler?.process(image, qualityFactor: q, isRefine: isRefine) ?? image))
            if let stage, let upscaler, let vp, vp.needsOverlay {
                if !vp.isPinching,
                   let zoomed = upscaler.upscaleZoomed(image, imageRegion: nil, viewport: vp,
                                                       qualityFactor: q, isRefine: isRefine) {
                    stage.present(zoomed.image, region: zoomed.region)
                } else {
                    // 双指正在连续捏合，或高速滚动（>40fps）期间跳过局部超分：底图已送入 displayLayer 满帧滚动，平滑退掉旧静止局部层，停稳 80ms 后由 settleZoomed 立即补回超分层。
                    stage.presentedWhole()
                }
            } else {
                stage?.presentedWhole()
            }
            onPresent?()
        }, settle: settle)
        #if os(macOS)
        metal?.setTargetSizeChangedHandler { [weak presenter, weak metal] in
            guard let presenter, let metal else { return }
            presenter.reprocessLatest { image, _ in
                guard zoomViewport?.state.needsOverlay != true else { return }
                if metal.present(image) {
                    receiverStats.setMetalDirect(true, lanczos: metal.currentPresentMode == .lanczos3)
                }
            }
        }
        #endif
        zoomViewport?.setRefreshHandler { [weak presenter] in
            guard let presenter else { return }
            presenter.reprocessLatest { image, frame in
                guard let stage else { return }
                let vp = zoomViewport?.state
                guard vp?.isPinching != true else { return }
                let q = upscaler?.qualityFactor(for: frame, image: image) ?? 1.0
                if let upscaler, let vp, vp.needsOverlay,
                   let zoomed = upscaler.upscaleZoomedImmediate(image, imageRegion: frame.region,
                                                                viewport: vp, qualityFactor: q) {
                    stage.present(zoomed.image, region: zoomed.region)
                } else if let region = frame.region {
                    stage.present(image, region: region)
                } else {
                    stage.presentedWhole()
                }
                onPresent?()
            }
        }
        receiver.setHandlers(
            onImage: { [weak receiver] image, frame in
                presenter.submit(image, frame)
                receiver?.stats.setPresentSkipped(presenter.skipped)
            },
            onCursor: { cursor in
                DispatchQueue.main.async { MainActor.assumeIsolated { onCursor(cursor) } }
            })
    }

    func detachCanvas() {
        bindAttachedUpscaler(nil)
        receiver.setHandlers(onImage: nil, onCursor: nil)
    }
}

/// 放大后那一块画面的图层放在哪儿。
///
/// 父图层用「单位坐标」：bounds 固定是 `unit`×`unit`，代表整块显示器（或窗口），由画布按画面在屏幕上的位置和大小
/// 缩放、摆好。这样图层在父图层里的位置只由帧头里的区域决定，解码队列上就能摆，不用回主线程问画布的缩放。
nonisolated enum RemoteDesktopRegionPlacement {
    static let unit: CGFloat = 10_000

    static func frame(for region: RemoteDesktopRegion) -> CGRect {
        CGRect(x: region.x * unit, y: region.y * unit, width: region.width * unit, height: region.height * unit)
    }

    /// 把单位坐标的父图层摆成占满 `bounds`（画面区域自己的坐标）。在主线程上、画布排版时调。
    @MainActor static func layout(_ unitLayer: CALayer, in bounds: CGRect) {
        unitLayer.anchorPoint = .zero
        unitLayer.bounds = CGRect(x: 0, y: 0, width: unit, height: unit)
        unitLayer.position = bounds.origin
        unitLayer.setAffineTransform(CGAffineTransform(scaleX: bounds.width / unit, y: bounds.height / unit))
    }
}

/// 放大后那一块画面：两个图层轮着用，在解码队列上摆（显式事务，不带动画）。
///
/// 为什么要两个：图层的位置和它里面的画面走的是两条路——位置随事务马上生效，画面要等显示层自己换上去，前后差
/// 一两帧。只有一层时，Mac 换了一块（捏合途中每隔一小会儿换一次），旧画面会先被拉到新位置上一两帧才换成新的，
/// 看起来就是画面在闪（2026-11-17 真机）。所以换一块时把新画面送进另一层、摆在上面，旧的那层原地留着（内容和
/// 位置仍然对得上，只是旧了几十毫秒），等新的显示出来再收走。回到整块同理：整块的那张先送进底下的显示层，
/// 上面这两层过一会儿才收。
nonisolated final class RemoteDesktopRegionStage: @unchecked Sendable {
    /// 新层以 `opacity = 0` 入队首帧后等待 MediaToolbox 附着 `IOSurface` 再揭示，避免空视频层闪黑一帧。
    static let revealDelay: TimeInterval = 0.024
    /// 换下来的旧层在新层揭示完之后再延迟收走，彻底消除两层切换瞬间的断档闪烁。
    static let retireDelay: TimeInterval = 0.12
    static let slotCount = 4

    private struct Slot {
        let layer: AVSampleBufferDisplayLayer
        let renderer: RemoteDesktopRenderer
        /// 这层此刻摆在哪一块上；nil = 收着（藏起来、里面是空的）。
        var region: RemoteDesktopRegion?
        /// 排着的「揭示 / 收走」认这个数：这层又被用上时加一，排着的旧任务就作废。
        var ticket = 0
        var lastUsedOrder = 0
        /// 换到这一块之后，图层的位置、大小已经在主线程上摆好、第一张已经送进去。没摆好之前同一块的后续画面也排到
        /// 主线程上，跟在摆位置那一步后面进图层，不会先在旧位置、旧大小上露一下。
        var placed = true
    }

    private let lock = NSLock()
    private var slots: [Slot]
    /// 正在收画面的那一层。
    private var front: Int?
    private var zOrder = 0

    /// 在 `space`（单位坐标的图层）里建 4 个槽位图层。主线程上、画布接上会话时调；重复接上时换掉上一回建的。
    @MainActor init(space: CALayer) {
        space.sublayers?.forEach { $0.removeFromSuperlayer() }
        slots = (0..<Self.slotCount).map { _ in
            let layer = AVSampleBufferDisplayLayer()
            layer.videoGravity = .resize
            layer.isHidden = true
            layer.opacity = 0
            space.addSublayer(layer)
            return Slot(layer: layer, renderer: RemoteDesktopRenderer(layer.sampleBufferRenderer))
        }
    }

    /// 一帧只画了 `region` 那一块的画面。
    func present(_ image: CVPixelBuffer, region: RemoteDesktopRegion) {
        lock.lock()
        if let front, slots[front].region == region {
            let renderer = slots[front].renderer
            let placed = slots[front].placed
            lock.unlock()
            if placed {
                renderer.enqueue(image)
            } else {
                // 送进显示层的缓冲只读不写，跨到主线程没有竞争。
                nonisolated(unsafe) let frame = image
                Self.onMainThread { renderer.enqueue(frame) }
            }
            return
        }
        // 换了一块：优先挑空的（`region == nil`）；4 个槽位全在退役途中时挑最老的非当前层，并先清空旧图像再挪 frame，杜绝旧图被新框拉变形。
        let previous = front
        let next: Int
        if let idle = slots.indices.first(where: { $0 != previous && slots[$0].region == nil }) {
            next = idle
        } else {
            next = slots.indices.filter { $0 != previous }.min(by: { slots[$0].lastUsedOrder < slots[$1].lastUsedOrder }) ?? 0
        }
        let needsPreFlush = slots[next].region != nil
        slots[next].ticket &+= 1
        let ticket = slots[next].ticket
        slots[next].region = region
        slots[next].placed = false
        zOrder &+= 1
        let z = CGFloat(zOrder)
        slots[next].lastUsedOrder = zOrder
        let layer = slots[next].layer
        let renderer = slots[next].renderer
        front = next
        if let previous { retireSoon(previous) }
        lock.unlock()

        let targetFrame = RemoteDesktopRegionPlacement.frame(for: region)
        nonisolated(unsafe) let frame = image
        // 清空、挪位置、送第一张在主线程上按这个顺序一起做：挑中的那层可能还露着（4 层都在退役途中），先送图的话
        // 新画面会在旧位置、旧大小上露一帧。
        Self.onMainThread { [weak self] in
            if needsPreFlush {
                renderer.renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            layer.frame = targetFrame
            layer.zPosition = z
            layer.isHidden = false
            CATransaction.commit()
            renderer.enqueue(frame)
            self?.markPlaced(next, ticket: ticket)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealDelay) { [weak self] in
            self?.reveal(next, ticket: ticket)
        }
    }

    private func markPlaced(_ index: Int, ticket: Int) {
        lock.withLock {
            if slots[index].ticket == ticket { slots[index].placed = true }
        }
    }

    private func reveal(_ index: Int, ticket: Int) {
        lock.lock()
        guard slots[index].ticket == ticket, slots[index].region != nil else {
            lock.unlock()
            return
        }
        let layer = slots[index].layer
        lock.unlock()
        Self.onMainThread {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 1
            CATransaction.commit()
        }
    }

    /// 来了一帧整块的画面（已经送进底下的显示层）：上面这些局部层等底图显示出来再收。
    func presentedWhole() {
        lock.lock()
        defer { lock.unlock() }
        guard front != nil else { return }
        front = nil
        for index in slots.indices where slots[index].region != nil { retireSoon(index) }
    }

    /// 各层此刻摆在哪一块上（收着的为 nil）与正在收画面的那一层。测试用。
    var placement: (regions: [RemoteDesktopRegion?], front: Int?) {
        lock.lock()
        defer { lock.unlock() }
        return (slots.map(\.region), front)
    }

    private func retireSoon(_ index: Int) {
        slots[index].ticket &+= 1
        let ticket = slots[index].ticket
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retireDelay) { [weak self] in
            self?.retire(index, ticket: ticket)
        }
    }

    private func retire(_ index: Int, ticket: Int) {
        lock.lock()
        guard slots[index].ticket == ticket, slots[index].region != nil, front != index else {
            lock.unlock()
            return
        }
        slots[index].region = nil
        if slots.allSatisfy({ $0.region == nil }) { zOrder = 0 }
        let layer = slots[index].layer
        let renderer = slots[index].renderer
        lock.unlock()

        Self.onMainThread {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            layer.isHidden = true
            CATransaction.commit()
        }
        // 里面那张清掉：下次再露出来时不该先闪一下上一回的画面。
        renderer.renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private static func onMainThread(_ block: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(block)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(block) }
        }
    }
}

/// 两端画布上自己画的那个箭头光标（手机一直画；Mac 主控端在本机指针不在画面上时画）。
nonisolated enum RemoteDesktopArrowCursor {
    /// 尖端在原点，尺寸固定（视图点），不随缩放变。两端的画布都是 y 向下。
    static func path() -> CGPath {
        let path = CGMutablePath()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: 17))
        path.addLine(to: CGPoint(x: 4.2, y: 13))
        path.addLine(to: CGPoint(x: 7.2, y: 19.5))
        path.addLine(to: CGPoint(x: 9.8, y: 18.3))
        path.addLine(to: CGPoint(x: 6.9, y: 12))
        path.addLine(to: CGPoint(x: 12.3, y: 12))
        path.closeSubpath()
        return path
    }
}
