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
}
