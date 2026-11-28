import SwiftUI
import XCTest
@testable import uTerm

/// Markdown 正文里的链接悬停换手形光标（用户报的：控制台聊天里的网址悬停还是箭头）。光标本身要真鼠标才看得到，这里钉住
/// 它依赖的两件事：链接那几段被标出来，画的时候记下的位置正好是链接那一截（不是整段）。
@MainActor
final class MarkdownLinkPointerTests: XCTestCase {
    private func paragraph() -> AttributedString {
        var link = AttributedString("https://github.com/0xJacky/nginx-ui")
        link.link = URL(string: "https://github.com/0xJacky/nginx-ui")
        return AttributedString("两个 advisory 都贴了评论：") + link + AttributedString(" 之后再看")
    }

    func test_only_paragraphs_with_links_are_tracked() {
        XCTAssertTrue(MarkdownLinkText.hasLinks(paragraph()))
        XCTAssertFalse(MarkdownLinkText.hasLinks(AttributedString("没有链接的一段")))
    }

    func test_renderer_records_where_the_link_is_drawn() throws {
        let box = MarkdownLinkRects()
        let view = MarkdownLinkText.text(paragraph())
            .font(.system(size: 14))
            .fixedSize()
            .textRenderer(MarkdownLinkRenderer(box: box))
        let renderer = ImageRenderer(content: view)
        let image = try XCTUnwrap(renderer.nsImage)
        let width = image.size.width

        XCTAssertFalse(box.rects.isEmpty, "画的时候记下了链接的位置")
        let link = box.rects.reduce(CGRect.null) { $0.union($1) }
        XCTAssertGreaterThan(link.minX, 40, "前面那段中文不算链接")
        XCTAssertLessThan(link.maxX, width - 20, "后面那段也不算")
        XCTAssertTrue(box.contains(CGPoint(x: link.midX, y: link.midY)))
        XCTAssertFalse(box.contains(CGPoint(x: 5, y: link.midY)), "悬停在前面的字上：不换光标")
    }
}

extension MarkdownLinkPointerTests {
    /// 拼出来的 `Text` 排的就是原文（插值的键不进文案目录、不被翻译）。
    func test_composed_text_reads_as_the_original() throws {
        let box = MarkdownLinkRects()
        let plain = ImageRenderer(content: Text(paragraph()).font(.system(size: 14)).fixedSize())
        let marked = ImageRenderer(content: MarkdownLinkText.text(paragraph()).font(.system(size: 14)).fixedSize()
            .textRenderer(MarkdownLinkRenderer(box: box)))
        let a = try XCTUnwrap(plain.nsImage), b = try XCTUnwrap(marked.nsImage)
        XCTAssertEqual(a.size.width, b.size.width, accuracy: 0.5, "和一整段 Text 排得一样宽")
        XCTAssertEqual(a.size.height, b.size.height, accuracy: 0.5)
    }
}
