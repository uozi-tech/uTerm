import Foundation

/// 没有 tree-sitter grammar 的语言用的正则规则。按顺序上色，后面的规则盖住前面的。
nonisolated enum PatternHighlightRules {
    /// `group` 是要上色的捕获组，0 = 整个匹配。ICU 不支持 `\K` 和变长的后顾断言，
    /// 只想染匹配里的一段时用捕获组。只读着用（`NSRegularExpression` 做匹配是线程安全的），可以跨线程。
    struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let captureName: String
        let group: Int
    }

    static func make(language: String) -> [Rule] {
        let patterns = language == "dotenv" ? dotenvPatterns : genericPatterns(language: language)
        return patterns.compactMap { pattern, captureName, group in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return Rule(regex: regex, captureName: captureName, group: group)
        }
    }

    static func tokens(in text: String, rules: [Rule]) -> [SyntaxHighlightToken] {
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        return rules.flatMap { rule in
            rule.regex.matches(in: text, range: fullRange).compactMap { match in
                let range = match.range(at: rule.group)
                guard range.location != NSNotFound, range.length > 0 else { return nil }
                return SyntaxHighlightToken(range: range, captureName: rule.captureName)
            }
        }
    }

    /// `KEY=value` 一行一条。通用规则不能用：值里的 URL 有 `//`、连接串里有 `;`，
    /// 会被当成注释染掉后半行；`#` 只在行首或空白之后才是注释。
    private static let dotenvPatterns: [(String, String, Int)] = [
        // 行尾注释：空白之后的 `#`。引号里的 `#` 先被染上，下面的字符串规则再盖回去。
        (#"(?m)(?<=[ \t])#.*$"#, "comment", 0),
        // 整个值是数字 / 布尔时才上色，`v1.2.3`、`abc123` 这类不动
        (#"(?m)=[ \t]*(-?\d+(?:\.\d+)?)(?=[ \t]*(?:#.*)?$)"#, "number", 1),
        (#"(?m)=[ \t]*(true|false|TRUE|FALSE|True|False)(?=[ \t]*(?:#.*)?$)"#, "boolean", 1),
        (#""(?:\\.|[^"\\\n])*"|'[^'\n]*'|`[^`\n]*`"#, "string", 0),
        (#"\$\{[^}\n]*\}|\$[A-Za-z_][A-Za-z0-9_]*"#, "constant", 0),
        (#"(?m)^[ \t]*(export)[ \t]+[A-Za-z_]"#, "keyword", 1),
        (#"(?m)^[ \t]*(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_.\-]*)[ \t]*="#, "property", 1),
        (#"(?m)^[ \t]*#.*$"#, "comment", 0),
    ]

    private static func genericPatterns(language: String) -> [(String, String, Int)] {
        var rules: [(String, String, Int)] = [
            (#"\b\d+(?:\.\d+)?\b"#, "number", 0),
            (#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, "string", 0)
        ]

        let keywords = keywordPattern(for: language)
        if !keywords.isEmpty {
            rules.insert((keywords, "keyword", 0), at: 0)
        }
        rules.append((#"(?m)(#|//|;).*$"#, "comment", 0))
        return rules
    }

    private static func keywordPattern(for language: String) -> String {
        let common = [
            "if", "else", "for", "while", "do", "return", "switch", "case",
            "default", "break", "continue", "true", "false", "null", "nil"
        ]
        let languageKeywords: [String]
        switch language {
        case "nginx":
            languageKeywords = [
                "server", "location", "listen", "root", "index", "proxy_pass",
                "upstream", "include", "rewrite", "return", "ssl", "http"
            ]
        case "dockerfile":
            languageKeywords = [
                "FROM", "RUN", "COPY", "ADD", "CMD", "ENTRYPOINT", "ENV", "ARG",
                "WORKDIR", "EXPOSE", "USER", "VOLUME", "LABEL", "ONBUILD"
            ]
        case "makefile":
            languageKeywords = [
                "include", "define", "endef", "override", "export", "unexport",
                "private", "vpath", "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif"
            ]
        default:
            languageKeywords = common
        }

        let words = Array(Set(common + languageKeywords)).sorted()
        guard !words.isEmpty else { return "" }
        let alternation = words.map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        return #"(?<![A-Za-z0-9_])("# + alternation + #")(?![A-Za-z0-9_])"#
    }
}
