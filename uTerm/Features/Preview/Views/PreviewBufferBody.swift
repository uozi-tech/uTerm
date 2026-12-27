import UDesignKit
import SwiftUI
import AppKit

/// 按 `FileBuffer.kind` 路由到具体 body。
///
/// 改造前这个文件里还有一个 `PreviewBodyRouter`（「没有面板树时画单文件正文，
/// 否则画空态」）—— 组模型下永远有组，空组由 `UPaneGroupView` 的 `emptyGroup`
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
        AppKitFittingHost { Self.make(bufferID, issue) }.id(message)
    }

    private var message: String { Self.texts(issue).message }

    private static func texts(_ issue: FileBuffer.AutosaveIssue) -> (message: String, button: String) {
        switch issue {
        case .conflict:
            (String(localized: "这个文件在你打开后被别处改过，没有自动覆盖。"),
             String(localized: "选择保留哪份…", comment: "自动保存遇到远端改动时的按钮：弹出覆盖 / 放弃本地改动的选择"))
        case .failed(let reason):
            (String(localized: "自动保存失败：\(reason)"), String(localized: "重试", comment: "自动保存失败后再存一次"))
        }
    }

    private static func make(_ bufferID: UUID, _ issue: FileBuffer.AutosaveIssue) -> NSView {
        let texts = texts(issue)
        let label = UDLabel(texts.message, style: .note, color: UDNSColor.text2, lines: 2, yieldsWidth: true)
        label.toolTip = texts.message
        let button = UDButtonView(texts.button, style: .secondary, height: 26) {
            NotificationCenter.default.post(name: .savePreviewBuffer, object: nil, userInfo: [SavePreviewBufferKey.bufferID: bufferID])
        }
        let row = UDDialogStack.row([UDSymbolView("exclamationmark.triangle.fill", size: 12, color: UDNSColor.warning), label, button], spacing: 8)
        return TintBox(row, UDNSColor.warning.withAlphaComponent(0.12), radius: 0, insets: NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12))
    }
}

private struct PreviewLoadingBody: View {
    var body: some View {
        AppKitHost {
            let label = UDLabel(String(localized: "正在检查文件…"), style: .note, color: UDNSColor.text3)
            return PreviewMessage([UDIndeterminateBarView().pinned(width: 140), label], spacing: 10)
        }
    }
}

/// 不能预览的文件：只剩「打开 / 打开方式 ▸ / 下载…」（叫法见 `RemoteFileAction`），经 `.remoteFileCommand` 交给所在窗口做，
/// 下载进状态栏那条传输队列。
private struct PreviewUnavailableBody: View {
    let buffer: FileBuffer
    let title: String
    let message: String

    var body: some View { AppKitHost { make() }.id(message) }

    private func make() -> NSView {
        let path = buffer.remotePath, size = buffer.byteSize
        func centered(_ text: String, _ style: UDTextStyle, _ color: NSColor, lines: Int = 0, truncation: NSLineBreakMode = .byTruncatingTail) -> UDLabel {
            let label = UDLabel(text, style: style, color: color, lines: lines, truncation: truncation, yieldsWidth: true)
            label.alignment = .center
            label.isSelectable = true
            return label
        }
        let open = UDButtonView(RemoteFileAction.open.title, systemImage: RemoteFileAction.open.systemImage) { RemoteFileCommand.open(path: path, route: .preferred).post() }
        open.toolTip = RemoteFileAction.open.help
        let choices = FileMenus.OpenWithMenu(path: path) { RemoteFileCommand.open(path: path, route: $0).post() }
        let openWith = UDButtonView(RemoteFileAction.openWith.title, style: .secondary, systemImage: RemoteFileAction.openWith.systemImage)
        openWith.onPress = { [weak openWith] in
            if let openWith { choices.menu.popUp(positioning: nil, at: NSPoint(x: 0, y: openWith.bounds.height + 4), in: openWith) }
        }
        openWith.toolTip = RemoteFileAction.openWith.help
        let download = UDButtonView(RemoteFileAction.download.title, style: .secondary, systemImage: RemoteFileAction.download.systemImage) {
            RemoteFileCommand.download(path: path, size: size).post()
        }
        download.toolTip = RemoteFileAction.download.help
        let buttons = NSStackView(views: [open, openWith, download])
        buttons.spacing = 8
        var views: [NSView] = [UDSymbolView("doc.badge.exclamationmark", size: 32, color: UDNSColor.text3), centered(title, .section, UDNSColor.text),
                               centered(message, .body, UDNSColor.text2), centered(path, .metric, UDNSColor.text3)]
        if let size, size > 0 { views.append(centered(UFormat.bytes(size), .metric, UDNSColor.text3)) }
        views += [buttons, centered(OpenWithChoices.openTargetDescription(forPath: path), .note, UDNSColor.text3)]
        return PreviewMessage(views, spacing: 12)
    }
}

/// 预览区居中的一叠说明，和编辑器同底。
final class PreviewMessage: NSView {
    init(_ views: [NSView], spacing: CGFloat) {
        super.init(frame: .zero)
        fill(with: FillView(EditorTheme.background))
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48), stack.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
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

    var body: some View { AppKitInlineHost { Self.make(action) } }

    static func make(_ action: @escaping @MainActor () -> Void) -> NSView {
        let button = UDIconButtonView(systemImage: "xmark", side: 22, accessibilityName: String(localized: "关闭"), onPress: action)
        button.toolTip = String(localized: "关闭")
        return button
    }
}
