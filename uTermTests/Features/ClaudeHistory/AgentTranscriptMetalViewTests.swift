import AppKit
import Metal
import XCTest
@testable import uTerm

/// 会话记录的 Metal 原型（`AgentTranscriptMetalView`，markdown-core）：挂进窗口、喂一份记录，打开就停在末尾、
/// 画出了字（读回核心画的那一帧）、全选后 ⌘C 拷到的是页面上的字，展开一行只换那一段。
@MainActor
final class AgentTranscriptMetalViewTests: XCTestCase {
    private func items(answers: Int = 3) -> [AgentTranscriptItem] {
        var items: [AgentTranscriptItem] = []
        for index in 0..<answers {
            items.append(AgentTranscriptItem(id: "u\(index)", kind: .userText("第 \(index) 个问题：这个函数做什么？")))
            let call = AgentToolCall(toolUseID: "t\(index)", name: "Bash", summary: "ls -la",
                                     result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("a\nb", limit: 100),
                                                             isError: false, imageCount: 0))
            items.append(AgentTranscriptItem(id: "t\(index)", kind: .toolCall(call)))
            items.append(AgentTranscriptItem(id: "a\(index)", kind: .assistantText("""
                ## 第 \(index) 段回答

                正文 **加粗**、`行内代码` 和 [链接](https://example.com)。

                - 第一项
                - 第二项

                ```swift
                let x = \(index)
                ```
                """)))
        }
        items.append(AgentTranscriptItem(id: "last", kind: .assistantText("最后一句回答 Zebra。")))
        return items
    }

    private func host(_ view: AgentTranscriptMetalView, size: NSSize = NSSize(width: 720, height: 520)) -> NSWindow {
        view.frame = NSRect(origin: .zero, size: size)
        return ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .offScreen)
    }

    /// 读回核心最后画的那一帧，数不透明的像素（背景透明）。核心的命令在它自己的队列上，等它画完。
    private func inkedPixels(_ layer: TranscriptMetalLayer) throws -> (inked: Int, total: Int) {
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
        return (inked, texture.width * texture.height)
    }

    func testOpensAtEndDrawsTextAndCopiesTheSelection() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        let window = host(view)
        defer { window.orderOut(nil) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-transcript-metal-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard

        let layout = AgentTranscriptLayout(items: items(answers: 12))
        let document = AgentTranscriptDocument(rows: layout.rows)
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)

        XCTAssertEqual(view.mainThreadFrames, 1, "挂上就在主线程画了第一帧")
        XCTAssertNotNil(view.firstFrameTime)
        XCTAssertEqual(view.sourceText, document.markdown, "核心拿到的是整篇")
        XCTAssertGreaterThan(view.pageFrame.height, 1_500, "十几段回答排出来比一屏高")
        XCTAssertTrue(view.isAtEnd, "打开停在最后一条")

        let (inked, total) = try inkedPixels(view.canvasLayer)
        XCTAssertGreaterThan(inked, 2_000, "画出了字")
        XCTAssertLessThan(inked, total / 2, "背景透明，不是整片涂满")

        view.selectAll(nil)
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "⌘C 拷到了字")
        XCTAssertTrue(copied.contains("最后一句回答 Zebra。"), copied.suffix(200).description)
        XCTAssertTrue(copied.contains("第 0 个问题：这个函数做什么？"))
        XCTAssertTrue(copied.contains("let x = 3"), "代码块里的字也拷到")
        XCTAssertFalse(copied.contains("uterm://"), "拷的是页面上的字，不是 Markdown 源码")
    }

    func testExpandingARowReplacesOnlyItsText() async throws {
        let view = AgentTranscriptMetalView(frame: .zero)
        let window = host(view)
        defer { window.orderOut(nil) }
        let layout = AgentTranscriptLayout(items: items(answers: 2))
        var document = AgentTranscriptDocument(rows: layout.rows)
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
        let height = view.pageFrame.height

        let edit = try XCTUnwrap(document.toggle("t1.open"))
        view.replace(edit)
        XCTAssertEqual(view.sourceText, document.markdown, "只换那一段，核心手里的原文和整篇一致")
        // 显示链接画下一帧时排版，页面变高（展开出一个代码块）。
        let deadline = ContinuousClock.now + .seconds(5)
        while view.pageFrame.height <= height, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(view.pageFrame.height, height, "展开后页面变高")

        // 收回去，原文回到原样。
        view.replace(try XCTUnwrap(document.toggle("t1.open")))
        XCTAssertEqual(view.sourceText, AgentTranscriptDocument(rows: layout.rows).markdown)
    }

    /// 画出来的样子存成 PNG（浅色、深色各一张）看排版。默认跳过：`TEST_RUNNER_UTERM_METAL_SHOT_DIR=<目录>` 打开（空串 = 测试宿主的临时目录，宿主带沙盒、别处写不进）。
    func testSnapshotForLooking() throws {
        guard let directory = ProcessInfo.processInfo.environment["UTERM_METAL_SHOT_DIR"] else {
            throw XCTSkip("没设 UTERM_METAL_SHOT_DIR")
        }
        for dark in [false, true] {
            let view = AgentTranscriptMetalView(frame: .zero)
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            let window = host(view, size: NSSize(width: 900, height: 900))
            defer { window.orderOut(nil) }
            var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(answers: 3)).rows)
            view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
            view.replace(try XCTUnwrap(document.toggle("t2.open")))
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            let texture = try XCTUnwrap(view.canvasLayer.lastDrawable?.texture)
            let device = try XCTUnwrap(view.canvasLayer.device)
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
            // BGRA、预乘；垫上窗口底色再存。
            let background: UInt8 = dark ? 30 : 255
            let pixels = buffer.contents().bindMemory(to: UInt8.self, capacity: rowBytes * texture.height)
            var rgba = [UInt8](repeating: 255, count: rowBytes * texture.height)
            for index in stride(from: 0, to: rowBytes * texture.height, by: 4) {
                let alpha = Int(pixels[index + 3])
                for channel in 0..<3 {
                    let source = Int(pixels[index + 2 - channel])
                    rgba[index + channel] = UInt8(min(255, source + Int(background) * (255 - alpha) / 255))
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
            let image = try XCTUnwrap(CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: rowBytes, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let url = URL(fileURLWithPath: directory.isEmpty ? NSTemporaryDirectory() : directory).appendingPathComponent("transcript-metal\(dark ? "-dark" : "").png")
            let rep = NSBitmapImageRep(cgImage: image)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
            print("[metal-shot] \(url.path)")
        }
    }
}
