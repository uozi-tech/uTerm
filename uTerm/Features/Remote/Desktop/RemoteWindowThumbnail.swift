import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 两张采集帧是不是逐字节一样（同格式、同尺寸才比）。只比每行用到的字节，行尾的填充不算。
nonisolated enum RemoteFrameCompare {
    static func identical(_ first: CVPixelBuffer, previousSeed: UInt32? = nil,
                          _ second: CVPixelBuffer, currentSeed: UInt32? = nil) -> Bool {
        if first === second { return true }
        if let s1 = CVPixelBufferGetIOSurface(first)?.takeUnretainedValue(),
           let s2 = CVPixelBufferGetIOSurface(second)?.takeUnretainedValue(),
           CFEqual(s1, s2), let previousSeed, let currentSeed, previousSeed == currentSeed {
            return true
        }
        guard CVPixelBufferGetPixelFormatType(first) == CVPixelBufferGetPixelFormatType(second),
              CVPixelBufferGetWidth(first) == CVPixelBufferGetWidth(second),
              CVPixelBufferGetHeight(first) == CVPixelBufferGetHeight(second) else { return false }
        CVPixelBufferLockBaseAddress(first, .readOnly)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(second, .readOnly)
            CVPixelBufferUnlockBaseAddress(first, .readOnly)
        }
        let planar = CVPixelBufferIsPlanar(first)
        let planeCount = planar ? CVPixelBufferGetPlaneCount(first) : 1
        // 先在主平面上均匀抽查 16 行：窗口在滚动、底部终端出字时直接命中小跨度退出，不用先扫完上面几千行（几十 MB）。
        if let firstBase = planar ? CVPixelBufferGetBaseAddressOfPlane(first, 0) : CVPixelBufferGetBaseAddress(first),
           let secondBase = planar ? CVPixelBufferGetBaseAddressOfPlane(second, 0) : CVPixelBufferGetBaseAddress(second) {
            let width = planar ? CVPixelBufferGetWidthOfPlane(first, 0) : CVPixelBufferGetWidth(first)
            let height = planar ? CVPixelBufferGetHeightOfPlane(first, 0) : CVPixelBufferGetHeight(first)
            let firstStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(first, 0) : CVPixelBufferGetBytesPerRow(first)
            let secondStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(second, 0) : CVPixelBufferGetBytesPerRow(second)
            if width > 0, height > 16 {
                let rowBytes = min(firstStride, secondStride, width * max(1, min(firstStride, secondStride) / width))
                let samples = 16
                for i in 0..<samples {
                    let row = (i * (height - 1)) / (samples - 1)
                    if memcmp(firstBase + row * firstStride, secondBase + row * secondStride, rowBytes) != 0 {
                        return false
                    }
                }
            }
        }
        for plane in 0..<planeCount {
            let width = planar ? CVPixelBufferGetWidthOfPlane(first, plane) : CVPixelBufferGetWidth(first)
            let height = planar ? CVPixelBufferGetHeightOfPlane(first, plane) : CVPixelBufferGetHeight(first)
            let firstStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(first, plane) : CVPixelBufferGetBytesPerRow(first)
            let secondStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(second, plane) : CVPixelBufferGetBytesPerRow(second)
            guard width > 0, height > 0,
                  let firstBase = planar ? CVPixelBufferGetBaseAddressOfPlane(first, plane) : CVPixelBufferGetBaseAddress(first),
                  let secondBase = planar ? CVPixelBufferGetBaseAddressOfPlane(second, plane) : CVPixelBufferGetBaseAddress(second)
            else { return false }
            // 每个采样几个字节：行跨度除以宽（BGRA 是 4，4:2:0 的色度面是 2，10-bit 各翻倍）。
            let rowBytes = min(firstStride, secondStride, width * max(1, min(firstStride, secondStride) / width))
            for row in 0..<height where memcmp(firstBase + row * firstStride, secondBase + row * secondStride, rowBytes) != 0 {
                return false
            }
        }
        return true
    }
}

nonisolated enum RemoteDesktopCaptureError: LocalizedError {
    case displayNotFound
    /// 要看的那个窗口没了（关了、挪到别的桌面去了）。
    case windowNotFound
    /// 系统「屏幕共享」以高性能模式连着，它的独占虚拟屏把别的显示器都断开了，自己又采不到。
    case heldByScreenSharing

    var errorDescription: String? {
        switch self {
        case .displayNotFound: return String(localized: "找不到要采集的显示器")
        case .windowNotFound: return String(localized: "找不到要看的窗口，它可能已经关闭或挪到了别的桌面")
        case .heldByScreenSharing: return String(localized: "Mac 正被系统「屏幕共享」占用。断开屏幕共享后重试。")
        }
    }
}

/// 窗口的缩略图（主控端的「打开窗口」用）：按窗口截小图，被别的窗口盖着也截得到。
nonisolated enum RemoteWindowThumbnail {
    private struct Shot: @unchecked Sendable {
        let id: UInt32
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
    }

    /// 几个一起截：窗口清单只查一次，截图和编码各自并行、不占主线程（同一条线程上还有流控）。
    @concurrent
    static func capture(_ ids: [UInt32], pixels: Int) async -> [UInt32: Data] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return [:] }
        let shots = Set(ids).compactMap { id -> Shot? in
            let window = content.windows.first { $0.windowID == id }
            // 完整列表里也有自绘全屏藏起来的主窗口，仍然要截 App 铺满的那一屏。
            if window?.isOnScreen != true, let (entry, found) = RemoteDesktopWindows.viewed(id: id), let full = found {
                guard let app = content.applications.first(where: { $0.processID == entry.pid }),
                      let capture = OwnFullScreenCapture(app: app, displays: content.displays).capture(for: full.backdrop.bounds)
                else { return nil }
                return shot(id, filter: capture.filter, size: full.backdrop.bounds.size, pixels: pixels)
            }
            guard let window, window.frame.width >= 1, window.frame.height >= 1 else { return nil }
            return shot(id, filter: SCContentFilter(desktopIndependentWindow: window), size: window.frame.size, pixels: pixels)
        }
        return await withTaskGroup(of: (UInt32, Data?).self) { group in
            for shot in shots {
                group.addTask {
                    let image = try? await SCScreenshotManager.captureImage(contentFilter: shot.filter, configuration: shot.configuration)
                    return (shot.id, image.flatMap { RemoteComputerUseCapture.encoded($0, type: .jpeg, quality: 0.72) })
                }
            }
            var found: [UInt32: Data] = [:]
            for await (id, data) in group { found[id] = data }
            return found
        }
    }

    private static func shot(_ id: UInt32, filter: SCContentFilter, size: CGSize, pixels: Int) -> Shot {
        let scale = CGFloat(pixels) / max(size.width, size.height)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int((size.width * scale).rounded()))
        configuration.height = max(2, Int((size.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        return Shot(id: id, filter: filter, configuration: configuration)
    }
}
