import AVFoundation
import CoreVideo
import Metal

/// 只看一个窗口时，窗口四周让出来的地方垫的那层毛玻璃（几何和取色的规则见 `RemoteDesktopWindowEdgeFill`）。
///
/// 每来一张整块画面，用 GPU 算一张很小的图（屏幕上 4 点一格，Duo 展开时约 240×170）：每一格取窗口边上离它最近的颜色，再横竖
/// 各揉一遍；交给一个显示层拉满屏幕，垫在画面下面。
///
/// - 颜色不转换：输入输出是同一种像素格式，各平面在原来的编码值上取平均，色彩标记照搬，经同一种显示层显示，HDR、10 位都和
///   画面接得上。系统的 `UIVisualEffectView` 会自己加底色，接不上，也要逐帧重新采样整屏。
/// - 不拖画面：GPU 上异步做，送画面的队列不等它；上一张没算完又来了新的，算完接着算最新的那张，中间的跳过。
/// - 不碰 SwiftUI / UIKit 视图，只有一个 `layer`，排版时调 `layout`，来画面时调 `present`。
nonisolated final class RemoteDesktopWindowEdgeGlass: @unchecked Sendable {
    /// 小图一格在屏幕上多大（点）。
    static let texel: CGFloat = 4
    /// 揉多开（高斯的标准差，点）。
    static let spread: CGFloat = 12
    /// 边上的文字、图标留多少影子：0 只剩底色，1 是原样取平均（滚动时会一明一暗）。
    static let trace = 0.2

    /// 挂在画面下面。
    @MainActor let layer = CALayer()
    @MainActor private let display = AVSampleBufferDisplayLayer()

    /// 算一张要知道的几何。
    struct Geometry: Equatable {
        var fill: RemoteDesktopWindowEdgeFill
        /// 视图多大。
        var view: CGSize
        /// 窗口在视频帧里占的那一块（归一化）。
        var contentFraction: CGSize
        var contentOrigin: CGPoint

        /// 小图多少格：盖满视图，长宽取偶数（4:2:0 的色度平面正好一半）。
        var grid: (width: Int, height: Int) {
            func cells(_ length: CGFloat) -> Int { max(2, Int((length / texel / 2).rounded(.up)) * 2) }
            return (cells(view.width), cells(view.height))
        }
    }

    private let lock = NSLock()
    private let renderer: RemoteDesktopRenderer
    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.edge-glass", qos: .userInteractive)
    /// 只在 `queue` 上用。头一回要用时才建：编译着色器要一会儿，不拖慢打开画布。
    private var painter: Painter?
    private var geometry: Geometry?
    /// 最近一张整块画面：静止的桌面上才轮到要用时（窗口刚调好大小、转屏），Mac 不会再送一张来。
    private var latest: CVPixelBuffer?
    private var painting = false
    /// 正在算的那张之后又变过。
    private var stale = false

    @MainActor init() {
        renderer = RemoteDesktopRenderer(display.sampleBufferRenderer)
        display.videoGravity = .resize
        layer.masksToBounds = true
        layer.isHidden = true
        layer.addSublayer(display)
    }

    /// 送显示的队列上调：底图刚送了哪一张，这里就用同一张。
    func present(_ image: CVPixelBuffer) {
        lock.withLock {
            latest = image
            stale = true
        }
        paintIfNeeded()
    }

    /// 画布排版时调（已经在关掉隐式动画的事务里）。`fill` 为 nil：四周没有空出来的，不画也不算。
    @MainActor func layout(_ fill: RemoteDesktopWindowEdgeFill?, view: CGSize, contentFraction: CGSize, contentOrigin: CGPoint) {
        layer.isHidden = fill == nil
        let next = fill.map { Geometry(fill: $0, view: view, contentFraction: contentFraction, contentOrigin: contentOrigin) }
        if let next {
            layer.frame = CGRect(origin: .zero, size: view)
            display.frame = CGRect(x: 0, y: 0, width: CGFloat(next.grid.width) * Self.texel, height: CGFloat(next.grid.height) * Self.texel)
        }
        lock.withLock {
            guard next != geometry else { return }
            geometry = next
            stale = true
        }
        paintIfNeeded()
    }

    private func paintIfNeeded() {
        let ready = lock.withLock {
            guard stale, !painting, latest != nil, geometry != nil else { return false }
            painting = true
            return true
        }
        guard ready else { return }
        queue.async { [self] in
            // 轮到了才取：排队的这一会儿里又来了新的，直接算新的。
            let work: (CVPixelBuffer, Geometry)? = lock.withLock {
                guard let latest, let geometry else { return nil }
                stale = false
                return (latest, geometry)
            }
            if painter == nil { painter = Painter() }
            let started = work.map { work in
                painter?.paint(work.0, geometry: work.1) { [weak self] image in
                    guard let self else { return }
                    // 同一时刻只有一张在算，送显示不会并发。
                    if let image { renderer.enqueue(image) }
                    lock.withLock {
                        painting = false
                        // 没算成（App 在后台时不让用 GPU）：不马上重试，等下一次排版或下一张画面。
                        if image == nil { stale = true }
                    }
                    if image != nil { paintIfNeeded() }
                } ?? false
            } ?? false
            if !started { lock.withLock { painting = false } }
        }
    }
}

extension RemoteDesktopWindowEdgeGlass {
    /// 把一张画面算成那张小图。每个平面（亮度、色度，或 BGRA 的一整块）各跑同样的三步：取色、横着揉、竖着揉。
    nonisolated final class Painter: @unchecked Sendable {
        private struct Params {
            var picture: SIMD4<Float>
            var content: SIMD4<Float>
            var cell: SIMD2<Float>
            var scale: Float
            var windowRadius: Float
            var sigma: SIMD2<Float>
            var ringCount: UInt32
        }

        private let device: any MTLDevice
        private let queue: any MTLCommandQueue
        private let pick: any MTLComputePipelineState
        private let blur: any MTLComputePipelineState
        private let cache: CVMetalTextureCache
        private let rings: [SIMD2<Float>]
        // 以下由调用方保证不并发（同一时刻只算一张）。
        private var pool: CVPixelBufferPool?
        private var poolKey: (width: Int, height: Int, format: OSType)?
        private var scratch: [ScratchKey: [any MTLTexture]] = [:]
        /// 最近一张在 GPU 上花了多久（秒，测试和探针读）。
        private(set) var gpuSeconds: Double = 0

        private struct ScratchKey: Hashable { var width: Int, height: Int }

        /// 编译一次着色器，各画布共用。
        private static let library: (device: any MTLDevice, pick: any MTLComputePipelineState, blur: any MTLComputePipelineState)? = {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let library = try? device.makeLibrary(source: shader, options: nil),
                  let pick = library.makeFunction(name: "edgeGlassPick").flatMap({ try? device.makeComputePipelineState(function: $0) }),
                  let blur = library.makeFunction(name: "edgeGlassBlur").flatMap({ try? device.makeComputePipelineState(function: $0) })
            else { return nil }
            return (device, pick, blur)
        }()

        init?() {
            guard let shared = Self.library, let queue = shared.device.makeCommandQueue() else { return nil }
            var cache: CVMetalTextureCache?
            guard CVMetalTextureCacheCreate(nil, nil, shared.device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
            device = shared.device
            pick = shared.pick
            blur = shared.blur
            self.queue = queue
            self.cache = cache
            let total = RemoteDesktopWindowEdgeFill.rings.reduce(0) { $0 + $1.weight }
            rings = RemoteDesktopWindowEdgeFill.rings.map { SIMD2(Float($0.depth), Float($0.weight / total)) }
        }

        /// 各平面用哪种纹理格式；不认识的格式为空。
        static func planeFormats(_ format: OSType) -> [MTLPixelFormat] {
            switch format {
            case kCVPixelFormatType_32BGRA: return [.bgra8Unorm]
            case kCVPixelFormatType_ARGB2101010LEPacked: return [.bgr10a2Unorm]
            default:
                guard let info = RemoteYCbCrPixelFormat(cvPixelFormat: format) else { return [] }
                return info.tenBit ? [.r16Unorm, .rg16Unorm] : [.r8Unorm, .rg8Unorm]
            }
        }

        /// 开始算一张，算完在 GPU 的回调线程上交出去（失败给 nil）。返回 false：没开始，不会有回调。
        func paint(_ image: CVPixelBuffer, geometry: Geometry, done: @escaping @Sendable (CVPixelBuffer?) -> Void) -> Bool {
            let format = CVPixelBufferGetPixelFormatType(image), formats = Self.planeFormats(format), grid = geometry.grid
            guard !formats.isEmpty, let output = makeBuffer(width: grid.width, height: grid.height, format: format),
                  let commands = queue.makeCommandBuffer() else { return false }
            CVBufferPropagateAttachments(image, output)
            var keep: [CVMetalTexture] = []
            for (plane, pixelFormat) in formats.enumerated() {
                guard let source = texture(image, plane: plane, format: pixelFormat),
                      let target = texture(output, plane: plane, format: pixelFormat),
                      let temp = scratchTextures(width: target.texture.width, height: target.texture.height),
                      let encoder = commands.makeComputeCommandEncoder() else { return false }
                keep += [source.ref, target.ref]
                encode(encoder, from: source.texture, through: temp, to: target.texture, geometry: geometry)
            }
            let held = Held(textures: keep, input: image, output: output)
            commands.addCompletedHandler { [weak self] commands in
                // CoreVideo 要求 GPU 用完之前纹理一直有人拿着。
                let output = held.output
                self?.gpuSeconds = commands.gpuEndTime - commands.gpuStartTime
                done(commands.status == .completed ? output : nil)
            }
            commands.commit()
            return true
        }

        private struct Held: @unchecked Sendable {
            let textures: [CVMetalTexture]
            let input: CVPixelBuffer
            let output: CVPixelBuffer
        }

        private func encode(_ encoder: any MTLComputeCommandEncoder, from source: any MTLTexture, through temp: [any MTLTexture],
                            to target: any MTLTexture, geometry: Geometry) {
            let fill = geometry.fill, grid = geometry.grid, texel = RemoteDesktopWindowEdgeGlass.texel
            let cell = CGSize(width: CGFloat(grid.width) * texel / CGFloat(target.width),
                              height: CGFloat(grid.height) * texel / CGFloat(target.height))
            let spread = RemoteDesktopWindowEdgeGlass.spread
            var params = Params(
                picture: SIMD4(Float(fill.picture.minX), Float(fill.picture.minY), Float(fill.picture.maxX), Float(fill.picture.maxY)),
                content: SIMD4(Float(geometry.contentOrigin.x), Float(geometry.contentOrigin.y),
                               Float(geometry.contentFraction.width), Float(geometry.contentFraction.height)),
                cell: SIMD2(Float(cell.width), Float(cell.height)), scale: Float(fill.scale),
                windowRadius: Float(RemoteDesktopWindowEdgeFill.windowRadius),
                sigma: SIMD2(Float(spread / cell.width), Float(spread / cell.height)), ringCount: UInt32(rings.count))
            func run(_ pipeline: any MTLComputePipelineState, _ input: any MTLTexture, _ output: any MTLTexture) {
                encoder.setComputePipelineState(pipeline)
                encoder.setTexture(input, index: 0)
                encoder.setTexture(output, index: 1)
                let width = pipeline.threadExecutionWidth
                encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: width, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / width), depth: 1))
            }
            encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            encoder.setBytes(rings, length: MemoryLayout<SIMD2<Float>>.stride * rings.count, index: 1)
            run(pick, source, temp[0])
            var direction = SIMD2<Int32>(1, 0)
            encoder.setBytes(&direction, length: MemoryLayout<SIMD2<Int32>>.stride, index: 2)
            run(blur, temp[0], temp[1])
            direction = SIMD2(0, 1)
            encoder.setBytes(&direction, length: MemoryLayout<SIMD2<Int32>>.stride, index: 2)
            run(blur, temp[1], target)
            encoder.endEncoding()
        }

        private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> (ref: CVMetalTexture, texture: any MTLTexture)? {
            let planar = CVPixelBufferIsPlanar(buffer)
            let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
            let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
            var ref: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, width, height, plane, &ref) == kCVReturnSuccess,
                  let ref, let texture = CVMetalTextureGetTexture(ref) else { return nil }
            return (ref, texture)
        }

        /// 两步之间放中间结果。亮度和 4:4:4 的色度一样大，接连着用，不会打架（同一个命令缓冲里各编码器先后执行）。
        private func scratchTextures(width: Int, height: Int) -> [any MTLTexture]? {
            let key = ScratchKey(width: width, height: height)
            if let hit = scratch[key] { return hit }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let first = device.makeTexture(descriptor: descriptor), let second = device.makeTexture(descriptor: descriptor) else { return nil }
            // 转屏、折叠开合后旧尺寸的不留着。
            if scratch.count >= 2 { scratch.removeAll() }
            scratch[key] = [first, second]
            return [first, second]
        }

        private func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
            if poolKey?.width != width || poolKey?.height != height || poolKey?.format != format {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true,
                ]
                pool = nil
                CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attributes as CFDictionary, &pool)
                poolKey = (width, height, format)
                CVMetalTextureCacheFlush(cache, 0)
            }
            guard let pool else { return nil }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            return buffer
        }

        /// `source(of:)` 和 `RemoteDesktopWindowEdgeFill.source(of:depth:)` 是同一个算法，改一处要改两处（有测试对照）。
        private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Params {
            float4 picture;       // 窗口在视图里的 minX, minY, maxX, maxY
            float4 content;       // 窗口在视频帧里的 x, y, 宽, 高（归一化）
            float2 cell;          // 一格多大（点）
            float scale;          // Mac 的一点在视图里多长
            float windowRadius;   // Mac 的点
            float2 sigma;         // 揉多开（格）
            uint ringCount;
        };

        static float2 source(float2 p, constant Params &u, float depth) {
            float inset = depth * u.scale, radius = (u.windowRadius - depth) * u.scale;
            float2 low = u.picture.xy + inset, high = u.picture.zw - inset;
            float2 near = clamp(p, low + radius, high - radius);
            float2 away = p - near;
            float distance = length(away);
            if (distance > 0.001) { return near + away / distance * radius; }
            float4 sides = float4(p.x - low.x, high.x - p.x, p.y - low.y, high.y - p.y);
            float least = min(min(sides.x, sides.y), min(sides.z, sides.w));
            if (least == sides.x) { return float2(low.x, p.y); }
            if (least == sides.y) { return float2(high.x, p.y); }
            if (least == sides.z) { return float2(p.x, low.y); }
            return float2(p.x, high.y);
        }

        kernel void edgeGlassPick(texture2d<float, access::sample> image [[texture(0)]],
                                  texture2d<float, access::write> output [[texture(1)]],
                                  constant Params &u [[buffer(0)]],
                                  constant float2 *rings [[buffer(1)]],
                                  uint2 cell [[thread_position_in_grid]]) {
            constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
            // 在前后各三格里错开取八处，横竖两个方向上都分得开：只看一小块，正好压着笔画时会把字当成底色。
            const uint spotCount = 8;
            const float2 spots[spotCount] = { float2(-2.8, 0.4), float2(-2.0, -2.0), float2(-1.2, 1.2), float2(-0.4, -2.8),
                                              float2(0.4, 2.8), float2(1.2, -1.2), float2(2.0, 2.0), float2(2.8, -0.4) };
            float2 size = u.picture.zw - u.picture.xy;
            float4 values[spotCount * 16];
            uint count = min(u.ringCount, 16u);
            float4 mean = 0;
            for (uint s = 0; s < spotCount; s++) {
                float2 p = (float2(cell) + 0.5 + spots[s]) * u.cell;
                for (uint r = 0; r < count; r++) {
                    float2 at = (source(p, u, rings[r].x) - u.picture.xy) / size;
                    float4 value = image.sample(smooth, u.content.xy + at * u.content.zw);
                    values[s * 16 + r] = value;
                    mean += value * rings[r].y / spotCount;
                }
            }
            // 文字、图标只占一小部分，离平均色远：按远近压低它们，剩下的就是底色。滚动时底色不变，补边也就不闪。
            // 权重是连续的，两种颜色各占一半时落在中间，不会跳。
            float4 sum = 0;
            float total = 0;
            for (uint s = 0; s < spotCount; s++) {
                for (uint r = 0; r < count; r++) {
                    float4 value = values[s * 16 + r], away = value - mean;
                    float weight = rings[r].y * exp(-dot(away.rgb, away.rgb) * 5.0);
                    sum += value * weight;
                    total += weight;
                }
            }
            output.write(mix(sum / max(total, 1e-6), mean, \(RemoteDesktopWindowEdgeGlass.trace)), cell);
        }

        kernel void edgeGlassBlur(texture2d<float, access::read> input [[texture(0)]],
                                  texture2d<float, access::write> output [[texture(1)]],
                                  constant Params &u [[buffer(0)]],
                                  constant int2 &direction [[buffer(2)]],
                                  uint2 cell [[thread_position_in_grid]]) {
            float sigma = max(0.5, direction.x != 0 ? u.sigma.x : u.sigma.y);
            int reach = int(ceil(sigma * 2.5));
            int2 last = int2(input.get_width(), input.get_height()) - 1;
            float4 sum = 0;
            float total = 0;
            for (int i = -reach; i <= reach; i++) {
                float weight = exp(-float(i * i) / (2 * sigma * sigma));
                sum += input.read(uint2(clamp(int2(cell) + direction * i, int2(0), last))) * weight;
                total += weight;
            }
            output.write(sum / total, cell);
        }
        """
    }
}
