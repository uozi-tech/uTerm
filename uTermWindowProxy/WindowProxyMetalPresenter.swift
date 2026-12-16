import CoreGraphics
import CoreVideo
import IOSurface
import Metal
import QuartzCore

/// `uTermWindowProxy.app` 内的零拷贝 Metal 渲染层：
/// - 通过 `IOSurfaceLookup(surfaceID)` 零拷贝映射来自 40 Gbps 雷电 RDMA 接收池的 10-bit Display P3 `'l10r'` / 8-bit `32BGRA` 表面；
/// - 1:1 匹配时零开销 `blit.copy` 直出，缩小显示时执行两趟分离式线性光 Lanczos-3 保持文字锐利。
nonisolated final class ProxyMetalPresenter: @unchecked Sendable {
    let layer: CAMetalLayer
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let lanczosHState: MTLComputePipelineState?
    private let lanczosVBGRAState: MTLRenderPipelineState?
    private let lanczosV10BitState: MTLRenderPipelineState?
    private let renderQueue = DispatchQueue(label: "com.uozi.uTerm.WindowProxy.metal", qos: .userInteractive)

    private let lock = NSLock()
    private var desiredTargetPixels = CGSize.zero
    private var currentSize = CGSize.zero
    private var currentFormat: MTLPixelFormat = .bgra8Unorm
    // 仅在 renderQueue 访问
    private var cachedSurfaces: [UInt32: IOSurfaceRef] = [:]
    private var lastSurfaceID: UInt32 = 0
    private var lastSurfaceSpec: (width: Int, height: Int, format: OSType)?
    private var intermediateTex: MTLTexture?
    private var fallbackUploadTex: MTLTexture?

    private struct LanczosParams {
        var srcW: UInt32
        var srcH: UInt32
        var dstW: UInt32
        var dstH: UInt32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LanczosParams { uint srcW; uint srcH; uint dstW; uint dstH; };

    static inline float3 srgbToLinear(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        return select(fast::powr((c + 0.055f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);
    }
    static inline float3 linearToSrgb(float3 l) {
        l = clamp(l, 0.0f, 1.0f);
        return select(1.055f * fast::powr(l, 1.0f / 2.4f) - 0.055f, l * 12.92f, l <= 0.0031308f);
    }
    static inline float lanczos3(float x) {
        float ax = fabs(x);
        if (ax < 1e-6f) return 1.0f;
        if (ax >= 3.0f) return 0.0f;
        float pix = 3.14159265359f * ax;
        return (fast::sin(pix) / pix) * (fast::sin(pix / 3.0f) / (pix / 3.0f));
    }

    kernel void proxyLanczos3H(texture2d<float, access::read> src [[texture(0)]],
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
            sum += srgbToLinear(src.read(uint2(uint(ix), gid.y)).rgb) * w;
            wsum += w;
        }
        dst.write(half4(half3(wsum > 1e-6f ? sum / wsum : float3(0.0f)), 1.0h), gid);
    }

    struct FullscreenOut { float4 pos [[position]]; };
    vertex FullscreenOut proxyFullscreenVert(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
        FullscreenOut out;
        out.pos = float4(pos[vid], 0.0f, 1.0f);
        return out;
    }

    fragment float4 proxyLanczos3VFrag(FullscreenOut in [[stage_in]],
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
            sum += float3(midTex.read(uint2(x, uint(iy))).rgb) * w;
            wsum += w;
        }
        return float4(linearToSrgb(wsum > 1e-6f ? sum / wsum : float3(0.0f)), 1.0f);
    }
    """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        if let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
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

        let metalLayer = CAMetalLayer()
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        metalLayer.minificationFilter = .trilinear
        metalLayer.magnificationFilter = .linear
        self.layer = metalLayer
    }

    func setTargetPixelSize(_ size: CGSize) {
        let rounded = CGSize(width: max(0, size.width.rounded()), height: max(0, size.height.rounded()))
        let changed: Bool = lock.withLock {
            guard abs(desiredTargetPixels.width - rounded.width) >= 2
                || abs(desiredTargetPixels.height - rounded.height) >= 2 else { return false }
            desiredTargetPixels = rounded
            return true
        }
        if changed {
            renderQueue.async { [weak self] in
                guard let self, self.lastSurfaceID != 0, let spec = self.lastSurfaceSpec else { return }
                self.renderSurfaceOnQueue(surfaceID: self.lastSurfaceID,
                                          width: spec.width, height: spec.height, pixelFormat: spec.format)
            }
        }
    }

    func presentSurface(surfaceID: UInt32, width: Int, height: Int, pixelFormat: OSType) {
        renderQueue.async { [weak self] in
            self?.renderSurfaceOnQueue(surfaceID: surfaceID, width: width, height: height, pixelFormat: pixelFormat)
        }
    }

    func presentBGRA(width: Int, height: Int, bytesPerRow: Int, data: Data) {
        renderQueue.async { [weak self] in
            self?.renderBGRAOnQueue(width: width, height: height, bytesPerRow: bytesPerRow, data: data)
        }
    }

    private func renderSurfaceOnQueue(surfaceID: UInt32, width: Int, height: Int, pixelFormat: OSType) {
        guard width > 0, height > 0 else { return }
        let mtlFmt: MTLPixelFormat
        switch pixelFormat {
        case kCVPixelFormatType_ARGB2101010LEPacked: mtlFmt = .bgr10a2Unorm
        case kCVPixelFormatType_32BGRA: mtlFmt = .bgra8Unorm
        default: return
        }
        let surface: IOSurfaceRef
        if let existing = cachedSurfaces[surfaceID] {
            surface = existing
        } else if let lookedUp = IOSurfaceLookup(surfaceID) {
            if cachedSurfaces.count >= 8 { cachedSurfaces.removeAll() }
            cachedSurfaces[surfaceID] = lookedUp
            surface = lookedUp
        } else {
            return
        }
        lastSurfaceID = surfaceID
        lastSurfaceSpec = (width, height, pixelFormat)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: mtlFmt, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let srcTex = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return }
        renderTextureOnQueue(srcTex, pixelFormat: mtlFmt)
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
            guard let created = device.makeTexture(descriptor: desc) else { return }
            fallbackUploadTex = created
            tex = created
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
        }
        renderTextureOnQueue(tex, pixelFormat: .bgra8Unorm)
    }

    private func renderTextureOnQueue(_ srcTexture: MTLTexture, pixelFormat: MTLPixelFormat) {
        let srcW = srcTexture.width
        let srcH = srcTexture.height
        let targetPixels = lock.withLock { desiredTargetPixels }
        let renderPipe = pixelFormat == .bgr10a2Unorm ? lanczosV10BitState : lanczosVBGRAState
        let canLanczos = lanczosHState != nil && renderPipe != nil

        var outW = srcW
        var outH = srcH
        var usesLanczos = false
        if canLanczos, targetPixels.width >= 64, targetPixels.height >= 64 {
            let tw = min(srcW, Int(targetPixels.width.rounded()))
            let th = min(srcH, Int(targetPixels.height.rounded()))
            if abs(tw - srcW) > 1 || abs(th - srcH) > 1 {
                outW = max(64, tw)
                outH = max(64, th)
                usesLanczos = true
            }
        }
        let outSize = CGSize(width: outW, height: outH)
        let needsConfig: Bool = lock.withLock {
            let changed = currentSize != outSize || currentFormat != pixelFormat
            currentSize = outSize
            currentFormat = pixelFormat
            return changed
        }
        if needsConfig {
            DispatchQueue.main.sync {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if self.layer.pixelFormat != pixelFormat { self.layer.pixelFormat = pixelFormat }
                if self.layer.drawableSize != outSize { self.layer.drawableSize = outSize }
                CATransaction.commit()
            }
        }
        guard let drawable = layer.nextDrawable(),
              drawable.texture.width == outW,
              drawable.texture.height == outH,
              drawable.texture.pixelFormat == pixelFormat,
              let cmd = commandQueue.makeCommandBuffer() else { return }

        if usesLanczos, let hState = lanczosHState, let vState = renderPipe {
            let mid: MTLTexture
            if let existing = intermediateTex, existing.width == outW, existing.height == srcH {
                mid = existing
            } else {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outW, height: srcH, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                guard let created = device.makeTexture(descriptor: d) else { return }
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
        cmd.present(drawable)
        cmd.commit()
    }
}
