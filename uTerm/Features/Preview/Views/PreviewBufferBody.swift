import UDesignKit
import SwiftUI
import AppKit

/// 按 `FileBuffer.kind` 路由到具体 body。
///
/// 改造前这个文件里还有一个 `PreviewBodyRouter`（「没有面板树时画单文件正文，
/// 否则画空态」）—— 组模型下永远有组，空组由 `UPaneGroupArea` 的 `emptyGroup`
/// 闭包画「最近打开」，那层路由没有存在意义了。
struct PreviewBufferBody: View {
    let buffer: FileBuffer
    /// 编辑器焦点请求（透传给 CodeBody → CodeEditorView 消费）。
    var focusRequest: EditorFocusRequest? = nil
    let onLoadMarkdownImage: MarkdownBufferImageLoader
    @Environment(\.previewPaneClose) private var close

    var body: some View {
        Group {
            switch buffer.state {
            case .loading:
                PreviewLoadingBody()
            case .failed(let message):
                PreviewUnavailableBody(
                    buffer: buffer,
                    title: String(localized: "无法预览此文件"),
                    message: message)
            case .loaded, .saving:
                VStack(spacing: 0) {
                    if let issue = buffer.autosaveIssue {
                        AutosaveIssueBanner(bufferID: buffer.id, issue: issue)
                    }
                    previewContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Markdown 的关闭在它自己的顶栏里；别的（代码、图片、出错页）没有顶栏，浮在右上角。
        .overlay(alignment: .topTrailing) {
            if let close, !showsHeader {
                PreviewPaneCloseButton(action: close.action).padding(6)
            }
        }
    }

    private var showsHeader: Bool {
        switch buffer.state {
        case .loaded, .saving:
            if case .markdown = buffer.kind { return true }
            return false
        default:
            return false
        }
    }

    @ViewBuilder
    private var previewContent: some View {
        switch buffer.kind {
        case .code(let lang):
            CodeBody(buffer: buffer, language: LanguageDetector.grammarId(for: lang),
                     focusRequest: focusRequest)
        case .markdown:
            PreviewMarkdownBody(buffer: buffer, loadImage: onLoadMarkdownImage)
                .equatable()
        case .image:
            ImageBody(buffer: buffer)
        case .plainText:
            CodeBody(buffer: buffer, language: "", focusRequest: focusRequest)
        }
    }

}

/// Markdown 正文，按 buffer 判等（同 `ServerRow`，闭包不比）：读图的闭包每次 body 都是新的、永远不相等，挂在比较里
/// 的话切标签、聚焦、开关标签都会把所有打开着的 Markdown 标签的每一块重建一遍（标签都常驻挂着）。读图只跟着 buffer 走。
private struct PreviewMarkdownBody: View, Equatable {
    static func == (lhs: PreviewMarkdownBody, rhs: PreviewMarkdownBody) -> Bool {
        lhs.buffer === rhs.buffer
    }

    let buffer: FileBuffer
    let loadImage: MarkdownBufferImageLoader

    var body: some View {
        let buffer = buffer
        let loadImage = loadImage
        MarkdownBody(buffer: buffer, imageLoader: { source in try await loadImage(source, buffer) })
    }
}

/// 自动保存没成的那一条：远端被别处改过（没覆盖）或写失败。按钮走 ⌘S 同一条路（`saveInteractively`）。
private struct AutosaveIssueBanner: View {
    let bufferID: UUID
    let issue: FileBuffer.AutosaveIssue

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(UD.warning)
            Text(message)
                .font(UD.caption)
                .foregroundStyle(UD.text2)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            UDButton(title: buttonTitle, style: .secondary) {
                NotificationCenter.default.post(name: .savePreviewBuffer, object: nil,
                                                userInfo: [SavePreviewBufferKey.bufferID: bufferID])
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(UD.warning.opacity(0.12))
    }

    private var message: String {
        switch issue {
        case .conflict:
            return String(localized: "这个文件在你打开后被别处改过，没有自动覆盖。")
        case .failed(let reason):
            return String(localized: "自动保存失败：\(reason)")
        }
    }

    private var buttonTitle: String {
        switch issue {
        case .conflict: return String(localized: "选择保留哪份…", comment: "自动保存遇到远端改动时的按钮：弹出覆盖 / 放弃本地改动的选择")
        case .failed: return String(localized: "重试", comment: "自动保存失败后再存一次")
        }
    }
}

private struct PreviewLoadingBody: View {
    var body: some View {
        VStack(spacing: 10) {
            UDIndeterminateBar()
                .frame(width: 140)
            Text("正在检查文件…")
                .font(UD.caption)
                .foregroundStyle(UD.text3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: EditorTheme.background))
    }
}

/// 不能预览的文件：只剩「打开 / 打开方式 ▸ / 下载…」（叫法见 `RemoteFileAction`），
/// 经 `.remoteFileCommand` 交给所在窗口执行——下载进状态栏的传输 Dock，与右键下载同一条队列。
private struct PreviewUnavailableBody: View {
    let buffer: FileBuffer
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.badge.exclamationmark")
                .font(.system(size: 34))
                .foregroundStyle(UD.text3)
            Text(title)
                .font(.headline)
                .foregroundStyle(UD.text)
            Text(message)
                .font(UD.body)
                .foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 460)
            Text(buffer.remotePath)
                .font(UD.mono(11))
                .foregroundStyle(UD.text4)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: 520)

            if let byteSize = buffer.byteSize, byteSize > 0 {
                Text(UFormat.bytes(byteSize))
                    .font(UD.mono(10.5))
                    .foregroundStyle(UD.text4)
            }

            HStack(spacing: 8) {
                UDButton(title: RemoteFileAction.open.title, style: .primary,
                         systemImage: RemoteFileAction.open.systemImage) {
                    RemoteFileCommand.open(path: buffer.remotePath, route: .preferred).post()
                }
                .help(RemoteFileAction.open.help)
                OpenWithMenuButton(path: buffer.remotePath) { route in
                    RemoteFileCommand.open(path: buffer.remotePath, route: route).post()
                }
                .help(RemoteFileAction.openWith.help)
                UDButton(title: RemoteFileAction.download.title, style: .secondary,
                         systemImage: RemoteFileAction.download.systemImage) {
                    RemoteFileCommand.download(path: buffer.remotePath, size: buffer.byteSize).post()
                }
                .help(RemoteFileAction.download.help)
            }

            Text(OpenWithChoices.openTargetDescription(forPath: buffer.remotePath))
                .font(UD.caption)
                .foregroundStyle(UD.text4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: EditorTheme.background))
    }
}


/// 文件开成一格（本机终端窗口里开在旁边的文件，组标签条是藏着的）时，所在的窗口交来的「关掉这一格」。
/// 没有交（预览区的文件标签自己有标签条上的关闭）时为 nil，不画关闭按钮。
struct PreviewPaneClose {
    let action: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var previewPaneClose: PreviewPaneClose? = nil
}

/// 关掉这一格文件的 ×。
struct PreviewPaneCloseButton: View {
    let action: @MainActor () -> Void

    var body: some View {
        UDIconButton(systemImage: "xmark", size: 22, action: action)
            .help(String(localized: "关闭"))
            .accessibilityLabel(Text("关闭"))
    }
}
