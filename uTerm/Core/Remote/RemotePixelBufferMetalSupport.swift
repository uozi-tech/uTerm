import CoreVideo
import Foundation
#if !targetEnvironment(simulator)
import Metal
#endif

/// 远程桌面视频帧共用的双平面 YCbCr 像素格式描述（`RemoteDesktopUpscaler` 与 `RemoteFrameScaler` 共用）。
nonisolated struct RemoteYCbCrPixelFormat: Equatable, Sendable {
    let is444: Bool
    let tenBit: Bool
    let fullRange: Bool

    init?(cvPixelFormat format: OSType) {
        switch format {
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            self.is444 = true; self.tenBit = true; self.fullRange = true
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            self.is444 = true; self.tenBit = true; self.fullRange = false
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            self.is444 = true; self.tenBit = false; self.fullRange = true
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            self.is444 = true; self.tenBit = false; self.fullRange = false
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            self.is444 = false; self.tenBit = true; self.fullRange = false
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            self.is444 = false; self.tenBit = true; self.fullRange = true
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            self.is444 = false; self.tenBit = false; self.fullRange = false
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            self.is444 = false; self.tenBit = false; self.fullRange = true
        default:
            return nil
        }
    }

    #if !targetEnvironment(simulator)
    var yMetalFormat: MTLPixelFormat { tenBit ? .r16Unorm : .r8Unorm }
    var uvMetalFormat: MTLPixelFormat { tenBit ? .rg16Unorm : .rg8Unorm }
    #endif
}

#if !targetEnvironment(simulator)
/// `CVPixelBuffer` 与 Metal 纹理之间的共享零拷贝绑定辅助。
nonisolated enum RemoteMetalPixelBuffer {
    static func makeTextureCache(device: MTLDevice) -> CVMetalTextureCache? {
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else {
            return nil
        }
        return cache
    }

    static func makeTexture(cache: CVMetalTextureCache, buffer: CVPixelBuffer,
                            pixelFormat: MTLPixelFormat, width: Int, height: Int,
                            plane: Int) -> (ref: CVMetalTexture, texture: MTLTexture)? {
        var ref: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, pixelFormat, width, height, plane, &ref
        ) == kCVReturnSuccess,
              let ref,
              let texture = CVMetalTextureGetTexture(ref) else {
            return nil
        }
        return (ref, texture)
    }

    static func makeYCbCrTextures(
        cache: CVMetalTextureCache,
        buffer: CVPixelBuffer,
        format: RemoteYCbCrPixelFormat
    ) -> (yRef: CVMetalTexture, y: MTLTexture, uvRef: CVMetalTexture, uv: MTLTexture)? {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let uvW = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(buffer, 1)
        guard let yPlane = makeTexture(cache: cache, buffer: buffer, pixelFormat: format.yMetalFormat,
                                       width: w, height: h, plane: 0),
              let uvPlane = makeTexture(cache: cache, buffer: buffer, pixelFormat: format.uvMetalFormat,
                                        width: uvW, height: uvH, plane: 1) else {
            return nil
        }
        return (yPlane.ref, yPlane.texture, uvPlane.ref, uvPlane.texture)
    }
}
#endif
