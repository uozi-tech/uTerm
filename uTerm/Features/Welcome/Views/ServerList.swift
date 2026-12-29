import AppKit
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers

extension UTType {
    /// 欢迎窗口里拖主机（载荷是那台主机的 ID）。专属类型、只本进程可见：别的 App 拖进来的文字不会被当成拖主机。
    /// 需在 `Info.plist` 的 `UTExportedTypeDeclarations` 里登记。
    nonisolated static let utermWelcomeHost = UTType(exportedAs: "com.uozi.uterm.welcome-host")
    /// 欢迎窗口侧栏里拖分组排序（载荷为空）。同上。
    nonisolated static let utermWelcomeGroup = UTType(exportedAs: "com.uozi.uterm.welcome-group")
}

extension NSPasteboard.PasteboardType {
    static let welcomeHost = Self(UTType.utermWelcomeHost.identifier)
    static let welcomeGroup = Self(UTType.utermWelcomeGroup.identifier)
}

/// 欢迎窗口里拖主机、拖分组的载荷。只写专属类型、不带文字：拖到终端、文本框里不会被当成粘贴，
/// 别的 App 拖来的文字也不会被当成主机。
enum WelcomeDragPayload {
    static func hostItem(_ id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(id.uuidString.utf8), forType: .welcomeHost)
        return item
    }

    static func groupItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: .welcomeGroup)
        return item
    }

    static func hostID(in pasteboard: NSPasteboard) -> UUID? {
        pasteboard.data(forType: .welcomeHost).flatMap { String(data: $0, encoding: .utf8) }.flatMap(UUID.init(uuidString:))
    }
}

enum ServerListLayout {
    /// Welcome 主列表行贴齐列表列边界；行自身负责内容内距。
    nonisolated static let contentPadding: CGFloat = 0
    nonisolated static let rowSpacing: CGFloat = 0

    /// 详情栏的宽度：够宽时 320，窗口窄时让到 264。
    nonisolated static let detailIdealWidth: CGFloat = 320
    nonisolated static let detailMinWidth: CGFloat = 264
    /// 列表列放得下整行（名称 + 上次连接 + 分组标签）的宽度。详情栏要等列表列有了这么宽才开始变宽。
    nonisolated static let listComfortWidth: CGFloat = 340

    /// 「列表 | 详情」两栏一共 `available` 宽时详情栏占多少。
    ///
    /// 窗口从窄到宽：先是详情栏停在最小宽度、多出来的都给列表；列表够 `listComfortWidth` 之后详情栏长到 320；
    /// 再往后又都给列表。欢迎窗口最窄 720（侧栏 224 之后剩 496）时是 232 | 264，而不是以前的 176 | 320。
    nonisolated static func detailWidth(available: CGFloat) -> CGFloat {
        min(detailIdealWidth, max(detailMinWidth, available - listComfortWidth))
    }
}

/// 主机页：左边主机列表，右边选中那台的详情。没有命中时只有一句说明。
final class ServerList: SettingsSectionView {
    typealias Table = ListTable<ServerRow.Content, ServerRow>

    private let model: WelcomeModel
    private let perform: (WelcomeModel.HostAction, ServerProfile) -> Void
    private(set) var table: Table!
    private let empty = NSView()
    private let detail = NSView()
    private let separator = FillView.hairline(vertical: true)
    private var detailWidth: NSLayoutConstraint!
    private var shownDetail: ServerProfile?
    private var shownRevision = 0
    private var selectedRow: ServerProfile?

    /// - Parameter perform: 行上的动作交给谁；测试里换成记录，免得真的开窗口。
    init(model: WelcomeModel, perform: ((WelcomeModel.HostAction, ServerProfile) -> Void)? = nil) {
        self.model = model
        self.perform = perform ?? { model.perform($0, on: $1) }
        super.init()
        table = Table(rowHeight: ServerRowLayout.height, make: { [weak self] in
            let row = ServerRow()
            row.onSelect = { self?.model.selectedID = $0.id }
            row.onOpen = {
                self?.model.selectedID = $0.id
                self?.perform(.connect, $0)
            }
            row.onDrag = { row, profile, event in
                guard let self, self.model.canDragHosts else { return }
                self.table.beginReorder(row, event: event, item: WelcomeDragPayload.hostItem(profile.id))
            }
            row.menuProvider = { self?.menu(for: $0) }
            return row
        }, configure: { $0.show($1) })
        table.onReorder = { [weak self] in self?.model.moveHost(from: $0, to: $1) }
        table.canReorderTo = { [weak self] _ in self?.model.canReorderHosts ?? false }

        let list = NSView()
        list.fill(with: table)
        list.fill(with: empty)
        list.setContentHuggingPriority(.init(1), for: .horizontal)
        let columns = UDDialogStack.row([list, separator, detail], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        detailWidth = detail.widthAnchor.constraint(equalToConstant: ServerListLayout.detailIdealWidth)
        detailWidth.isActive = true
        fill(with: columns)

        observe({ [weak self] in self?.rows() ?? [] }, apply: { [weak self] in self?.show($0) })
        observe({ model.filter.query }, apply: { [weak self] in self?.showNoMatch($0) })
    }

    override func layout() {
        let width = ServerListLayout.detailWidth(available: bounds.width)
        if detailWidth.constant != width { detailWidth.constant = width }
        super.layout()
    }

    private func rows() -> [ServerRow.Content] {
        let list = model.visibleHosts, colors = model.groupColors, query = model.filter.query
        let selected = model.selected(in: list)
        return list.map { ServerRow.Content(profile: $0, query: query, isSelected: $0 === selected, tint: colors[$0.group ?? ""]) }
    }

    private func show(_ rows: [ServerRow.Content]) {
        table.show(rows)
        table.isHidden = rows.isEmpty
        empty.isHidden = !rows.isEmpty
        let position = rows.firstIndex(where: \.isSelected)
        let selected = position.map { rows[$0] }
        // 筛掉或删掉了选中的那台：记成现在看到的这台，之后的键盘移动、换筛选都从它算起。
        if model.selectedID != selected?.info.id { model.selectedID = selected?.info.id }
        separator.isHidden = selected == nil
        detail.isHidden = selected == nil
        if let position, selected?.profile !== selectedRow { table.scrollTo(row: position) }
        selectedRow = selected?.profile
        // 导入改了主机的属性不发观察通知，详情整个重建。
        let revision = model.profiles.importRevision
        guard selected?.profile !== shownDetail || revision != shownRevision else { return }
        shownDetail = selected?.profile
        shownRevision = revision
        detail.subviews.forEach { $0.removeFromSuperview() }
        if let profile = shownDetail { detail.fill(with: HostDetailPanel(profile: profile, model: model)) }
    }

    private func showNoMatch(_ query: String) {
        empty.subviews.forEach { $0.removeFromSuperview() }
        empty.fill(with: EmptyStateView(symbol: "magnifyingglass", title: String(localized: "没有匹配的主机"),
                                        message: query.isEmpty ? nil : String(localized: "「\(query)」无结果")))
    }

    // MARK: - 右键菜单

    func menu(for profile: ServerProfile) -> NSMenu {
        func item(_ title: String, _ action: WelcomeModel.HostAction, key: String = "", _ modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let item = NSMenuItem.run(title) { [perform] in perform(action, profile) }
            // 只为在右侧显示键位，按键本身由 `WelcomeModel.handleKey` 接。
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        let menu = NSMenu()
        // 「仅 SFTP」的主机不开终端会话，SFTP 就是它的回车。
        if !profile.sftpOnly {
            menu.addItem(item(String(localized: "在工作区打开"), .connect, key: "\r"))
            menu.addItem(item(String(localized: "在终端中打开"), .openTerminalWindow, key: "\r", .option))
            menu.addItem(item(CodeTabButton.title, .openCode, key: "\r", .shift))
        }
        menu.addItem(item(String(localized: "在 SFTP 中打开"), .openSFTP, key: "\r", profile.sftpOnly ? [] : .command))
        menu.addItem(item(profile.isPinned ? String(localized: "取消置顶") : String(localized: "置顶"), .togglePin))
        menu.addItem(item(String(localized: "编辑…"), .edit, key: "e", .command))
        menu.addItem(item(String(localized: "复制为新主机…"), .duplicate, key: "d", .command))
        let groups = NSMenuItem(title: String(localized: "移动到分组"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let names = ServerGrouping.existingNames(in: model.entries)
        submenu.items = names.map { item($0, .moveToGroup($0)) } + (names.isEmpty ? [] : [.separator()])
            + [item(String(localized: "未分组"), .moveToGroup(nil)), item(String(localized: "新分组…"), .newGroup)]
        groups.submenu = submenu
        menu.addItem(groups)
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "删除…"), .delete, key: "\u{8}", .command))
        return menu
    }
}
