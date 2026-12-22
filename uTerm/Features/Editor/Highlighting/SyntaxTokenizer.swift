import Foundation
import Synchronization
import SwiftTreeSitter

/// 一次性把一段代码切成上色的 token（两端共用）：注册了 tree-sitter grammar 的语言走 tree-sitter，
/// 其余认得的语言走规则高亮（`PatternHighlightRules`）。不增量；编辑器的增量高亮在 Mac 的 `TreeSitterHighlighter`。
///
/// 不在主线程也能调：grammar、查询、规则都按语言缓存且加了锁，解析器每次新建。
nonisolated enum SyntaxTokenizer {
    private static let patternRules = Mutex<[String: [PatternHighlightRules.Rule]]>([:])

    /// `language` 是 grammar id（`LanguageDetector` 给的那套名字）；空串不上色。
    static func tokens(in code: String, language: String) -> [SyntaxHighlightToken] {
        guard !language.isEmpty, !code.isEmpty else { return [] }
        if let entry = GrammarRegistry.entry(for: language),
           let query = GrammarRegistry.query(for: language) {
            return treeSitterTokens(in: code, language: entry.language, query: query)
        }
        let rules = patternRules.withLock { cache in
            if let cached = cache[language] { return cached }
            let made = PatternHighlightRules.make(language: language)
            cache[language] = made
            return made
        }
        return PatternHighlightRules.tokens(in: code, rules: rules)
    }

    private static func treeSitterTokens(in code: String, language: Language, query: Query) -> [SyntaxHighlightToken] {
        let parser = Parser()
        guard (try? parser.setLanguage(language)) != nil,
              let tree = parser.parse(code), let root = tree.rootNode else { return [] }
        let matches = query.execute(node: root, in: tree).resolve(with: .init(string: code))
        return tokens(from: matches, length: (code as NSString).length)
    }

    /// 查询结果 → token，按「后来的盖住前面的」的上色顺序排好（编辑器也用它）。
    ///
    /// - 匹配要先 `resolve(with:)`：按原文求值查询里的谓词（`#match?`、`#eq?`）。不求值的话带谓词的模式对所有
    ///   节点都成立，比如上游 Python 查询里「全大写的标识符是常量」会把每个标识符都染成常量。
    /// - 排序用 SwiftTreeSitter 的 `QueryCapture` 顺序：浅的节点在前，同一个节点上名字更具体、模式更靠后的在后。
    ///   上游查询把泛泛的 `(identifier) @variable` 写在最前面，靠后面更具体的模式盖掉它；照游标吐出来的顺序上色的话，
    ///   函数名会被 `variable` 盖回去。
    static func tokens(from matches: some Sequence<QueryMatch>, length: Int) -> [SyntaxHighlightToken] {
        matches.flatMap(\.captures).sorted().compactMap { capture in
            let range = capture.node.range
            guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= length else { return nil }
            return SyntaxHighlightToken(range: range, captureName: capture.name ?? "")
        }
    }
}

/// 把会互相重叠的 token 摊平成互不重叠、按位置排好的着色段：后面的 token 盖住前面的（同 Mac 编辑器上色的顺序）。
/// 没被任何 token 盖到的文字不出段。iOS 用它一段一段拼 `AttributedString`（按 `NSRange` 逐个设属性是 O(n²)），
/// Mac 编辑器用它只给可视区附近、颜色变了的文字换色（`EditorHighlightWindow`）。
nonisolated enum SyntaxHighlightRuns {
    struct Run: Equatable, Sendable {
        let range: NSRange
        let role: SyntaxColorRole
    }

    static func runs(_ tokens: [SyntaxHighlightToken], length: Int) -> [Run] {
        guard length > 0, !tokens.isEmpty else { return [] }
        // 0 = 没上色，否则是 role.rawValue + 1。
        var roles = [UInt8](repeating: 0, count: length)
        // 一门语言的 capture 名只有几十个，token 有几万个：认角色要比好多次字符串，记下来。
        var known: [String: UInt8] = [:]
        for token in tokens {
            let start = max(0, token.range.location)
            let end = min(length, NSMaxRange(token.range))
            guard start < end else { continue }
            let value = known[token.captureName] ?? SyntaxColorRole.role(for: token.captureName).rawValue + 1
            known[token.captureName] = value
            for i in start..<end { roles[i] = value }
        }
        var runs: [Run] = []
        var i = 0
        while i < length {
            let value = roles[i]
            var j = i + 1
            while j < length, roles[j] == value { j += 1 }
            if value != 0, let role = SyntaxColorRole(rawValue: value - 1) {
                runs.append(Run(range: NSRange(location: i, length: j - i), role: role))
            }
            i = j
        }
        return runs
    }
}
