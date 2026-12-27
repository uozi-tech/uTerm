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

/// 读文档里引用的图：给源码里的地址（原样），回文件的字节。只读同一台主机上的文件（`FilePreviewModel.loadMarkdownImage`）。
typealias MarkdownImageLoader = @MainActor (String) async throws -> Data
typealias MarkdownBufferImageLoader = @MainActor (String, FileBuffer) async throws -> Data

/// Markdown：顶上一条是路径、大纲、预览 / 编辑的切换，下面是预览（`MarkdownDocument`，整篇画成一个 Metal 文档）或源码（`CodeBody`，能改、自动保存）。
struct MarkdownBody: View {
    let buffer: FileBuffer
    var imageLoader: MarkdownImageLoader?

    /// 存的是 rawValue；旧值、坏值读出来是默认值，同 `MarkdownViewMode.stored`。
    @AppStorage(DefaultsKey.markdownViewMode) private var mode: MarkdownViewMode = .preview
    @State private var control = MarkdownDocumentControl()
    @Environment(\.preferencesStore) private var store
    @Environment(\.previewPaneClose) private var close

    var body: some View {
        VStack(spacing: 0) {
            AppKitHost {
                MarkdownToolbar(path: buffer.remotePath, mode: Preference(DefaultsKey.markdownViewMode, default: .preview, store: store),
                                control: control, onClose: close?.action)
            }
            .frame(height: MarkdownToolbar.height)
            .id(buffer.remotePath)
            switch mode {
            case .preview:
                MarkdownDocument(source: buffer.text, documentID: buffer.id, style: .preview,
                                 imageSource: imageLoader.map(MarkdownImageDecoder.source(loading:)), control: control)
            case .source:
                CodeBody(buffer: buffer, language: "markdown")
            }
        }
        .background(Color(nsColor: EditorTheme.background))
    }
}

final class MarkdownToolbar: SettingsSectionView {
    static let height: CGFloat = 40

    init(path: String, mode: Preference<MarkdownViewMode>, control: MarkdownDocumentControl, onClose: (@MainActor () -> Void)?) {
        super.init()
        let outline = UDIconButtonView(systemImage: "list.bullet.indent", accessibilityName: String(localized: "大纲"))
        outline.toolTip = String(localized: "大纲")
        let list = UDDropdownPanel(width: 300, alignment: .trailing) { panel in
            MarkdownOutlineList(entries: control.outline) { index in
                panel.close()
                control.scrollToHeading(index)
            }
        }
        outline.onPress = { [weak outline] in if let outline { list.toggle(from: outline) } }
        observe { outline.isHidden = mode.value != .preview }
        let switcher = segmented(mode, [(.preview, String(localized: "预览")), (.source, String(localized: "编辑"))])
        var views: [NSView] = [PathButton(path), UDDialogStack.spacer(), outline, switcher]
        if let onClose { views.append(PreviewPaneCloseButton.make(onClose)) }
        let row = NSView()
        row.fill(with: UDDialogStack.row(views, spacing: 8), insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 10))
        fill(with: UDDialogStack.group([row, FillView.hairline()], spacing: 0))
    }

    /// 文件在哪：目录淡、文件名清楚，太长从开头省略。点按拷贝路径，右键还能拷贝文件名。
    private final class PathButton: HoverRow {
        private let path: String
        private let icon = SlotView()
        private var reset: Task<Void, Never>?

        init(_ path: String) {
            self.path = path
            let name = (path as NSString).lastPathComponent
            let label = UDLabel(path, style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingHead)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            if !name.isEmpty { label.tint(name, UDNSColor.text) }
            super.init(path)
            onPress = { [weak self] in self?.copyPath() }
            radius = 5
            toolTip = String(localized: "点按拷贝路径：\(path)")
            setAccessibilityHelp(String(localized: "拷贝路径"))
            label.setAccessibilityElement(false)
            icon.setHuggingPriority(.required, for: .horizontal)
            fill(with: UDDialogStack.row([icon, label], spacing: 6), insets: NSEdgeInsets(top: 4, left: 5, bottom: 4, right: 5))
            setContentHuggingPriority(.defaultHigh, for: .horizontal)
            showIcon(copied: false)
        }

        private func showIcon(copied: Bool) {
            icon.show(UDSymbolView(copied ? "checkmark" : "doc.text", size: 11, color: copied ? UDNSColor.success : UDNSColor.text3).pinned(width: 14))
        }

        private func copyPath() {
            Pasteboard.copy(path)
            showIcon(copied: true)
            reset?.cancel()
            reset = Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
                self?.showIcon(copied: false)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            menu.items = [.run(String(localized: "拷贝路径"), symbol: "doc.on.doc") { [path] in Pasteboard.copy(path) },
                          .run(String(localized: "拷贝文件名"), symbol: "doc.on.clipboard") { [path] in Pasteboard.copy((path as NSString).lastPathComponent) }]
            return menu
        }
    }
}

/// 顶层标题的列表（`MarkdownOutline`，从核心读），点哪个滚到哪。
final class MarkdownOutlineList: NSView {
    init(entries: [MarkdownOutline.Entry], onSelect: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        let title = UDLabel(String(localized: "大纲"), style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1)
        guard !entries.isEmpty else {
            let none = UDLabel(String(localized: "这篇文档没有标题"), color: UDNSColor.text3, yieldsWidth: true)
            fill(with: UDDialogStack.group([title, none], spacing: 8), insets: NSEdgeInsets(top: 12, left: 14, bottom: 14, right: 14))
            return
        }
        let rowHeight: CGFloat = 28
        let indents = entries.map { MarkdownOutline.indent(of: $0, in: entries) }
        let table = ListTable<(entry: MarkdownOutline.Entry, indent: Int), Row>(rowHeight: rowHeight, make: { Row(onSelect) }, configure: { $0.show($1.entry, indent: $1.indent) })
        table.show(Array(zip(entries, indents)))
        table.heightAnchor.constraint(equalToConstant: min(CGFloat(entries.count) * rowHeight, 420)).isActive = true
        let header = NSView()
        header.fill(with: title, insets: NSEdgeInsets(top: 4, left: 8, bottom: 6, right: 8))
        fill(with: UDDialogStack.group([header, table], spacing: 0), insets: NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private final class Row: HoverRow {
        private let label = UDLabel(lines: 1, yieldsWidth: true)
        private var leading: NSLayoutConstraint!
        private var index = 0

        init(_ onSelect: @escaping (Int) -> Void) {
            super.init("")
            onPress = { [weak self] in if let self { onSelect(index) } }
            label.setAccessibilityElement(false)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            leading = label.leadingAnchor.constraint(equalTo: leadingAnchor)
            NSLayoutConstraint.activate([leading, label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }

        func show(_ entry: MarkdownOutline.Entry, indent: Int) {
            index = entry.index
            label.style = indent == 0 ? .emphasis : .body
            label.text = entry.title
            leading.constant = 8 + CGFloat(indent) * 14
            setAccessibilityLabel(entry.title)
        }
    }
}
