import CoreGraphics
import SwiftUI
import UDesignKit
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

// 聊天界面（整段对话画成一个 Metal 文档）的样子：各界面一份读数（正文字号、行高、栏宽、两边留的空、标题比例、各色，
// 其中有你说的话的气泡底色），照换过去之前那一界面的读数填。两端共用这个结构，值各自写（颜色取各自平台的 token）。

extension MarkdownDocumentStyle {
    struct ChatPreset {
        var bodySize: BodySize
        /// 行高是正文字号的几倍。
        var lineHeight: Double
        /// 一栏最宽多少点。
        var columnWidth: CGFloat
        /// 一栏两边至少留的空。
        var pagePadding: CGFloat
        /// 一到六级标题是正文的几倍。
        var headingScale: [Double]
        var colors: Colors
    }

    static func chat(_ preset: ChatPreset) -> MarkdownDocumentStyle {
        var style = MarkdownDocumentStyle(bodySize: preset.bodySize, pagePadding: preset.pagePadding,
                                          headingScale: preset.headingScale, colors: preset.colors)
        style.lineHeight = preset.lineHeight
        style.columnWidth = preset.columnWidth
        return style
    }
}

#if canImport(AppKit)
extension MarkdownDocumentStyle.ChatPreset {
    /// Mac 工作区右侧的 Agent（`AssistantView`）：照换过去之前的读数（旧渲染器的 `MarkdownStyle.chat`）——
    /// 正文 13（系统正文档）、行距 3（行高约 19，1.46 倍）、两边留 14、标题 22 / 18 / 16 / 14 / 13 / 12；
    /// 字色、代码底、分隔线取 `UD`；你说的话的气泡是强调色淡底（`UD.accentTint`，叠到面板底色上）。
    static var agentSidebar: Self {
        Self(bodySize: .points(13), lineHeight: 1.46, columnWidth: 780, pagePadding: 14,
             headingScale: [22, 18, 16, 14, 13, 12].map { $0 / 13 },
             colors: .init(text: NSColor(UD.text), secondary: NSColor(UD.text2), link: NSColor(UD.accent),
                           codeBackground: NSColor(UD.inputBg), codeBorder: NSColor(UD.border),
                           codeBlock: NSColor(UD.inputBg), rule: NSColor(UD.border), quoteBar: .tertiaryLabelColor,
                           selection: .selectedTextBackgroundColor, selectionEdge: .controlAccentColor,
                           find: .findHighlightColor, bubble: NSColor(UD.accentTint), surface: NSColor(UD.panel)))
    }

    /// Mac 终端窗口的 Agent 模式（`TerminalAgentView`）：正文 13（同侧栏），一栏最宽 760、居中，两边至少留 24；
    /// 坐在终端窗口的内容卡里，底色是卡面（`UD.card`）；你说的话的气泡同原来的 `UD.accentSoft`。
    static var terminalAgent: Self {
        var preset = agentSidebar
        preset.columnWidth = 760
        preset.pagePadding = 24
        preset.colors.bubble = NSColor(UD.accentSoft)
        preset.colors.surface = NSColor(UD.card)
        return preset
    }

    /// Mac 控制台的聊天（`ConsoleChatView`）：照换过去之前的读数（旧渲染器的 `MarkdownStyle.console`）——正文 14、
    /// 行距 6.5（约 1.66 倍行高）、一栏最宽 760、两边至少留 18，标题 22 / 19 / 17 / 15 / 14 / 14；坐在 Code 标签页的
    /// 内容卡里（`UD.card`）；你的消息的气泡同原来的 `UD.fillSoft`。
    static var console: Self {
        Self(bodySize: .points(14), lineHeight: 1.66, columnWidth: 760, pagePadding: 18,
             headingScale: [22, 19, 17, 15, 14, 14].map { $0 / 14 },
             colors: .init(text: NSColor(UD.text), secondary: NSColor(UD.text2), link: NSColor(UD.accent),
                           codeBackground: NSColor(UD.inputBg), codeBorder: NSColor(UD.border),
                           codeBlock: NSColor(UD.inputBg), rule: NSColor(UD.border), quoteBar: .tertiaryLabelColor,
                           selection: .selectedTextBackgroundColor, selectionEdge: .controlAccentColor,
                           find: .findHighlightColor, bubble: NSColor(UD.fillSoft), surface: NSColor(UD.card)))
    }

    /// 控制台计划卡片里的一段字（说明、详情、要发出的内容、Claude 的备注；`MarkdownDocument` 按内容定高）：同控制台的聊天
    /// （`.console`）换个字号（原来是 14 / 13 / 12.5），一栏占满卡片（留空归卡片），底是卡面；`secondary`：字用次一级的颜色（备注）。
    static func consoleCard(size: CGFloat = 14, secondary: Bool = false) -> Self {
        var preset = console
        preset.bodySize = .points(size)
        preset.columnWidth = 10_000
        preset.pagePadding = 0
        if secondary { preset.colors.text = NSColor(UD.text2) }
        return preset
    }
}
#endif
