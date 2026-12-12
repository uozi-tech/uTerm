import UDesignKit
// uTerm/Views/Markdown/ChatCodeBlock.swift
import SwiftUI
import AppKit

/// 聊天代码块：顶栏（语言名 + 复制）+ 高亮正文。
/// 流式中只渲染纯等宽（不跑高亮），落定后做一次高亮，避免每 token 重 parse。
struct ChatCodeBlock: View {
    static let containerCornerRadius = UD.Radius.lg

    let code: String
    let language: String?
    let isStreaming: Bool
    let style: MarkdownStyle

    @State private var copied = false
    /// 每拷贝一次加一：「已拷贝」的复位挂在它上面（`.task(id:)`），连点两下时第一次的计时器不会提前复位。
    @State private var copiedToken = 0
    /// 整块一个 `onHover`：既门控 tooltip，也让复制钮的按压反馈有处可依。
    @State private var isHovering = false

    private var trimmed: String { code.trimmingCharacters(in: .newlines) }
    private var containerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: style.codeBlock?.cornerRadius ?? Self.containerCornerRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // 正文单独一个视图：`isHovering` / `copied` 变了（指针进出、滚动时代码块从指针下滑过）不重算它，
            // 不在主线程上把整块重新高亮一遍。
            ChatCodeBody(code: trimmed, language: language, isStreaming: isStreaming, style: style)
        }
        .background { containerShape.fill(style.codeBlockBackground) }
        .clipShape(containerShape)
        .overlay { containerShape.strokeBorder(style.border, lineWidth: 1) }
        .onHover { isHovering = $0 }
        .task(id: copiedToken) {
            guard copiedToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    /// 复制钮**保持 `Button`**。试过按 uTable playbook §四 第 2 层把它换成
    /// `onTapGesture` + 手工 AX，同轮读数是反的（`docs/scroll-perf-findings.md`
    /// 「Agent 消息流」§反例）：`Button` 一去，命中不再早早落在真控件上，
    /// hitTest p50 473 → 664µs；而且整棵消息树套着 `.textSelection(.enabled)`，
    /// 「复制」两个字从按钮标签变成可选文本后，每个代码块反而多长出一个
    /// `SelectionTextField`（803 → 817 个 NSView）。留下的只有 tooltip 那一半。
    private var header: some View {
        HStack {
            Text(language?.isEmpty == false ? language! : "code")
                .font(.system(size: 10.5))
                .foregroundStyle(style.textMuted)
            Spacer()
            Button(action: copy) {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    Text(copied ? "已拷贝" : "拷贝")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(copied ? UD.success : style.textMuted)
            }
            .buttonStyle(.udPlain)
            .accessibilityLabel(copied ? "已拷贝代码" : "拷贝代码")
            // tooltip 走悬停门控：`NSToolTipManager` 每个滚动 tick 都要全量重算
            // 全窗的 tooltip 区域，一条回复里七八个代码块就是七八块常驻区域。
            .help(whenHovering: isHovering, String(localized: "拷贝代码"))
        }
        // 语言名和下面的代码左边对齐。
        .padding(.horizontal, style.codeBlock?.padding ?? ChatCodeBody.defaultPadding)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(style.border).frame(height: 1) }
    }

    private func copy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(trimmed, forType: .string)
        copied = true
        copiedToken += 1
        AccessibilityNotification.Announcement(String(localized: "已拷贝代码")).post()
    }
}

/// 代码块的正文：流式中纯等宽，落定后高亮。输入只有代码、语言、是否流式、样式，父视图的悬停 / 拷贝状态变了不重算。
struct ChatCodeBody: View {
    let code: String
    let language: String?
    let isStreaming: Bool
    let style: MarkdownStyle
    /// 这门语言的高亮查询在后台编译好了一次就加一：让 body 重算、换成上了色的。
    @State private var warmed = 0

    /// 侧栏对话的代码块：字号 12、默认行高、内边距 10。记录的按正文推导（`MarkdownStyle.codeBlock`）。
    static let defaultFontSize: CGFloat = 12
    static let defaultPadding: CGFloat = 10

    var body: some View {
        let _ = warmed
        let metrics = style.codeBlock
        let size = metrics?.fontSize ?? Self.defaultFontSize
        ScrollView(.horizontal) {
            Group {
                if isStreaming {
                    Text(code)
                        .font(.system(size: size, design: .monospaced))
                        .foregroundStyle(style.textPrimary)
                } else if CodeHighlighter.isReady(language: language) {
                    Text(CodeHighlighter.attributed(code: code, language: language, size: metrics?.fontSize))
                } else {
                    // 启动后第一次碰到这门语言：编译它的高亮查询要几十到几百毫秒（Swift 最慢），不在主线程上等——
                    // 打开一份带 Swift 代码块的记录曾为此卡住大半秒。先画不上色的（字体一样、大小不变），编译好再上色。
                    Text(CodeHighlighter.plain(code, size: metrics?.fontSize))
                        .task(id: language) {
                            await CodeHighlighter.warmUp(language: language)
                            warmed += 1
                        }
                }
            }
            .lineSpacing(metrics.map { Self.lineSpacing(size: $0.fontSize, lineHeight: $0.lineHeight) } ?? 0)
            // 代码和预格式化诊断依赖列对齐；窄侧边栏中应横向滚动，不应把行尾
            // emoji 折到下一行。
            .fixedSize(horizontal: true, vertical: false)
            .textSelection(.enabled)
            .padding(metrics?.padding ?? Self.defaultPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 代码永远从左往右排：从右到左的界面语言下也左起、横向滚动从行首开始（顶栏照常跟界面镜像）。
        .environment(\.layoutDirection, .leftToRight)
    }
}

extension ChatCodeBody {
    /// 行高到字号的 `lineHeight` 倍要在字本身的行高之外加多少行距（等宽字的自然行高约 1.2 倍）。
    static func lineSpacing(size: CGFloat, lineHeight: CGFloat) -> CGFloat {
        let font = CodeHighlighter.font(size: size)
        return max(0, size * lineHeight - NSLayoutManager().defaultLineHeight(for: font))
    }
}
