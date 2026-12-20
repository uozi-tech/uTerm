import CoreVideo
import Foundation
import Metal

/// 主程序（`RemoteDesktopMetalPresenter`）与独立窗口代理进程（`ProxyMetalPresenter`）共用的
/// 线性光两趟分离式 Lanczos-3 Metal 管线与命令编码辅助。
///
/// 着色器（`proxyLanczos3H`、`proxyFullscreenVert`、`proxyLanczos3VFrag`）由 `WindowProxyShaders.metal`
/// 在编译期预编译进两端各自的 `default.metallib`，零运行时着色器编译停顿。
nonisolated struct RemoteLanczosMetalPipelines: @unchecked Sendable {
    struct Params {
        var srcW: UInt32
        var srcH: UInt32
        var dstW: UInt32
        var dstH: UInt32
    }

    let horizontal: MTLComputePipelineState?
    let verticalBGRA: MTLRenderPipelineState?
    let vertical10Bit: MTLRenderPipelineState?

    init(device: MTLDevice) {
        if let lib = device.makeDefaultLibrary(),
           let hFn = lib.makeFunction(name: "proxyLanczos3H"),
           let vFn = lib.makeFunction(name: "proxyFullscreenVert"),
           let fFn = lib.makeFunction(name: "proxyLanczos3VFrag") {
            self.horizontal = try? device.makeComputePipelineState(function: hFn)
            func makeRender(format: MTLPixelFormat) -> MTLRenderPipelineState? {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vFn
                descriptor.fragmentFunction = fFn
                descriptor.colorAttachments[0].pixelFormat = format
                return try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            self.verticalBGRA = makeRender(format: .bgra8Unorm)
            self.vertical10Bit = makeRender(format: .bgr10a2Unorm)
        } else {
            self.horizontal = nil
            self.verticalBGRA = nil
            self.vertical10Bit = nil
        }
    }

    func verticalPipeline(for format: MTLPixelFormat) -> MTLRenderPipelineState? {
        format == .bgr10a2Unorm ? vertical10Bit : verticalBGRA
    }

    func canLanczos(for format: MTLPixelFormat) -> Bool {
        horizontal != nil && verticalPipeline(for: format) != nil
    }

    static func metalPixelFormat(for cvFormat: OSType) -> MTLPixelFormat? {
        switch cvFormat {
        case kCVPixelFormatType_32BGRA: return .bgra8Unorm
        case kCVPixelFormatType_ARGB2101010LEPacked: return .bgr10a2Unorm
        default: return nil
        }
    }

    static func ensureIntermediateTexture(device: MTLDevice, current: inout MTLTexture?,
                                          width: Int, height: Int) -> MTLTexture? {
        if let existing = current, existing.width == width, existing.height == height {
            return existing
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let created = device.makeTexture(descriptor: descriptor)
        current = created
        return created
    }

    /// 编码两趟线性光 Lanczos-3（Pass 1 水平 Compute → `.rgba16Float` 中间纹理，Pass 2 垂直 Render → 目标 drawable）。
    @discardableResult
    static func encodeLanczos3(commandBuffer: MTLCommandBuffer,
                               pipelines: RemoteLanczosMetalPipelines,
                               device: MTLDevice,
                               intermediateTex: inout MTLTexture?,
                               srcTexture: MTLTexture,
                               dstTexture: MTLTexture,
                               pixelFormat: MTLPixelFormat) -> Bool {
        guard let hState = pipelines.horizontal,
              let vState = pipelines.verticalPipeline(for: pixelFormat) else {
            return false
        }
        let srcW = srcTexture.width
        let srcH = srcTexture.height
        let dstW = dstTexture.width
        let dstH = dstTexture.height
        guard let mid = ensureIntermediateTexture(device: device, current: &intermediateTex,
                                                  width: dstW, height: srcH) else {
            return false
        }
        var params = Params(srcW: UInt32(srcW), srcH: UInt32(srcH),
                            dstW: UInt32(dstW), dstH: UInt32(dstH))
        guard let ce = commandBuffer.makeComputeCommandEncoder() else { return false }
        ce.setComputePipelineState(hState)
        ce.setTexture(srcTexture, index: 0)
        ce.setTexture(mid, index: 1)
        ce.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (dstW + 15) / 16, height: (srcH + 15) / 16, depth: 1)
        ce.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        ce.endEncoding()

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dstTexture
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let re = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return false }
        re.setRenderPipelineState(vState)
        re.setFragmentTexture(mid, index: 0)
        re.setFragmentBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        re.endEncoding()
        return true
    }

    /// 1:1 点对点直出拷贝。
    @discardableResult
    static func encodeBlit(commandBuffer: MTLCommandBuffer,
                           srcTexture: MTLTexture,
                           dstTexture: MTLTexture) -> Bool {
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.copy(from: srcTexture,
                  sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: srcTexture.width, height: srcTexture.height, depth: 1),
                  to: dstTexture,
                  destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        return true
    }
}
