import AppKit
import SwiftData
import SwiftUI
import UDesignKit

struct GroupRenameEditorState<ID: Hashable>: Equatable {
    var editingID: ID?
    var draft = ""
    var hasError = false

    var canSave: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isEditing(_ id: ID) -> Bool {
        editingID == id
    }

    mutating func begin(id: ID, currentName: String) {
        editingID = id
        draft = currentName
        hasError = false
    }

    @discardableResult
    mutating func save(id: ID, commit: (String) -> Bool) -> Bool {
        guard isEditing(id), canSave else {
            hasError = true
            return false
        }
        guard commit(draft) else {
            hasError = true
            return false
        }
        editingID = nil
        hasError = false
        return true
    }

    mutating func cancel(currentName: String) {
        draft = currentName
        editingID = nil
        hasError = false
    }
}

enum GroupRowDeleteButtonLayout {
    static let hitWidth: CGFloat = 30
    static let hitHeight: CGFloat = 30
    static let visibleSize: CGFloat = 22
    static let iconSize: CGFloat = 10
}

/// 分组管理窗口（设计稿 `groups.jsx`）。两窗格：左=新建输入 + 组列表（含底部统计）+
/// 未分组只读行；右=选中组详情（图标头 / 重命名 / 色板 / 成员「成员·添加」分页增删）。
///
/// 与设计稿差异说明：
/// - 「置顶」组在设计稿里只展示星标、未给开关；本实现保留语义（影响侧栏排序），
///   故置顶切换收进组行右键菜单（不破坏设计稿视觉）。
/// - 「未分组」在设计稿里是一条 builtin 组行；这里是由 `ServerProfile.group` 为空派生的
///   计算行，成员只读（既不能移出也不能再加入），其余视觉对齐 builtin 组。
/// - 组行拖拽手柄 hover 浮现，整行可拖拽重排（实时重排 + 持久化 `sortOrder`，见 `moveGroup`）；
///   「未分组」builtin 行不参与拖拽，始终置底。
struct GroupsManagerView: View {
    @Environment(\.modelContext) private var context

    var body: some View {
        AppKitHost { GroupsManagerPage(context: context) }
            .frame(minWidth: 860, minHeight: 580)
            .ignoresSafeArea(.container, edges: .top)
            .background(UD.bg)
            .background { WorkspaceWindowChrome(serverName: String(localized: "分组管理")) }
    }
}

private enum GroupSelection: Hashable {
    case group(PersistentIdentifier)
    case ungrouped
}

private final class GroupsManagerPage: SettingsSectionView {
    @MainActor @Observable
    final class State {
        var selection: GroupSelection?
    }

    private let context: ModelContext
    private let groups: ModelQuery<ServerGroup>
    private let profiles: ModelQuery<ServerProfile>
    private let state = State()
    private let detail = NSView()
    private var store: GroupStore { GroupStore(context: context) }
    private var sortedGroups: [ServerGroup] { GroupStore.sortedForSidebar(groups.items) }

    init(context: ModelContext) {
        self.context = context
        groups = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        profiles = ModelQuery(context)
        super.init()
        state.selection = sortedGroups.first.map { .group($0.persistentModelID) }
        let columns = UDDialogStack.row([makeSidebar().pinned(width: 240), FillView.hairline(vertical: true), detail], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        detail.setContentHuggingPriority(.init(1), for: .horizontal)
        let titleBar = WindowTitleBarView(title: String(localized: "分组管理"))
        fill(with: UDDialogStack.group([titleBar.pinned(height: WindowTitleBarView.height), columns], spacing: 0))
        observe({ [state] in state.selection }, apply: { [weak self] in self?.showDetail($0) })
    }

    // MARK: - 左栏

    private func makeSidebar() -> NSView {
        let name = UDTextFieldView(placeholder: String(localized: "新建分组…"))
        let add = UDButtonView(String(localized: "添加"), height: 34)
        add.isEnabled = false
        let create = { [weak self] in
            guard let self else { return }
            // 已有同名分组：照旧选中那一行，不另建。
            switch store.createUnique(name: name.text) {
            case .created(let group), .duplicate(let group):
                name.text = ""
                add.isEnabled = false
                groups.reload()
                state.selection = .group(group.persistentModelID)
            case .emptyName: break
            }
        }
        name.onChange = { add.isEnabled = !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        name.onSubmit = create
        add.onPress = create
        let createBar = NSView()
        createBar.fill(with: UDDialogStack.row([name, add], spacing: 6), insets: NSEdgeInsets(top: 12, left: 12, bottom: 10, right: 12))

        weak var list: ListTable<GroupRow.Content, GroupRow>?
        let table = ListTable<GroupRow.Content, GroupRow>(
            rowHeight: 34, insets: NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0),
            make: { [weak self] in
                let row = GroupRow()
                row.onSelect = { self?.state.selection = $0 }
                row.onDelete = { self?.confirmDelete($0) }
                row.onTogglePin = { self?.store.setPinned($0, !$0.isPinned) }
                row.onDrag = { list?.beginReorder($0, event: $1) }
                return row
            }, configure: { $0.show($1) })
        list = table
        table.onReorder = { [weak self] in self?.move($0, $1) }
        table.canReorderTo = { [weak self] in $0 < self?.groups.items.count ?? 0 }   // 「未分组」始终置底

        let groupCount = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let hostCount = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        observe({ [weak self] in self?.rows ?? [] }, apply: { [weak self] rows in
            table.show(rows)
            groupCount.text = String(localized: "\(rows.count) 个分组")
            hostCount.text = String(localized: "\(self?.profiles.items.count ?? 0) 台主机")
        })
        let footer = NSView()
        footer.fill(with: UDDialogStack.row([groupCount, hostCount], spacing: 6), insets: NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12))
        return UDDialogStack.group([createBar, FillView.hairline(), table, FillView.hairline(), footer], spacing: 0)
    }

    private var rows: [GroupRow.Content] {
        // 一趟聚合成 [组名: 台数]，不按行去扫全部主机。
        let counts = ServerGrouping.memberCounts(profiles.items)
        let ungrouped = profiles.items.count - counts.values.reduce(0, +)
        var rows = sortedGroups.map { group in
            GroupRow.Content(group: group, name: group.name, color: NSColor(group.color), count: counts[group.name] ?? 0, isPinned: group.isPinned,
                             isSelected: state.selection == .group(group.persistentModelID))
        }
        if ungrouped > 0 {
            rows.append(GroupRow.Content(group: nil, name: String(localized: "未分组"), color: Self.ungroupedColor, count: ungrouped,
                                         isPinned: false, isSelected: state.selection == .ungrouped))
        }
        return rows
    }

    static let ungroupedColor = NSColor(ServerGroupTint.color(hex: "#9aa7b5"))

    /// 拖着经过另一组时立刻换位并存下新的 `sortOrder`。
    private func move(_ from: Int, _ to: Int) {
        var order = sortedGroups
        guard order.indices.contains(from), order.indices.contains(to) else { return }
        order.insert(order.remove(at: from), at: to)
        store.reorder(order)
        groups.reload()
    }

    // MARK: - 右栏

    private func showDetail(_ selection: GroupSelection?) {
        detail.subviews.forEach { $0.removeFromSuperview() }
        switch selection {
        case .group(let id):
            guard let group = groups.items.first(where: { $0.persistentModelID == id }) else { fallthrough }
            detail.fill(with: GroupDetailPage(group: group, profiles: profiles, store: store))
        case nil:
            detail.fill(with: EmptyStateView(symbol: "tag", title: String(localized: "选择一个分组")))
        case .ungrouped:
            detail.fill(with: GroupDetailPage(group: nil, profiles: profiles, store: store))
        }
    }

    private func confirmDelete(_ group: ServerGroup) {
        let count = GroupStore.members(of: group.name, in: profiles.items).count
        confirmDeletion(String(localized: "删除分组「\(group.name)」？"),
                        String(localized: "里面的 \(String(count)) 台主机会移到「未分组」，不会被删除。")) { [weak self] in
            guard let self else { return }
            let id = group.persistentModelID
            if state.selection == .group(id) {
                state.selection = sortedGroups.first { $0.persistentModelID != id }.map { .group($0.persistentModelID) }
            }
            store.delete(group)
            groups.reload()
        }
    }
}

// MARK: - 组行

/// 单条分组行：彩点 / 名称（含星标·系统徽标）/ 主机数。悬停时主机数换成删除按钮；「未分组」没有动作。
private final class GroupRow: NSView {
    struct Content {
        /// nil = 「未分组」。
        let group: ServerGroup?
        let name: String
        let color: NSColor
        let count: Int
        let isPinned: Bool
        let isSelected: Bool
    }

    var onSelect: ((GroupSelection) -> Void)?
    var onDelete: ((ServerGroup) -> Void)?
    var onTogglePin: ((ServerGroup) -> Void)?
    var onDrag: ((GroupRow, NSEvent) -> Void)?

    private let button = HoverRow("")
    private let dot = UDStatusDotView(color: .clear, diameter: 9)
    private let name = UDLabel(lines: 1, yieldsWidth: true)
    private let star = UDSymbolView("star", size: 9, color: UDNSColor.text3)
    private let system = UDBadgeView(chip: String(localized: "系统"))
    private let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let remove = UDIconButtonView(systemImage: "trash", side: GroupRowDeleteButtonLayout.visibleSize, style: .danger,
                                          accessibilityName: String(localized: "删除分组"))
    private var content: Content?

    init() {
        super.init(frame: .zero)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        count.alignment = .center
        remove.toolTip = String(localized: "删除分组")
        remove.isHidden = true
        remove.onPress = { [weak self] in if let self, let group = content?.group { onDelete?(group) } }
        button.radius = 6
        button.onPress = { [weak self] in
            guard let self, let content else { return }
            onSelect?(content.group.map { .group($0.persistentModelID) } ?? .ungrouped)
        }
        button.onDrag = { [weak self] event in
            if let self, content?.group != nil { onDrag?(self, event) }
        }
        fill(with: button, insets: NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        // 删除按钮要自己接鼠标，不能放进 `button` 里。
        for view in [dot, name, star, system, count] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        button.fill(with: UDDialogStack.row([dot, name, star, system, UDDialogStack.spacer()], spacing: 8),
                    insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 8 + GroupRowDeleteButtonLayout.hitWidth))
        for view in [count, remove] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -14 - GroupRowDeleteButtonLayout.hitWidth / 2),
                view.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { showsRemove(content?.group != nil) }
    override func mouseExited(with event: NSEvent) { showsRemove(false) }

    private func showsRemove(_ shown: Bool) {
        remove.isHidden = !shown
        count.isHidden = shown
    }

    func show(_ content: Content) {
        self.content = content
        let builtin = content.group == nil
        dot.color = content.color
        name.text = content.name
        name.color = content.isSelected ? UDNSColor.text : UDNSColor.text2
        star.isHidden = !content.isPinned
        system.isHidden = !builtin
        count.text = String(content.count)
        showsRemove(false)
        button.isSelected = content.isSelected
        button.setAccessibilityLabel(builtin ? String(localized: "\(content.name)，\(UFormat.count(content.count)) 台主机，系统内置")
                                             : String(localized: "\(content.name)，\(UFormat.count(content.count)) 台主机"))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let group = content?.group else { return nil }
        let menu = NSMenu()
        menu.addItem(.run(group.isPinned ? String(localized: "取消置顶") : String(localized: "置顶")) { [weak self] in self?.onTogglePin?(group) })
        menu.addItem(.separator())
        menu.addItem(.run(String(localized: "删除")) { [weak self] in self?.onDelete?(group) })
        return menu
    }
}

// MARK: - 组详情

/// 选中组：图标头 / 重命名 / 色板 / 成员增删。`group` 为 nil 时是「未分组」：由没填分组的主机派生，成员只读。
private final class GroupDetailPage: SettingsSectionView {
    private enum Tab: Hashable {
        case members
        case add
    }

    @MainActor @Observable
    fileprivate final class State {
        var rename = GroupRenameEditorState<PersistentIdentifier>()
        fileprivate var showsCandidates = false
    }

    private let group: ServerGroup?
    private let profiles: ModelQuery<ServerProfile>
    private let store: GroupStore
    private let state = State()

    init(group: ServerGroup?, profiles: ModelQuery<ServerProfile>, store: GroupStore) {
        self.group = group
        self.profiles = profiles
        self.store = store
        super.init()
        let list = memberList()
        let top = NSView()
        let sections = [header()] + (group.map { [palette($0)] } ?? []) + [memberHeader()]
        top.fill(with: UDDialogStack.group(sections, spacing: 22), insets: NSEdgeInsets(top: 22, left: 26, bottom: 12, right: 26))
        fill(with: UDDialogStack.group([top, list], spacing: 0))
    }

    private var members: [ServerProfile] {
        if let group { return GroupStore.members(of: group.name, in: profiles.items) }
        return profiles.items.filter { ($0.group ?? "").isEmpty }
    }

    private var candidates: [ServerProfile] {
        guard let group else { return [] }
        return profiles.items.filter { $0.group != group.name }
    }

    // MARK: - 头部

    private func header() -> NSView {
        let tile = SymbolTile("circle.fill", side: 38)
        let count = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        observe { [weak self, group] in
            tile.tint = group.map { NSColor($0.color) } ?? GroupsManagerPage.ungroupedColor
            let hosts = UFormat.count(self?.members.count ?? 0)
            count.text = group == nil ? String(localized: "\(hosts) 台主机  ·  系统内置，不可删除") : String(localized: "\(hosts) 台主机")
        }
        let title = group.map(titleEditor) ?? UDLabel(String(localized: "未分组"), style: FormParts.pageTitle)
        let row = UDDialogStack.row([tile, UDDialogStack.group([title, count], spacing: 4)], spacing: 14)
        row.alignment = .top
        return row
    }

    private func titleEditor(_ group: ServerGroup) -> NSView {
        let state = self.state, store = self.store, id = group.persistentModelID
        let name = UDLabel(style: FormParts.pageTitle, lines: 1, yieldsWidth: true)
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let field = UDTextFieldView(placeholder: String(localized: "分组名")) { state.rename.draft = $0 }.pinned(width: 220)
        let edit = UDIconButtonView(systemImage: "pencil", side: 24, accessibilityName: String(localized: "重命名")) {
            state.rename.begin(id: id, currentName: group.name)
            field.text = group.name
            field.focus()
        }
        edit.toolTip = String(localized: "重命名")
        // 失败（重名 / 空名）时编辑器留着并标红，让用户改正。
        let commit = { _ = state.rename.save(id: id) { store.rename(group, to: $0) } }
        let save = UDButtonView(String(localized: "保存"), height: 34, onPress: commit)
        field.onSubmit = commit
        field.onCancel = { state.rename.cancel(currentName: group.name) }
        observe {
            let editing = state.rename.isEditing(id)
            name.text = group.name
            name.isHidden = editing
            edit.isHidden = editing
            field.isHidden = !editing
            save.isHidden = !editing
            save.isEnabled = state.rename.canSave
            field.errorMessage = state.rename.hasError ? String(localized: "名称不能为空或已存在") : nil
        }
        let row = UDDialogStack.row([name, edit, field, save, UDDialogStack.spacer()], spacing: 8)
        row.alignment = .top
        return row
    }

    // MARK: - 颜色

    private func palette(_ group: ServerGroup) -> NSView {
        let swatches = ServerGroup.palette.map { hex in
            ColorSwatch(hex) { [store] in store.setColor(group, hex: hex) }
        }
        observe { for swatch in swatches { swatch.isOn = swatch.hex == group.colorHex } }
        return UDDialogStack.group([caption(String(localized: "颜色", comment: "分组颜色")),
                                    UDDialogStack.row(swatches + [UDDialogStack.spacer()], spacing: 8)], spacing: 12)
    }

    private func caption(_ text: String) -> UDLabel {
        let label = UDLabel(text, style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        label.markAsHeading()
        return label
    }

    // MARK: - 成员

    private func memberHeader() -> NSView {
        let title = caption(String(localized: "成员", comment: "分组里的主机"))
        guard group != nil else { return title }
        let tabs = UDSegmentedView<Tab>(selection: .members, options: [], height: 24) { [state] in state.showsCandidates = $0 == .add }
        observe { [weak self] in
            guard let self else { return }
            tabs.options = [(.members, String(localized: "成员 \(members.count)", comment: "分组详情标签页，数字是主机数")),
                            (.add, String(localized: "添加 \(candidates.count)", comment: "分组详情标签页，数字是可加入的主机数"))]
        }
        return UDDialogStack.row([title, tabs])
    }

    private func memberList() -> NSView {
        // 一组可能有上千台，只建露出来的行。
        let table = ListTable<MemberRow.Content, MemberRow>(rowHeight: 40, make: { MemberRow() }, configure: { $0.show($1) })
        let box = BoxedList(table, rowHeight: 40)
        let empty = SlotView()
        let area = NSView()
        area.fill(with: UDDialogStack.group([box, empty], spacing: 0), insets: NSEdgeInsets(top: 0, left: 26, bottom: 22, right: 26))
        observe({ [weak self] () -> ([MemberRow.Content], Bool) in
            guard let self else { return ([], false) }
            let adds = state.showsCandidates
            return ((adds ? candidates : members).map { host in
                let name = serverProfileMemberDisplayName(host)
                guard self.group != nil else { return MemberRow.Content(name: name, action: nil) }
                return MemberRow.Content(name: name, action: (adds, { [weak self] in self?.apply(host, adds: adds) }))
            }, adds)
        }, apply: { [weak self] rows, adds in
            table.show(rows)
            box.fit(rows: rows.count)
            box.isHidden = rows.isEmpty
            empty.show(rows.isEmpty ? self?.emptyState(adds: adds) : nil)
        })
        return area
    }

    private func apply(_ host: ServerProfile, adds: Bool) {
        guard let group else { return }
        if adds { store.addMember(host, to: group.name) } else { store.removeMember(host) }
    }

    private func emptyState(adds: Bool) -> NSView {
        if group == nil { return EmptyStateView(symbol: "tray", title: String(localized: "没有未分组的主机")) }
        if adds { return EmptyStateView(symbol: "checkmark.circle", title: String(localized: "所有主机都在这个分组里")) }
        return EmptyStateView(symbol: "tray", title: String(localized: "这个分组还没有主机"),
                              message: String(localized: "切到「添加」标签页，把已有主机加入此分组"))
    }
}

/// 成员行：首字母方块、名字，右边「移出」或「加入」。
private final class MemberRow: NSView {
    struct Content {
        let name: String
        /// nil = 只读（未分组）；`adds` 为真是加入。
        let action: (adds: Bool, run: () -> Void)?
    }

    private let initials = UDBadgeView(chip: "")
    private let name = UDLabel(style: .code, lines: 1, yieldsWidth: true)
    private let action = UDButtonView("", style: .secondary, height: 24)

    init() {
        super.init(frame: .zero)
        fill(with: UDDialogStack.row([initials, name, action], spacing: 10), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: Content) {
        initials.text = memberInitials(content.name)
        name.text = content.name
        action.isHidden = content.action == nil
        guard let act = content.action else { return }
        action.title = act.adds ? String(localized: "+ 加入") : String(localized: "移出")
        action.onPress = act.run
        action.setAccessibilityLabel(act.adds ? String(localized: "把 \(content.name) 加入分组") : String(localized: "移出 \(content.name)"))
    }
}

/// 色块：选中时外面一圈同色、中间白勾。
private final class ColorSwatch: HoverRow {
    let hex: String
    var isOn = false {
        didSet {
            setAccessibilitySelected(isOn)
            needsDisplay = true
        }
    }

    init(_ hex: String, onPress: @escaping () -> Void) {
        self.hex = hex
        super.init(String(localized: "颜色 \(hex)"), onPress: onPress)
        toolTip = title
        radius = 9
        setContentHuggingPriority(.required, for: .horizontal)
        _ = pinned(width: 32, height: 32)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor(ServerGroupTint.color(hex: hex))
        color.setFill()
        let inset: CGFloat = isOn ? 5 : 3
        NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 7, yRadius: 7).fill()
        guard isOn else { return }
        color.setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        ring.lineWidth = 2
        ring.stroke()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold).applying(.init(paletteColors: [.white]))
        guard let mark = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        mark.draw(in: NSRect(x: bounds.midX - mark.size.width / 2, y: bounds.midY - mark.size.height / 2, width: mark.size.width, height: mark.size.height))
    }
}

func serverProfileMemberDisplayName(_ profile: ServerProfile) -> String {
    let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? profile.host.trimmingCharacters(in: .whitespacesAndNewlines) : name
}

/// 成员显示名首字母缩写（按 `-` / `_` 拆词取首字母，最多两位）——设计稿成员头像。
private func memberInitials(_ name: String) -> String {
    let parts = name.split(whereSeparator: { $0 == "-" || $0 == "_" })
    return String(parts.compactMap(\.first).prefix(2))
}
