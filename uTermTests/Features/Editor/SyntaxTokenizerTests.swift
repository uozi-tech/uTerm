import XCTest
@testable import uTerm

/// 两端共用的一次性高亮：tree-sitter / 规则的选择、围栏语言名、摊平成不重叠的着色段。
final class SyntaxTokenizerTests: XCTestCase {

    private func roles(_ code: String, _ language: String) -> [String: SyntaxColorRole] {
        let ns = code as NSString
        var result: [String: SyntaxColorRole] = [:]
        for run in SyntaxHighlightRuns.runs(SyntaxTokenizer.tokens(in: code, language: language), length: ns.length) {
            // 有的 grammar 把键后面的空格也算进节点（INI 的 `setting_name` 是 `"port "`），按去掉首尾空白的文字记。
            result[ns.substring(with: run.range).trimmingCharacters(in: .whitespaces)] = run.role
        }
        return result
    }

    func test_treeSitterLanguage() {
        let r = roles("def main():\n    return 1  # done\n", "python")
        XCTAssertEqual(r["def"], .keyword, "内置的兜底查询过去编译不过（True / None 是节点不是关键字），.py 一直没上色")
        XCTAssertEqual(r["main"], .function, "函数名上色说明用的是 vendor 里上游的查询")
        XCTAssertEqual(r["return"], .keyword)
        XCTAssertEqual(r["1"], .number)
        XCTAssertEqual(r["# done"], .comment)
    }

    func test_javascriptUsesUpstreamQuery() {
        let r = roles("function greet() { return this.x ?? null }\n", "javascript")
        XCTAssertEqual(r["greet"], .function)
        XCTAssertEqual(r["return"], .keyword)
    }

    /// TOML / INI 的 grammar 一直链着却没注册，过去走的是规则高亮。
    func test_tomlAndIniUseTreeSitter() {
        XCTAssertNotNil(GrammarRegistry.entry(for: "toml"))
        XCTAssertNotNil(GrammarRegistry.entry(for: "ini"))
        XCTAssertEqual(roles("[server]\nport = 8080\n", "toml")["port"], .variable)
        XCTAssertEqual(roles("[server]\nport = 8080\n", "ini")["port"], .variable)
    }

    func test_ruleFallbackForLanguagesWithoutGrammar() {
        XCTAssertNil(GrammarRegistry.entry(for: "dotenv"))
        let r = roles("API_KEY=abc # note\n", "dotenv")
        XCTAssertEqual(r["API_KEY"], .variable)
        XCTAssertEqual(r["# note"], .comment)
        XCTAssertTrue(SyntaxTokenizer.tokens(in: "x", language: "").isEmpty)
    }

    func test_fenceTags() {
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "py"), "python")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "Python"), "python")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "shell"), "bash")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "ts"), "typescript")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "yml"), "yaml")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "env"), "dotenv")
        XCTAssertEqual(LanguageDetector.language(forFenceTag: "dockerfile"), "dockerfile")
        XCTAssertNil(LanguageDetector.language(forFenceTag: "text"))
        XCTAssertNil(LanguageDetector.language(forFenceTag: "console"))
        XCTAssertNil(LanguageDetector.language(forFenceTag: nil))
        XCTAssertNil(LanguageDetector.language(forFenceTag: " "))
    }

    func test_runsLaterTokenWinsAndDoNotOverlap() {
        let tokens = [
            SyntaxHighlightToken(range: NSRange(location: 0, length: 10), captureName: "string"),
            SyntaxHighlightToken(range: NSRange(location: 3, length: 2), captureName: "string.escape"),
            SyntaxHighlightToken(range: NSRange(location: 8, length: 5), captureName: "comment"),
        ]
        XCTAssertEqual(SyntaxHighlightRuns.runs(tokens, length: 12), [
            .init(range: NSRange(location: 0, length: 3), role: .string),
            .init(range: NSRange(location: 3, length: 2), role: .stringEscape),
            .init(range: NSRange(location: 5, length: 3), role: .string),
            .init(range: NSRange(location: 8, length: 4), role: .comment),   // 超出长度的部分截掉
        ])
        XCTAssertEqual(SyntaxHighlightRuns.runs([], length: 5), [])
    }

    /// 后台线程上高亮（iOS 文件预览就是这样）：并发调用结果一致、不崩。
    func test_concurrentTokenizing() async {
        let code = "func main() { return 1 }"
        let expected = SyntaxTokenizer.tokens(in: code, language: "go")
        XCTAssertFalse(expected.isEmpty)
        await withTaskGroup(of: [SyntaxHighlightToken].self) { group in
            for _ in 0..<16 { group.addTask { SyntaxTokenizer.tokens(in: code, language: "go") } }
            for await tokens in group { XCTAssertEqual(tokens, expected) }
        }
    }

    func test_captureRoles() {
        XCTAssertEqual(SyntaxColorRole.role(for: "keyword.function"), .keyword)
        XCTAssertEqual(SyntaxColorRole.role(for: "string.escape"), .stringEscape)
        XCTAssertEqual(SyntaxColorRole.role(for: "property"), .variable)
        XCTAssertEqual(SyntaxColorRole.role(for: "tag.name"), .storageType)
        XCTAssertEqual(SyntaxColorRole.role(for: "embedded"), .other)
    }
}
