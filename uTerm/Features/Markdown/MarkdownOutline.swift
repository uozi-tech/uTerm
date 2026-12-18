import Foundation

/// Markdown 文档的大纲：顶层的标题。标题由核心给（`MarkdownCoreHandle.headings`，按顺序、含引用和列表里的、含空标题），
/// 这里挑进大纲的：嵌在列表、引用里的标题不算——那多半不是文档的章节；空标题不列。跳过去按核心的顺序号
/// （`MarkdownDocumentView.scrollToHeading`）。
nonisolated enum MarkdownOutline {
    struct Entry: Equatable, Sendable {
        /// 第几个标题（核心的顺序，引用、列表里的也数）。
        let index: Int
        let level: Int
        let title: String
    }

    /// 从核心给的标题里挑出大纲。顶层看源码里标题那一行：`#` 顶格写的（ATX），或者顶格的一行字下面一行 `===` / `---`
    /// （Setext，那一行字不以引用、列表的记号开头）。列表、引用里的标题那一行前面有缩进或记号。
    static func entries(from headings: [MarkdownCoreHandle.Heading], source: String) -> [Entry] {
        guard !headings.isEmpty else { return [] }
        let lines = Lines(source)
        return headings.compactMap { heading in
            let title = heading.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, isTopLevel(lines.line(heading.line)) else { return nil }
            return Entry(index: heading.index, level: heading.level, title: title)
        }
    }

    private static func isTopLevel(_ line: Substring?) -> Bool {
        guard let line, let first = line.first else { return false }
        if first == "#" { return true }
        if first == " " || first == "\t" || first == ">" { return false }
        // Setext 的那一行字：不是列表项（`- `、`* `、`+ `、`1. `、`1) `）。
        if "-*+".contains(first), line.dropFirst().first == " " { return false }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        if !digits.isEmpty {
            let rest = line.dropFirst(digits.count)
            if let mark = rest.first, mark == "." || mark == ")", rest.dropFirst().first == " " { return false }
        }
        return true
    }

    /// 缩进几级：按文档里最大的那一级算起（从 `##` 开始写的文档不该整体缩进一格）。
    static func indent(of entry: Entry, in entries: [Entry]) -> Int {
        let top = entries.map(\.level).min() ?? entry.level
        return max(0, entry.level - top)
    }

    /// 文内链接 `#锚点` 指的是第几个标题：照 GitHub 给标题起锚点的规则（小写、去掉标点、空格换成 `-`，重名的依次加 `-1`、`-2`），
    /// 所有标题都算（锚点不分顶层）。找不到为 nil。
    static func heading(forAnchor anchor: String, in headings: [MarkdownCoreHandle.Heading]) -> Int? {
        let wanted = (anchor.removingPercentEncoding ?? anchor).lowercased()
        var seen: [String: Int] = [:]
        for heading in headings {
            let base = slug(heading.title)
            let count = seen[base, default: 0]
            seen[base] = count + 1
            let slug = count == 0 ? base : "\(base)-\(count)"
            if slug == wanted { return heading.index }
        }
        return nil
    }

    /// GitHub 的锚点：小写，字母、数字、`-`、`_`、空格留下（中日韩字也是字母），空格换成 `-`。
    static func slug(_ title: String) -> String {
        let kept = title.lowercased().unicodeScalars.filter { scalar in
            scalar == " " || scalar == "-" || scalar == "_" || CharacterSet.alphanumerics.contains(scalar)
        }
        return String(String.UnicodeScalarView(kept)).replacingOccurrences(of: " ", with: "-")
    }

    /// 源码按行取（从 1 数）。
    private struct Lines {
        private var lines: [Substring] = []

        init(_ source: String) {
            lines = source.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.last == "\r" ? line.dropLast() : line
            }
        }

        func line(_ number: Int) -> Substring? {
            number >= 1 && number <= lines.count ? lines[number - 1] : nil
        }
    }
}
