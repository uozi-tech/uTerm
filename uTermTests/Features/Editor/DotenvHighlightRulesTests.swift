import XCTest
@testable import uTerm

/// `.env` 文件的规则高亮：键、注释、字符串、变量引用各自上色，值里的 URL / 分号不被当注释。
final class DotenvHighlightRulesTests: XCTestCase {

    /// 每个字符最后落到的 capture（规则按顺序应用、后面的盖住前面的，和编辑器上色一致）。
    private func captures(_ text: String) -> [String?] {
        let rules = PatternHighlightRules.make(language: "dotenv")
        var result = [String?](repeating: nil, count: (text as NSString).length)
        for token in PatternHighlightRules.tokens(in: text, rules: rules) {
            for i in token.range.location..<NSMaxRange(token.range) {
                result[i] = token.captureName
            }
        }
        return result
    }

    /// `text` 里第一次出现的 `piece` 上每个字符的 capture，全一样就返回它，否则 nil。
    private func capture(of piece: String, in text: String, occurrence: Int = 0) -> String?? {
        let ns = text as NSString
        var search = NSRange(location: 0, length: ns.length)
        var range = NSRange(location: NSNotFound, length: 0)
        for _ in 0...occurrence {
            range = ns.range(of: piece, range: search)
            guard range.location != NSNotFound else { return nil }
            search = NSRange(location: NSMaxRange(range), length: ns.length - NSMaxRange(range))
        }
        let all = captures(text)[range.location..<NSMaxRange(range)]
        guard let first = all.first, all.allSatisfy({ $0 == first }) else { return nil }
        return .some(first)
    }

    func test_allRulesCompile() {
        XCTAssertEqual(PatternHighlightRules.make(language: "dotenv").count, 8)
    }

    func test_keysAndExport() {
        let text = "DATABASE_URL=postgres://u@h:5432/db\nexport API_KEY=abc\n  LOG.LEVEL = info\n"
        XCTAssertEqual(capture(of: "DATABASE_URL", in: text), "property")
        XCTAssertEqual(capture(of: "export", in: text), "keyword")
        XCTAssertEqual(capture(of: "API_KEY", in: text), "property")
        XCTAssertEqual(capture(of: "LOG.LEVEL", in: text), "property")
        // 未加引号的值保持默认色：URL 里的 `//` 不是注释
        XCTAssertEqual(capture(of: "postgres://u@h:5432/db", in: text), .some(nil))
        XCTAssertEqual(capture(of: "abc", in: text), .some(nil))
    }

    func test_comments() {
        let text = "# full line\nA=1 # trailing\nB=pa#ss\nC=\"x # y\" # real\n"
        XCTAssertEqual(capture(of: "# full line", in: text), "comment")
        XCTAssertEqual(capture(of: "# trailing", in: text), "comment")
        // 紧挨着值的 `#` 是值的一部分
        XCTAssertEqual(capture(of: "pa#ss", in: text), .some(nil))
        // 引号里的 `#` 是字符串，引号后面的才是注释
        XCTAssertEqual(capture(of: "\"x # y\"", in: text), "string")
        XCTAssertEqual(capture(of: "# real", in: text), "comment")
        // 注释里像 KEY= 的东西不上键的颜色
        XCTAssertEqual(capture(of: "# OLD=1", in: "# OLD=1\n"), "comment")
    }

    func test_valuesAndInterpolation() {
        let text = "PORT=8080\nDEBUG=true\nVERSION=v1.2.3\nNAME='single $X'\nURL=\"http://${HOST}:$PORT\"\nCONN=host=a;port=b\n"
        XCTAssertEqual(capture(of: "8080", in: text), "number")
        XCTAssertEqual(capture(of: "true", in: text), "boolean")
        XCTAssertEqual(capture(of: "v1.2.3", in: text), .some(nil))
        XCTAssertEqual(capture(of: "'single", in: text), "string")
        XCTAssertEqual(capture(of: "${HOST}", in: text), "constant")
        XCTAssertEqual(capture(of: "$PORT", in: text), "constant")
        XCTAssertEqual(capture(of: "\"http://", in: text), "string")
        // 值里的 `;` 不是注释
        XCTAssertEqual(capture(of: ";port=b", in: text), .some(nil))
    }
}
