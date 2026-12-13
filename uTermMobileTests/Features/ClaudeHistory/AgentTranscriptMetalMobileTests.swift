import Metal
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 的会话记录 Metal 宿主视图（`AgentTranscriptMetalView+iOS.swift`）：挂进窗口、喂一份记录，打开就停在末尾、
/// 画出了字（读回核心画的那一帧），读屏看得见各项、按下工具行就展开（元素表跟着多出展开的内容）。
@MainActor
final class AgentTranscriptMetalMobileTests: XCTestCase {
    private func items() -> [AgentTranscriptItem] {
        var items: [AgentTranscriptItem] = []
        for index in 0..<4 {
            items.append(AgentTranscriptItem(id: "u\(index)", kind: .userText("第 \(index) 个问题：这个函数做什么？")))
            let call = AgentToolCall(toolUseID: "t\(index)", name: "Bash", summary: "ls -la",
                                     result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("a\nb", limit: 100),
                                                             isError: false, imageCount: 0))
            items.append(AgentTranscriptItem(id: "t\(index)", kind: .toolCall(call)))
            items.append(AgentTranscriptItem(id: "a\(index)", kind: .assistantText("""
                ## 第 \(index) 段回答

                正文 **加粗**、`行内代码` 和 [链接](https://example.com)。

                ```swift
                let x = \(index)
                ```
                """)))
        }
        items.append(AgentTranscriptItem(id: "last", kind: .assistantText("最后一句回答 Zebra。")))
        return items
    }

    private final class Box {
        var document: AgentTranscriptDocument
        init(_ document: AgentTranscriptDocument) { self.document = document }
    }

    /// 读回核心最后画的那一帧，数不透明的像素（背景透明）。
    private func inkedPixels(_ layer: TranscriptMetalLayer) throws -> Int {
        let texture = try XCTUnwrap(layer.lastDrawable?.texture, "核心没有取画面")
        let device = try XCTUnwrap(layer.device)
        let rowBytes = texture.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var inked = 0
        for _ in 0..<40 {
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
            inked = stride(from: 3, to: rowBytes * texture.height, by: 4).reduce(0) { $0 + (pixels[$1] > 0 ? 1 : 0) }
            if inked > 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return inked
    }

    /// 给人看的一张：画面垫上白底存成 PNG（`NSTemporaryDirectory()`，路径打在日志里）。
    private func saveShot(_ layer: TranscriptMetalLayer, name: String) throws {
        let texture = try XCTUnwrap(layer.lastDrawable?.texture)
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
        var rgba = [UInt8](repeating: 255, count: rowBytes * texture.height)
        for index in stride(from: 0, to: rowBytes * texture.height, by: 4) {
            let alpha = Int(pixels[index + 3])
            for channel in 0..<3 {
                rgba[index + channel] = UInt8(min(255, Int(pixels[index + 2 - channel]) + 255 * (255 - alpha) / 255))
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
        let image = try XCTUnwrap(CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: rowBytes, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name).png")
        try XCTUnwrap(UIImage(cgImage: image).pngData()).write(to: url)
        print("[metal-shot] \(url.path)")
    }

    func testOpensAtEndDrawsAndVoiceOverExpandsARow() async throws {
        TranscriptMetalLayer.readableForTests = true
        defer { TranscriptMetalLayer.readableForTests = false }
        let size = CGSize(width: 390, height: 700)
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        defer { window.isHidden = true }
        let view = AgentTranscriptMetalView(frame: CGRect(origin: .zero, size: size))
        host.view.addSubview(view)
        let box = Box(AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items()).rows))
        view.artLookup = { box.document.art(forAddress: $0) }
        view.accessibilityEntries = { box.document.accessibilityEntries() }
        view.onKey = { key in
            if let edit = box.document.toggle(key) { view.replace(edit) }
        }
        view.setMarkdown(box.document.markdown, isNewDocument: true, scrollsToEnd: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while view.firstFrameTime == nil || !view.frameIsCurrent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(view.firstFrameTime, "没画第一帧")
        XCTAssertTrue(view.isAtEnd, "打开没停在末尾")
        XCTAssertGreaterThan(try inkedPixels(view.canvasLayer), 2_000, "没画出字")

        try saveShot(view.canvasLayer, name: "transcript-metal-ios")

        let elements = view.accessibilityChildrenForTesting.compactMap { $0 as? UIAccessibilityElement }
        XCTAssertGreaterThanOrEqual(elements.count, 10, "读屏看不见记录的各项")
        let last = try XCTUnwrap(elements.last { ($0.accessibilityLabel ?? "").contains("Zebra") }, "最后一句读屏念不到")
        XCTAssertTrue(window.bounds.insetBy(dx: -1, dy: -1).intersects(window.convertFromScreenCoordinates(last.accessibilityFrame)),
                      "最后一句不在屏上：\(last.accessibilityFrame)")
        XCTAssertNotNil(elements.first { $0.accessibilityLabel == "你" && $0.accessibilityValue == "第 0 个问题：这个函数做什么？" })
        let tool = try XCTUnwrap(elements.first { $0.accessibilityTraits.contains(.button) && $0.accessibilityValue == nil })
        XCTAssertTrue(tool.accessibilityActivate())
        let after = view.accessibilityChildrenForTesting.compactMap { $0 as? UIAccessibilityElement }
        XCTAssertGreaterThan(after.count, elements.count, "展开后多出了内容")
        XCTAssertTrue(after.contains { $0 === tool })
        XCTAssertEqual(tool.accessibilityValue, "已展开")
        XCTAssertTrue(after.contains { ($0.accessibilityLabel ?? "").contains("$ ls -la") }, "展开的命令念得到")
    }
}

private extension UIWindow {
    func convertFromScreenCoordinates(_ rect: CGRect) -> CGRect {
        convert(rect, from: screen.coordinateSpace)
    }
}
