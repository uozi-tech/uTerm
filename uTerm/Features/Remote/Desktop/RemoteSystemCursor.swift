import AppKit
import Darwin

/// 被控的 Mac 上此刻的系统光标（不管是哪个 app 设的）：给主控端当本机光标用。
///
/// 先读 WindowServer 维护的 `CGSCurrentCursorSeed()`（一次约 50 ns）：种子没变说明系统光标一点没动，
/// 直接回上次的指纹，省掉每 100 ms 调 `NSCursor.currentSystem` 取位图再做整块哈希。
/// 种子变了（或符号不可用）再取最小位图的像素加热点算指纹，图取 2 倍那张编成 PNG。
@MainActor
enum RemoteSystemCursor {
    private static let cursorSeedFn: (@convention(c) () -> Int32)? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCurrentCursorSeed") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
    }()

    private static var cachedSeedSignature: (seed: Int32, signature: Int?)?

    static func signature() -> Int? {
        signature(seed: { cursorSeedFn?() }, compute: computeSignature)
    }

    static func signature(seed: () -> Int32?, compute: () -> Int?) -> Int? {
        if let currentSeed = seed() {
            if let cached = cachedSeedSignature, cached.seed == currentSeed {
                return cached.signature
            }
            let computed = compute()
            cachedSeedSignature = (currentSeed, computed)
            return computed
        }
        return compute()
    }

    static func resetCacheForTesting() {
        cachedSeedSignature = nil
    }

    private static func computeSignature() -> Int? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        var hasher = Hasher()
        hasher.combine(cursor.hotSpot.x)
        hasher.combine(cursor.hotSpot.y)
        hasher.combine(cursor.image.size.width)
        hasher.combine(cursor.image.size.height)
        if let rep = cursor.image.representations
            .compactMap({ $0 as? NSBitmapImageRep })
            .min(by: { $0.pixelsWide < $1.pixelsWide }),
            let data = rep.bitmapData {
            // 直接哈希位图内存，不拷一份 Data：只在光标种子变化时算一次。
            hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: rep.bytesPerRow * rep.pixelsHigh))
        } else if let tiff = cursor.image.tiffRepresentation {
            hasher.combine(tiff)
        }
        return hasher.finalize()
    }

    static func image() -> RemoteDesktopCursorImage? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let size = cursor.image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let bitmaps = cursor.image.representations.compactMap { $0 as? NSBitmapImageRep }
        let target = bitmaps.first { $0.pixelsWide == Int(size.width * 2) } ?? bitmaps.max { $0.pixelsWide < $1.pixelsWide }
        guard let cgImage = target?.cgImage ?? cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        guard let png else { return nil }
        return RemoteDesktopCursorImage(png: png, width: size.width, height: size.height,
                                        hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y)
    }
}
