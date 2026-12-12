import SwiftUI

/// Markdown 渲染的主题 token —— 颜色、字号、间距（两端共用的 `MarkdownBlocks` 只认它）。
///
/// 预设按平台各写一份（取各自的设计 token）：Mac 的 `.preview`（文件预览）/ `.chat`（侧栏 Agent 对话）/
/// `.console`（控制台）在 `MarkdownBlocks+Mac.swift`，iOS 的 `.mobile`（Agent 对话、文档预览）在
/// `uTermMobile/Screens/Agent/MAgentMarkdown.swift`。两端都有 `.transcript`：Code 标签页的记录（iOS 上也是控制台的聊天），
/// 间距比对话松（`AgentTranscriptMarkdown` 的默认值）。
struct MarkdownStyle {
    var textPrimary: Color
    var textSecondary: Color
    var textMuted: Color
    /// 正文段落色。预览 / 聊天都用主色，避免长文在深色 Markdown 预览里发灰。
    var bodyColor: Color
    var accent: Color
    var border: Color
    /// 分隔线、表格行之间的细线。
    var divider: Color
    var bgRaised: Color
    /// 块级代码背景独立于 inline code，避免聊天代码块误用固定终端黑底。
    var codeBlockBackground: Color
    var inlineCodeBackground: Color
    /// 表头的底色；`.clear` = 只加粗、不垫底（iOS：与首行之间已有细线）。
    var tableHeaderBackground: Color
    var cornerRadius: CGFloat
    /// 正文字体。nil = 跟外面给的 `.font`（Mac：控制台、预览各自设字号）；iOS 显式钉住（继承的默认 body 约 17pt，
    /// 会撑大正文、打乱标题层级）。
    var bodyFont: Font?
    var inlineCodeFont: Font
    /// h1…h6 的字号。都要不小于正文，否则 h3 以下比正文还小、层级倒挂。
    var headingSizes: [CGFloat]
    /// 标题上面多留的空（在块间距之外）：大标题（h1、h2）与小标题。标题和下面的正文贴近、和上一段拉开，读起来才分得出节。
    var headingTopSpacing: (major: CGFloat, minor: CGFloat)
    /// 顶层块之间的间距（段落与段落、段落与列表）。
    var blockSpacing: CGFloat
    /// 列表项之间、列表项里几块之间的间距。
    var listItemSpacing: CGFloat
    /// 段落行距。
    var lineSpacing: CGFloat
    /// 聊天皮肤用带顶栏（语言名 + 拷贝）与高亮的代码块；预览皮肤用纯等宽块。只 Mac 看它（iOS 一律带顶栏、不高亮）。
    var usesChatCodeBlock: Bool
    /// 行内代码底色左右各让出的空（只有 Mac 能连着选的那一套排版认它，`MarkdownAttributedBuilder`）。0 = 底色贴着字。
    var inlineCodePadding: CGFloat = 0
    /// 表格单元格的内边距。
    var tableCellPadding: (vertical: CGFloat, horizontal: CGFloat) = (4, 6)
    /// 表格单元格里的行内代码画成圆角小块（`MDTableCell`）。关着时同正文：`Text` 的底色，直角、贴着字。
    var tableCodeChips = false
    /// 开放式表格（照 Codex 的聊天排版）：没有外框、没有底色，表头下一道深一点的线、行与行之间一道浅线，
    /// 第一列贴左、列与列之间空一截；字比正文小（`tableFontSize`）。关着时是带圆角外框的表格。
    var opensTables = false
    /// 表格的字号；nil = 同正文。
    var tableFontSize: CGFloat?
    /// 开放式表格表头下面那道线；nil = `border`。行与行之间是 `divider`。
    var tableHeaderRule: Color?
    /// 列表内容离列表左边界多远（符号在这一截里靠右，和内容之间空 8）。nil = 按最宽的符号留位置（符号贴左、往里 4）。
    var listIndent: CGFloat?
    /// 引用块的文字离竖线左边多远（竖线宽 3 也在里面）。nil = 13（竖线 3 + 空 10）。
    var quoteIndent: CGFloat?
    /// 表格上面的空（只认排进文本视图的开放式表格）。nil = 同 `blockSpacing`。
    var tableSpacing: CGFloat?
    /// 带顶栏的代码块（`ChatCodeBlock`，只 Mac）的字号、行高、内边距、圆角；nil = 它自己的默认值（侧栏对话）。
    var codeBlock: CodeBlockMetrics?

    nonisolated struct CodeBlockMetrics: Equatable {
        var fontSize: CGFloat
        /// 行高是字号的几倍。
        var lineHeight: CGFloat
        var padding: CGFloat
        var cornerRadius: CGFloat
    }
}

/// 列表的排法（两端的 `MDBlockView.listView` 与 Mac 的 `MarkdownAttributedBuilder` 共用）：整体往里 4，符号和内容之间空 8。
nonisolated enum MarkdownListLayout {
    static let inset: CGFloat = 4
    static let markerGap: CGFloat = 8
}

/// markdown-core（`vendor/markdown-core`，会话记录以后的 Metal 渲染）的版式比例：间距、缩进、代码与表格的大小都是正文字号的倍数，
/// 照它的 `src/base/base.odin` 的 `metrics` 与 `src/layout/layout.odin` 的常量。记录现在的排版（TextKit / SwiftUI）
/// 按同一组比例推导（`MarkdownStyle.withBodyRatios`），换成 Metal 之后两条路看起来一样。
nonisolated enum MarkdownBodyRatios {
    /// 段前（段落与段落之间）。
    static let paragraph: CGFloat = 0.8
    /// 列表项之间。
    static let listItem: CGFloat = 0.2
    /// 列表一层的缩进。
    static let listIndent: CGFloat = 1.6
    /// 引用一层的缩进。
    static let quoteIndent: CGFloat = 1.5
    /// 表格上面的空。
    static let largeBlock: CGFloat = 1.6
    /// 代码（行内与代码块）的字号。
    static let codeSize: CGFloat = 0.9
    /// 代码块的行高（代码字号的倍数）。
    static let codeLineHeight: CGFloat = 1.3
    /// 标题上面的空 = 正文 × 0.6 + 标题字号 × 0.5（`layout.odin` 的 `space_above`）。
    static let headingAboveBody: CGFloat = 0.6
    static let headingAboveSelf: CGFloat = 0.5
    /// 表格格子的内边距：左右、上下。
    static let cellPaddingX: CGFloat = 0.75
    static let cellPaddingY: CGFloat = 0.5
    /// 代码块的内边距、圆角（点，不随字号）。
    static let codePadding: CGFloat = 16
    static let codeRadius: CGFloat = 16
}

extension MarkdownStyle {
    /// 按正文字号推导间距、缩进、代码与表格的大小（`MarkdownBodyRatios`）。正文字号、行距（`lineSpacing`）、标题字号由调用方先定好。
    ///
    /// markdown-core 的空是在「行框」之间量的：行框 = 正文 × 行高倍数，字在行框里上下居中。这里的间距是在字本身的行高之间量的
    /// （TextKit 段前距 = 间距 − 行距，SwiftUI 的 `VStack` 间距），行框比字多出的那截就是 `lineSpacing`。所以两段文字之间
    /// 要再加一份 `lineSpacing`（上一段的下半截、下一段的上半截），文字与表格之间加半份。
    func withBodyRatios(body: CGFloat) -> MarkdownStyle {
        typealias R = MarkdownBodyRatios
        var style = self
        let leading = lineSpacing
        style.blockSpacing = body * R.paragraph + leading
        style.listItemSpacing = body * R.listItem + leading
        // 标题：markdown-core 在标题上面空「正文 × 0.6 + 标题 × 0.5」，这里多留的空 = 那一截 − 段间距。
        // 大标题按 h2 算（记录里最常见的节标题），小标题按 h3。
        func headingExtra(_ level: Int) -> CGFloat {
            let size = headingSizes[min(level - 1, headingSizes.count - 1)]
            let above = body * R.headingAboveBody + size * R.headingAboveSelf + leading / 2
            return max(0, (above - style.blockSpacing).rounded())
        }
        style.headingTopSpacing = (major: headingExtra(2), minor: headingExtra(3))
        style.listIndent = body * R.listIndent
        style.quoteIndent = body * R.quoteIndent
        style.tableSpacing = body * R.largeBlock + leading / 2
        style.tableCellPadding = (vertical: body * R.cellPaddingY, horizontal: body * R.cellPaddingX)
        style.inlineCodeFont = .system(size: body * R.codeSize, design: .monospaced)
        style.codeBlock = CodeBlockMetrics(fontSize: body * R.codeSize, lineHeight: R.codeLineHeight,
                                           padding: R.codePadding, cornerRadius: R.codeRadius)
        return style
    }
}
