import CoreImage
import CoreVideo
import Metal
import VideoToolbox

/// 采集帧的高质量缩小：在线性光下用 Lanczos 缩到视频尺寸，直接写进编码器要的 4:2:0。
///
/// 为什么不让 ScreenCaptureKit 直接缩（调研 §14.5）：它的缩放与双线性相当，5K 缩 2.39 倍时字发软
///（锐度比 Lanczos 低约 18%），码率给多少都补不回来。所以采集只按整数倍缩（`RemoteDesktopGeometry.captureSize`），
/// 剩下那一截在这里缩。几种缩法实测（2560×1440 → 2144×1206，真实桌面 + 1 px 黑白条纹）：
/// - VideoToolbox 像素转换：最快，但偏糊（锐度 2.68）。
/// - Metal / Core Image 在 gamma 码值上做 Lanczos：锐（2.85），但缩小时没把高频压下去，条纹残留 33.8——滚动时细笔画会闪。
/// - **Core Image 在线性光下做 Lanczos**：最锐（2.94，≈ 原生 5K 直接 Lanczos 的效果），条纹残留 22.7。每帧约 5 ms。
///
/// 现在只给静止精修用（运动帧走 `RemoteFastFrameScaler`）：精修帧要的是看得清，几毫秒不要紧。
/// 采集队列与连接队列都会调（不同时），`CIContext` 与缓冲池都可跨线程用。
nonisolated final class RemoteFrameScaler: @unchecked Sendable {
    let width: Int
    let height: Int
    private let context: CIContext
    private let outputPool: CVPixelBufferPool
    private static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    /// 没有 Metal 设备等情况下返回 nil：调用方退回让 ScreenCaptureKit 直接缩。
    init?(width: Int, height: Int, outputFormat: OSType) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: outputFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            return nil
        }
        self.width = width
        self.height = height
        // 工作色彩空间用默认的线性 sRGB 扩展：滤波在线性光下做，缩小时高频才被正确压下去。
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        outputPool = pool
    }

    /// `image` 是 BGRA（Display P3 码值）。返回视频尺寸的 4:2:0，标注与编码器一致；失败返回 nil（这一帧丢掉）。
    /// `crop`：只取 `image` 里的这一块（像素，左上角原点）铺满输出；nil = 整张。
    func scale(_ image: CVPixelBuffer, crop: CGRect? = nil) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &created) == kCVReturnSuccess, let output = created,
              let filter = CIFilter(name: "CILanczosScaleTransform") else { return nil }
        // 先标好：Core Image 按输出缓冲上的矩阵转 YUV。
        Self.tag(output)
        var input = CIImage(cvPixelBuffer: image, options: [.colorSpace: Self.colorSpace])
        if let crop {
            // Core Image 是左下角原点：把要的那块裁出来，挪到原点。
            let flipped = CGRect(x: crop.minX, y: input.extent.height - crop.maxY, width: crop.width, height: crop.height)
            input = input.cropped(to: flipped).transformed(by: CGAffineTransform(translationX: -flipped.minX, y: -flipped.minY))
        }
        let scale = CGFloat(height) / input.extent.height
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(scale, forKey: kCIInputScaleKey)
        filter.setValue(CGFloat(width) / input.extent.width / scale, forKey: kCIInputAspectRatioKey)
        guard let scaled = filter.outputImage else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(scaled.cropped(to: bounds), to: output, bounds: bounds, colorSpace: Self.colorSpace)
        return output
    }

    /// 采集给的码值是 Display P3、sRGB 曲线，转 YUV 用 709 矩阵：与 `RemoteVideoEncoder` 写进码流的标注一致。
    static func tag(_ buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }
}

/// 运动帧的缩小与格式转换：VideoToolbox 像素转换，走专用的缩放硬件，GPU 时间≈0、每帧约 1 ms（调研 §14.5 的 B 项实测）。
///
/// 用于 1:1 色彩格式转换（如原生尺寸 `BGRA → xf44`）、窄链路临时降分辨率，以及 `RemoteMetalLanczosScaler` 不可用时的兜底。
/// 非整数倍采集缩小改走 `RemoteMetalLanczosScaler`，避免双线性缩放导致运动帧与主流参考链字缘发糊。
///
/// 只在调用方自己的串行队列上调用。
nonisolated final class RemoteFastFrameScaler: @unchecked Sendable {
    let width: Int
    let height: Int
    private let session: VTPixelTransferSession
    private let outputPool: CVPixelBufferPool

    init?(width: Int, height: Int, outputFormat: OSType) {
        var created: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &created) == noErr,
              let session = created else { return nil }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        // 码值本来就是 Display P3、sRGB 曲线：目标标得一样，转换只缩放、转 YUV，不做色域变换。
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                             value: kCVImageBufferColorPrimaries_P3_D65)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
                             value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: outputFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            VTPixelTransferSessionInvalidate(session)
            return nil
        }
        self.width = width
        self.height = height
        self.session = session
        outputPool = pool
    }

    deinit { VTPixelTransferSessionInvalidate(session) }

    /// 现在是不是「只取源图的 clean aperture」那一档（只在调用的队列上读写）。
    private var cropping = false

    /// `image` 是 BGRA（Display P3 码值）。失败返回 nil（这一帧丢掉）。
    /// `crop`：只取 `image` 里的这一块（像素，左上角原点）铺满输出；nil = 整张。裁的那块写在源图的 clean aperture
    /// 上，转换时只取它。
    func scale(_ image: CVPixelBuffer, crop: CGRect? = nil) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &created) == kCVReturnSuccess, let output = created else {
            return nil
        }
        RemoteFrameScaler.tag(output)
        if let crop {
            // 偏移量是这一块的中心相对整张图中心的位置。
            let aperture: [CFString: Any] = [
                kCVImageBufferCleanApertureWidthKey: crop.width,
                kCVImageBufferCleanApertureHeightKey: crop.height,
                kCVImageBufferCleanApertureHorizontalOffsetKey: crop.midX - CGFloat(CVPixelBufferGetWidth(image)) / 2,
                kCVImageBufferCleanApertureVerticalOffsetKey: crop.midY - CGFloat(CVPixelBufferGetHeight(image)) / 2,
            ]
            CVBufferSetAttachment(image, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldNotPropagate)
        } else {
            CVBufferRemoveAttachment(image, kCVImageBufferCleanApertureKey)
        }
        if cropping != (crop != nil) {
            cropping = crop != nil
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                                 value: cropping ? kVTScalingMode_CropSourceToCleanAperture : kVTScalingMode_Normal)
        }
        let status = VTPixelTransferSessionTransferImage(session, from: image, to: output)
        // 源图还会被别人用（精修时重缩）：标记用完就摘掉。
        if crop != nil { CVBufferRemoveAttachment(image, kCVImageBufferCleanApertureKey) }
        return status == noErr ? output : nil
    }
}

/// 采集帧的实时两趟分离式 Metal 线性光 Lanczos-3 缩放与 BT.709 YCbCr 转换（`xf44` / `444f` / `x420` / `420v`）。
///
/// 为什么不用 `RemoteFastFrameScaler`（`VTPixelTransferSession`）做非整数倍缩小：
/// 实测 4608×2592 → 2852×1604（1.615× 缩小，等宽代码与中文）下，`VTPixelTransferSession` 双线性缩放会损失约 30.5% 的字缘梯度能量
///（相对线性光 Lanczos 的 PSNR 仅 25.7 dB）；而桌面若有光标闪烁、状态栏图标微动（`0.0%` 微帧以 35–54 fps 持续到达），既会拦住
/// 300 ms 静止精修，也会在精修发出后下一帧就把主流参考链的糊画面刷回全屏。
///
/// 本缩放器利用纹理单元的 `.bgra8Unorm_srgb` 硬件零开销完成 sRGB → 线性光解码，经水平 Lanczos-3（写入 `.private` 半精度中间纹理）+
/// 垂直 Lanczos-3 + BT.709 矩阵直接写出 4:4:4 或 4:2:0 双平面表面：
/// - 4608×2592 → 2852×1604 `xf44` 实测 p50 仅 **1.58 ms**（比 `CIContext` 快近 5 倍、CPU≈0），相对 `CIContext` 线性 Lanczos 达 **55.1 dB**、字缘锐度 100%。
/// - 每帧直出满锐度 Lanczos-3，无需额外扣留一张 48 MB 的 4K 原始 BGRA 表面等静止重缩。
///
/// 只在采集源自己的串行队列上调用。
nonisolated final class RemoteMetalLanczosScaler: @unchecked Sendable {
    let width: Int
    let height: Int
    let outputFormat: OSType

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelines: Pipelines
    private let textureCache: CVMetalTextureCache
    private let outputPool: CVPixelBufferPool
    private let is444: Bool
    private let tenBit: Bool
    private let fullRange: Bool
    private var midTexture: MTLTexture?
    private var flushCounter = 0

    nonisolated private struct HParams {
        var srcOriginX: Float
        var scaleX: Float
        var rowStart: UInt32
        var srcW: UInt32
        var srcH: UInt32
        var dstW: UInt32
        var midRows: UInt32
    }

    nonisolated private struct VParams {
        var srcOffsetY: Float
        var scaleY: Float
        var midRows: UInt32
        var dstW: UInt32
        var dstH: UInt32
        var fullRange: UInt32
        var tenBit: UInt32
    }

    nonisolated private final class Pipelines: @unchecked Sendable {
        let horizontal: MTLComputePipelineState
        let vertical444: MTLComputePipelineState
        let vertical420: MTLComputePipelineState

        init?(device: MTLDevice) {
            guard let library = try? device.makeLibrary(source: RemoteMetalLanczosScaler.shaderSource, options: nil),
                  let fnH = library.makeFunction(name: "lanczos3Horizontal"),
                  let fnV444 = library.makeFunction(name: "lanczos3Vertical444"),
                  let fnV420 = library.makeFunction(name: "lanczos3Vertical420"),
                  let psoH = try? device.makeComputePipelineState(function: fnH),
                  let psoV444 = try? device.makeComputePipelineState(function: fnV444),
                  let psoV420 = try? device.makeComputePipelineState(function: fnV420) else {
                return nil
            }
            horizontal = psoH
            vertical444 = psoV444
            vertical420 = psoV420
        }
    }

    nonisolated private final class PipelineCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [ UInt64: Pipelines ] = [:]

        func pipelines(for device: MTLDevice) -> Pipelines? {
            lock.lock()
            if let cached = entries[device.registryID] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            guard let built = Pipelines(device: device) else { return nil }
            lock.lock()
            entries[device.registryID] = built
            lock.unlock()
            return built
        }
    }

    private static let pipelineCache = PipelineCache()

    private static func formatDescriptor(_ format: OSType) -> (is444: Bool, tenBit: Bool, fullRange: Bool)? {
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

    init?(width: Int, height: Int, outputFormat: OSType) {
        guard width > 0, height > 0,
              let desc = Self.formatDescriptor(outputFormat),
              let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let pipelines = Self.pipelineCache.pipelines(for: device) else {
            return nil
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            return nil
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: outputFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            return nil
        }
        self.width = width
        self.height = height
        self.outputFormat = outputFormat
        self.device = device
        self.commandQueue = commandQueue
        self.pipelines = pipelines
        self.textureCache = cache
        self.outputPool = pool
        self.is444 = desc.is444
        self.tenBit = desc.tenBit
        self.fullRange = desc.fullRange
    }

    func scale(_ image: CVPixelBuffer, crop: CGRect? = nil) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA else { return nil }
        let srcW = CVPixelBufferGetWidth(image)
        let srcH = CVPixelBufferGetHeight(image)
        guard srcW > 0, srcH > 0 else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: srcW, height: srcH)
        let region = (crop ?? bounds).intersection(bounds)
        guard region.width >= 1, region.height >= 1 else { return nil }

        let scaleX = Float(region.width / CGFloat(width))
        let scaleY = Float(region.height / CGFloat(height))
        let padY = Int(ceil(3.0 * Double(max(1.0, scaleY)))) + 1
        let rowStart = max(0, Int(floor(region.minY)) - padY)
        let rowEnd = min(srcH, Int(ceil(region.maxY)) + padY)
        let midRows = max(1, rowEnd - rowStart)

        guard let mid = intermediateTexture(minRows: midRows) else { return nil }

        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, outputPool, &created) == kCVReturnSuccess,
              let output = created else { return nil }
        RemoteFrameScaler.tag(output)

        let yFormat: MTLPixelFormat = tenBit ? .r16Unorm : .r8Unorm
        let uvFormat: MTLPixelFormat = tenBit ? .rg16Unorm : .rg8Unorm
        let uvW = CVPixelBufferGetWidthOfPlane(output, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(output, 1)

        var srcRef: CVMetalTexture?
        var yRef: CVMetalTexture?
        var uvRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, image, nil, .bgra8Unorm_srgb, srcW, srcH, 0, &srcRef) == kCVReturnSuccess,
              let srcRef, let srcTex = CVMetalTextureGetTexture(srcRef),
              CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, output, nil, yFormat, width, height, 0, &yRef) == kCVReturnSuccess,
              let yRef, let yTex = CVMetalTextureGetTexture(yRef),
              CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, output, nil, uvFormat, uvW, uvH, 1, &uvRef) == kCVReturnSuccess,
              let uvRef, let uvTex = CVMetalTextureGetTexture(uvRef),
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        var hp = HParams(
            srcOriginX: Float(region.minX),
            scaleX: scaleX,
            rowStart: UInt32(rowStart),
            srcW: UInt32(srcW),
            srcH: UInt32(srcH),
            dstW: UInt32(width),
            midRows: UInt32(midRows)
        )
        var vp = VParams(
            srcOffsetY: Float(region.minY - CGFloat(rowStart)),
            scaleY: scaleY,
            midRows: UInt32(midRows),
            dstW: UInt32(width),
            dstH: UInt32(height),
            fullRange: fullRange ? 1 : 0,
            tenBit: tenBit ? 1 : 0
        )

        let tg = MTLSize(width: 16, height: 16, depth: 1)
        enc.setComputePipelineState(pipelines.horizontal)
        enc.setTexture(srcTex, index: 0)
        enc.setTexture(mid, index: 1)
        enc.setBytes(&hp, length: MemoryLayout<HParams>.stride, index: 0)
        enc.dispatchThreadgroups(
            MTLSize(width: (width + 15) / 16, height: (midRows + 15) / 16, depth: 1),
            threadsPerThreadgroup: tg)

        if is444 {
            enc.setComputePipelineState(pipelines.vertical444)
            enc.setTexture(mid, index: 0)
            enc.setTexture(yTex, index: 1)
            enc.setTexture(uvTex, index: 2)
            enc.setBytes(&vp, length: MemoryLayout<VParams>.stride, index: 0)
            enc.dispatchThreadgroups(
                MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1),
                threadsPerThreadgroup: tg)
        } else {
            enc.setComputePipelineState(pipelines.vertical420)
            enc.setTexture(mid, index: 0)
            enc.setTexture(yTex, index: 1)
            enc.setTexture(uvTex, index: 2)
            enc.setBytes(&vp, length: MemoryLayout<VParams>.stride, index: 0)
            enc.dispatchThreadgroups(
                MTLSize(width: (uvW + 15) / 16, height: (uvH + 15) / 16, depth: 1),
                threadsPerThreadgroup: tg)
        }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        flushCounter &+= 1
        if flushCounter & 31 == 0 {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        return cmd.status == .completed ? output : nil
    }

    private func intermediateTexture(minRows: Int) -> MTLTexture? {
        if let midTexture, midTexture.width == width, midTexture.height >= minRows {
            return midTexture
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: minRows, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        let created = device.makeTexture(descriptor: desc)
        midTexture = created
        return created
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HParams {
        float srcOriginX;
        float scaleX;
        uint rowStart;
        uint srcW;
        uint srcH;
        uint dstW;
        uint midRows;
    };

    struct VParams {
        float srcOffsetY;
        float scaleY;
        uint midRows;
        uint dstW;
        uint dstH;
        uint fullRange;
        uint tenBit;
    };

    inline float sinc(float x) {
        if (abs(x) < 1e-5f) return 1.0f;
        float px = M_PI_F * x;
        return sin(px) / px;
    }

    inline float lanczos3(float x) {
        if (abs(x) >= 3.0f) return 0.0f;
        return sinc(x) * sinc(x * (1.0f / 3.0f));
    }

    inline half3 linearToSrgb(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        float3 lo = c * 12.92f;
        float3 hi = 1.055f * pow(c, float3(1.0f / 2.4f)) - 0.055f;
        return half3(select(hi, lo, c <= 0.0031308f));
    }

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

    kernel void lanczos3Horizontal(texture2d<half, access::read> src [[texture(0)]],
                                   texture2d<half, access::write> mid [[texture(1)]],
                                   constant HParams& p [[buffer(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.dstW || gid.y >= p.midRows) return;
        float center = p.srcOriginX + (float(gid.x) + 0.5f) * p.scaleX - 0.5f;
        float support = max(1.0f, p.scaleX);
        float invSupport = 1.0f / support;
        int radius = int(ceil(3.0f * support));
        int c0 = int(floor(center));
        int xStart = c0 - radius + 1;
        int count = min(24, 2 * radius);
        uint sy = min(p.rowStart + gid.y, p.srcH - 1);
        int maxX = int(p.srcW) - 1;
        float3 acc = float3(0.0f);
        float wsum = 0.0f;
        for (int i = 0; i < count; ++i) {
            int sx = xStart + i;
            float w = lanczos3((float(sx) - center) * invSupport);
            acc += float3(src.read(uint2(uint(clamp(sx, 0, maxX)), sy)).rgb) * w;
            wsum += w;
        }
        mid.write(half4(half3(acc / max(1e-6f, wsum)), 1.0h), gid);
    }

    kernel void lanczos3Vertical444(texture2d<half, access::read> mid [[texture(0)]],
                                    texture2d<float, access::write> dstY [[texture(1)]],
                                    texture2d<float, access::write> dstUV [[texture(2)]],
                                    constant VParams& p [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.dstW || gid.y >= p.dstH) return;
        float center = p.srcOffsetY + (float(gid.y) + 0.5f) * p.scaleY - 0.5f;
        float support = max(1.0f, p.scaleY);
        float invSupport = 1.0f / support;
        int radius = int(ceil(3.0f * support));
        int c0 = int(floor(center));
        int yStart = c0 - radius + 1;
        int count = min(24, 2 * radius);
        int maxY = int(p.midRows) - 1;
        float3 acc = float3(0.0f);
        float wsum = 0.0f;
        for (int j = 0; j < count; ++j) {
            int sy = yStart + j;
            float w = lanczos3((float(sy) - center) * invSupport);
            acc += float3(mid.read(uint2(gid.x, uint(clamp(sy, 0, maxY)))).rgb) * w;
            wsum += w;
        }
        float3 rgb = float3(linearToSrgb(acc / max(1e-6f, wsum)));
        float y  =  0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
        float cb = -0.114572f * rgb.r - 0.385428f * rgb.g + 0.5f * rgb.b;
        float cr =  0.5f * rgb.r - 0.454153f * rgb.g - 0.045847f * rgb.b;
        float yOut = encodeLuma(y, p.fullRange, p.tenBit);
        float2 uvOut = encodeChroma(cb, cr, p.fullRange, p.tenBit);
        dstY.write(float4(yOut, 0.0f, 0.0f, 1.0f), gid);
        dstUV.write(float4(uvOut.x, uvOut.y, 0.0f, 1.0f), gid);
    }

    kernel void lanczos3Vertical420(texture2d<half, access::read> mid [[texture(0)]],
                                    texture2d<float, access::write> dstY [[texture(1)]],
                                    texture2d<float, access::write> dstUV [[texture(2)]],
                                    constant VParams& p [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        uint x0 = gid.x * 2;
        uint y0 = gid.y * 2;
        if (x0 >= p.dstW || y0 >= p.dstH) return;
        float support = max(1.0f, p.scaleY);
        float invSupport = 1.0f / support;
        int radius = int(ceil(3.0f * support));
        int count = min(24, 2 * radius);
        int maxY = int(p.midRows) - 1;
        uint x1 = min(x0 + 1, p.dstW - 1);

        float cbSum = 0.0f;
        float crSum = 0.0f;
        for (uint dy = 0; dy < 2; ++dy) {
            uint py = min(y0 + dy, p.dstH - 1);
            float center = p.srcOffsetY + (float(py) + 0.5f) * p.scaleY - 0.5f;
            int c0 = int(floor(center));
            int yStart = c0 - radius + 1;
            float3 acc0 = float3(0.0f);
            float3 acc1 = float3(0.0f);
            float wsum = 0.0f;
            for (int j = 0; j < count; ++j) {
                int sy = yStart + j;
                float w = lanczos3((float(sy) - center) * invSupport);
                uint clampedY = uint(clamp(sy, 0, maxY));
                acc0 += float3(mid.read(uint2(x0, clampedY)).rgb) * w;
                acc1 += float3(mid.read(uint2(x1, clampedY)).rgb) * w;
                wsum += w;
            }
            float invW = 1.0f / max(1e-6f, wsum);
            float3 rgb0 = float3(linearToSrgb(acc0 * invW));
            float3 rgb1 = float3(linearToSrgb(acc1 * invW));

            float luma0 =  0.2126f * rgb0.r + 0.7152f * rgb0.g + 0.0722f * rgb0.b;
            float cb0   = -0.114572f * rgb0.r - 0.385428f * rgb0.g + 0.5f * rgb0.b;
            float cr0   =  0.5f * rgb0.r - 0.454153f * rgb0.g - 0.045847f * rgb0.b;

            float luma1 =  0.2126f * rgb1.r + 0.7152f * rgb1.g + 0.0722f * rgb1.b;
            float cb1   = -0.114572f * rgb1.r - 0.385428f * rgb1.g + 0.5f * rgb1.b;
            float cr1   =  0.5f * rgb1.r - 0.454153f * rgb1.g - 0.045847f * rgb1.b;

            cbSum += cb0 + cb1;
            crSum += cr0 + cr1;

            if (y0 + dy < p.dstH) {
                dstY.write(float4(encodeLuma(luma0, p.fullRange, p.tenBit), 0.0f, 0.0f, 1.0f), uint2(x0, py));
                if (x0 + 1 < p.dstW) {
                    dstY.write(float4(encodeLuma(luma1, p.fullRange, p.tenBit), 0.0f, 0.0f, 1.0f), uint2(x0 + 1, py));
                }
            }
        }
        float2 uvOut = encodeChroma(cbSum * 0.25f, crSum * 0.25f, p.fullRange, p.tenBit);
        dstUV.write(float4(uvOut.x, uvOut.y, 0.0f, 1.0f), gid);
    }
    """
}

/// 缩好的帧画的是哪一块：挂在帧上，从采集源带到发送端（写进视频帧头）。
nonisolated enum RemoteFrameRegionTag {
    private static var key: CFString { "com.uozi.uTerm.remote.frameRegion" as CFString }

    /// 缩放器的输出缓冲是池里轮着用的：整块的帧也要调一次，把上一轮的标记摘掉。
    static func set(_ region: RemoteDesktopRegion?, on image: CVPixelBuffer) {
        guard let region else {
            CVBufferRemoveAttachment(image, key)
            return
        }
        let values = [region.x, region.y, region.width, region.height] as CFArray
        CVBufferSetAttachment(image, key, values, .shouldNotPropagate)
    }

    static func region(of image: CVPixelBuffer) -> RemoteDesktopRegion? {
        guard let values = CVBufferCopyAttachment(image, key, nil) as? [Double], values.count == 4 else { return nil }
        return RemoteDesktopRegion(x: values[0], y: values[1], width: values[2], height: values[3])
    }
}

/// 采集帧本轮真正发生像素变化的矩形列表（像素坐标）：挂在帧上供雷电 RDMA 零编码发送端计算 `dirtyStripMask`。
nonisolated enum RemoteFrameDirtyRectsTag {
    private static var key: CFString { "com.uozi.uTerm.remote.frameDirtyRects" as CFString }

    static func set(_ rects: [CGRect]?, on image: CVPixelBuffer) {
        guard let rects, !rects.isEmpty else {
            CVBufferRemoveAttachment(image, key)
            return
        }
        var flat: [Double] = []
        flat.reserveCapacity(rects.count * 4)
        for rect in rects {
            flat.append(Double(rect.origin.x))
            flat.append(Double(rect.origin.y))
            flat.append(Double(rect.size.width))
            flat.append(Double(rect.size.height))
        }
        CVBufferSetAttachment(image, key, flat as CFArray, .shouldNotPropagate)
    }

    static func rects(of image: CVPixelBuffer) -> [CGRect]? {
        guard let flat = CVBufferCopyAttachment(image, key, nil) as? [Double],
              !flat.isEmpty, flat.count.isMultiple(of: 4) else { return nil }
        var result: [CGRect] = []
        result.reserveCapacity(flat.count / 4)
        var index = 0
        while index + 3 < flat.count {
            result.append(CGRect(x: flat[index], y: flat[index + 1], width: flat[index + 2], height: flat[index + 3]))
            index += 4
        }
        return result
    }
}
