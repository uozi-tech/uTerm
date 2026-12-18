import SwiftUI
import Markdown

/// Markdown 渲染内核（两端共用）：把已解析的 Document 渲染成纵向 block 列表（无内层 ScrollView，滚动由调用方负责）。
/// 颜色、字号、间距全部来自 `MarkdownStyle`。
///
/// 只有两样按平台各写：代码块（`MarkdownCodeBlockView`：Mac 带高亮、用 AppKit 拷贝；iOS 纯等宽、用 UIKit 拷贝）
/// 和整段一张图的卡片（`MarkdownImageBlockView`，只 Mac：聊天里不读图，卡上写「图片预览不可用」），在 `MarkdownBlocks+Mac.swift`。
/// iOS 的在 `MAgentMarkdown.swift`。文件预览不走这里（`MarkdownDocument`，Metal）。
///
/// 外层是 `VStack`，不是懒栈（`1a0bd63d` 的窗口缩放卡死修复）。
struct MarkdownBlocks: View {
    let document: Markdown.Document
    let style: MarkdownStyle
    var isStreaming: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: style.blockSpacing) {
            ForEach(Array(document.blockChildren.enumerated()), id: \.offset) { _, block in
                MDBlockView(block: block, style: style, isStreaming: isStreaming)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 记录里的一段 Markdown（Code 标签页的记录、控制台的聊天）：第一次排版就是解析好的样子。
///
/// 不用流式的那个（`StreamingMarkdownView` / iOS 的 `MStreamingMarkdown`）：它在 `onAppear` 里才解析，没出现过的行懒栈
/// 都按空文档量高（几乎是 0），整份对话量出来只有实际的几分之一（120 条：4957 vs 22751pt）。往回翻时一行行出现、
/// 一行行长到真实高度，内容高度在滚动中一次变几百上千点，视口里的内容跟着往前跳、或者整屏换到别处
/// （`ClaudeTranscriptScrollProbeTests`）。记录里的文字是落定的，这里在 body 里同步取解析结果，第一次量高就是对的；
/// 解析过的进缓存（两端共用一份），回收后再出现不重解析。
struct AgentTranscriptMarkdown: View {
    let text: String
    var style: MarkdownStyle = .transcript

    var body: some View {
        // Mac 上连着的文字块排进同一个文本视图，选中能跨段落、列表项（`MarkdownSelectableBlocks`）。
        #if os(macOS)
        MarkdownSelectableBlocks(text: text, style: style)
        #else
        MarkdownBlocks(document: MarkdownDocumentCache.transcript.document(for: text), style: style)
        #endif
    }
}

/// 一个块。Mac 上能连着选的那一套（`MarkdownSelectableBlocks`）也用它画排不进文本视图的块（代码块、表格、图片卡）。
struct MDBlockView: View {
    let block: Markup
    let style: MarkdownStyle
    var isStreaming: Bool = false
    /// 列表符号的字体：样式没钉正文字体时跟外面给的（同 `MDInlineView.inheritedFont`）。
    @Environment(\.font) private var inheritedFont

    /// 不包 `AnyView`：类型擦除每次都要动态比对、流式时块的类型一变就整块拆了重建。外面包一层 `VStack`，
    /// 每块是一个视图，不是裸 `switch`。
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch block {
            case let h as Heading:        headingView(h)
            case let p as Paragraph:      paragraphView(p)
            case let cb as CodeBlock:
                MarkdownCodeBlockView(code: cb.code, language: cb.language, isStreaming: isStreaming, style: style)
            case let ul as UnorderedList: listView(items: Array(ul.listItems), ordered: false)
            case let ol as OrderedList:   listView(items: Array(ol.listItems), ordered: true)
            case let bq as BlockQuote:    blockQuoteView(bq)
            case let tbl as MarkdownTable: tableView(tbl)
            case is ThematicBreak:
                // 分隔线上下各让出一截：它分开的是两节，贴着上下文就像下划线。
                Rectangle().fill(style.divider).frame(height: 1).padding(.vertical, style.blockSpacing / 2)
            default:                      EmptyView()
            }
        }
    }

    @ViewBuilder
    private func headingView(_ h: Heading) -> some View {
        let size = style.headingSizes[min(h.level - 1, style.headingSizes.count - 1)]
        // 字号交给 MDInlineView 自己设：它里面可能钉着正文字号，外面再套 `.font` 会被里面的盖掉。iOS 上跟着「文字大小」缩放。
        MDInlineView(node: h, style: style, font: .scaledSystem(size: size, weight: .semibold))
            .foregroundStyle(style.textPrimary)
            .padding(.top, h.level <= 2 ? style.headingTopSpacing.major : style.headingTopSpacing.minor)
            .accessibilityAddTraits(.isHeader)
    }

    /// 整段只有一张图时 Mac 画成图片卡（`MarkdownImageBlockView`，卡上写「图片预览不可用」），iOS 与别的段落照旧按替代文字内联。
    /// 用编译期的 `#if`：iOS 上这里没有条件视图（5 万块的文档每段多一层条件视图，SwiftUI 的属性图会撑爆）。
    @ViewBuilder
    private func paragraphView(_ p: Paragraph) -> some View {
        #if os(macOS)
        if let lone = MarkdownParagraphLayout.loneImage(p) {
            MarkdownImageBlockView(image: lone.image, style: style, link: lone.destination)
        } else {
            MDInlineView(node: p, style: style)
        }
        #else
        MDInlineView(node: p, style: style)
        #endif
    }

    @ViewBuilder
    private func listView(items: [ListItem], ordered: Bool) -> some View {
        VStack(alignment: .leading, spacing: style.listItemSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                HStack(alignment: .firstTextBaseline, spacing: MarkdownListLayout.markerGap) {
                    Text(verbatim: ordered ? "\(idx + 1)." : "•")
                        .font(style.bodyFont ?? inheritedFont)
                        .foregroundStyle(style.textMuted)
                        // 给了缩进（`MarkdownStyle.listIndent`）：符号在这一截里靠右，内容从缩进处起（同 `MarkdownAttributedBuilder.list`）。
                        .frame(minWidth: markerColumn, alignment: .trailing)
                    VStack(alignment: .leading, spacing: style.listItemSpacing) {
                        ForEach(Array(item.blockChildren.enumerated()), id: \.offset) { _, child in
                            MDBlockView(block: child, style: style, isStreaming: isStreaming)
                        }
                    }
                }
            }
        }
        .padding(.leading, MarkdownListLayout.inset)
    }

    /// 列表符号那一列的宽度：缩进减去往里的 4 和符号后的空。没给缩进时 0（符号多宽占多宽）。
    private var markerColumn: CGFloat {
        guard let indent = style.listIndent else { return 0 }
        return max(0, indent - MarkdownListLayout.inset - MarkdownListLayout.markerGap)
    }

    @ViewBuilder
    private func blockQuoteView(_ bq: BlockQuote) -> some View {
        HStack(spacing: 0) {
            Rectangle().fill(style.border).frame(width: 3)
            VStack(alignment: .leading, spacing: style.blockSpacing) {
                ForEach(Array(bq.blockChildren.enumerated()), id: \.offset) { _, c in
                    MDBlockView(block: c, style: style, isStreaming: isStreaming)
                }
            }
            .padding(.leading, (style.quoteIndent ?? 13) - 3)
            .foregroundStyle(style.textMuted)
        }
    }

    @ViewBuilder
    private func tableView(_ tbl: MarkdownTable) -> some View {
        if style.opensTables {
            openTableView(tbl)
        } else {
            boxedTableView(tbl)
        }
    }

    /// 开放式表格（`MarkdownStyle.opensTables`）：样子照 Codex 聊天里的表格——上下内边距按 `tableCellPadding`，
    /// 列间两份左右内边距，表头加粗、下面一道 `border`，行间一道更浅的线，最后一行下面不画。
    private func openTableView(_ tbl: MarkdownTable) -> some View {
        let size = style.tableFontSize ?? 14
        let gutter = (style.tableCellPadding.horizontal * 2).rounded()
        let padding = style.tableCellPadding.vertical.rounded()
        let rows = Array(tbl.body.rows)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: gutter) {
                ForEach(Array(tbl.head.cells.enumerated()), id: \.offset) { _, cell in
                    tableCell(cell).frame(maxWidth: .infinity, alignment: .leading).fontWeight(.semibold)
                }
            }
            .padding(.vertical, padding)
            .overlay(alignment: .bottom) { Rectangle().fill(style.tableHeaderRule ?? style.border).frame(height: 1) }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack(alignment: .firstTextBaseline, spacing: gutter) {
                    ForEach(Array(row.cells.enumerated()), id: \.offset) { _, cell in
                        tableCell(cell).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, padding)
                .overlay(alignment: .bottom) {
                    if index < rows.count - 1 { Rectangle().fill(style.divider).frame(height: 1) }
                }
            }
        }
        .font(.system(size: size))
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func boxedTableView(_ tbl: MarkdownTable) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                ForEach(Array(tbl.head.cells.enumerated()), id: \.offset) { _, cell in
                    tableCell(cell).frame(maxWidth: .infinity, alignment: .leading).bold()
                }
            }
            .padding(.vertical, style.tableCellPadding.vertical).padding(.horizontal, style.tableCellPadding.horizontal)
            .background(style.tableHeaderBackground)

            ForEach(Array(tbl.body.rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    ForEach(Array(row.cells.enumerated()), id: \.offset) { _, cell in
                        tableCell(cell).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, style.tableCellPadding.vertical).padding(.horizontal, style.tableCellPadding.horizontal)
                .overlay(alignment: .top) { Rectangle().fill(style.divider).frame(height: 0.5) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 先裁成圆角再描边：表头的底色不会在四角露出直角。
        .clipShape(RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous).strokeBorder(style.border, lineWidth: 1)
        }
    }

    @ViewBuilder
    private func tableCell(_ cell: Markup) -> some View {
        if style.tableCodeChips, cell.children.contains(where: { $0 is InlineCode }) {
            MDTableCell(node: cell, style: style)
        } else {
            MDInlineView(node: cell, style: style)
        }
    }
}

/// 表格单元格里有行内代码时：代码画成圆角小块，和前后的文字按顺序排成能折行的一串（`MarkdownStyle.tableCodeChips`）。
/// `Text` 的底色只能是贴着字的直角块（2026-12-11 用户报表格里的代码没有圆角）。
private struct MDTableCell: View {
    let node: Markup
    let style: MarkdownStyle

    private enum Segment {
        case code(String)
        case text([Markup])
    }

    var body: some View {
        MDFlowLayout(spacing: 4, lineSpacing: 4) {
            ForEach(Array(Self.segments(node).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .code(let code):
                    // 表格字小（`tableFontSize`）时代码跟着小：同正文里一样是旁边字的 0.92（Codex 的比例）。
                    Text(verbatim: code)
                        .font(style.tableFontSize.map { .system(size: $0 * 0.92, design: .monospaced) } ?? style.inlineCodeFont)
                        .padding(.horizontal, max(style.inlineCodePadding, 3))
                        .padding(.vertical, 1)
                        .background {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(style.inlineCodeBackground)
                        }
                        .environment(\.layoutDirection, .leftToRight)
                case .text(let nodes):
                    MDInlineView(nodes: nodes, style: style)
                }
            }
        }
    }

    /// 按顺序切成代码与文字两种段；只有空白的文字段丢掉（段与段之间有固定的空）。
    private static func segments(_ node: Markup) -> [Segment] {
        var segments: [Segment] = []
        var run: [Markup] = []
        func flush() {
            if !run.map({ $0.format() }).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(.text(run))
            }
            run = []
        }
        for child in node.children {
            if let code = child as? InlineCode {
                flush()
                segments.append(.code(code.code))
            } else {
                run.append(child)
            }
        }
        flush()
        return segments
    }
}

/// 从左往右排、排不下换行，同一行里按竖直居中对齐。
///
/// 每段不折行时的大小记在缓存里：外面的 `HStack` 一次布局要按几种宽度问好几遍（量弹性、再定宽），
/// 每遍都让里面的 `Text` 重新排一次版，表格一大就成了打开记录时主线程的大头。
private struct MDFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    struct Cache {
        var natural: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(natural: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews, natural: cache.natural).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let frames = arrange(width: bounds.width, subviews: subviews, natural: cache.natural).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews, natural: [CGSize]) -> (frames: [CGRect], size: CGSize) {
        var lines: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            var size = index < natural.count ? natural[index] : subview.sizeThatFits(.unspecified)
            // 一段比整格还宽（长文字）才按格宽再量一次，让它自己折行。
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append((index, size))
            x += size.width + spacing
        }
        var frames = Array(repeating: CGRect.zero, count: subviews.count)
        var y: CGFloat = 0
        var maxX: CGFloat = 0
        for line in lines where !line.isEmpty {
            let height = line.map(\.1.height).max() ?? 0
            var lineX: CGFloat = 0
            for (index, size) in line {
                frames[index] = CGRect(x: lineX, y: y + (height - size.height) / 2, width: size.width, height: size.height)
                lineX += size.width + spacing
            }
            maxX = max(maxX, lineX - spacing)
            y += height + lineSpacing
        }
        return (frames, CGSize(width: maxX, height: max(y - lineSpacing, 0)))
    }
}

/// 图外面包着网址链接：整张图可点，点了交给系统打开（同正文里的链接）。只认网址（`TerminalLink`）——
/// 文档是主机上的，里面的链接谁都能写。
struct MDImageLink: ViewModifier {
    let link: String?
    @Environment(\.openURL) private var openURL

    private var url: URL? {
        guard let link, case .web = TerminalLink.classify(link) else { return nil }
        return URL(string: link)
    }

    func body(content: Content) -> some View {
        if let url {
            Button { openURL(url) } label: { content }
                .buttonStyle(.plain)
                #if os(macOS)
                .pointerStyle(.link)
                .help(url.absoluteString)
                #endif
                .accessibilityAddTraits(.isLink)
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    /// 正文、行内代码里的文件路径也做成链接（`MarkdownAutolink`）。点了交给 `openURL`，地址是 `uterm-path:`，
    /// 由打开它的一方解析、打开（控制台的聊天，见 `ConsoleChatView`）。默认只认网址。
    @Entry var markdownPathLinks = false
}

/// inline 子节点 → AttributedString → Text。
private struct MDInlineView: View {
    /// 一整个块的子节点，或表格格子按行内代码切开后的一段（两头空白去掉）。
    let nodes: [Markup]
    let style: MarkdownStyle
    /// 这段的字体（标题）；nil 用正文的（`style.bodyFont`，再 nil 就跟外面给的 `.font`）。
    private let font: Font?
    private let trimsEnds: Bool
    @Environment(\.markdownPathLinks) private var pathLinks
    /// 外面给的字体（控制台、预览各自设字号）。样式没钉正文字体时用它：`.font(nil)` 不是「跟外面的」，是清回默认。
    /// 不用条件视图只在有字体时套 `.font`：每段多一层，大文档会把属性图撑爆（见 `paragraphView`）。
    @Environment(\.font) private var inheritedFont

    init(node: Markup, style: MarkdownStyle, font: Font? = nil) {
        nodes = Array(node.children)
        self.style = style
        self.font = font
        trimsEnds = false
    }

    init(nodes: [Markup], style: MarkdownStyle) {
        self.nodes = nodes
        self.style = style
        font = nil
        trimsEnds = true
    }

    var body: some View {
        let content = trimsEnds ? MarkdownParagraphLayout.trimmed(attributed(nodes)) : attributed(nodes)
        let hasLinks = MarkdownLinkText.hasLinks(content)
        // 有链接时链接那几段带标记、悬停换手形光标（`MarkdownLinkPointer`，只 Mac）；没有就是普通的一个 `Text`。
        (hasLinks ? MarkdownLinkText.text(content) : Text(content))
            .font(font ?? style.bodyFont ?? inheritedFont)
            .foregroundStyle(style.bodyColor)
            .lineSpacing(style.lineSpacing)
            #if os(iOS)
            .fixedSize(horizontal: false, vertical: true)
            #endif
            .markdownLinkPointer(hasLinks)
    }

    private func attributed(_ node: Markup) -> AttributedString {
        attributed(Array(node.children))
    }

    private func attributed(_ children: [Markup]) -> AttributedString {
        var result = AttributedString()
        for child in children {
            switch child {
            case let t as MarkdownText:
                // 没包成 Markdown 链接的网址（与路径，见 `markdownPathLinks`）也能点。
                for segment in MarkdownAutolink.segments(in: t.string, paths: pathLinks) {
                    var a = AttributedString(segment.text)
                    if let url = segment.link?.url { a.link = url; a.foregroundColor = style.accent }
                    result.append(a)
                }
            case let s as Strong:
                var a = attributed(s); a.inlinePresentationIntent = .stronglyEmphasized; result.append(a)
            case let e as Emphasis:
                var a = attributed(e); a.inlinePresentationIntent = .emphasized; result.append(a)
            case let c as InlineCode:
                var a = AttributedString(c.code)
                a.font = style.inlineCodeFont
                a.backgroundColor = style.inlineCodeBackground
                a.foregroundColor = style.textPrimary
                if let url = MarkdownAutolink.inlineCode(c.code, paths: pathLinks)?.url {
                    a.link = url; a.foregroundColor = style.accent
                }
                result.append(a)
            case let link as MarkdownLink:
                var a = attributed(link)
                // 只放行网址（`TerminalLink`）：文档来自主机、回复来自模型，`file:///Applications/…` 点一下就会在
                // 本机打开 App，`x-apple…:`、`tel:`、`shortcuts:`、自定义 scheme 会拉起别的 App 或跑捷径。
                // 别的链接照常显示文字，不可点。
                if let dest = link.destination, case .web(let url) = TerminalLink.classify(dest) {
                    a.link = url; a.foregroundColor = style.accent
                }
                result.append(a)
            case let img as MarkdownImage:
                var a = AttributedString(String(localized: "[图片：\(img.source ?? "")]",
                                                comment: "Markdown 里没画出来的图片：占位文字，后面是图片地址"))
                a.foregroundColor = style.textMuted
                result.append(a)
            case is LineBreak:  result.append(AttributedString("\n"))
            case is SoftBreak:  result.append(AttributedString(" "))
            default:            result.append(attributed(child))
            }
        }
        return result
    }
}

private typealias MarkdownText = Markdown.Text
private typealias MarkdownTable = Markdown.Table
private typealias MarkdownLink = Markdown.Link
private typealias MarkdownImage = Markdown.Image
