import Foundation
import Markdown

/// Markdown 文档的大纲：顶层的标题，各自记着是第几个顶层块（预览按这个号滚过去，见 `MarkdownBlockAnchor`）。
/// 嵌在列表、引用里的标题不算——那多半不是文档的章节。
nonisolated enum MarkdownOutline {
    struct Entry: Equatable, Sendable {
        /// 在 `Document.blockChildren` 里的位置。
        let blockIndex: Int
        let level: Int
        let title: String
    }

    static func entries(in source: String) -> [Entry] {
        entries(in: Document(parsing: source))
    }

    static func entries(in document: Document) -> [Entry] {
        document.blockChildren.enumerated().compactMap { index, block in
            guard let heading = block as? Heading else { return nil }
            let title = text(of: heading).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return Entry(blockIndex: index, level: heading.level, title: title)
        }
    }

    /// 标题读出来的字：行内代码不带反引号、强调不带星号（swift-markdown 的 `plainText` 会把反引号留着）。
    private static func text(of node: Markup) -> String {
        switch node {
        case let text as Markdown.Text: text.string
        case let code as InlineCode: code.code
        case is SoftBreak, is LineBreak: " "
        default: node.children.map(text(of:)).joined()
        }
    }

    /// 缩进几级：按文档里最大的那一级算起（从 `##` 开始写的文档不该整体缩进一格）。
    static func indent(of entry: Entry, in entries: [Entry]) -> Int {
        let top = entries.map(\.level).min() ?? entry.level
        return max(0, entry.level - top)
    }
}

/// 预览里顶层块的滚动锚点（`ScrollViewReader.scrollTo`）。包一层类型，免得和同一滚动区里别的 id 撞上。
nonisolated struct MarkdownBlockAnchor: Hashable, Sendable {
    let index: Int
}
