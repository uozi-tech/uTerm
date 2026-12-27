import AppKit
import SwiftUI
import UDesignKit

/// 右边的详情：选中一项时是图标、属性、路径和几个动作；没选或选了好几项时一句说明。
final class SFTPInspector: NSView {
    struct Actions {
        /// 文件是「打开」，文件夹是「进入」。
        let onOpen: (RemoteEntry) -> Void
        let onDownload: (RemoteEntry) -> Void
        let onPermissions: (RemoteEntry) -> Void
        let onRename: (RemoteEntry) -> Void
        let onDelete: (RemoteEntry) -> Void
    }

    private let actions: Actions
    private var shown: (RemoteEntry?, Int, String)?

    init(actions: Actions) {
        self.actions = actions
        super.init(frame: .zero)
        setContentHuggingPriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter count: 选中了几项；多选时没有单个条目可看，只报数量。
    func show(_ entry: RemoteEntry?, count: Int, in directory: String) {
        guard shown == nil || shown! != (entry, count, directory) else { return }
        shown = (entry, count, directory)
        subviews.forEach { $0.removeFromSuperview() }
        fill(with: entry.map { detail($0, in: directory) } ?? Self.empty(count: count))
    }

    private static func empty(count: Int) -> NSView {
        EmptyStateView(symbol: "folder", title: count > 1 ? String(localized: "已选择 \(count) 项") : String(localized: "未选择文件"),
                       message: count > 1 ? String(localized: "右键点按选中的项目，\n可以一起下载、拷贝或删除。") : String(localized: "选择文件或文件夹，\n查看详情与可用操作。"))
    }

    private func detail(_ entry: RemoteEntry, in directory: String) -> NSView {
        let name = UDLabel(entry.name, style: .section, yieldsWidth: true)
        let size = UDLabel(entry.sizeOrKindText, style: .metric, color: UDNSColor.text3)
        for label in [name, size] { label.alignment = .center }
        let icon = NSView().pinned(height: 44), image = FileIconView(entry.kind, size: 40)
        image.translatesAutoresizingMaskIntoConstraints = false
        icon.addSubview(image)
        NSLayoutConstraint.activate([image.centerXAnchor.constraint(equalTo: icon.centerXAnchor), image.centerYAnchor.constraint(equalTo: icon.centerYAnchor)])

        let facts: [(String, String, Bool)] = [
            (String(localized: "种类", comment: "文件详情字段"), entry.kind.label, false),
            (String(localized: "大小", comment: "文件详情字段"), entry.sizeOrKindText, false),
            (String(localized: "修改时间", comment: "文件详情字段"), entry.modifiedAt.map { UFormat.dateTime($0) } ?? UFormat.placeholder, false),
            (String(localized: "权限", comment: "文件详情字段"), entry.symbolicText, true),
            (String(localized: "所有者", comment: "文件详情字段"), entry.ownerDisplayText, false),
        ]
        let table = UDDialogStack.group(facts.map { title, value, isMonospaced in
            let caption = UDLabel(title, style: .note, color: UDNSColor.text3, lines: 1)
            let text = UDLabel(value, style: isMonospaced ? .code : .note, color: UDNSColor.text2, yieldsWidth: true)
            text.alignment = .right
            text.isSelectable = true
            return UDDialogStack.row([caption, text], spacing: 12)
        }, spacing: 12)

        let path = UDLabel(entry.fullPath(in: directory), style: .code, color: UDNSColor.text2, yieldsWidth: true)
        path.lineBreakMode = .byCharWrapping
        path.isSelectable = true
        let pathSection = UDDialogStack.group([UDLabel(String(localized: "路径"), style: .label, color: UDNSColor.text3),
                                               BorderedBox(path, insets: NSEdgeInsets(top: 9, left: 11, bottom: 9, right: 11), radius: 7)], spacing: 6)
        let head = UDDialogStack.group([icon, name, size], spacing: 6)
        head.setCustomSpacing(12, after: icon)

        let footer = NSView()
        footer.fill(with: buttons(for: entry), insets: NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14))
        return UDDialogStack.group([ScrollColumn(UDDialogStack.group([head, table, pathSection], spacing: 22), insets: NSEdgeInsets(top: 24, left: 20, bottom: 18, right: 20)),
                                    FillView.hairline(), footer], spacing: 0)
    }

    private func buttons(for entry: RemoteEntry) -> NSView {
        func secondary(_ title: String, _ symbol: String? = nil, style: UDButtonView.Style = .secondary, run: @escaping (RemoteEntry) -> Void) -> UDButtonView {
            UDButtonView(title, style: style, systemImage: symbol, fillsWidth: true) { run(entry) }
        }
        let primary = UDButtonView(entry.isDirectory ? String(localized: "进入") : RemoteFileAction.open.title,
                                   systemImage: entry.isDirectory ? "arrow.forward" : RemoteFileAction.open.systemImage, fillsWidth: true) { [actions] in actions.onOpen(entry) }
        var rows: [NSView] = [primary]
        if !entry.isDirectory {
            let download = secondary(RemoteFileAction.download.title, RemoteFileAction.download.systemImage, run: actions.onDownload)
            download.toolTip = RemoteFileAction.download.help
            rows.append(download)
        }
        rows.append(secondary(String(localized: "权限设置…"), "lock", run: actions.onPermissions))
        let pair = NSStackView(views: [secondary(String(localized: "重命名"), run: actions.onRename), secondary(String(localized: "删除"), style: .danger, run: actions.onDelete)])
        pair.distribution = .fillEqually
        pair.spacing = 8
        return UDDialogStack.group(rows + [pair], spacing: 8)
    }
}
