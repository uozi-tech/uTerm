import AppKit
import SwiftUI
import UDesignKit

/// 独立 SFTP 窗口的路径栏：后退 / 前进、可以点的面包屑、筛选、上传 / 新建 / 刷新；「在工作区打开」和「操作」菜单
/// 在 `trailing` 里，浏览时坐到右边详情那一栏的顶上。
final class SFTPPathBar: NSView {
    static let height: CGFloat = 48

    let trailing: NSView
    let search: UDSearchFieldView
    private let back = UDIconButtonView(systemImage: "chevron.backward", side: 30, accessibilityName: String(localized: "后退", comment: "浏览历史"))
    private let forward = UDIconButtonView(systemImage: "chevron.forward", side: 30, accessibilityName: String(localized: "前进", comment: "浏览历史"))
    private let crumbs: CrumbBar

    struct Actions {
        let onBack: () -> Void
        let onForward: () -> Void
        let onCrumb: (String) -> Void
        let onQuery: (String) -> Void
        let onUpload: () -> Void
        let onNewFolder: () -> Void
        /// 没有工作区、终端可开的（远程 Mac）为 nil，不显示。
        var onOpenWorkspace: (() -> Void)?
        var onOpenTerminal: (() -> Void)?
    }

    init(model: FileBrowserModel, actions: Actions) {
        crumbs = CrumbBar(onPress: actions.onCrumb)
        search = UDSearchFieldView(showsHotkeyChip: false, onChange: actions.onQuery)
        trailing = Self.trailing(model, actions)
        super.init(frame: .zero)
        back.onPress = actions.onBack
        forward.onPress = actions.onForward
        for button in [back, forward] { button.toolTip = button.accessibilityName }
        func tool(_ symbol: String, _ title: String, _ run: @escaping () -> Void) -> NSView {
            let button = UDIconButtonView(systemImage: symbol, side: 32, accessibilityName: title, onPress: run)
            button.toolTip = title
            return button
        }
        let tools = UDDialogStack.row([tool("square.and.arrow.up", String(localized: "上传文件"), actions.onUpload),
                                       tool("folder.badge.plus", String(localized: "新建文件夹"), actions.onNewFolder),
                                       tool("arrow.clockwise", String(localized: "刷新")) { Task { await model.refresh() } }], spacing: 4)
        // 栏窄时先让出筛选框，再截面包屑。
        let width = search.widthAnchor.constraint(equalToConstant: 200)
        width.priority = .init(490)
        NSLayoutConstraint.activate([width, search.widthAnchor.constraint(greaterThanOrEqualToConstant: 90)])
        fill(with: UDDialogStack.row([UDDialogStack.row([back, forward], spacing: 2), crumbs, search, tools], spacing: 10),
             insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        _ = pinned(height: Self.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(path: String, canBack: Bool, canForward: Bool) {
        back.isEnabled = canBack
        forward.isEnabled = canForward
        crumbs.show(path)
    }

    private static func trailing(_ model: FileBrowserModel, _ actions: Actions) -> NSView {
        let menu = UDDropdownMenu(width: 200, head: String(localized: "排序", comment: "文件列表排序方式"), alignment: .trailing) {
            var items = FileBrowserModel.SortKey.allCases.map { key in
                UDMenuItem(label: key.label, active: key == model.sortKey, action: { model.setSort(key) })
            }
            items += [.divider(), UDMenuItem(label: String(localized: "显示隐藏文件"), active: model.showHidden, action: { model.showHidden.toggle() })]
            if let open = actions.onOpenTerminal {
                items += [.divider(), UDMenuItem(label: String(localized: "在终端中打开"), systemImage: "terminal", action: open)]
            }
            return items
        }
        let more = UDButtonView(String(localized: "操作"), style: .secondary, systemImage: "ellipsis.circle")
        more.onPress = { [weak more] in if let more { menu.toggle(from: more) } }
        more.setAccessibilityLabel(String(localized: "操作菜单"))
        more.toolTip = actions.onOpenTerminal == nil ? String(localized: "排序、显示隐藏文件") : String(localized: "排序、显示隐藏文件、在终端中打开")
        var views: [NSView] = [UDDialogStack.spacer()]
        if let open = actions.onOpenWorkspace {
            let button = UDButtonView(String(localized: "在工作区打开"), systemImage: "terminal", onPress: open)
            button.toolTip = String(localized: "在工作区中打开此连接（终端 + Agent）")
            views.append(button)
        }
        let bar = NSView().pinned(height: height)
        bar.fill(with: UDDialogStack.row(views + [more], spacing: 10), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        return bar
    }

    /// 一级一级的目录，点哪级去哪级；放不下时能横着滚，当前目录总看得见。
    private final class CrumbBar: NSScrollView {
        private let onPress: (String) -> Void
        private var path: String?

        init(onPress: @escaping (String) -> Void) {
            self.onPress = onPress
            super.init(frame: .zero)
            drawsBackground = false
            borderType = .noBorder
            hasHorizontalScroller = false
            hasVerticalScroller = false
            verticalScrollElasticity = .none
            setContentHuggingPriority(.init(1), for: .horizontal)
            setContentCompressionResistancePriority(.init(1), for: .horizontal)
            _ = pinned(height: 32)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ path: String) {
            guard path != self.path else { return }
            self.path = path
            let crumbs = RemotePath.breadcrumbs(path)
            let row = UDDialogStack.row(crumbs.enumerated().flatMap { index, crumb -> [NSView] in
                let button = Crumb(crumb.name, path: crumb.full, isRoot: index == 0, isCurrent: index == crumbs.count - 1, onPress: onPress)
                return index == 0 ? [button] : [UDSymbolView("chevron.forward", size: 8, weight: .semibold, color: UDNSColor.text4), button]
            }, spacing: 2)
            row.translatesAutoresizingMaskIntoConstraints = true
            row.frame = NSRect(origin: .zero, size: NSSize(width: row.fittingSize.width, height: 32))
            documentView = row
            needsLayout = true
        }

        override func layout() {
            super.layout()
            guard let row = documentView else { return }
            contentView.scroll(to: NSPoint(x: max(0, row.frame.width - contentView.bounds.width), y: 0))
        }
    }

    private final class Crumb: HoverRow {
        init(_ name: String, path: String, isRoot: Bool, isCurrent: Bool, onPress: @escaping (String) -> Void) {
            super.init(isRoot ? String(localized: "根目录") : String(localized: "进入目录 \(name)")) { onPress(path) }
            setAccessibilityValue(path)
            // 根目录只用磁盘图标，不写「root」，免得和真正的 /root 目录撞名。
            toolTip = isRoot ? String(localized: "根目录 /") : path
            let content: NSView = isRoot
                ? UDSymbolView("internaldrive.fill", size: 11, color: UDNSColor.accentInk)
                : UDLabel(name, style: UDTextStyle(size: 13, line: 18, weight: isCurrent ? .medium : .regular), color: isCurrent ? UDNSColor.text : UDNSColor.text2, lines: 1)
            content.setAccessibilityElement(false)
            fill(with: UDDialogStack.row([content]), insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
            _ = pinned(height: 28)
            setContentHuggingPriority(.required, for: .horizontal)
            selectedFill = { NSColor(UD.fillSoft) }
            isSelected = isCurrent
        }
    }
}
