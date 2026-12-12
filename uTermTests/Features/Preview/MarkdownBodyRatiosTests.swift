import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 记录的版式按 markdown-core 的「正文字号倍数」推导（2026-12-12 用户定：和以后的 Metal 渲染对齐）。
/// 钉住比例本身、记录（正文 14、行高 21）推出来的数，和这些数确实进了排版。
@MainActor
final class MarkdownBodyRatiosTests: XCTestCase {
    /// 比例照 markdown-core（`src/base/base.odin` 的 `metrics`、`src/layout/layout.odin` 的常量）。改了要和那边一起改。
    func test_ratios_follow_markdown_core() {
        typealias R = MarkdownBodyRatios
        XCTAssertEqual(R.paragraph, 0.8)
        XCTAssertEqual(R.listItem, 0.2)
        XCTAssertEqual(R.listIndent, 1.6)
        XCTAssertEqual(R.quoteIndent, 1.5)
        XCTAssertEqual(R.largeBlock, 1.6)
        XCTAssertEqual(R.codeSize, 0.9)
        XCTAssertEqual(R.codeLineHeight, 1.3)
        XCTAssertEqual(R.cellPaddingX, 0.75)
        XCTAssertEqual(R.cellPaddingY, 0.5)
        XCTAssertEqual(R.codePadding, 16)
        XCTAssertEqual(R.codeRadius, 16)
    }

    /// 记录：正文 14、行距 4（行高 21）。markdown-core 的空量在行框之间，这里量在字的行高之间，两段文字之间多一份行距。
    func test_transcript_spacing_is_derived_from_the_body_size() throws {
        let style = MarkdownStyle.transcript
        XCTAssertEqual(MarkdownStyle.transcriptBodySize, 14)
        XCTAssertEqual(style.lineSpacing, 4)
        XCTAssertEqual(style.blockSpacing, 14 * 0.8 + 4, accuracy: 0.001)
        XCTAssertEqual(style.listItemSpacing, 14 * 0.2 + 4, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(style.listIndent), 14 * 1.6, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(style.quoteIndent), 14 * 1.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(style.tableSpacing), 14 * 1.6 + 2, accuracy: 0.001)
        XCTAssertEqual(style.tableCellPadding.vertical, 7, accuracy: 0.001)
        XCTAssertEqual(style.tableCellPadding.horizontal, 10.5, accuracy: 0.001)
        // 标题上面：正文 × 0.6 + 标题 × 0.5 + 半份行距，减去段距；大标题按 h2（17.5），小标题按 h3（16）。
        XCTAssertEqual(style.headingTopSpacing.major, (8.4 + 8.75 + 2 - 15.2).rounded())
        XCTAssertEqual(style.headingTopSpacing.minor, (8.4 + 8 + 2 - 15.2).rounded())
        let code = try XCTUnwrap(style.codeBlock)
        XCTAssertEqual(code, MarkdownStyle.CodeBlockMetrics(fontSize: 14 * 0.9, lineHeight: 1.3, padding: 16, cornerRadius: 16))
        XCTAssertEqual(style.cornerRadius, 16, "表格、图片和代码块一样圆")

        let resolved = MarkdownTextKitStyle(style, environment: EnvironmentValues())
        XCTAssertEqual(resolved.inlineCodeFont.pointSize, 14 * 0.9, accuracy: 0.01, "行内代码是正文的 0.9")
        XCTAssertTrue(resolved.inlineCodeFont.isFixedPitch)
        let table = try XCTUnwrap(resolved.table)
        XCTAssertEqual(table.headerPadding, 7)
        XCTAssertEqual(table.cellPadding, 7)
        XCTAssertEqual(table.gutter, 21, "列间是两份左右内边距")
    }

    /// 侧栏对话不跟着变：它流式时每批长高的量要小于贴底跟随的容差（见 `MarkdownStyle.chat`）。
    func test_side_chat_keeps_its_own_spacing() {
        let chat = MarkdownStyle.chat
        XCTAssertNil(chat.listIndent)
        XCTAssertNil(chat.quoteIndent)
        XCTAssertNil(chat.tableSpacing)
        XCTAssertNil(chat.codeBlock)
        XCTAssertEqual(chat.blockSpacing, 8)
        XCTAssertEqual(chat.listItemSpacing, 4)
    }

    /// 控制台：正文 14、行距 6.5，同样的比例按自己的行距推导。
    func test_console_derives_with_its_own_line_spacing() {
        let console = MarkdownStyle.console
        XCTAssertEqual(console.lineSpacing, 6.5)
        XCTAssertEqual(console.blockSpacing, ConsoleMarkdown.fontSize * 0.8 + 6.5, accuracy: 0.001)
        XCTAssertEqual(console.listItemSpacing, ConsoleMarkdown.fontSize * 0.2 + 6.5, accuracy: 0.001)
        XCTAssertEqual(console.headingSizes, [22, 19, 17, 15, 14, 14])
    }

    /// 排进文本视图：引用缩进、表格上面的空都按样式来。
    func test_quote_indent_and_table_gap_reach_the_text() throws {
        let style = MarkdownTextKitStyle(.transcript, environment: EnvironmentValues())
        let text = MarkdownAttributedBuilder.build(
            Array(Document(parsing: "> 引用里的话\n\n前面一段\n\n| a | b |\n|---|---|\n| 1 | 2 |").blockChildren), style: style).text
        func paragraph(_ needle: String) throws -> NSParagraphStyle {
            let location = (text.string as NSString).range(of: needle).location
            return try XCTUnwrap(text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)
        }
        XCTAssertEqual(try paragraph("引用里的话").headIndent, 14 * 1.5, accuracy: 0.01)
        let header = try XCTUnwrap(try paragraph("a").textBlocks.first)
        XCTAssertEqual(header.width(for: .padding, edge: .minY),
                       7 + (MarkdownStyle.transcript.tableSpacing! - MarkdownStyle.transcript.lineSpacing).rounded(),
                       accuracy: 0.01, "表头的上内边距里带着表格上面的空")
    }

    /// 代码块的行高是字号的 1.3 倍。
    func test_code_block_line_height() {
        let size: CGFloat = 12.6
        let natural = NSLayoutManager().defaultLineHeight(for: CodeHighlighter.font(size: size))
        XCTAssertEqual(natural + ChatCodeBody.lineSpacing(size: size, lineHeight: 1.3), size * 1.3, accuracy: 0.01)
        XCTAssertEqual(CodeHighlighter.font(size: 12), CodeHighlighter.font, "侧栏对话的字号用原来那个字体")
    }
}
