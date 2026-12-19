import CoreGraphics
import SwiftUI
import UDesignKit

// 各处的文档长什么样：只有字号、行高、栏宽、两边留的空、标题比例和底色，颜色都是 `Colors.document(on:)`。

extension MarkdownDocumentStyle {
    /// Code 标签页的会话记录：Mac 正文 14、行高 21（1.5 倍），一栏最宽 780、两边至少留 28；iOS 正文跟着「文字大小」
    /// （默认 17）、两边留 16。标题按对话界面的比例（`TranscriptPlatform.headingScale`）。
    static var transcript: Self {
        let scale = TranscriptPlatform.headingScale
        return Self(bodySize: .dynamicType, pagePadding: AgentTranscriptStyle.platform.columnPadding,
                    headingScale: [scale.0, scale.1, scale.2, scale.3, scale.4, scale.5],
                    colors: .document(on: MarkdownPlatformColor(UD.card)))
    }

    /// Markdown 文件的预览：字号、一栏同会话记录，标题照写文档的比例（核心自己的）；底色是它坐的那一面：Mac 同编辑器，
    /// iOS 是文件标签的底。
    static var preview: Self {
        #if canImport(AppKit)
        let surface = EditorTheme.background
        #else
        let surface = MarkdownPlatformColor(UD.panel)
        #endif
        return Self(bodySize: .dynamicType, pagePadding: AgentTranscriptStyle.platform.columnPadding,
                    colors: .document(on: surface))
    }

    /// 卡片里的一段字（按内容定高）：一栏占满，留空归卡片，底是卡面；`secondary`：用次一级的颜色（备注）。
    func inCard(secondary: Bool) -> Self {
        var style = self
        style.columnWidth = nil
        style.pagePadding = 0
        style.colors = .document(on: MarkdownPlatformColor(UD.card))
        if secondary { style.colors.text = style.colors.secondary }
        return style
    }
}

#if os(macOS)
extension MarkdownDocumentStyle {
    /// 工作区右侧的 Agent：正文 13（系统正文档）、行高约 19、两边留 14。
    static var agentSidebar: Self {
        Self(bodySize: .points(13), lineHeight: 1.46, pagePadding: 14, headingScale: [22, 18, 16, 14, 13, 12].map { $0 / 13 },
             colors: .document(on: MarkdownPlatformColor(UD.panel)))
    }

    /// 终端窗口的 Agent 模式：同侧栏，一栏最宽 760、两边至少留 24，坐在终端窗口的内容卡里。
    static var terminalAgent: Self {
        var style = agentSidebar
        style.columnWidth = 760
        style.pagePadding = 24
        style.colors = .document(on: MarkdownPlatformColor(UD.card))
        return style
    }

    /// 控制台的聊天：正文 14、行高约 1.66 倍、一栏最宽 760、两边至少留 18，坐在 Code 标签页的内容卡里。
    static var console: Self {
        Self(bodySize: .points(14), lineHeight: 1.66, columnWidth: 760, pagePadding: 18,
             headingScale: [22, 19, 17, 15, 14, 14].map { $0 / 14 }, colors: .document(on: MarkdownPlatformColor(UD.card)))
    }

    /// 控制台计划卡片里的一段字（说明、详情、要发出的内容、Claude 的备注）：同控制台的聊天，换个字号。
    static func consoleCard(size: CGFloat = 14, secondary: Bool = false) -> Self {
        var style = console
        style.bodySize = .points(size)
        return style.inCard(secondary: secondary)
    }
}
#endif
