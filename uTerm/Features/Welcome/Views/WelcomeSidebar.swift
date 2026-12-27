import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers

nonisolated struct WelcomeSidebarBuiltInRow: Equatable {
    let section: NavSection
    let icon: String
    let title: String
}

nonisolated enum WelcomeSidebarLayout {
    static func showsViewSection(pinnedCount: Int, recentCount: Int) -> Bool {
        pinnedCount > 0 || recentCount > 0
    }

    static func showsGroupSection(totalCount: Int, groupCount: Int, ungroupedCount: Int) -> Bool {
        totalCount > 0 || groupCount > 0 || ungroupedCount > 0
    }

    static func groupBuiltInRows(ungroupedCount: Int) -> [WelcomeSidebarBuiltInRow] {
        var rows = [
            WelcomeSidebarBuiltInRow(section: .allHosts,
                                     icon: "square.grid.2x2",
                                     title: String(localized: "全部", comment: "侧栏：全部主机"))
        ]
        if ungroupedCount > 0 {
            rows.append(WelcomeSidebarBuiltInRow(section: .ungrouped,
                                                 icon: "minus.circle",
                                                 title: String(localized: "未分组")))
        }
        return rows
    }
}

nonisolated struct WelcomeSidebarProfileDropTarget: Equatable {
    let section: NavSection
    let groupName: String?

    nonisolated init?(section: NavSection) {
        switch section {
        case .group(let name):
            self.section = section
            self.groupName = name
        case .ungrouped:
            self.section = section
            self.groupName = nil
        case .allHosts, .pinned, .recent:
            return nil
        }
    }
}

/// 欢迎窗口的侧栏：主机的几种视图与分组，快捷命令、「我的 Mac」、Provider、VPN。
///
/// 主机可以拖到分组或「未分组」上；分组之间拖着排序，经过哪行就立刻换到哪行。⌘1…⌘9、⌥↑↓ 在 `WelcomeModel.handleKey`。
final class WelcomeSidebar: SettingsSectionView, NSDraggingSource {
    enum Item: Equatable {
        case header(String, managesGroups: Bool)
        case row(Row)
    }

    struct Row: Equatable {
        let target: WelcomeNavTarget
        let symbol: String
        let title: String
        var color: NSColor?
        var count: Int?
        var hint: String?
        var isSelected = false
        /// 搜索时没有命中的一项：半透明，点不动。
        var isDimmed = false
        var group: PersistentIdentifier?

        var dropTarget: WelcomeSidebarProfileDropTarget? {
            if case .section(let section) = target { WelcomeSidebarProfileDropTarget(section: section) } else { nil }
        }
    }

    private let model: WelcomeModel
    private let column = UDDialogStack.group([], spacing: 1)
    private var items: [Item] = []
    private var draggingGroup: PersistentIdentifier?

    init(model: WelcomeModel, providers: ProviderDirectory?) {
        self.model = model
        super.init()
        fill(with: ScrollColumn(column, insets: NSEdgeInsets(top: 6, left: 0, bottom: 14, right: 0)))
        observe({ Self.items(model, providers: providers) }, apply: { [weak self] in self?.show($0) })
    }

    // MARK: - 内容

    static func items(_ model: WelcomeModel, providers: ProviderDirectory?) -> [Item] {
        let counts = ServerFilter.counts(in: model.entries, query: model.filter.query)
        let targets = model.navTargets(counts: counts)
        let current = model.currentTarget
        let groups = Dictionary(model.sortedGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        func row(_ target: WelcomeNavTarget, _ symbol: String, _ title: String, count: Int? = nil) -> Item {
            .row(Row(target: target, symbol: symbol, title: title, count: count,
                     hint: WelcomeSidebarNav.shortcutHint(for: target, in: targets), isSelected: target == current))
        }
        func hosts(_ section: NavSection, _ symbol: String, _ title: String, group: ServerGroup? = nil) -> Item {
            let count = counts[section] ?? 0, target = WelcomeNavTarget.section(section)
            return .row(Row(target: target, symbol: symbol, title: title, color: group.map { NSColor($0.color) }, count: count,
                            hint: WelcomeSidebarNav.shortcutHint(for: target, in: targets), isSelected: target == current,
                            isDimmed: !model.filter.query.isEmpty && count == 0 && section != .allHosts, group: group?.persistentModelID))
        }
        /// 每一组的小标题写在它的第一行前面。
        func header(before target: WelcomeNavTarget) -> Item? {
            switch target {
            case .section(.pinned): return .header(String(localized: "视图", comment: "侧栏分区标题"), managesGroups: false)
            case .section(.recent) where !targets.contains(.section(.pinned)):
                return .header(String(localized: "视图", comment: "侧栏分区标题"), managesGroups: false)
            case .section(.allHosts): return .header(String(localized: "分组"), managesGroups: true)
            case .quickCommands: return .header(String(localized: "动作", comment: "侧栏分区标题"), managesGroups: false)
            case .remoteMacs: return .header(String(localized: "远程控制"), managesGroups: false)
            case .vpns: return .header(String(localized: "网络", comment: "侧栏分区标题：前置 VPN"), managesGroups: false)
            default: return nil
            }
        }

        return targets.flatMap { target -> [Item] in
            let item = switch target {
            case .section(.pinned):
                hosts(.pinned, "star.fill", String(localized: "sidebar.pinned", defaultValue: "置顶", comment: "侧栏：置顶的主机（列表名，不是动作）"))
            case .section(.recent): hosts(.recent, "clock", String(localized: "最近", comment: "侧栏：最近连接的主机"))
            case .section(.allHosts): hosts(.allHosts, "square.grid.2x2", String(localized: "全部", comment: "侧栏：全部主机"))
            case .section(.ungrouped): hosts(.ungrouped, "minus.circle", String(localized: "未分组"))
            case .section(.group(let name)): hosts(.group(name), "circle.fill", name, group: groups[name])
            case .quickCommands: row(target, "bolt.fill", String(localized: "快捷命令"), count: model.commands.items.count)
            case .remoteMacs: row(target, "desktopcomputer", String(localized: "我的 Mac"))
            case .providers:
                row(target, "server.rack", String(localized: "Provider", comment: "设置分组：提供远程目标的服务"),
                    count: providers.map { $0.sections.reduce(0) { $0 + $1.rows.count } }.flatMap { $0 > 0 ? $0 : nil })
            case .vpns: row(target, "lock.shield", String(localized: "VPN"), count: model.vpns.items.count)
            }
            return [header(before: target), item].compactMap { $0 }
        }
    }

    /// 行数和小标题没变就只改行上的值：拖着分组换位时，正被拖的那一行不能拆掉。
    private func show(_ items: [Item]) {
        func shape(_ item: Item) -> String? { if case .header(let title, _) = item { title } else { nil } }
        if items.map(shape) != self.items.map(shape) {
            column.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for item in items {
                switch item {
                case .header(let title, let managesGroups): column.addArrangedSubview(header(title, managesGroups: managesGroups, isFirst: column.arrangedSubviews.isEmpty))
                case .row: column.addArrangedSubview(RowView(self))
                }
            }
        }
        self.items = items
        for case (.row(let row), let view as RowView) in zip(items, column.arrangedSubviews) { view.show(row) }
    }

    private func header(_ title: String, managesGroups: Bool, isFirst: Bool) -> NSView {
        let label = UDLabel(title.localizedUppercase, style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        label.setAccessibilityLabel(title)
        label.markAsHeading()
        var line: [NSView] = [label]
        if managesGroups {
            let manage = UDIconButtonView(systemImage: "slider.horizontal.3", side: 20, accessibilityName: String(localized: "管理分组")) {
                AppWindowOpener()(id: "groups")
            }
            manage.toolTip = String(localized: "管理分组")
            line.append(manage)
        }
        let view = NSView().pinned(height: isFirst ? 22 : 38)
        let row = UDDialogStack.row(line)
        row.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12), row.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: view.bottomAnchor, constant: -13),
        ])
        return view
    }

    // MARK: - 拖放

    private func beginDragging(_ row: RowView, _ group: PersistentIdentifier, _ event: NSEvent) {
        draggingGroup = group
        let item = NSDraggingItem(pasteboardWriter: WelcomeDragPayload.groupItem())
        item.setDraggingFrame(row.convert(row.bounds, to: self), contents: row.dragImage())
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { draggingGroup = nil }

    #if DEBUG
    var draggingGroupForTests: PersistentIdentifier? { get { draggingGroup } set { draggingGroup = newValue } }
    #endif

    /// 一行：点按切换，分组行可以拖着排序，分组和「未分组」接住拖来的主机。
    final class RowView: NSView {
        private unowned let sidebar: WelcomeSidebar
        private let button = UDSidebarRowView("")
        private let ring = BorderedBox(NSView(), radius: 6, border: UDNSColor.accentLine)
        private(set) var row: Row?

        fileprivate init(_ sidebar: WelcomeSidebar) {
            self.sidebar = sidebar
            super.init(frame: .zero)
            let insets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
            fill(with: button, insets: insets)
            fill(with: ring, insets: insets)
            ring.isHidden = true
            button.onPress = { [weak self] in
                if let self, let row { self.sidebar.model.select(row.target) }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        fileprivate func show(_ row: Row) {
            guard row != self.row else { return }
            self.row = row
            button.title = row.title
            button.systemImage = row.symbol
            button.iconColor = row.color
            button.count = row.count
            button.shortcutHint = row.hint
            button.isSelected = row.isSelected
            button.isEnabled = !row.isDimmed
            alphaValue = row.isDimmed ? 0.4 : 1
            unregisterDraggedTypes()
            if row.dropTarget != nil {
                registerForDraggedTypes([.welcomeHost] + (row.group == nil ? [] : [.welcomeGroup]))
            }
        }

        /// 按住拖出几个点才算拖，没拖开就是点按。能拖的行自己接鼠标，其余交给按钮。
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard super.hitTest(point) != nil else { return nil }
            return row?.isDimmed == true ? nil : row?.group == nil ? button : self
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, let group = row?.group else { return }
            button.isHighlighted = true
            defer { button.isHighlighted = false }
            while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
                if next.type == .leftMouseUp {
                    if bounds.contains(convert(next.locationInWindow, from: nil)) { button.onPress?() }
                    return
                }
                let start = event.locationInWindow, now = next.locationInWindow
                if hypot(now.x - start.x, now.y - start.y) > 4 { return sidebar.beginDragging(self, group, event) }
            }
        }

        private enum Payload { case host(UUID), group(PersistentIdentifier, onto: PersistentIdentifier) }

        /// 别处起的、或对不上在拖的那一组的都不接。
        private func payload(_ info: any NSDraggingInfo) -> Payload? {
            if row?.dropTarget != nil, let host = WelcomeDragPayload.hostID(in: info.draggingPasteboard) { return .host(host) }
            guard info.draggingPasteboard.types?.contains(.welcomeGroup) == true, let dragged = sidebar.draggingGroup, let group = row?.group else { return nil }
            return .group(dragged, onto: group)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            switch payload(sender) {
            case .host: ring.isHidden = false
            case .group(let dragged, let target): sidebar.model.moveGroup(dragged, to: target)
            case nil: return []
            }
            return .move
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { payload(sender) == nil ? [] : .move }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { ring.isHidden = true }
        override func draggingEnded(_ sender: any NSDraggingInfo) { ring.isHidden = true }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            switch payload(sender) {
            case .host(let host):
                guard let target = row?.dropTarget else { return false }
                sidebar.model.moveHost(host, toGroup: target.groupName)
                return true
            case .group: return true
            case nil: return false
            }
        }
    }
}
