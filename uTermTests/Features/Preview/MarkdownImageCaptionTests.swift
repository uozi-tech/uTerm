import XCTest
@testable import uTerm

final class MarkdownImageCaptionTests: XCTestCase {
    func testStandaloneMarkdownImageDoesNotRenderAltTextCaption() throws {
        // 图片视图两端各一份（Mac 在 MarkdownBlocks+Mac.swift，iOS 在 MAgentMarkdown.swift），共用的渲染内核在 MarkdownBlocks.swift。
        for path in ["uTerm/Features/Preview/Views/Markdown/MarkdownBlocks.swift",
                     "uTerm/Features/Preview/Views/Markdown/MarkdownBlocks+Mac.swift"] {
            let source = try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(
                source.contains("Text(altText)") || source.contains("Text(image.plainText)"),
                "Standalone markdown images should not render their alt text as a visible caption (\(path)).")
        }
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
