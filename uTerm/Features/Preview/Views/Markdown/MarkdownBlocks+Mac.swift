import AppKit
import Markdown
import SwiftUI
import UDesignKit

// `MarkdownBlocks`（两端共用）在 Mac 上的那一半：预设、代码块、整段一张图的卡片。iOS 的在 `MAgentMarkdown.swift`。

extension MarkdownStyle {
    /// 聊天皮肤的底（`.chat` 从它改）：跟随外观，字号由外面给。文件预览已经不用它（Metal，`MarkdownDocumentStyle.preview`）。
    static let preview = MarkdownStyle(
        textPrimary: UD.text,
        textSecondary: UD.text2,
        textMuted: UD.text3,
        bodyColor: UD.text,
        accent: UD.accent,
        border: UD.border,
        divider: UD.border,
        bgRaised: UD.panelHi,
        codeBlockBackground: UD.inputBg,
        inlineCodeBackground: UD.inputBg,
        tableHeaderBackground: UD.panelHi,
        cornerRadius: 5,
        bodyFont: nil,
        inlineCodeFont: .system(.body, design: .monospaced),
        headingSizes: [22, 18, 16, 14, 13, 12],
        headingTopSpacing: (major: 8, minor: 4),
        blockSpacing: 10,
        listItemSpacing: 4,
        lineSpacing: 0,
        usesChatCodeBlock: false)

    /// 侧栏的 Agent 对话：带顶栏的代码块，间距同原来。
    ///
    /// 不放宽：流式时每一批长高的量要小于贴底跟随的容差（`AgentScrollPolicy.bottomTolerance`，96pt），
    /// 行距、段距加大后一批就超过它，视口跟不住、停在最新输出上方（`AgentChatTailFollowTests`）。
    static let chat: MarkdownStyle = {
        var style = MarkdownStyle.preview
        style.blockSpacing = 8
        style.usesChatCodeBlock = true
        style.lineSpacing = 3
        return style
    }()

    /// Code 标签页的记录（`AgentTranscriptMarkdown` 的默认值）：正文 14（`AgentTranscriptStyle.proseFont`），
    /// 行高 21（1.5 倍）。记录一段常常很长、带标题、列表和表格，挤在一起读不下去（2026-11-29、2026-12-11 用户三次反馈
    /// 「太挤」「字太小」）。段距、列表、引用、表格、代码的大小按 markdown-core 的「正文字号倍数」推导
    /// （`withBodyRatios`，2026-12-12 用户定：和以后的 Metal 渲染对齐）；标题都不小于正文。
    static let transcript: MarkdownStyle = {
        var style = MarkdownStyle.chat
        // 正文 14pt、行高 21（SF Pro 14pt 本身行高 17，再加 4）：照 Claude Code Desktop（正文 14/20、长文 1.4～1.6 倍），
        // 取 1.5 倍（2026-12-12 用户定「14 配 21」）。
        style.headingSizes = [20, 17.5, 16, 14.5, 14, 14]
        style.lineSpacing = 4
        style = style.withBodyRatios(body: transcriptBodySize)
        style.inlineCodePadding = 4
        // 表格、图片的圆角跟代码块一样圆，不显得方正（2026-12-11 用户报「太方正」）。
        style.cornerRadius = style.codeBlock?.cornerRadius ?? style.cornerRadius
        // 代码块、表头不垫灰底，只留边框与分隔线（2026-12-11 用户定：记录里的内容块用边框，不用灰底）。行内代码照旧垫底。
        style.codeBlockBackground = .clear
        style.tableHeaderBackground = .clear
        // 行内代码的底色淡一档（表格里一格一块，深了一片灰），表格里的也画成圆角小块。
        style.inlineCodeBackground = UD.inputBgSoft
        style.tableCodeChips = true
        // 表格照 Codex：开放式、字比正文小一点。格子的内边距按正文推导（上下 0.5、左右 0.75，列间是两份左右）。
        // 原来照 Codex 取正文的 0.875（12.25），2026-12-12 用户报「表格的字有点小」，改 13。
        style.opensTables = true
        style.tableFontSize = 13
        style.tableHeaderRule = UD.borderHi
        style.divider = UD.border
        return style
    }()

    /// 记录的正文字号（同 `AgentTranscriptStyle.proseFont`、Metal 那边的 `MarkdownDocumentStyle.transcriptBodySize`）。
    nonisolated static var transcriptBodySize: CGFloat { MarkdownDocumentStyle.transcriptBodySize }

    /// 控制台的聊天（工作流的报告、计划）：比记录读得久，标题大一号、行距再放宽。
    /// 正文字号由外面的 `.font` 给（`ConsoleMarkdown.fontSize`），间距照记录的比例按它和这里的行距重新推导；标题都不小于正文的 14。
    static let console: MarkdownStyle = {
        var style = MarkdownStyle.transcript
        style.headingSizes = [22, 19, 17, 15, 14, 14]
        style.lineSpacing = 6.5
        style = style.withBodyRatios(body: ConsoleMarkdown.fontSize)
        style.cornerRadius = style.codeBlock?.cornerRadius ?? style.cornerRadius
        return style
    }()
}

/// 代码块：聊天皮肤带顶栏（语言名 + 拷贝）与高亮（`ChatCodeBlock`），预览皮肤纯等宽。
struct MarkdownCodeBlockView: View {
    let code: String
    let language: String?
    let isStreaming: Bool
    let style: MarkdownStyle

    var body: some View {
        if style.usesChatCodeBlock {
            ChatCodeBlock(code: code, language: language, isStreaming: isStreaming, style: style)
        } else {
            Text(code.trimmingCharacters(in: .newlines))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(style.textSecondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                // 代码永远从左往右排，从右到左的界面语言下也左起。
                .environment(\.layoutDirection, .leftToRight)
                .background(style.codeBlockBackground)
                .clipShape(RoundedRectangle(cornerRadius: style.cornerRadius))
        }
    }
}

/// 整段只有一张图（聊天里）：聊天不读图，画一张卡说明「图片预览不可用」，带着图的地址。替代文字不画成看得见的说明
/// （留给读屏，见 `MarkdownImageCaptionTests`）。包着网址链接的，点卡打开（`MDImageLink`）。
struct MarkdownImageBlockView: View {
    let image: Markdown.Image
    let style: MarkdownStyle
    /// 包着这张图的链接：点图打开（只认网址，见 `MDImageLink`）。
    var link: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(style.textMuted)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.isEmpty ? String(localized: "图片地址为空") : String(localized: "图片预览不可用"))
                    .font(UD.caption)
                    .foregroundStyle(style.textSecondary)
                Text(source)
                    .font(UD.mono(10.5))
                    .foregroundStyle(style.textMuted)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.bgRaised)
        .clipShape(RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous).stroke(style.border, lineWidth: 0.5) }
        .accessibilityLabel(accessibilityLabel)
        .modifier(MDImageLink(link: link))
    }

    private var source: String {
        image.source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 无障碍标签：优先用图片的 alt 文本，缺失时回落到图片地址。
    private var accessibilityLabel: String {
        image.plainText.isEmpty ? source : image.plainText
    }
}
