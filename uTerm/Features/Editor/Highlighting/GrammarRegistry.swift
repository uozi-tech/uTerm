// uTerm/Editor/Highlighting/GrammarRegistry.swift
import Foundation
import Synchronization
import SwiftTreeSitter
import TreeSitterGo
import TreeSitterTypeScript
import TreeSitterJSON
import TreeSitterBash
import TreeSitterMarkdown
import TreeSitterSwift
import TreeSitterPython
import TreeSitterJavaScript
import TreeSitterYAML
import TreeSitterTOML
import TreeSitterINI

/// language id（如 "go" / "swift"）→ 已注册 grammar 句柄。
///
/// 全部 11 门（两端共用）：
/// - 外部 SPM：swift（alex-pinkus/with-generated-files 分支）/ go / typescript /
///   json / bash / markdown
/// - 内部 vendor（`vendor/tree-sitter-grammars/`）：python / javascript / yaml / toml / ini
///   —— 因上游 Package.swift 用 `FileManager.fileExists` 条件加 scanner.c
///   在 SPM manifest eval 不可靠，vendor 化后自写硬编码 sources 一次性绕开。
///
/// 高亮查询用不起来的语言（bundle 里没有 .scm、内置的也编译不过）当作没有 grammar：
/// 交给规则高亮，不让编辑器挂一个什么都不染的 tree-sitter。
nonisolated enum GrammarRegistry {

    struct Entry: Sendable {
        let language: Language
        let highlightsQueryText: String
    }

    /// 每门语言只建一次：`makeEntry` 要从 bundle 读 .scm、编译查询、再拿样例解析校验，
    /// 聊天代码块每次求 body 都会来问（Agent 流式时曾占主线程 5%）。未注册的语言记成 nil。
    /// iOS 的文件预览在后台线程上高亮，所以加锁。
    private static let entries = Mutex<[String: Entry?]>([:])
    private static let queries = Mutex<[String: Query]>([:])

    static func entry(for language: String) -> Entry? {
        entries.withLock { cache in
            if let cached = cache[language] { return cached }
            let made = makeEntry(for: language)
            cache[language] = made
            return made
        }
    }

    /// 编译好的高亮查询（按语言缓存）。没有 grammar 的语言返回 nil。
    static func query(for language: String) -> Query? {
        guard let entry = entry(for: language) else { return nil }
        return queries.withLock { cache in
            if let cached = cache[language] { return cached }
            guard let data = entry.highlightsQueryText.data(using: .utf8),
                  let query = try? Query(language: entry.language, data: data) else { return nil }
            cache[language] = query
            return query
        }
    }

    /// 现在给这门语言高亮不用等：它的查询已经编译好，或者它用不上 tree-sitter（没有 grammar、查询用不起来，走规则高亮）。
    ///
    /// 第一次用一门语言要编译它的高亮查询，在调用的线程上：Swift 的约 0.7 秒、别的二三十毫秒（调试构建的读数）。
    /// 在主线程的 body 里高亮的（`CodeHighlighter`），靠这个判断要不要先画不上色的、放到后台编译（`CodeHighlighter.warmUp`）。
    /// 不等锁：别的线程正在编译（拿着锁）也算没好。
    static func isWarm(_ language: String) -> Bool {
        guard grammar(for: language) != nil else { return true }
        let unusable: Bool? = entries.withLockIfAvailable { cache in
            if case .some(.none) = cache[language] { return true }
            return false
        }
        if unusable == true { return true }
        return queries.withLockIfAvailable { $0[language] != nil } ?? false
    }

    private static func makeEntry(for language: String) -> Entry? {
        guard let grammar = grammar(for: language) else { return nil }
        let query = loadQuery(named: language, language: grammar)
        guard !query.isEmpty else { return nil }
        return Entry(language: grammar, highlightsQueryText: query)
    }

    private static func grammar(for language: String) -> Language? {
        switch language {
        case "swift":
            return Language(language: tree_sitter_swift())
        case "go":
            return Language(language: tree_sitter_go())

        case "typescript":
            return Language(language: tree_sitter_typescript())
        case "json":
            return Language(language: tree_sitter_json())
        case "bash":
            return Language(language: tree_sitter_bash())
        case "markdown":
            return Language(language: tree_sitter_markdown())
        case "python":
            return Language(language: tree_sitter_python())
        case "javascript":
            return Language(language: tree_sitter_javascript())
        case "yaml":
            return Language(language: tree_sitter_yaml())
        case "toml":
            return Language(language: tree_sitter_toml())
        case "ini":
            return Language(language: tree_sitter_ini())
        default:
            return nil
        }
    }

    /// 加载 highlights query 文本。优先用 grammar 包自带的 highlights.scm；
    /// 找不到走内置 fallback（仅 keyword/string/number/comment 四色）。
    private static func loadQuery(named language: String, language grammar: Language) -> String {
        // Grammar SPM packages ship queries as bundle resources.
        // The bundle resource path depends on SPM layout; try common patterns.
        let baseBundleName = bundleBaseNames[language] ?? "TreeSitter\(language.capitalized)"
        let bundleNames = [
            "\(baseBundleName)_\(baseBundleName)",
            // `vendor/tree-sitter-grammars` 里的几套：包名 + target 名
            "uTermVendoredGrammars_\(baseBundleName)",
            baseBundleName
        ]
        for bundleName in bundleNames {
            if let bundleURL = Bundle.main.url(forResource: bundleName, withExtension: "bundle"),
               let bundle = Bundle(url: bundleURL),
               let url = bundle.url(forResource: "highlights", withExtension: "scm", subdirectory: "queries"),
               let text = try? String(contentsOf: url, encoding: .utf8),
               canUseQuery(text, language: grammar, sample: sampleSnippets[language] ?? "") {
                return text
            }
        }
        if let fallback = fallbackQueries[language],
           canUseQuery(fallback, language: grammar, sample: sampleSnippets[language] ?? "") {
            return fallback
        }
        return ""
    }

    private static func canUseQuery(_ text: String, language: Language, sample: String) -> Bool {
        guard !text.isEmpty,
              !sample.isEmpty,
              let data = text.data(using: .utf8),
              let query = try? Query(language: language, data: data) else {
            return false
        }

        let parser = Parser()
        do {
            try parser.setLanguage(language)
        } catch {
            return false
        }
        guard let tree = parser.parse(sample), let root = tree.rootNode else { return false }
        let cursor = query.execute(node: root, in: tree)
        while let match = cursor.next() {
            if match.captures.contains(where: { capture in
                let range = capture.node.range
                return range.location != NSNotFound && range.length > 0
            }) {
                return true
            }
        }
        return false
    }

    private static let bundleBaseNames: [String: String] = [
        "swift": "TreeSitterSwift",
        "go": "TreeSitterGo",
        "typescript": "TreeSitterTypeScript",
        "json": "TreeSitterJSON",
        "bash": "TreeSitterBash",
        "markdown": "TreeSitterMarkdown",
        "python": "TreeSitterPython",
        "javascript": "TreeSitterJavaScript",
        "yaml": "TreeSitterYAML",
        "toml": "TreeSitterTOML",
        "ini": "TreeSitterINI"
    ]

    private static let sampleSnippets: [String: String] = [
        "swift": "func main() { return }",
        "go": "func main() { return }",
        "typescript": "function main() { return 1 }",
        "json": #"{"value": 1}"#,
        "bash": "if true; then echo \"ok\"; fi",
        "markdown": "# Title\n`code`",
        "python": "def main():\n    return 1",
        "javascript": "function main() { return 1 }",
        "yaml": "key: value",
        "toml": "# c\nkey = \"value\"",
        "ini": "; c\n[section]\nkey = value"
    ]

    // Minimal four-color fallback queries for each language.
    // These cover the most visible tokens without needing the full grammar query file.
    private static let fallbackQueries: [String: String] = [
        "swift": """
            (line_comment) @comment
            (multiline_comment) @comment
            ["let" "var" "func" "if" "else" "guard" "return" "import" "class"
             "struct" "enum" "protocol" "extension" "init" "deinit" "self"
             "Self" "super" "for" "in" "while" "do" "catch" "throw" "throws"
             "rethrows" "try" "as" "is" "where" "switch" "case" "default"
             "break" "continue" "fallthrough" "static" "public" "private"
             "internal" "fileprivate" "open" "final" "lazy" "weak" "unowned"
             "mutating" "nonmutating" "convenience" "required" "override"
             "associatedtype" "typealias" "inout" "indirect" "nil" "true" "false"
             "async" "await" "actor" "isolated" "nonisolated" "any" "some"] @keyword
            (integer_literal) @number
            (real_literal) @number
            (line_string_literal) @string
            (raw_string_literal) @string
            (multi_line_string_literal) @string
            """,
        "go": """
            (comment) @comment
            ["func" "var" "const" "return" "if" "else" "for" "range" "import"
             "package" "type" "struct" "interface" "map" "chan" "go" "defer"
             "select" "case" "default" "break" "continue" "goto" "fallthrough"
             "switch"] @keyword
            [(true) (false) (nil)] @constant
            (int_literal) @number
            (float_literal) @number
            (interpreted_string_literal) @string
            (raw_string_literal) @string
            """,
        "typescript": """
            (comment) @comment
            (template_string) @string
            ["function" "const" "let" "var" "if" "else" "return" "import"
             "export" "from" "class" "new" "for" "while" "do"
             "break" "continue" "switch" "case" "default" "typeof" "instanceof"
             "in" "of" "delete" "void" "throw" "try" "catch" "finally" "async"
             "await" "yield"
             "type" "interface" "enum" "namespace" "module" "declare" "abstract"
             "implements" "extends" "readonly" "keyof" "infer" "is" "as" "any"
             "unknown" "never" "object"] @keyword
            [(this) (super) (null) (undefined) (true) (false)] @keyword
            (number) @number
            (string) @string
            """,
        "json": """
            (number) @number
            (string) @string
            ["true" "false" "null"] @keyword
            """,
        "python": """
            (comment) @comment
            ["def" "class" "if" "else" "elif" "return" "import" "from" "as"
             "for" "while" "break" "continue" "pass" "in" "is" "not" "and"
             "or" "try" "except" "finally" "raise" "with" "yield" "async"
             "await" "lambda" "global" "nonlocal" "del" "assert"
             "match" "case"] @keyword
            [(none) (true) (false)] @keyword
            (integer) @number
            (float) @number
            (string) @string
            """,
        "javascript": """
            (comment) @comment
            (template_string) @string
            ["function" "const" "let" "var" "if" "else" "return" "import"
             "export" "from" "class" "new" "for" "while" "do"
             "break" "continue" "switch" "case" "default" "typeof" "instanceof"
             "in" "of" "delete" "void" "throw" "try" "catch" "finally" "async"
             "await" "yield"] @keyword
            [(this) (super) (null) (undefined) (true) (false)] @keyword
            (number) @number
            (string) @string
            """,
        "yaml": """
            (comment) @comment
            (block_mapping_pair key: (_) @keyword)
            (flow_mapping (_ key: (_) @keyword))
            ((plain_scalar) @number (#match? @number "^-?[0-9]+(\\\\.[0-9]+)?$"))
            ((plain_scalar) @keyword (#match? @keyword "^(true|false|null|~|yes|no|on|off)$"))
            (single_quote_scalar) @string
            (double_quote_scalar) @string
            (block_scalar) @string
            """,
        "toml": """
            (comment) @comment
            (bare_key) @property
            (quoted_key) @property
            (table ("[" @punctuation "]" @punctuation))
            (table_array_element ("[[" @punctuation "]]" @punctuation))
            (string) @string
            (integer) @number
            (float) @number
            (boolean) @keyword
            (offset_date_time) @number
            (local_date_time) @number
            (local_date) @number
            (local_time) @number
            """,
        "ini": """
            (comment) @comment
            (section_name) @keyword
            (setting_name) @property
            (setting_value) @string
            """,
        "bash": """
            (comment) @comment
            ["if" "then" "else" "elif" "fi" "for" "while" "do" "done"
             "case" "esac" "in" "function" "return" "local" "export"
             "source" "." "true" "false" "exit"] @keyword
            (string) @string
            (raw_string) @string
            (number) @number
            """,
        "markdown": """
            (atx_heading) @keyword
            (setext_heading) @keyword
            (code_span) @string
            (fenced_code_block) @string
            (link_title) @string
            (link_destination) @string
            """,
    ]
}
