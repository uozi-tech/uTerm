#if canImport(GhosttyVt)
import Accelerate
import Foundation
import GhosttyVt
import ImageIO

/// 给 libghostty-vt 接上 PNG 解码。库自己不带解码器，没接的话影子终端拒收 Kitty 协议里的 PNG（`f=100`，Claude Code 的图片
/// 缩略图就是），快照和回放里也就没有这些图。画面那一份（GhosttyKit）自带解码器，两份二进制的全局状态各是各的。
nonisolated enum ShadowPNGDecoder {
    /// 全进程只装一次。库要求在别的线程用它之前装好，所以建终端、解快照之前都先碰一下这个常量。
    static let install: Void = {
        let decode: GhosttySysDecodePngFn = { _, allocator, data, length, out in
            guard let data, let out,
                  let image = ShadowPNGDecoder.image(from: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: data), count: length,
                                                                deallocator: .none)) else { return false }
            let size = image.width * image.height * 4
            guard let pixels = ghostty_alloc(allocator, size) else { return false }
            guard ShadowPNGDecoder.draw(image, into: pixels) else {
                ghostty_free(allocator, pixels, size)
                return false
            }
            out.pointee.width = UInt32(image.width)
            out.pointee.height = UInt32(image.height)
            out.pointee.data = pixels
            out.pointee.data_len = size
            return true
        }
        ghostty_sys_set(GHOSTTY_SYS_OPT_DECODE_PNG, unsafeBitCast(decode, to: UnsafeRawPointer.self))
    }()

    /// 先看尺寸再解：解开后放不进影子图片上限的不解（程序能发一张几 KB、解开几个 GB 的 PNG）。
    private static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= ShadowTerminal.imageStorageLimit, height <= ShadowTerminal.imageStorageLimit,
              width * height * 4 <= ShadowTerminal.imageStorageLimit else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    /// 写成 8 位 RGBA，透明度不预乘、不换色彩空间（和画面那一份的解码结果一致）。`pixels` 有 宽 × 高 × 4 字节。
    private static func draw(_ image: CGImage, into pixels: UnsafeMutablePointer<UInt8>) -> Bool {
        let isRGB = image.colorSpace?.model == .rgb
        guard let space = isRGB ? image.colorSpace : CGColorSpace(name: CGColorSpace.sRGB),
              var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)) else { return false }
        var buffer = vImage_Buffer(data: pixels, height: vImagePixelCount(image.height), width: vImagePixelCount(image.width),
                                   rowBytes: image.width * 4)
        return vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate)) == kvImageNoError
    }
}
#endif
