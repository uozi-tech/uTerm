#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import MarkdownCore
import Metal
import QuartzCore
import XCTest

/// Markdown 核心（`vendor/markdown-core`，`Packages/MarkdownCore`）接进来了、能用：建一个渲染器，给样式和一段 Markdown，
/// 排版、往离屏的 `CAMetalLayer` 画一帧，读回像素（macOS / iOS 双端 `MarkdownCoreSmokeTests` 共用）。
@MainActor
enum MarkdownCoreSmokeProbe {
    /// 记下核心取的每个画面（drawable），画完从它的纹理读像素。
    private final class CapturingMetalLayer: CAMetalLayer {
        var drawables: [any CAMetalDrawable] = []

        override func nextDrawable() -> (any CAMetalDrawable)? {
            let drawable = super.nextDrawable()
            if let drawable { drawables.append(drawable) }
            return drawable
        }
    }

    private static let markdown = """
        # 会话记录

        正文 **加粗**、`代码` 和 [链接](https://example.com)。

        - 第一项
        - 第二项

        | 列 | 值 |
        |---|---|
        | a | 1 |

        ```swift
        let x = 1
        ```
        """

    static func verifyFrameDraw() throws {
        XCTAssertTrue(MarkdownCoreRuntime.canCreateRenderer(), "这台机器上建得出渲染器（有 Metal）")
        let layer = CapturingMetalLayer()
        layer.isOpaque = false
        let ctx = try XCTUnwrap(mdcore_create(Unmanaged.passUnretained(layer).toOpaque()), "建不出渲染器（没有 Metal？）")
        defer {
            mdcore_destroy(ctx)
            CATransaction.flush()
        }
        // 核心建渲染器时把层设成只给屏幕用（framebufferOnly），读不回像素；测试里改回来。
        layer.framebufferOnly = false

        #if os(macOS)
        let body = NSFont.systemFont(ofSize: 14)
        let bold = NSFont.boldSystemFont(ofSize: 14)
        let code = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        #elseif os(iOS)
        let body = UIFont.systemFont(ofSize: 14)
        let bold = UIFont.boldSystemFont(ofSize: 14)
        let code = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        #endif
        var style = mdcore_style()
        style.body_size = 14
        style.line_height = 1.5
        style.page_padding = 16
        style.text = mdcore_color(r: 0, g: 0, b: 0, a: 255)
        style.secondary = mdcore_color(r: 110, g: 110, b: 115, a: 255)
        style.link = mdcore_color(r: 0, g: 104, b: 218, a: 255)
        withExtendedLifetime((body, bold, code)) {
            style.body_font = UnsafeRawPointer(Unmanaged.passUnretained(body).toOpaque())
            style.bold_font = UnsafeRawPointer(Unmanaged.passUnretained(bold).toOpaque())
            style.heading_font = UnsafeRawPointer(Unmanaged.passUnretained(bold).toOpaque())
            style.code_font = UnsafeRawPointer(Unmanaged.passUnretained(code).toOpaque())
            mdcore_set_style(ctx, &style)
        }

        let revisionBefore = mdcore_layout_revision(ctx)
        markdown.withCString { mdcore_set_markdown(ctx, $0, strlen($0)) }
        mdcore_resize(ctx, 420, 360, 2)
        XCTAssertEqual(layer.drawableSize, CGSize(width: 840, height: 720), "层的像素大小 = 视图大小 × 倍率")
        autoreleasepool { mdcore_draw(ctx, 0) }

        var top = 0.0, height = 0.0
        let revision = mdcore_page_area(ctx, &top, &height)
        XCTAssertGreaterThan(revision, revisionBefore, "画了一帧，排版版本往前走")
        XCTAssertGreaterThan(height, 150, "排出来的页面有高度：标题、段落、列表、表格、代码块")
        var length = 0
        let source = try XCTUnwrap(mdcore_source(ctx, &length))
        XCTAssertEqual(String(decoding: UnsafeRawBufferPointer(start: UnsafeRawPointer(source), count: length), as: UTF8.self), markdown)

        // 读回这一帧：背景透明，画了字的地方不透明。
        let texture = try XCTUnwrap(layer.drawables.last?.texture, "核心没有取画面")
        let device = try XCTUnwrap(layer.device)
        let rowBytes = texture.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        var inked = 0
        // 核心的命令在它自己的队列上，等它画完（最多 1 秒）。
        for _ in 0..<20 {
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
        let total = texture.width * texture.height
        XCTAssertGreaterThan(inked, 2_000, "画出了字")
        XCTAssertLessThan(inked, total / 2, "背景是透明的，不是整片涂满")
    }
}
