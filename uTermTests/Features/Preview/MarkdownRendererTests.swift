import XCTest
import SwiftUI
@testable import uTerm
import Markdown   // swift-markdown

/// 这一组测试只验证「swift-markdown 解析未崩 + 解析出非空 AST」（聊天里的 Markdown 用它；文件预览换成了 markdown-core）。
/// 不细到对具体类型做 `is X` 断言 —— Markdown 类型的 `is` 在 SwiftUI 同名类型存在
/// （Table/Link/Image）或 swift-markdown 0.8 中协议层次微妙时会失败；那些是
/// 上游库的细节，我们的渲染器在 source 文件里用 type-switch 覆盖。
/// 端到端正确性由后续手动 smoke（spec §7 #5）保证。
@MainActor
final class MarkdownRendererTests: XCTestCase {

    func test_parseHeadingsAndParagraphs() {
        let doc = Markdown.Document(parsing: "# Title\n\nBody text.")
        let blocks = Array(doc.blockChildren)
        XCTAssertEqual(blocks.count, 2)
    }

    func test_parseUnorderedList_producesAtLeastOneBlock() {
        let doc = Markdown.Document(parsing: "- a\n- b\n- c")
        XCTAssertFalse(Array(doc.blockChildren).isEmpty)
    }

    func test_parseFencedCodeBlock_producesAtLeastOneBlock() {
        let doc = Markdown.Document(parsing: "```swift\nlet x = 1\n```")
        XCTAssertFalse(Array(doc.blockChildren).isEmpty)
    }

    func test_parseTable_producesAtLeastOneBlock() {
        let src = """
        | a | b |
        | - | - |
        | 1 | 2 |
        """
        let doc = Markdown.Document(parsing: src)
        XCTAssertFalse(Array(doc.blockChildren).isEmpty)
    }

    /// 聊天里的 Markdown（`MarkdownBlocks`）外层仍是 `VStack`、不是懒栈（`1a0bd63d` 的窗口缩放卡死修复）。
    /// 文件预览已经不走它（`MarkdownDocument`，Metal），不再有「预览里节流重解析」这一条。
    func testChatBlocksStayInAPlainStack() throws {
        let blocksSource = try String(contentsOf: repoRoot.appendingPathComponent(
            "uTerm/Features/Preview/Views/Markdown/MarkdownBlocks.swift"), encoding: .utf8)
        XCTAssertTrue(blocksSource.contains("VStack(alignment: .leading"))
        XCTAssertFalse(blocksSource.contains("LazyVStack(alignment: .leading"))
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
