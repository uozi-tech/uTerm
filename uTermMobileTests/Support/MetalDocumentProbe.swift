import Metal
import SwiftUI
import UIKit
@testable import uTermMobile

/// Metal 文档（`MarkdownDocumentView`）用例共用的几样：读回画面、等条件、在视图树里找文档。
/// 画布要先开着读回（`MarkdownDocumentMetalLayer.readableForTests`，或 `framebufferOnly = false` 加 `keepsLastDrawable`）。
struct MetalShot: Equatable {
    /// BGRA、预乘，背景透明，一行 `width * 4` 字节。
    let bytes: [UInt8]
    let width: Int
    let height: Int

    @MainActor private static var queue: (any MTLCommandQueue)?

    /// 画布最后取的那个画面；还没取过为 nil。
    @MainActor init?(_ layer: MarkdownDocumentMetalLayer) {
        guard let texture = layer.lastDrawable?.texture, let device = layer.device else { return nil }
        if Self.queue?.device !== device { Self.queue = device.makeCommandQueue() }
        let rowBytes = texture.width * 4, length = rowBytes * texture.height
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared),
              let commands = Self.queue?.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: length)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        bytes = Array(UnsafeRawBufferPointer(start: buffer.contents(), count: length))
        width = texture.width
        height = texture.height
    }

    func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }

    /// 不透明度大于 `threshold` 的像素占多少（横竖都隔 `step` 个取一个）。
    func inkFraction(above threshold: UInt8 = 0, step: Int = 1) -> Double {
        var inked = 0, total = 0
        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                total += 1
                if alpha(x, y) > threshold { inked += 1 }
            }
        }
        return total == 0 ? 0 : Double(inked) / Double(total)
    }

    /// 从上往下每段连着有字（不透明度大于 `threshold`）的像素行，只看左边 `columns` 个像素。
    func inkBands(above threshold: UInt8, columns: Int = .max) -> [Range<Int>] {
        var bands: [Range<Int>] = []
        var start: Int?
        for y in 0 ..< height {
            let inked = stride(from: 0, to: min(width, columns), by: 2).contains { alpha($0, y) > threshold }
            if inked, start == nil { start = y }
            if !inked, let from = start {
                bands.append(from ..< y)
                start = nil
            }
        }
        return bands
    }

    /// 透明底的图；给了 `background`（0 黑、255 白）就垫上它，存给人看。
    func image(over background: UInt8? = nil) -> CGImage? {
        var pixels = bytes
        if let background {
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let rest = Int(background) * (255 - Int(pixels[i + 3])) / 255
                for channel in 0 ..< 3 { pixels[i + channel] = UInt8(min(255, Int(pixels[i + channel]) + rest)) }
                pixels[i + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// 等到 `condition` 成立，最多等 `timeout`（到点了也返回，成没成立由后面的断言说）。
/// 是全局函数，不挂在 `XCTestCase` 上：别的测试类自己有参数不同的同名方法，不和它们撞。
@MainActor
func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
}

extension UIView {
    /// 视图树里的 Metal 文档，外面的在前；`nested`：文档里嵌的（槽里的卡片）也要。
    func metalDocuments(nested: Bool = false) -> [MarkdownDocumentView] {
        let own = (self as? MarkdownDocumentView).map { [$0] } ?? []
        return own.isEmpty || nested ? own + subviews.flatMap { $0.metalDocuments(nested: nested) } : own
    }
}
