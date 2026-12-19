import Metal
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 的文件预览（`MarkdownDocument` → `MarkdownDocumentView+iOS`，markdown-core 画成一个 Metal 文档）：画出了字和图、
/// 太高的图按比例缩、整篇是一个读屏元素、全选拷到的是页面上的字、`#锚点` 跳到标题。
@MainActor
final class MarkdownDocumentMobileTests: XCTestCase {
    private func frame(_ layer: MarkdownDocumentMetalLayer) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let texture = try XCTUnwrap(layer.lastDrawable?.texture, "核心没有取画面")
        let device = try XCTUnwrap(layer.device)
        let rowBytes = texture.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                  destinationBytesPerImage: rowBytes * texture.height)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let pixels = buffer.contents().bindMemory(to: UInt8.self, capacity: rowBytes * texture.height)
        return (Array(UnsafeBufferPointer(start: pixels, count: rowBytes * texture.height)), texture.width, texture.height)
    }

    /// 不透明的纯红像素的外框（像素）。
    private func redBounds(_ shot: (bytes: [UInt8], width: Int, height: Int)) -> CGRect? {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<shot.height {
            for x in 0..<shot.width {
                let i = (y * shot.width + x) * 4
                guard shot.bytes[i + 3] == 255, shot.bytes[i + 2] > 230, shot.bytes[i + 1] < 30, shot.bytes[i] < 30 else { continue }
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        return maxX < 0 ? nil : CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private static func picture(_ size: CGSize) -> MarkdownPicture {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return MarkdownPicture(image: context.makeImage()!)
    }

    func testPreviewDrawsTextAndImagesAndReadsAsOneElement() async throws {
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = false }
        let size = CGSize(width: 390, height: 800)
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        defer { window.isHidden = true }
        let view = MarkdownDocumentView(frame: CGRect(origin: .zero, size: size), style: .preview)
        host.view.addSubview(view)
        view.imageSource = { address in address == "img/tall.png" ? Self.picture(CGSize(width: 200, height: 1_000)) : nil }
        view.setMarkdown("# Title\n\nBody **text** with a [link](https://example.com).\n\n![tall](img/tall.png)\n",
                         isNewDocument: true, scrollsToEnd: false)

        var red: CGRect?
        let deadline = ContinuousClock.now + .seconds(5)
        while red == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard view.frameIsCurrent, view.canvasLayer.lastDrawable != nil else { continue }
            red = redBounds(try frame(view.canvasLayer))
        }
        let image = try XCTUnwrap(red, "图没画出来")
        let scale = CGFloat(try frame(view.canvasLayer).width) / size.width
        XCTAssertEqual(image.height / scale, 520, accuracy: 2, "太高的图按比例缩到 520")
        XCTAssertEqual(image.width / scale, 104, accuracy: 2)

        let elements = view.accessibilityChildrenForTesting.compactMap { $0 as? UIAccessibilityElement }
        XCTAssertEqual(elements.count, 1, "没有读屏分项时整篇一个元素")
        let text = elements.first?.accessibilityLabel ?? ""
        XCTAssertTrue(text.contains("Body text with a link."), text)

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        view.pasteboard = pasteboard
        view.selectAll(nil)
        view.copy(nil)
        XCTAssertTrue((pasteboard.string ?? "").contains("Body text with a link."), pasteboard.string ?? "")
    }

    /// 表格拷成一行一行、格子之间制表符（核心补丁 #6，同 Mac 的 `testCopyingATableBetweenParagraphs` 等几条）。
    func testCopyingTables() throws {
        let size = CGSize(width: 390, height: 800)
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        defer { window.isHidden = true }
        let view = MarkdownDocumentView(frame: CGRect(origin: .zero, size: size), style: .preview)
        host.view.addSubview(view)
        view.setMarkdown("Before.\n\n| Name | Value |\n|---|---|\n| cpu | |\n| mem | 33% |\n\nAfter.",
                         isNewDocument: true, scrollsToEnd: false)
        view.layoutIfNeeded()
        view.selectAll(nil)
        XCTAssertEqual(view.selectedText, "Before.\nName\tValue\ncpu\t\nmem\t33%\nAfter.")
        let before = try XCTUnwrap(view.pageRectForTesting(ofText: "Before"))
        let after = try XCTUnwrap(view.pageRectForTesting(ofText: "After"))
        let table = try XCTUnwrap(view.pageRectForTesting(ofText: "Name"))
        let middle = CGPoint(x: table.minX + 20, y: table.midY)
        view.dragSelectForTesting(from: CGPoint(x: before.minX + 1, y: before.midY), to: middle)
        XCTAssertEqual(view.selectedText, "Before.\nName\tValue\ncpu\t")
        view.dragSelectForTesting(from: middle, to: CGPoint(x: after.minX + 300, y: after.midY))
        XCTAssertEqual(view.selectedText, "cpu\t\nmem\t33%\nAfter.")
        view.dragSelectForTesting(from: middle, to: CGPoint(x: middle.x, y: middle.y + table.height / 3))
        XCTAssertEqual(view.selectedText, "cpu\nmem\n", "只选了一列的两格")
    }
}
