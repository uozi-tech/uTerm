// uTerm/Views/Markdown/StreamingMarkdownView.swift
import SwiftUI
import Markdown

/// 聊天助手消息的流式 Markdown 渲染。
/// - 流式中：最多每 ~100ms 重解析一次，降低高频重建。
/// - 流式结束：立即最终解析，保证落定结果完整正确。
struct StreamingMarkdownView: View {
    let text: String
    let isStreaming: Bool
    var style: MarkdownStyle = .chat
    var imageLoader: MarkdownImageLoader?
    /// 分段渲染的一段大小（见 `MarkdownBlockWindow`）；聊天皮肤不分段。
    var maxBlocks: Int = .max
    /// 分段上限（见 `MarkdownBlocks.moreBlocks`）。
    var moreBlocks: Binding<Int?>?

    /// 节流器与 iOS 共用（`StreamingMarkdownRenderer.swift`），macOS 固定 100ms。落定的文字进共用缓存：第一次 body 里
    /// 同步解析的那一份（`document`），`onAppear` 里再取就命中，不解析两遍。
    @State private var renderer = StreamingMarkdownRenderer(settledCache: .shared)

    /// 第一次 body 在 `onAppear` 之前，renderer 还是空文档：落定的文字在这里同步解析给第一次排版用，懒栈里的行
    /// 第一次量高就对，不先量成 0 再长高（往回翻长对话时会跳）。流式中的照旧等节流。
    private var document: Markdown.Document {
        guard renderer.renderedSource.isEmpty, !text.isEmpty, !isStreaming else { return renderer.document }
        return MarkdownDocumentCache.shared.document(for: text)
    }

    var body: some View {
        MarkdownBlocks(
            document: document,
            style: style,
            imageLoader: imageLoader,
            isStreaming: isStreaming,
            maxBlocks: maxBlocks,
            moreBlocks: moreBlocks)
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
