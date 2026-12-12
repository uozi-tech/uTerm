import XCTest
import AppKit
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
