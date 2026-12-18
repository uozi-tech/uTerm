import AppKit
import Markdown
import SwiftUI

// 能连着选的 Markdown（Mac）：连着的文字块拼成一份 `NSAttributedString`，交给一个文本视图（`MarkdownSelectableText`）。
// 这个文件是「块 → 富文本」那一半：切段、把 `MarkdownStyle` 换成 AppKit 的字体与颜色、拼文字和段落样式。

/// 一条消息的顶层块切成几段：连着的文字块（标题、段落、列表、引用）并成一段，一段一个文本视图，选区能跨块；
/// 代码块、表格、图片卡、分隔线各自是一段，照旧由 `MDBlockView` 画，选区到它们那里断开。
nonisolated enum MarkdownTextSegment {
    case text([Markup])
    case block(Markup)

    /// `tablesAsText`：顶层的表格也排进文本视图（开放式表格，`MarkdownStyle.opensTables`；`MarkdownAttributedBuilder` 用
    /// TextKit 的表格排），选区能连着表格前后的文字。列表、引用里夹着的表格照旧由 `MDBlockView` 画。
    static func split(_ blocks: [Markup], tablesAsText: Bool = false) -> [MarkdownTextSegment] {
        var result: [MarkdownTextSegment] = []
        var run: [Markup] = []
        for block in blocks {
            if isText(block) || (tablesAsText && block is Markdown.Table) {
                run.append(block)
            } else if draws(block) {
                if !run.isEmpty { result.append(.text(run)); run = [] }
                result.append(.block(block))
            }
            // 画不出东西的块（HTML 块之类，`MDBlockView` 里是 `EmptyView`）不占一段：不然会平白把选区截断。
        }
        if !run.isEmpty { result.append(.text(run)) }
        return result
    }

    /// 整块都是文字、排得进文本视图。列表、引用里只要夹着代码块或表格，整块照旧由 `MDBlockView` 画。
    static func isText(_ block: Markup) -> Bool {
        switch block {
        case is Heading:
            return true
        case let paragraph as Paragraph:
            // 整段只有一张图：画成图片卡（同 `MDBlockView.paragraphView`）。
            return MarkdownParagraphLayout.loneImage(paragraph) == nil
        case let list as UnorderedList:
            return list.listItems.allSatisfy { $0.blockChildren.allSatisfy(isText) }
        case let list as OrderedList:
            return list.listItems.allSatisfy { $0.blockChildren.allSatisfy(isText) }
        case let quote as BlockQuote:
            return quote.blockChildren.allSatisfy(isText)
        default:
            return false
        }
    }

    private static func draws(_ block: Markup) -> Bool {
        switch block {
        case is CodeBlock, is Markdown.Table, is ThematicBreak, is Paragraph,
             is UnorderedList, is OrderedList, is BlockQuote:
            return true
        default:
            return false
        }
    }
}

/// `MarkdownStyle` 在当前环境（外观、外面给的字体）下解出来的 AppKit 字体与颜色。能当键：拼好的文字按它缓存
///（`MarkdownTextContentCache`），外观、字号变了才重拼。
nonisolated struct MarkdownTextKitStyle: Hashable {
    var bodyFont: NSFont
    var inlineCodeFont: NSFont
    /// h1…h6。
    var headingFonts: [NSFont]
    var headingTopMajor: CGFloat
    var headingTopMinor: CGFloat
    var blockSpacing: CGFloat
    var listItemSpacing: CGFloat
    var lineSpacing: CGFloat
    var body: NSColor
    var heading: NSColor
    var muted: NSColor
    var accent: NSColor
    var inlineCodeBackground: NSColor
    /// 行内代码底色左右各让出的空（`MarkdownStyle.inlineCodePadding`）。
    var inlineCodePadding: CGFloat
    var quoteBar: NSColor
    /// 列表内容的缩进、引用的缩进、表格上面的空（`MarkdownStyle` 的同名项）；nil = 原来的排法。
    var listIndent: CGFloat?
    var quoteIndent: CGFloat?
    var tableSpacing: CGFloat?
    /// 正文里的文件路径也做成链接（`EnvironmentValues.markdownPathLinks`）。
    var pathLinks: Bool
    /// 开放式表格（`MarkdownStyle.opensTables`）排进文本视图时的字体、间距与线；nil = 表格不排进文本视图。
    var table: Table?

    /// 数值同 `MDBlockView.openTableView`：上下内边距、列间按 `MarkdownStyle.tableCellPadding`（列间是两份左右内边距），
    /// 代码是旁边字的 0.92。
    struct Table: Hashable {
        var font: NSFont
        var headerFont: NSFont
        var codeFont: NSFont
        var gutter: CGFloat
        var headerPadding: CGFloat
        var cellPadding: CGFloat
        var headerRule: NSColor
        var rule: NSColor
    }

    /// `font` 是外面给的字体（`\.font`），`fontContext` 是 `\.fontResolutionContext`。颜色按 `colorScheme` 解。
    @MainActor
    init(_ style: MarkdownStyle, font inherited: Font?, fontContext: Font.Context, colorScheme: ColorScheme, pathLinks: Bool) {
        var appearance = EnvironmentValues()
        appearance.colorScheme = colorScheme
        func font(_ font: Font) -> NSFont { font.resolve(in: fontContext).ctFont as NSFont }
        func color(_ color: Color) -> NSColor {
            NSColor(cgColor: color.resolve(in: appearance).cgColor) ?? .labelColor
        }
        bodyFont = font(style.bodyFont ?? inherited ?? .body)
        inlineCodeFont = font(style.inlineCodeFont)
        headingFonts = style.headingSizes.map { font(.scaledSystem(size: $0, weight: .semibold)) }
        headingTopMajor = style.headingTopSpacing.major
        headingTopMinor = style.headingTopSpacing.minor
        blockSpacing = style.blockSpacing
        listItemSpacing = style.listItemSpacing
        lineSpacing = style.lineSpacing
        body = color(style.bodyColor)
        heading = color(style.textPrimary)
        muted = color(style.textMuted)
        accent = color(style.accent)
        inlineCodeBackground = color(style.inlineCodeBackground)
        inlineCodePadding = style.inlineCodePadding
        quoteBar = color(style.border)
        listIndent = style.listIndent
        quoteIndent = style.quoteIndent
        tableSpacing = style.tableSpacing
        self.pathLinks = pathLinks
        if style.opensTables {
            let size = style.tableFontSize ?? bodyFont.pointSize
            table = Table(font: .monospacedDigitSystemFont(ofSize: size, weight: .regular),
                          headerFont: .monospacedDigitSystemFont(ofSize: size, weight: .semibold),
                          codeFont: .monospacedSystemFont(ofSize: size * 0.92, weight: .regular),
                          gutter: (style.tableCellPadding.horizontal * 2).rounded(),
                          headerPadding: style.tableCellPadding.vertical.rounded(),
                          cellPadding: style.tableCellPadding.vertical.rounded(),
                          headerRule: color(style.tableHeaderRule ?? style.border), rule: color(style.divider))
        }
    }

    @MainActor
    init(_ style: MarkdownStyle, environment: EnvironmentValues) {
        self.init(style, font: environment.font, fontContext: environment.fontResolutionContext,
                  colorScheme: environment.colorScheme, pathLinks: environment.markdownPathLinks)
    }
}

nonisolated extension NSAttributedString.Key {
    /// 行内代码的底色（`NSColor`）。不用 `.backgroundColor`：那个按整行的高度填，行距大时底色会一直垫到下一行，
    /// 由 `MarkdownLayoutManager` 只垫字的高度。
    static let markdownInlineCode = NSAttributedString.Key("uTerm.markdown.inlineCode")
    /// 引用块左边那几条竖线的横坐标（`[NSNumber]`，嵌套几层几条），由 `MarkdownLayoutManager` 画。
    static let markdownQuoteBars = NSAttributedString.Key("uTerm.markdown.quoteBars")
    /// 那几条竖线的颜色（`NSColor`），和 `markdownQuoteBars` 一起加。
    static let markdownQuoteBarColor = NSAttributedString.Key("uTerm.markdown.quoteBarColor")
}

/// 文字块 → 一份富文本。排出来和 `MDBlockView` 的那一套对得上：
/// - 块之间、列表项之间的空用段前距（TextKit 在段与段之间也加一份行距，所以段前距 = 间距 − 行距）；
/// - 列表符号和内容之间是制表符，折行靠悬挂缩进对齐到内容；同一个列表的符号按最宽的那个留位置；
/// - 段内的硬换行是行分隔符（U+2028），不另起一段；
/// - 链接只放行网址与（调用方打开时）路径，规则同 `MDInlineView`。
struct MarkdownAttributedBuilder {
    /// 引用块：竖线宽 3、和文字之间空 10（同 `MDBlockView.blockQuoteView`）。
    nonisolated static let quoteBarWidth: CGFloat = 3
    /// 行内代码的底色和左右的字之间再空出的一截（底色本身的内边距是 `MarkdownTextKitStyle.inlineCodePadding`）。
    nonisolated static let inlineCodeGap: CGFloat = 2
    /// 行内代码两头垫的字：零宽、不让在这里折行（U+2060 WORD JOINER），宽度全靠字距给。拷贝时去掉（`MarkdownTextView.plainText`）。
    nonisolated static let inlineCodeSpacer = "\u{2060}"
    /// 前面那个垫字之前再放一个零宽空格（U+200B），不带底色、不占宽：代码前面照样能折行，不然中文里代码前一个字会被一起拽到下一行。
    nonisolated static let inlineCodeBreak = "\u{200B}"
    private static let quoteIndent: CGFloat = 13
    /// 列表：整体往里、符号和内容之间的空（同 `MDBlockView.listView`）。
    private static let listInset = MarkdownListLayout.inset
    private static let markerGap = MarkdownListLayout.markerGap

    private let style: MarkdownTextKitStyle
    private let output = NSMutableAttributedString()
    /// 下一段前面要空多少（上一层容器定的；嵌套的第一块沿用外层的）。
    private var pendingGap: CGFloat = 0
    /// 这一层内容的左边界。
    private var indent: CGFloat = 0
    /// 还没写出去的列表符号（`- - a` 这种一行有两个）与各自的横坐标。
    private var markers: [(text: String, x: CGFloat)] = []
    private var quoteBars: [CGFloat] = []
    /// 第一段是标题时它上面留的空：TextKit 不给第一段加段前距，交给文本视图自己留。
    private var topInset: CGFloat = 0
    /// 表格里的行内代码用的字体（比正文里的小）；nil = 用 `style.inlineCodeFont`。
    private var codeFont: NSFont?

    static func build(_ blocks: [Markup], style: MarkdownTextKitStyle) -> (text: NSAttributedString, topInset: CGFloat) {
        var builder = MarkdownAttributedBuilder(style: style)
        builder.blocks(blocks, spacing: style.blockSpacing)
        return (builder.output, builder.topInset)
    }

    private init(style: MarkdownTextKitStyle) {
        self.style = style
    }

    private mutating func blocks(_ children: [Markup], spacing: CGFloat) {
        for (index, child) in children.enumerated() {
            if index > 0 { pendingGap = spacing }
            block(child)
        }
    }

    private mutating func block(_ block: Markup) {
        switch block {
        case let heading as Heading:
            let font = style.headingFonts.isEmpty
                ? style.bodyFont
                : style.headingFonts[min(heading.level - 1, style.headingFonts.count - 1)]
            paragraph(inline(Array(heading.children), [.font: font, .foregroundColor: style.heading]),
                      extraTop: heading.level <= 2 ? style.headingTopMajor : style.headingTopMinor)
        case let paragraph as Paragraph:
            self.paragraph(inline(Array(paragraph.children), [.font: style.bodyFont, .foregroundColor: style.body]))
        case let list as UnorderedList:
            self.list(Array(list.listItems), ordered: false)
        case let list as OrderedList:
            self.list(Array(list.listItems), ordered: true)
        case let quote as BlockQuote:
            let outer = indent
            quoteBars.append(indent)
            indent += style.quoteIndent ?? Self.quoteIndent
            blocks(Array(quote.blockChildren), spacing: style.blockSpacing)
            quoteBars.removeLast()
            indent = outer
        case let table as Markdown.Table:
            self.table(table)
        default:
            break
        }
    }

    /// 开放式表格：TextKit 的表格（`NSTextTable`），一格一段。列等宽；表头加粗、下面一道深一点的线，行与行之间一道浅线，
    /// 最后一行下面不画。样子照 `MDBlockView.openTableView`；原来那一套每格是一个（带圆角小块时是好几个）SwiftUI 的 `Text`，
    /// 一张十几行的表要建几百个视图，打开一份带表格的记录主线程大半花在这上面。
    private mutating func table(_ markup: Markdown.Table) {
        guard let look = style.table else { return }
        let rows = [Array(markup.head.cells)] + markup.body.rows.map { Array($0.cells) }
        let columns = rows.map(\.count).max() ?? 0
        guard columns > 0 else { return }
        // 前面有字时表格上面空得多一些（`MarkdownStyle.tableSpacing`）；一段的开头是表格时照旧（上面的空归外面的 `VStack`）。
        let gap = output.length > 0 ? style.tableSpacing ?? pendingGap : pendingGap
        pendingGap = 0

        let table = NSTextTable()
        table.numberOfColumns = columns
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setContentWidth(100, type: .percentageValueType)

        // 格子里最后一行字下面 TextKit 还带一份行距，下内边距里扣掉它：线离字的距离同原来（表头上下 0.5 em、格子上下 0.625 em）。
        // 内边距都取整：带小数的话线落不到像素上，一道线画成三个像素高。
        let headerSpacing = min(style.lineSpacing, max(0, look.headerPadding - 1))
        let rowBottom = max(0, (look.cellPadding - style.lineSpacing).rounded())
        for (rowIndex, cells) in rows.enumerated() {
            let isHeader = rowIndex == 0
            let isLast = rowIndex == rows.count - 1
            for column in 0..<columns {
                let block = NSTextTableBlock(table: table, startingRow: rowIndex, rowSpan: 1,
                                             startingColumn: column, columnSpan: 1)
                block.setContentWidth(100 / CGFloat(columns), type: .percentageValueType)
                block.verticalAlignment = .baselineAlignment
                // 列与列之间空一截，第一列贴左、最后一列贴右。
                block.setWidth(column == 0 ? 0 : look.gutter / 2, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(column == columns - 1 ? 0 : look.gutter / 2, type: .absoluteValueType, for: .padding, edge: .maxX)
                // 表格前面有字时，和它之间的空也算在表头的上内边距里（表头上面没有线，看不出区别；TextKit 不认合并边线的表格的外边距）。
                let above = isHeader && output.length > 0 ? max(0, gap - style.lineSpacing).rounded() : 0
                block.setWidth((isHeader ? look.headerPadding : look.cellPadding) + above, type: .absoluteValueType,
                               for: .padding, edge: .minY)
                // 最后一行留足整份：后面那一段的段前距是按「间距 − 行距」算的。
                block.setWidth(isLast ? look.cellPadding : isHeader ? 0 : rowBottom, type: .absoluteValueType,
                               for: .padding, edge: .maxY)
                if !isLast {
                    block.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                    block.setBorderColor(isHeader ? look.headerRule : look.rule, for: .maxY)
                }

                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                paragraph.lineSpacing = isHeader ? headerSpacing : style.lineSpacing
                let attributes: [NSAttributedString.Key: Any] = [.font: isHeader ? look.headerFont : look.font,
                                                                 .foregroundColor: style.body]
                codeFont = look.codeFont
                let content = NSMutableAttributedString(attributedString: column < cells.count
                    ? Self.droppingLeadingBreak(inline(Array(cells[column].children), attributes)) : NSAttributedString())
                codeFont = nil
                // 空的格子也要占一段（段落样式挂在字上）：放一个零宽空格。
                if content.length == 0 { content.append(NSAttributedString(string: "\u{200B}", attributes: attributes)) }
                content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
                if output.length > 0 {
                    output.append(NSAttributedString(string: "\n", attributes: [.font: look.font]))
                } else {
                    topInset = gap
                }
                output.append(content)
            }
        }
    }

    private mutating func list(_ items: [ListItem], ordered: Bool) {
        let labels = items.indices.map { ordered ? "\($0 + 1)." : "•" }
        let widths = labels.map { ($0 as NSString).size(withAttributes: [.font: style.bodyFont]).width }
        let widest = widths.max() ?? 0
        let outer = indent
        let markerX = outer + Self.listInset
        indent = markerX + widest.rounded(.up) + Self.markerGap
        // 给了缩进（`MarkdownStyle.listIndent`）：内容在这一截之后（符号太宽时再往里），符号靠右、和内容之间空 `markerGap`。
        if let listIndent = style.listIndent { indent = max(indent, (outer + listIndent).rounded()) }
        for (index, item) in items.enumerated() {
            if index > 0 { pendingGap = style.listItemSpacing }
            let waiting = markers.count
            let x = style.listIndent == nil ? markerX : (indent - Self.markerGap - widths[index]).rounded(.down)
            markers.append((labels[index], x))
            blocks(Array(item.blockChildren), spacing: style.listItemSpacing)
            // 空的列表项：符号也要写出来。
            if markers.count > waiting { paragraph(NSAttributedString(), allowsEmpty: true) }
        }
        indent = outer
    }

    private mutating func paragraph(_ content: NSAttributedString, extraTop: CGFloat = 0, allowsEmpty: Bool = false) {
        guard content.length > 0 || allowsEmpty else { return }
        let gap = pendingGap + extraTop
        pendingGap = 0

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.headIndent = indent
        paragraph.firstLineHeadIndent = markers.first?.x ?? indent
        // 符号之后跳到下一个符号、最后跳到内容的左边界。没有符号的段落不设制表位（正文里的制表符按默认的走）。
        if !markers.isEmpty {
            paragraph.tabStops = (markers.dropFirst().map(\.x) + [indent]).map {
                NSTextTab(textAlignment: .left, location: $0)
            }
        }
        if output.length > 0 {
            paragraph.paragraphSpacingBefore = max(0, gap - style.lineSpacing)
            output.append(NSAttributedString(string: "\n", attributes: [.font: style.bodyFont]))
        } else {
            topInset = gap
        }

        let line = NSMutableAttributedString()
        for marker in markers {
            line.append(NSAttributedString(string: marker.text + "\t",
                                           attributes: [.font: style.bodyFont, .foregroundColor: style.muted]))
        }
        markers.removeAll()
        line.append(Self.droppingLeadingBreak(content))
        let whole = NSRange(location: 0, length: line.length)
        line.addAttribute(.paragraphStyle, value: paragraph, range: whole)
        if !quoteBars.isEmpty {
            line.addAttribute(.markdownQuoteBars, value: quoteBars.map { NSNumber(value: Double($0)) }, range: whole)
            line.addAttribute(.markdownQuoteBarColor, value: style.quoteBar, range: whole)
        }
        output.append(line)
    }

    /// 一段、一格的开头就是行内代码：去掉它前面那个给折行用的零宽空格（`inlineCodeBreak`）。前面没有字，留着的话
    /// 代码一行排不下时会在它后面折，平白空出第一行（窄的表格列里常见）。
    private static func droppingLeadingBreak(_ content: NSAttributedString) -> NSAttributedString {
        guard content.string.hasPrefix(inlineCodeBreak) else { return content }
        let length = (inlineCodeBreak as NSString).length
        return content.attributedSubstring(from: NSRange(location: length, length: content.length - length))
    }

    // MARK: 行内

    private func inline(_ children: [Markup], _ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for child in children {
            switch child {
            case let text as Markdown.Text:
                // 没包成 Markdown 链接的网址（与路径）也能点。
                for segment in MarkdownAutolink.segments(in: text.string, paths: style.pathLinks) {
                    result.append(NSAttributedString(string: segment.text,
                                                     attributes: linked(attributes, segment.link?.url)))
                }
            case let strong as Strong:
                result.append(inline(Array(strong.children), adding(.bold, to: attributes)))
            case let emphasis as Emphasis:
                result.append(inline(Array(emphasis.children), adding(.italic, to: attributes)))
            case let code as InlineCode:
                var attributes = attributes
                let codeFont = codeFont ?? style.inlineCodeFont
                attributes[.font] = codeFont
                attributes[.foregroundColor] = style.heading
                attributes[.markdownInlineCode] = style.inlineCodeBackground
                attributes = linked(attributes, MarkdownAutolink.inlineCode(code.code, paths: style.pathLinks)?.url)
                guard style.inlineCodePadding > 0 else {
                    result.append(NSAttributedString(string: code.code, attributes: attributes))
                    break
                }
                // 两头各垫一个零宽的字，字距撑出「内边距 + 和旁边的字之间的空」；底色由 `MarkdownLayoutManager` 只画到内边距。
                var spacer = attributes
                spacer[.kern] = style.inlineCodePadding + Self.inlineCodeGap
                result.append(NSAttributedString(string: Self.inlineCodeBreak, attributes: [.font: codeFont]))
                result.append(NSAttributedString(string: Self.inlineCodeSpacer, attributes: spacer))
                result.append(NSAttributedString(string: code.code, attributes: attributes))
                result.append(NSAttributedString(string: Self.inlineCodeSpacer, attributes: spacer))
            case let link as Markdown.Link:
                // 只放行网址（`TerminalLink`），理由见 `MDInlineView`：回复来自模型，别的 scheme 点一下会拉起别的 App。
                var url: URL?
                if let destination = link.destination, case .web(let web) = TerminalLink.classify(destination) { url = web }
                result.append(inline(Array(link.children), linked(attributes, url)))
            case let image as Markdown.Image:
                var attributes = attributes
                attributes[.foregroundColor] = style.muted
                result.append(NSAttributedString(
                    string: String(localized: "[图片：\(image.source ?? "")]",
                                   comment: "Markdown 里没画出来的图片：占位文字，后面是图片地址"),
                    attributes: attributes))
            case is LineBreak:
                result.append(NSAttributedString(string: "\u{2028}", attributes: attributes))
            case is SoftBreak:
                result.append(NSAttributedString(string: " ", attributes: attributes))
            default:
                result.append(inline(Array(child.children), attributes))
            }
        }
        return result
    }

    private func linked(_ attributes: [NSAttributedString.Key: Any], _ url: URL?) -> [NSAttributedString.Key: Any] {
        guard let url else { return attributes }
        var attributes = attributes
        attributes[.link] = url
        attributes[.foregroundColor] = style.accent
        return attributes
    }

    private func adding(_ trait: NSFontDescriptor.SymbolicTraits,
                        to attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        guard let current = attributes[.font] as? NSFont else { return attributes }
        let font = ReadingFont.plain(current)
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        var attributes = attributes
        attributes[.font] = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        return attributes
    }
}
