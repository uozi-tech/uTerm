import SwiftUI
import UIKit
import Markdown
import UDesignKit

/// Markdown 在 iOS 上：渲染内核是两端共用的 `MarkdownBlocks`（`uTerm/Features/Preview/Views/Markdown/`），这里只有
/// iOS 的预设（`.mobile`，取 `M` token）、流式包装、代码块（高亮走 `MCodeBlockHighlighter`；用
/// `UIPasteboard` 拷贝）与图片（读图者直接给 `UIImage`）。图片默认按替代文字内联（聊天不读远端图片）；文档预览经环境
/// 放进读图者（`markdownImageLoader`），段落里的图就画成图。

extension MarkdownStyle {
    /// iOS 的 Agent 对话、文档预览。正文钉 15pt（继承的默认 body 约 17pt，会撑大正文、打乱标题层级）。
    /// 间距同原来：流式时一批长高的量要小于贴底跟随的容差（同 Mac 的 `.chat`）。
    static var mobile: MarkdownStyle { cached(loose: false) }

    /// Code 标签页的记录、控制台的聊天（`AgentTranscriptMarkdown` 的默认值）：行距、段距、列表项之间都留出呼吸
    /// （2026-11-29 用户反馈「太挤」）。
    static var transcript: MarkdownStyle { cached(loose: true) }

    /// 按「文字大小」档位与强调色各建一份、记下来：字号在建字体时读当前档位（`M.sans`），存成一个常量就停在第一次的档位上；
    /// 每次现建又会让记录里每一行的块都重新求值（样式里的字体每次是新的，SwiftUI 比对不出没变）。
    /// 读档位和强调色时注册了观察，任何一样一变，用它的视图照样重画。
    private static func cached(loose: Bool) -> MarkdownStyle {
        let key = MobileStyleKey(textSize: AppTextScale.shared.dynamicTypeSize, accent: AccentState.shared.selected,
                                 loose: loose)
        if let style = mobileStyles[key] { return style }
        var style = makeMobile()
        if loose {
            // 行距 5（正文 15 行高约 23）；段距、列表、引用、表格格子、行内代码按 markdown-core 的正文字号倍数推导，同 Mac 的
            // `.transcript`（`MarkdownStyle.withBodyRatios`）。代码块是 iOS 自己的（`MarkdownCodeBlockView`），不认 `codeBlock`。
            style.lineSpacing = 5
            style = style.withBodyRatios(body: mobileBodySize)
            // 行内代码照样跟着「文字大小」缩放。
            style.inlineCodeFont = M.mono(mobileBodySize * MarkdownBodyRatios.codeSize)
        }
        mobileStyles[key] = style
        return style
    }

    /// iOS 记录的正文字号（`makeMobile` 的 `bodyFont`）。
    private static let mobileBodySize: CGFloat = 15

    private struct MobileStyleKey: Hashable {
        var textSize: DynamicTypeSize
        var accent: AccentColor
        var loose: Bool
    }

    @MainActor private static var mobileStyles: [MobileStyleKey: MarkdownStyle] = [:]

    private static func makeMobile() -> MarkdownStyle {
        MarkdownStyle(
            textPrimary: M.text,
            textSecondary: M.text2,
            textMuted: M.text3,
            bodyColor: M.text,
            accent: M.accent,
            border: M.border,
            divider: M.divider,
            bgRaised: M.panelHi,
            codeBlockBackground: M.inputBg,
            // 浅色下 inputBg(#FFFFFF) 与气泡 panel(#FFFFFF) 同色，内联 code 的底看不出；panelHi 两档都与气泡底有对比。
            inlineCodeBackground: M.panelHi,
            tableHeaderBackground: .clear,
            cornerRadius: MRadius.xs,
            bodyFont: M.sans(mobileBodySize),
            inlineCodeFont: M.mono(15),
            headingSizes: [24, 20, 18, 16, 15, 15],
            headingTopSpacing: (major: 6, minor: 2),
            blockSpacing: 8,
            listItemSpacing: 4,
            lineSpacing: 3,
            usesChatCodeBlock: true)
    }
}

// MARK: - 流式渲染包装

/// 流式 Markdown：流式中按长度降频重解析；落定后立即最终解析。
/// 节流器与 macOS `StreamingMarkdownView` 共用 `StreamingMarkdownRenderer`，这里打开两个 iOS 选项：
///  - 节流间隔随文本长度放大（几十 KB 的长回复按固定 100ms 整段重解析会占掉主线程一大块）；
///  - 落定消息的解析结果按全文缓存（懒栈回收后再出现会重新 `onAppear`，命中缓存就不用重解析）。
///
/// 节流窗口里解析的是 renderer 存着的最新文本：改前定时任务捕获的是排队时的旧 View 值，
/// 流式中一直落后一个窗口。
struct MStreamingMarkdown: View {
    let text: String
    let isStreaming: Bool

    @State private var renderer = StreamingMarkdownRenderer(scalesDelayWithLength: true,
                                                            settledCache: .shared)
    @Environment(\.markdownImageLoader) private var imageLoader

    var body: some View {
        MarkdownBlocks(document: renderer.document, style: .mobile, imageLoader: imageLoader, isStreaming: isStreaming)
            .onAppear { renderer.renderImmediately(text, isStreaming: isStreaming) }
            .onChange(of: text) { _, newText in
                renderer.update(newText, isStreaming: isStreaming)
            }
            .onChange(of: isStreaming) { _, streaming in
                renderer.update(text, isStreaming: streaming)
            }
            .onDisappear { renderer.cancel() }
    }
}

// MARK: - 图片

/// 给 Markdown 读图的人（文档预览标签：读同一台主机上的文件）。没有时图片按替代文字内联。
/// Mac 那份同名，读的是字节（`MarkdownRenderer.swift`）；这里直接给图。
typealias MarkdownImageLoader = @MainActor (String) async throws -> UIImage

extension EnvironmentValues {
    @Entry var markdownImageLoader: MarkdownImageLoader? = nil
}

/// 一张图（`MarkdownBlocks` 在 iOS 上画图用它）。
struct MarkdownImageBlockView: View {
    let image: Markdown.Image
    let style: MarkdownStyle
    var imageLoader: MarkdownImageLoader?
    /// 包着这张图的链接：点图打开（只认网址，见 `MDImageLink`）。
    var link: String? = nil
    /// 和别的图排在一行时限一个宽度（行布局按理想尺寸排，不限的话大图会撑出屏幕）；单独一张时铺满可用宽度为止。
    var maxWidthInRow: CGFloat? = nil

    private enum Phase { case loading, loaded(UIImage), failed }
    @State private var phase = Phase.loading

    private var source: String { image.source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private var label: String { image.plainText.isEmpty ? source : image.plainText }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView()
                    .frame(minWidth: 44, maxWidth: maxWidthInRow == nil ? .infinity : 44, minHeight: 44)
            case .loaded(let image):
                MDFittedImageLayout(intrinsic: image.size, maxWidth: maxWidthInRow) {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                }
                .clipShape(RoundedRectangle(cornerRadius: style.cornerRadius))
                .accessibilityLabel(Text(verbatim: label))
            case .failed:
                Label {
                    Text(verbatim: label)
                } icon: {
                    Image(systemName: "photo")
                }
                .font(M.sans(13))
                .foregroundStyle(style.textMuted)
            }
        }
        .frame(maxWidth: maxWidthInRow == nil ? .infinity : nil, alignment: .leading)
        .modifier(MDImageLink(link: link))
        .task(id: source) {
            guard let imageLoader else { phase = .failed; return }
            phase = .loading
            do {
                phase = .loaded(try await imageLoader(source))
            } catch {
                phase = .failed
            }
        }
    }
}

// MARK: - 聊天代码块

/// 代码块（`MarkdownBlocks` 在 iOS 上画代码块用它）：顶栏（语言名 + 拷贝）+ 等宽正文（自动换行）。
/// 结构同 macOS 的 `ChatCodeBlock`：流式中纯文本，落定后高亮（`MCodeBlockHighlighter`，与 Mac 同一套 token）；
/// 随主题取色而非强制深色。
struct MarkdownCodeBlockView: View {
    let code: String
    let language: String?
    let isStreaming: Bool
    let style: MarkdownStyle

    @State private var copied = false
    /// 每拷贝一次加一：「已拷贝」的复位挂在它上面（`.task(id:)`），连点两下时第一次的计时器不会提前复位。
    @State private var copiedToken = 0

    private var trimmed: String { code.trimmingCharacters(in: .newlines) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: MRadius.md, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // 正文单独一个视图：拷贝状态变了不重求它。
            MarkdownCodeBody(code: trimmed, language: language, isStreaming: isStreaming, style: style)
        }
        .background { shape.fill(style.codeBlockBackground) }
        .clipShape(shape)
        .task(id: copiedToken) {
            guard copiedToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private var header: some View {
        HStack {
            Text(language?.isEmpty == false ? language! : "code")
                .font(M.mono(10.5)).foregroundStyle(style.textMuted)
            Spacer()
            Button {
                UIPasteboard.general.string = trimmed
                copied = true
                copiedToken += 1
            } label: {
                HStack(spacing: 4) {
                    MIcon(name: copied ? "check" : "copy", size: 11, color: copied ? M.success : M.text3)
                    Text(copied ? "已拷贝" : "拷贝")
                        .font(M.sans(10.5)).foregroundStyle(copied ? M.success : M.text3)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? "已拷贝代码" : "拷贝代码")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(style.divider).frame(height: 1) }
    }
}

/// 代码块正文：流式中纯文本（每个 token 都重解析不值），落定后高亮。
private struct MarkdownCodeBody: View {
    let code: String
    let language: String?
    let isStreaming: Bool
    let style: MarkdownStyle

    var body: some View {
        Group {
            if !isStreaming, let highlighted = MCodeBlockHighlighter.attributed(code: code, fenceTag: language) {
                Text(highlighted)
            } else {
                Text(verbatim: code)
            }
        }
        .font(M.mono(12))
        .foregroundStyle(style.textPrimary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 代码永远从左往右排：从右到左的界面语言下也左起（顶栏照常跟界面镜像）。
        .environment(\.layoutDirection, .leftToRight)
    }
}
