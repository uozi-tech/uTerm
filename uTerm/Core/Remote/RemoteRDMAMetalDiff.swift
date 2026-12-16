#if os(macOS)
import CoreVideo
import Foundation
import IOSurface
import Metal

/// B1：被控端 Apple Silicon GPU 64×64 Tile / 1 MiB 条带逐像素差分引擎。
///
/// - 统一内存零拷贝读取 `ScreenCaptureKit` 产出的 4 BPP `IOSurface`（原生支持 8-bit `32BGRA` 与 10-bit Display P3 `'l10r'`，
///   统一按 `.r32Uint` 逐 32-bit 像素精确比对，零色域转换、零 CPU 锁表面扫缓存行）。
/// - 在单个 `MTLCommandBuffer` 内依次执行 `rdma_tile_strip_diff`（64×64 网格，`8×8` 线程组）与 `MTLBlitCommandEncoder`
///   快照拷贝到私有 `prevTexture`（与 SCK `queueDepth = 3` 表面池完全隔离，杜绝表面复用污染）。
/// - 彻底解决窗口模式 `dirtyRects == nil` 时单次光标闪烁重传整张 44 MB 画面的问题，同时精炼整屏模式下偏粗的 SCK 脏矩形。
nonisolated final class RemoteRDMAMetalDiff: @unchecked Sendable {
    struct Result: Equatable, Sendable {
        /// 精确到 1 MiB 水平条带的 64-bit 脏掩码（`0` 表示整帧逐像素完全相同，可 0 字节跳过）。
        var dirtyStripMask: UInt64
        /// 发生像素变化的 64×64 tile 个数（用于诊断与后续压缩/打包决策）。
        var dirtyTileCount: UInt32
        /// 帧内总 64×64 tile 个数。
        var totalTileCount: UInt32
    }

    private struct DiffParams {
        var width: UInt32
        var height: UInt32
        var bytesPerRow: UInt32
        var totalBytes: UInt32
        var stripBytes: UInt32
        var stripCount: UInt32
    }

    private struct DiffOutput {
        var maskLo: UInt32
        var maskHi: UInt32
        var dirtyTiles: UInt32
        var reserved: UInt32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DiffParams {
        uint width;
        uint height;
        uint bytesPerRow;
        uint totalBytes;
        uint stripBytes;
        uint stripCount;
    };

    struct DiffOutput {
        atomic_uint maskLo;
        atomic_uint maskHi;
        atomic_uint dirtyTiles;
        uint reserved;
    };

    kernel void rdma_tile_strip_diff(
        texture2d<uint, access::read> prevTex [[texture(0)]],
        texture2d<uint, access::read> currTex [[texture(1)]],
        constant DiffParams &p [[buffer(0)]],
        device DiffOutput *out [[buffer(1)]],
        uint2 tgPos [[threadgroup_position_in_grid]],
        uint2 tid [[thread_position_in_threadgroup]])
    {
        threadgroup atomic_uint tileDirty;
        if (tid.x == 0 && tid.y == 0) {
            atomic_store_explicit(&tileDirty, 0u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        uint xBase = tgPos.x * 64u + tid.x * 8u;
        uint yBase = tgPos.y * 64u + tid.y * 8u;

        bool changed = false;
        if (xBase < p.width && yBase < p.height) {
            uint xEnd = min(xBase + 8u, p.width);
            uint yEnd = min(yBase + 8u, p.height);
            for (uint y = yBase; y < yEnd && !changed; y++) {
                for (uint x = xBase; x < xEnd; x++) {
                    if (prevTex.read(uint2(x, y)).r != currTex.read(uint2(x, y)).r) {
                        changed = true;
                        break;
                    }
                }
            }
        }

        if (changed) {
            atomic_store_explicit(&tileDirty, 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (tid.x == 0 && tid.y == 0 && atomic_load_explicit(&tileDirty, memory_order_relaxed) != 0u) {
            atomic_fetch_add_explicit(&out->dirtyTiles, 1u, memory_order_relaxed);
            uint y0 = tgPos.y * 64u;
            uint y1 = min(y0 + 64u, p.height);
            if (y0 < y1 && p.stripBytes > 0u && p.stripCount > 0u) {
                uint64_t startByte = (uint64_t)y0 * (uint64_t)p.bytesPerRow;
                uint64_t endByte = min((uint64_t)p.totalBytes, (uint64_t)y1 * (uint64_t)p.bytesPerRow);
                if (endByte > startByte) {
                    uint firstStrip = (uint)(startByte / (uint64_t)p.stripBytes);
                    uint lastStrip = (uint)((endByte - 1ull) / (uint64_t)p.stripBytes);
                    if (firstStrip >= p.stripCount) firstStrip = p.stripCount - 1u;
                    if (lastStrip >= p.stripCount) lastStrip = p.stripCount - 1u;
                    uint lo = 0u;
                    uint hi = 0u;
                    for (uint s = firstStrip; s <= lastStrip && s < 64u; s++) {
                        if (s < 32u) {
                            lo |= (1u << s);
                        } else {
                            hi |= (1u << (s - 32u));
                        }
                    }
                    if (lo != 0u) atomic_fetch_or_explicit(&out->maskLo, lo, memory_order_relaxed);
                    if (hi != 0u) atomic_fetch_or_explicit(&out->maskHi, hi, memory_order_relaxed);
                }
            }
        }
    }
    """

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let outputBuffer: MTLBuffer
    private let lock = NSLock()
    private var prevTexture: MTLTexture?
    private var lastShape: (width: Int, height: Int, bytesPerRow: Int, pixelFormat: UInt32)?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let fn = library.makeFunction(name: "rdma_tile_strip_diff"),
              let pipeline = try? device.makeComputePipelineState(function: fn),
              let outBuf = device.makeBuffer(length: MemoryLayout<DiffOutput>.stride, options: .storageModeShared)
        else { return nil }
        self.device = device
        self.commandQueue = queue
        self.pipeline = pipeline
        self.outputBuffer = outBuf
    }

    func reset() {
        lock.withLock {
            prevTexture = nil
            lastShape = nil
        }
    }

    /// 对 `surface` 执行 GPU 64×64 tile 差分并更新内部 `prevTexture` 快照。
    /// 首帧或尺寸/像素格式变化时直接拷贝快照并返回全屏掩码。
    func diff(surface: IOSurfaceRef, width: Int, height: Int, bytesPerRow: Int,
              pixelFormat: UInt32, totalBytes: Int, stripBytes: Int) -> Result? {
        guard width > 0, height > 0, bytesPerRow > 0, totalBytes > 0, stripBytes > 0 else { return nil }
        let stripCount = RemoteRDMAGeometry.stripCount(totalBytes: totalBytes, stripBytes: stripBytes)
        let fullMask = RemoteRDMAGeometry.fullMask(stripCount: stripCount)
        let tilesX = (width + 63) / 64
        let tilesY = (height + 63) / 64
        let totalTiles = UInt32(tilesX * tilesY)

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Uint, width: width, height: height, mipmapped: false)
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared
        guard let currTex = device.makeTexture(descriptor: srcDesc, iosurface: surface, plane: 0) else {
            return nil
        }

        return lock.withLock {
            let shape = (width, height, bytesPerRow, pixelFormat)
            let isFirstOrResized = lastShape.map { $0 != shape } ?? true
            if isFirstOrResized || prevTexture == nil {
                let prevDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .r32Uint, width: width, height: height, mipmapped: false)
                prevDesc.usage = [.shaderRead]
                prevDesc.storageMode = .private
                guard let created = device.makeTexture(descriptor: prevDesc),
                      let cmd = commandQueue.makeCommandBuffer(),
                      let blit = cmd.makeBlitCommandEncoder() else {
                    return nil
                }
                blit.copy(from: currTex,
                          sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: created,
                          destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()
                prevTexture = created
                lastShape = shape
                return Result(dirtyStripMask: fullMask, dirtyTileCount: totalTiles, totalTileCount: totalTiles)
            }

            guard let prevTex = prevTexture,
                  let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeComputeCommandEncoder() else {
                return nil
            }
            memset(outputBuffer.contents(), 0, MemoryLayout<DiffOutput>.stride)
            var params = DiffParams(
                width: UInt32(width),
                height: UInt32(height),
                bytesPerRow: UInt32(bytesPerRow),
                totalBytes: UInt32(totalBytes),
                stripBytes: UInt32(stripBytes),
                stripCount: UInt32(stripCount)
            )
            enc.setComputePipelineState(pipeline)
            enc.setTexture(prevTex, index: 0)
            enc.setTexture(currTex, index: 1)
            enc.setBytes(&params, length: MemoryLayout<DiffParams>.stride, index: 0)
            enc.setBuffer(outputBuffer, offset: 0, index: 1)
            enc.dispatchThreadgroups(MTLSize(width: tilesX, height: tilesY, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            enc.endEncoding()

            // 同一条 CommandBuffer 内直接刷新 prevTexture，免去额外 GPU 同步往返。
            if let blit = cmd.makeBlitCommandEncoder() {
                blit.copy(from: currTex,
                          sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: prevTex,
                          destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
            }
            cmd.commit()
            cmd.waitUntilCompleted()

            let out = outputBuffer.contents().bindMemory(to: DiffOutput.self, capacity: 1).pointee
            let mask = (UInt64(out.maskHi) << 32) | UInt64(out.maskLo)
            return Result(dirtyStripMask: mask & fullMask, dirtyTileCount: out.dirtyTiles, totalTileCount: totalTiles)
        }
    }
}
#endif
