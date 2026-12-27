import AppKit
import SwiftUI
import UDesignKit

/// 预览区没有打开文件时：列出最近打开的。
struct EmptyBody: View {
    let model: FilePreviewModel
    var body: some View { AppKitHost { RecentFilesPage(model: model) } }
}

final class RecentFilesPage: SettingsSectionView {
    init(model: FilePreviewModel) {
        super.init()
        clipsToBounds = true
        let clear = UDButtonView(String(localized: "清空", comment: "清空最近打开的文件列表"), style: .ghost, height: 24) { model.clearRecents() }
        let title = UDLabel(String(localized: "最近打开"), style: .section, lines: 1, yieldsWidth: true)
        let table = ListTable<RecentFileEntry, RecentFileRow>(rowHeight: 44, make: { RecentFileRow { entry in Task { await model.reopen(entry) } } },
                                                              configure: { $0.show($1) })
        let hint = Hint()
        let area = NSView()
        area.setContentHuggingPriority(.init(1), for: .vertical)
        area.setContentCompressionResistancePriority(.init(1), for: .vertical)
        area.fill(with: table)
        area.fill(with: hint)
        let page = UDDialogStack.group([UDDialogStack.row([title, clear]), area], spacing: 10)
        page.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page)
        // 预览区能拖得很矮：放不下时从下面裁，不把标签条顶出去。
        let bottom = page.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        bottom.priority = .init(700)
        NSLayoutConstraint.activate([page.topAnchor.constraint(equalTo: topAnchor, constant: 20), page.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
                                     page.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20), bottom])
        observe {
            let recents = model.recents
            table.show(recents)
            table.isHidden = recents.isEmpty
            clear.isHidden = recents.isEmpty
            hint.isHidden = !recents.isEmpty
        }
    }

    /// 高度不够时先不画图标，再不够连文字也不画。
    private final class Hint: NSView {
        private let icon = UDSymbolView("doc.text.magnifyingglass", size: 30, weight: .light, color: UDNSColor.text3)
        private let label = UDLabel(String(localized: "选择一个文件来预览"), color: UDNSColor.text2, lines: 1)

        init() {
            super.init(frame: .zero)
            let stack = NSStackView(views: [icon, label])
            stack.orientation = .vertical
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            icon.isHidden = bounds.height < 70
            label.isHidden = bounds.height < 20
            super.layout()
        }
    }
}

private final class RecentFileRow: HoverRow {
    private let icon = SlotView()
    private let name = UDLabel(lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let path = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
    private let time = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private var entry: RecentFileEntry?

    init(onOpen: @escaping (RecentFileEntry) -> Void) {
        super.init("")
        onPress = { [weak self] in if let entry = self?.entry { onOpen(entry) } }
        for view in [name, path, time] { view.setAccessibilityElement(false) }
        icon.setHuggingPriority(.required, for: .horizontal)
        fill(with: UDDialogStack.row([icon, UDDialogStack.group([name, path], spacing: 1), time], spacing: 10), insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
    }

    func show(_ entry: RecentFileEntry) {
        self.entry = entry
        let symbol = switch entry.kindTag {
        case "markdown": "doc.richtext"
        case "image": "photo"
        case let tag where tag.hasPrefix("code:"): "doc.text"
        default: "doc"
        }
        icon.show(UDSymbolView(symbol, size: 13, color: UDNSColor.text3).pinned(width: 16))
        name.text = (entry.remotePath as NSString).lastPathComponent
        path.text = entry.remotePath
        time.text = UFormat.relative(entry.lastOpenedAt)
        toolTip = entry.remotePath
        setAccessibilityLabel(name.text)
        setAccessibilityValue("\(entry.remotePath) \(time.text)")
    }
}
