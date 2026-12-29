import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 欢迎窗口的状态与动作：侧栏、主机列表、详情和快捷键共用一份。
@MainActor
@Observable
final class WelcomeModel {
    enum FormRoute: Identifiable {
        case new
        case edit(ServerProfile)
        case duplicate(ServerProfile)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let profile): profile.id.uuidString
            case .duplicate(let profile): "dup-\(profile.id.uuidString)"
            }
        }
    }

    enum HostAction: Equatable {
        case connect
        case openTerminalWindow
        /// 打开这台主机的 Code 窗口。
        case openCode
        case openSFTP
        case togglePin
        case edit
        case duplicate
        /// nil 是「未分组」。
        case moveToGroup(String?)
        case newGroup
        case delete
    }

    var filter = ServerFilter()
    var pane: WelcomePane
    var selectedID: UUID?
    var formRoute: FormRoute?
    /// 正在给哪台主机起新分组名。
    var newGroupHost: ServerProfile?
    var pendingDelete: ServerProfile?
    let palette = CommandPaletteModel()
    /// 快捷命令的运行态放在这里：运行中切到「主机」再切回来，那一页会重建，跟着页走就看不到「运行中…」，
    /// 同一条命令还能再点一次、并发跑两份。
    let runner = QuickCommandRunner()

    let context: ModelContext
    let profiles: ModelQuery<ServerProfile>
    let groups: ModelQuery<ServerGroup>
    let commands: ModelQuery<QuickCommand>
    let vpns: ModelQuery<VPNProfile>
    @ObservationIgnored private let index = HostSearchIndex()
    @ObservationIgnored private let openWindow = AppWindowOpener()

    init(context: ModelContext, pane: WelcomePane = .hosts, selectedID: UUID? = nil) {
        self.context = context
        self.pane = pane
        self.selectedID = selectedID
        profiles = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        groups = ModelQuery(context)
        commands = ModelQuery(context, sortBy: [SortDescriptor(\.sortOrder)])
        vpns = ModelQuery(context)
    }

    // MARK: - 主机

    /// 界面上列的主机。同一个 `id` 只留一条：同步刚导入的重复主机在下次启动合并之前不会列出两行。
    var hosts: [ServerProfile] {
        #if DEBUG
        TweaksModel.shared.resolvedProfiles(real: profiles.items.uniquedByID())
        #else
        profiles.items.uniquedByID()
        #endif
    }

    /// 调试面板换上假数据时，不能拿它写真库、开窗口。
    private var isRealData: Bool {
        #if DEBUG
        TweaksModel.shared.welcomeSource == .real
        #else
        true
        #endif
    }

    var entries: [HostSearchIndex.Entry] { index.entries(for: hosts, revision: profiles.importRevision) }
    var visibleHosts: [ServerProfile] { filter.apply(to: entries) }
    var groupColors: [String: NSColor] { ServerGroupTint.colors(for: groups.items).mapValues { NSColor($0) } }
    var sortedGroups: [ServerGroup] { GroupStore.sortedForSidebar(groups.items) }

    /// 选中的主机不在列表里（筛掉、删掉）时落到第一台。
    func selected(in list: [ServerProfile]) -> ServerProfile? {
        list.first { $0.id == selectedID } ?? list.first
    }

    var canDragHosts: Bool { isRealData }

    /// 只有看着一个分组（或未分组）、没在搜索时才能拖着排序。
    var canReorderHosts: Bool {
        guard isRealData, filter.query.isEmpty else { return false }
        switch filter.section {
        case .group, .ungrouped: return true
        case .allHosts, .pinned, .recent: return false
        }
    }

    func moveHost(from: Int, to: Int) {
        var order = visibleHosts
        guard canReorderHosts, order.indices.contains(from), order.indices.contains(to) else { return }
        let moved = order.remove(at: from)
        order.insert(moved, at: to)
        selectedID = moved.id
        ServerProfileStore(context: context).reorderVisible(order, within: hosts)
        profiles.reload()
    }

    /// 把主机拖到侧栏的分组上。筛选不变，拖完还看着原来那一组。
    func moveHost(_ id: UUID, toGroup name: String?) {
        guard isRealData, let profile = profiles.items.first(where: { $0.id == id }) else { return }
        selectedID = id
        perform(.moveToGroup(name), on: profile)
    }

    func moveGroup(_ from: PersistentIdentifier, to target: PersistentIdentifier) {
        var order = sortedGroups
        guard let source = order.firstIndex(where: { $0.persistentModelID == from }),
              let destination = order.firstIndex(where: { $0.persistentModelID == target }), source != destination else { return }
        order.insert(order.remove(at: source), at: destination)
        GroupStore(context: context).reorder(order)
        groups.reload()
    }

    func perform(_ action: HostAction, on profile: ServerProfile) {
        guard isRealData else { return }
        switch action {
        case .connect:
            ServerWindowOpener.connect(profile, context: context, openWindow: openWindow)
        case .openTerminalWindow:
            // 有终端窗口就作为新标签送进最近用过的那个，没有才新开。
            touch(profile)
            TerminalWindowRouter.shared.openTab(serverID: profile.id) { [openWindow] in openWindow(value: $0) }
        case .openCode:
            // 每台主机一扇，开着就带到前台。
            CodeWindowRouter.shared.showCode(.server(profile.id), hostName: profile.name)
        case .openSFTP:
            touch(profile)
            openWindow(value: SFTPWindowID(id: UUID(), serverID: profile.id))
        case .togglePin:
            profile.isPinned.toggle()
            save()
        case .edit:
            formRoute = .edit(profile)
        case .duplicate:
            formRoute = .duplicate(profile)
        case .moveToGroup(let name):
            profile.group = name
            if let name { GroupStore(context: context).ensure(name: name) }
            save()
        case .newGroup:
            newGroupHost = profile
        case .delete:
            pendingDelete = profile
        }
    }

    func delete(_ profile: ServerProfile) {
        // 钥匙串、端口转发规则、跳板机引用的清理见 `ServerProfileStore.delete`。
        let id = profile.id
        if selectedID == id { selectedID = nil }
        ServerProfileStore(context: context).delete(profile)
        profiles.reload()
    }

    private func touch(_ profile: ServerProfile) {
        profile.lastConnectedAt = Date()
        save()
    }

    /// 失败不弹窗（改动还在内存里，下次保存会带上），但要留日志。
    private func save() {
        do {
            try context.save()
        } catch {
            AppLogger.error("欢迎窗口保存改动失败：\(error)", category: "welcome")
        }
    }

    // MARK: - 侧栏

    /// 有 VPN 才在侧栏出现；正开着 VPN 页（刚删光）时留着，免得当场消失。
    var showsVPNs: Bool { !vpns.items.isEmpty || pane == .vpns }

    var currentTarget: WelcomeNavTarget {
        switch pane {
        case .hosts: .section(filter.section)
        case .quickCommands: .quickCommands
        case .remoteMacs: .remoteMacs
        case .providers: .providers
        case .vpns: .vpns
        }
    }

    func select(_ target: WelcomeNavTarget) {
        switch target {
        case .section(let section):
            pane = .hosts
            filter.section = section
        case .quickCommands: pane = .quickCommands
        case .remoteMacs: pane = .remoteMacs
        case .providers: pane = .providers
        case .vpns: pane = .vpns
        }
    }

    // MARK: - 快捷键

    /// 主窗口里的一次按键；返回 true 表示已处理。弹窗是另一扇窗口，它的按键不会到这里；命令面板开着时全归它。
    func handleKey(_ event: NSEvent) -> Bool {
        guard !palette.isPresented else { return false }
        let editor = event.window?.firstResponder as? NSTextView
        // 正在用输入法选字：回车、方向键都是给它的。
        guard editor?.hasMarkedText() != true else { return false }
        return handleSidebarKey(event) || handleHostKey(event, isTextEditing: editor != nil)
    }

    /// ⌘1…⌘9 直达第几项，⌥↑ / ⌥↓ 上下切换。
    private func handleSidebarKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let targets = navTargets()
        if modifiers == .command, let digit = event.charactersIgnoringModifiers.flatMap({ Int($0) }), (1...9).contains(digit) {
            guard targets.indices.contains(digit - 1) else { return false }
            select(targets[digit - 1])
            return true
        }
        guard modifiers == .option, let step = [WelcomeKeymap.upArrow: -1, WelcomeKeymap.downArrow: 1][event.keyCode], !targets.isEmpty else { return false }
        let current = targets.firstIndex(of: currentTarget) ?? 0
        select(targets[max(0, min(targets.count - 1, current + step))])
        return true
    }

    func navTargets(counts: [NavSection: Int]? = nil) -> [WelcomeNavTarget] {
        let counts = counts ?? ServerFilter.counts(in: entries, query: filter.query)
        let ungrouped = counts[.ungrouped] ?? 0
        return WelcomeSidebarNav.entries(
            pinnedCount: counts[.pinned] ?? 0, recentCount: counts[.recent] ?? 0,
            showsGroupSection: WelcomeSidebarLayout.showsGroupSection(totalCount: counts[.allHosts] ?? 0, groupCount: groups.items.count,
                                                                      ungroupedCount: ungrouped),
            groupNames: sortedGroups.map(\.name), ungroupedCount: ungrouped, showsVPNs: showsVPNs)
    }

    private func handleHostKey(_ event: NSEvent, isTextEditing: Bool) -> Bool {
        guard pane == .hosts else { return false }
        let list = visibleHosts
        guard let current = selected(in: list) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if WelcomeKeymap.returnKeys.contains(event.keyCode) {
            guard let action = WelcomeKeymap.openAction(modifiers, sftpOnly: current.sftpOnly) else { return false }
            perform(action, on: current)
            return true
        }
        guard let key = WelcomeKeymap.listAction(
            keyCode: event.keyCode, chars: event.charactersIgnoringModifiers?.lowercased() ?? "",
            command: modifiers.contains(.command), option: modifiers.contains(.option), control: modifiers.contains(.control),
            isTextEditing: isTextEditing) else { return false }
        let position = list.firstIndex { $0 === current } ?? 0
        switch key {
        case .prev: selectedID = list[max(0, position - 1)].id
        case .next: selectedID = list[min(list.count - 1, position + 1)].id
        case .first: selectedID = list.first?.id
        case .last: selectedID = list.last?.id
        case .edit: perform(.edit, on: current)
        case .delete: perform(.delete, on: current)
        case .duplicate: perform(.duplicate, on: current)
        }
        return true
    }
}
