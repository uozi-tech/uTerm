import AppKit
import SwiftUI
import UDesignKit

/// Markdown 看哪一面：渲染好的预览，或者源码（编辑）。二选一，记住上次选的（所有 Markdown 标签共用一个设置）。
nonisolated enum MarkdownViewMode: String, CaseIterable, Sendable {
    case preview
    case source

    /// 没选过、或存着认不出的值：预览（点开 Markdown 多半是要看）。
    static func stored(_ raw: String?) -> MarkdownViewMode { raw.flatMap(Self.init(rawValue:)) ?? .preview }
}

/// Markdown body：顶上一条切换，下面是预览（`MarkdownRenderer`）或源码（`CodeBody`，能改、自动保存）。
struct MarkdownBody: View {
    let buffer: FileBuffer
    var imageLoader: MarkdownImageLoader?

    @AppStorage(DefaultsKey.markdownViewMode) private var storedMode = MarkdownViewMode.preview.rawValue
    @State private var jump: MarkdownJump?
    @Environment(\.previewPaneClose) private var close

    private var mode: Binding<MarkdownViewMode> {
        Binding(get: { MarkdownViewMode.stored(storedMode) }, set: { storedMode = $0.rawValue })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                MarkdownPathLabel(path: buffer.remotePath)
                Spacer(minLength: 8)
                if mode.wrappedValue == .preview {
                    MarkdownOutlineButton(source: buffer.text) { jump = MarkdownJump(blockIndex: $0) }
                }
                UDSegmented(selection: mode, options: [
                    (value: MarkdownViewMode.preview, label: String(localized: "预览")),
                    (value: MarkdownViewMode.source, label: String(localized: "编辑")),
                ])
                if let close {
                    PreviewPaneCloseButton(action: close.action)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) { Rectangle().fill(UD.border).frame(height: 1) }

            switch mode.wrappedValue {
            case .preview:
                MarkdownRenderer(source: buffer.text, imageLoader: imageLoader, jump: jump)
                    .padding(.horizontal, 16).padding(.vertical, 10)
            case .source:
                CodeBody(buffer: buffer, language: "markdown")
            }
        }
        .background(Color(nsColor: EditorTheme.background))
    }
}


/// 顶栏左边：文件在哪。目录淡、文件名清楚，太长从开头省略（文件名总在）。点按拷贝路径，右键还能拷贝文件名。
private struct MarkdownPathLabel: View {
    let path: String

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Button(action: copyPath) {
            HStack(spacing: 6) {
                Image(systemName: copied ? "checkmark" : (hovering ? "doc.on.doc" : "doc.text"))
                    .font(.system(size: 11))
                    .foregroundStyle(copied ? UD.success : UD.text3)
                    .frame(width: 14)
                Text(styledPath)
                    .font(UD.mono(11))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { hovering = $0 }
        .help(String(localized: "点按拷贝路径：\(path)"))
        .contextMenu {
            Button { Self.copy(path) } label: {
                Label("拷贝路径", systemImage: "doc.on.doc")
            }
            Button { Self.copy(fileName) } label: {
                Label("拷贝文件名", systemImage: "doc.on.clipboard")
            }
        }
        .accessibilityLabel(Text(verbatim: path))
        .accessibilityHint(Text("拷贝路径"))
    }

    private var fileName: String { (path as NSString).lastPathComponent }

    private var styledPath: AttributedString {
        let name = fileName
        var directory = AttributedString(String(path.dropLast(name.count)))
        directory.foregroundColor = hovering ? UD.text2 : UD.text4
        var file = AttributedString(name)
        file.foregroundColor = hovering ? UD.text : UD.text2
        return directory + file
    }

    private func copyPath() {
        Self.copy(path)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 顶栏右边、切换前面：大纲。点开列出顶层标题（`MarkdownOutline`），点哪个滚到哪。只在预览时出现。
private struct MarkdownOutlineButton: View {
    let source: String
    let onSelect: (Int) -> Void

    @State private var isPresented = false

    var body: some View {
        UDIconButton(systemImage: "list.bullet.indent", size: 26) { isPresented.toggle() }
            .help(String(localized: "大纲"))
            .accessibilityLabel(Text("大纲"))
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                MarkdownOutlineList(entries: MarkdownOutline.entries(in: source)) { index in
                    isPresented = false
                    onSelect(index)
                }
            }
    }
}

struct MarkdownOutlineList: View {
    let entries: [MarkdownOutline.Entry]
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("大纲")
                .font(UD.caption.weight(.semibold))
                .foregroundStyle(UD.text3)
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 6)
            if entries.isEmpty {
                Text("这篇文档没有标题")
                    .font(UD.body)
                    .foregroundStyle(UD.text3)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries, id: \.blockIndex) { entry in
                            Button { onSelect(entry.blockIndex) } label: {
                                Text(verbatim: entry.title)
                                    .font(.system(size: 12.5,
                                                  weight: MarkdownOutline.indent(of: entry, in: entries) == 0
                                                      ? .semibold : .regular))
                                    .foregroundStyle(UD.text)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .padding(.leading, CGFloat(MarkdownOutline.indent(of: entry, in: entries)) * 14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(MarkdownOutlineRowStyle())
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 300, alignment: .leading)
    }
}

private struct MarkdownOutlineRowStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: UD.Radius.sm)
                    .fill(hovering || configuration.isPressed ? UD.fillSoft : .clear)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
