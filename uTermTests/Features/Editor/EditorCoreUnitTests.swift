import AppKit
import SwiftTreeSitter
import TreeSitterGo
import XCTest
@testable import uTerm

@MainActor
final class CodeHighlighterTests: XCTestCase {

    func test_unknownLanguage_returnsPlainText() {
        let s = CodeHighlighter.attributed(code: "foo bar", language: "no-such-lang")
        XCTAssertEqual(String(s.characters), "foo bar")
    }

    func test_nilLanguage_returnsPlainText() {
        let s = CodeHighlighter.attributed(code: "x = 1", language: nil)
        XCTAssertEqual(String(s.characters), "x = 1")
    }

    func test_knownLanguage_preservesText() {
        let code = "let x = 1"
        let s = CodeHighlighter.attributed(code: code, language: "swift")
        XCTAssertEqual(String(s.characters), code)
    }
    /// 启动后第一次用一门语言要编译它的高亮查询（Swift 的在主线程上约 0.7 秒，打开带 Swift 代码块的记录为此卡过）：
    /// 聊天代码块先问 `isReady`，没好就在后台 `warmUp`、先画不上色的。
    func test_warmUp_compilesTheQueryOffTheMainThread() async {
        XCTAssertTrue(CodeHighlighter.isReady(language: nil), "不上色的不用等")
        XCTAssertTrue(CodeHighlighter.isReady(language: "no-such-lang"))
        XCTAssertTrue(GrammarRegistry.isWarm("rust"), "没有 tree-sitter grammar 的走规则高亮，不用等")

        await CodeHighlighter.warmUp(language: "ini")
        XCTAssertTrue(GrammarRegistry.isWarm("ini"))
        XCTAssertTrue(CodeHighlighter.isReady(language: "ini"))
        await CodeHighlighter.warmUp(language: "ini")

        let plain = CodeHighlighter.plain("a = 1")
        XCTAssertEqual(String(plain.characters), "a = 1")
        XCTAssertEqual(NSAttributedString(plain).attribute(.font, at: 0, effectiveRange: nil) as? NSFont, CodeHighlighter.font,
                       "没上色时字体同上了色的：换过去大小不变")
    }
}

final class EditorHighlightWindowTests: XCTestCase {
    func testSmallDocumentUsesFullRange() {
        let range = EditorHighlightWindow.applicationRange(
            textLength: 1_000,
            visibleRange: NSRange(location: 500, length: 20)
        )
        XCTAssertEqual(range, NSRange(location: 0, length: 1_000))
    }

    func testLargeDocumentBoundsAttributeWritesAroundViewport() {
        let length = EditorHighlightWindow.fullDocumentThreshold * 4
        let visible = NSRange(location: length / 2, length: 2_000)
        let range = EditorHighlightWindow.applicationRange(
            textLength: length,
            visibleRange: visible
        )

        XCTAssertTrue(EditorHighlightWindow.contains(visible, in: range))
        XCTAssertLessThanOrEqual(
            range.length,
            visible.length + EditorHighlightWindow.prefetchLength * 2
        )
        XCTAssertLessThan(range.length, length)
    }

    func testUnknownViewportStillAvoidsFullLargeDocumentWrite() {
        let length = EditorHighlightWindow.fullDocumentThreshold * 4
        let range = EditorHighlightWindow.applicationRange(
            textLength: length,
            visibleRange: nil
        )
        XCTAssertEqual(range.location, 0)
        XCTAssertLessThan(range.length, length)
    }
}

final class IndentGuideOverlayTests: XCTestCase {
    func test_leadingIndentColumns_expandTabsToTabStops() {
        XCTAssertEqual(IndentGuideLayout.leadingIndentColumns(in: "    key", tabWidth: 4), [4])
        XCTAssertEqual(IndentGuideLayout.leadingIndentColumns(in: "        child", tabWidth: 4), [4, 8])
        XCTAssertEqual(IndentGuideLayout.leadingIndentColumns(in: "\t\tvalue", tabWidth: 4), [4, 8])
        XCTAssertEqual(IndentGuideLayout.leadingIndentColumns(in: "  \tvalue", tabWidth: 4), [4])
    }
}

final class SameWordEmphasisTests: XCTestCase {

    func test_singleChar_doesNotEmphasize() {
        XCTAssertNil(SameWordEmphasis.targetWord(in: "foo bar baz", selection: NSRange(location: 0, length: 1)))
    }

    func test_whitespaceSelection_doesNotEmphasize() {
        XCTAssertNil(SameWordEmphasis.targetWord(in: "foo  bar", selection: NSRange(location: 3, length: 2)))
    }

    func test_crossLineSelection_doesNotEmphasize() {
        XCTAssertNil(SameWordEmphasis.targetWord(in: "foo\nbar", selection: NSRange(location: 0, length: 5)))
    }

    func test_fullIdentifier_emphasizes() {
        XCTAssertEqual(SameWordEmphasis.targetWord(in: "foo bar foo", selection: NSRange(location: 0, length: 3)), "foo")
    }

    func test_findsAllOccurrences() {
        let ranges = SameWordEmphasis.matches(of: "foo", in: "foo bar foo baz foo")
        XCTAssertEqual(ranges.map { $0.location }, [0, 8, 16])
    }
}

/// C.Verify hello-world test: confirms SwiftTreeSitter + TreeSitterGo SPM packages
/// link correctly and can parse a trivial Go snippet.
final class TreeSitterHelloWorldTests: XCTestCase {

    func test_goGrammar_parsesSimpleDeclaration() {
        let lang = Language(language: tree_sitter_go())
        let parser = Parser()
        try? parser.setLanguage(lang)
        let tree = parser.parse("package main")
        XCTAssertNotNil(tree, "Expected a parse tree for 'package main'")
        XCTAssertEqual(tree?.rootNode?.nodeType, "source_file")
    }

    func test_goGrammar_parsesEmptyString() {
        let lang = Language(language: tree_sitter_go())
        let parser = Parser()
        try? parser.setLanguage(lang)
        let tree = parser.parse("")
        XCTAssertNotNil(tree)
    }
}
