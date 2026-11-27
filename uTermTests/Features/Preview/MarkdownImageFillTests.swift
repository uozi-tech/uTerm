import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 文档预览里按高度缩小的图（高过 `MarkdownImageLayout.maxPreviewHeight`）：图框要贴着缩小后的图，
/// 右边不能留一大块图片底色（2026-11-27 用户报：截图右侧多出灰色填充）。
@MainActor
final class MarkdownImageFillTests: XCTestCase {
    func testTallImageLeavesNoBackdropBesideIt() async throws {
        let png = Self.png(CGSize(width: 400, height: 1_000), .systemRed)
        let document = Document(parsing: "![tall](img/tall.png)")
        let loader: MarkdownImageLoader = { _ in png }

        let size = NSSize(width: 640, height: 700)
        let host = NSHostingView(rootView: ScrollView {
            MarkdownBlocks(document: document, style: .preview, imageLoader: loader)
                .padding(16)
        }
        .frame(width: size.width, height: size.height)
        .background(Color.white))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        window.appearance = NSAppearance(named: .aqua)
        defer { window.orderOut(nil) }

        // 等图解码、排好：中间那一行出现红色为止。
        var rep: NSBitmapImageRep?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let shot = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: shot)
            if Self.isRed(Self.color(shot, host: host, x: 40, y: 200)) {
                rep = shot
                break
            }
        }
        let shot = try XCTUnwrap(rep, "图没画出来")

        // 400×1000 限高 520 → 208 宽，图在 x 16…224。右边 40pt 处应是页面的白底，不是图片底色。
        let beside = Self.color(shot, host: host, x: 16 + 208 + 40, y: 200)
        XCTAssertTrue(Self.isWhite(beside), "图右侧出现了填充色：\(beside)")
        let farRight = Self.color(shot, host: host, x: 16 + 400 - 8, y: 200)
        XCTAssertTrue(Self.isWhite(farRight), "图右侧出现了填充色：\(farRight)")
    }

    private static func png(_ size: CGSize, _ color: NSColor) -> Data {
        let image = NSImage(size: size, flipped: false) { rect in
            color.setFill(); rect.fill(); return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.representation(using: .png, properties: [:])!
    }

    private static func color(_ rep: NSBitmapImageRep, host: NSView, x: CGFloat, y: CGFloat) -> NSColor {
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let c = rep.colorAt(x: Int(x * scale), y: Int(y * scale)) ?? .clear
        return c.usingColorSpace(.sRGB) ?? c
    }

    private static func isRed(_ c: NSColor) -> Bool {
        c.redComponent > 0.8 && c.greenComponent < 0.4 && c.blueComponent < 0.4
    }

    private static func isWhite(_ c: NSColor) -> Bool {
        c.redComponent > 0.98 && c.greenComponent > 0.98 && c.blueComponent > 0.98
    }
}
