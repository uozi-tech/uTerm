import AppKit
import Markdown
import SwiftUI
import UDesignKit

// `MarkdownBlocks`（两端共用）在 Mac 上的那一半：预设、代码块、图片。iOS 的在 `MAgentMarkdown.swift`。

extension MarkdownStyle {
    /// 文件预览：跟随外观，字号由外面给。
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
    /// 行距、段距、列表项之间留出呼吸（≈ 行高 1.7）。记录一段常常很长、带标题、列表和表格，挤在一起读不下去
    /// （2026-11-29、2026-12-11 用户三次反馈「太挤」「字太小」）。行内代码小一号、底色左右留空；表格行高放宽；
    /// 标题都不小于正文。
    static let transcript: MarkdownStyle = {
        var style = MarkdownStyle.chat
        style.headingSizes = [22, 19, 17, 15, 14, 14]
        style.headingTopSpacing = (major: 20, minor: 12)
        style.blockSpacing = 16
        style.listItemSpacing = 9
        style.lineSpacing = 7
        style.inlineCodeFont = .system(size: 13, design: .monospaced)
        style.inlineCodePadding = 4
        style.tableCellPadding = (vertical: 8, horizontal: 12)
        return style
    }()

    /// 控制台的聊天（工作流的报告、计划）：比记录读得久，字大一号、行距与段距再放宽。
    /// 正文字号由外面的 `.font` 给（`ConsoleMarkdown`），这里管间距；标题都不小于正文的 14。
    static let console: MarkdownStyle = {
        var style = MarkdownStyle.transcript
        style.headingSizes = [22, 19, 17, 15, 14, 14]
        style.headingTopSpacing = (major: 14, minor: 8)
        style.blockSpacing = 14
        style.listItemSpacing = 7
        style.lineSpacing = 6.5
        style.inlineCodeFont = .system(size: 13, design: .monospaced)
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

/// 一张图：读字节、解码成 `NSImage`。读不到在原地说明原因（预览里看得到哪张图坏了）。
struct MarkdownImageBlockView: View {
    let image: Markdown.Image
    let style: MarkdownStyle
    var imageLoader: MarkdownImageLoader?
    /// 包着这张图的链接：点图打开（只认网址，见 `MDImageLink`）。
    var link: String? = nil
    /// 和别的图排在一行时限的宽度（行布局按理想尺寸排）；nil = 单独一张，铺满可用宽度为止。
    var maxWidthInRow: CGFloat? = nil

    @State private var phase: Phase = .idle

    var body: some View {
        // Alt text is preserved for accessibility instead of rendered as a
        // visible gray caption (see MarkdownImageCaptionTests).
        content
            .accessibilityLabel(accessibilityLabel)
            .frame(maxWidth: maxWidthInRow == nil ? .infinity : nil, alignment: .leading)
            .modifier(MDImageLink(link: link))
            .task(id: source) {
                await load()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .idle, .loading:
            if maxWidthInRow == nil {
                loadingView
            } else {
                ProgressView().controlSize(.small).frame(width: 44, height: 44)
            }
        case .loaded(let image):
            MDLoadedImageView(image: image, style: style, maxWidthInRow: maxWidthInRow)
        case .failed(let message):
            if maxWidthInRow == nil {
                failureView(message)
            } else {
                // 一行里的小图（多半是徽章）读不到：只留图标和替代文字，原因在悬停提示里。
                Label(accessibilityLabel, systemImage: "photo")
                    .font(UD.caption)
                    .foregroundStyle(style.textMuted)
                    .help(message)
            }
        }
    }

    private var loadingView: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(style.bgRaised)
            .frame(maxWidth: .infinity, minHeight: 120)
            .overlay {
                VStack(spacing: 8) {
                    UDIndeterminateBar()
                        .frame(width: 120)
                    Text("正在加载图片…")
                        .font(UD.caption)
                        .foregroundStyle(style.textMuted)
                }
            }
    }

    private func failureView(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(style.textMuted)
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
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
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(style.border, lineWidth: 0.5) }
    }

    private var source: String {
        image.source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 无障碍标签：优先用图片的 alt 文本，缺失时回落到图片地址。
    private var accessibilityLabel: String {
        image.plainText.isEmpty ? source : image.plainText
    }

    @MainActor
    private func load() async {
        guard !source.isEmpty else {
            phase = .failed(String(localized: "图片地址为空"))
            return
        }
        guard let imageLoader else {
            phase = .failed(String(localized: "图片预览不可用"))
            return
        }

        phase = .loading
        do {
            let data = try await imageLoader(source)
            guard let loaded = await MarkdownImageDecoder.decode(data) else {
                phase = .failed(String(localized: "无法解码图片"))
                return
            }
            phase = .loaded(loaded)
        } catch {
            phase = .failed(String(localized: "图片加载失败：\(FriendlyError.describe(error))"))
        }
    }

    private enum Phase {
        case idle
        case loading
        case loaded(NSImage)
        case failed(String)
    }
}

private struct MDLoadedImageView: View {
    let image: NSImage
    let style: MarkdownStyle
    var maxWidthInRow: CGFloat? = nil

    var body: some View {
        MDFittedImageLayout(intrinsic: image.size, maxWidth: maxWidthInRow) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
        }
        .background(style.bgRaised)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(style.border, lineWidth: 0.5) }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
