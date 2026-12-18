import SwiftUI
import UDesignKit
import UIKit

extension MarkdownDocumentStyle.ChatPreset {
    /// iOS 终端标签里的 Agent（`MobileAgentChat`）：照换过去之前的读数（旧渲染器的 `MarkdownStyle.mobile`）——正文 15
    /// 跟着「文字大小」放缩、行距 3（约 1.2 倍行高再加 3，取 1.4 倍）、一栏最宽 680（`M.readableWidth`）、两边留 16，
    /// 标题 24 / 20 / 18 / 16 / 15 / 15；底色是终端那一面（`M.surface`）。你说的话的气泡原来是强调色实底白字，核心画的气泡
    /// 字是正文颜色，换成强调色淡底（同 Mac）。
    static var mobileAgent: Self {
        Self(bodySize: .scaled(15), lineHeight: 1.4, columnWidth: M.readableWidth, pagePadding: 16,
             headingScale: [24, 20, 18, 16, 15, 15].map { $0 / 15 },
             colors: .init(text: UIColor(M.text), secondary: UIColor(M.text2), link: UIColor(M.accent),
                           codeBackground: UIColor(M.panelHi), codeBorder: UIColor(M.border),
                           codeBlock: UIColor(M.inputBg), rule: UIColor(M.divider), quoteBar: .tertiaryLabel,
                           selection: UIColor.tintColor.withAlphaComponent(0.25), selectionEdge: .tintColor,
                           find: UIColor.systemYellow.withAlphaComponent(0.45), bubble: UIColor(UD.accentTint),
                           surface: UIColor(M.surface)))
    }
}

extension MarkdownDocumentStyle {
    /// iOS 控制台的聊天（`MobileConsoleTranscript`）：同 Code 标签页的会话记录（`.transcript`：正文跟着「文字大小」、两边 16），
    /// 底色是控制台这一页的 `M.bg`，你的消息的气泡同原来的 `M.fillSoft`。
    static var consoleMobile: MarkdownDocumentStyle {
        var style = MarkdownDocumentStyle.transcript
        style.colors.bubble = UIColor(M.fillSoft)
        style.colors.surface = UIColor(M.bg)
        return style
    }

    /// iOS 控制台计划卡片里的一段字（说明、详情、要发出的内容、Claude 的备注；`MarkdownDocument` 按内容定高）：
    /// 同控制台的聊天，一栏占满卡片（留空归卡片），底是卡面（`M.card`）；`secondary`：字用次一级的颜色（备注）。
    static func consoleCardMobile(secondary: Bool = false) -> MarkdownDocumentStyle {
        var style = MarkdownDocumentStyle.consoleMobile
        style.pagePadding = 0
        style.columnWidth = 10_000
        style.colors.surface = UIColor(M.card)
        if secondary { style.colors.text = UIColor(M.text2) }
        return style
    }
}
