import Foundation
import UPaneGroups
import UPaneTree

/// 终端区的标签：浏览器 / iTerm2 / Ghostty 的模型——**一个窗口一条标签条，标签里套分屏**。
///
/// 每个标签是一棵分屏树（一个 `UPaneGroupsModel`），树里每个组**只装一个窗格**（组标签条隐藏，
/// `.uPaneGroupTabStrip(.hidden)`）。所以「窗格」= 组里唯一的那个 `UPaneTab`，「标签」= 窗口标签条上的一枚。
///
/// - 开新标签 = 新开一棵只有一个窗格的树，排在当前标签后面。
/// - 分屏（⌘D）= 在当前标签的活动窗格旁边开一个窗格，内容由 `makePaneForSplit` 给（终端：新会话）。
/// - 关窗格 = 那一组塌缩；标签里最后一个窗格关掉，标签跟着没了。
/// - 窗格被移出模型（关掉）时调 `onPaneRemoved`（关会话、放掉文档），换窗口（`detachTab`）时不调。
///
/// 窗格 id 在整个模型里唯一（会话 id）。组 id 也唯一，所以按组 id 定位不需要先知道是哪个标签。
@MainActor
@Observable
final class TerminalTabsModel<Payload> {
    /// 一个标签：自己的 id（与里面窗格的 id 无关）和一棵分屏树。
    struct Tab: Identifiable {
        let id: UUID
        let groups: UPaneGroupsModel<Payload>
    }

    private(set) var tabs: [Tab] = []
    /// 当前标签。失效时回落到第一个。
    var activeTabID: UUID? {
        didSet { if activeTabID != oldValue { onActiveTabChanged?() } }
    }

    // MARK: 钩子（`@ObservationIgnored`：接线不是状态）

    /// 窗格被关掉（不是换窗口）：`remaining` 是剩下的全部窗格。
    @ObservationIgnored var onPaneRemoved: ((_ removed: UPaneTab<Payload>, _ remaining: [UPaneTab<Payload>]) -> Void)?
    /// 分屏时新窗格里放什么。nil = 不分（例如 Code 标签页旁边不开）。参数是分屏起点那个窗格。
    @ObservationIgnored var makePaneForSplit: ((_ origin: UPaneTab<Payload>?) -> UPaneTab<Payload>?)?
    /// **别的窗口**的标签拖到本窗口某个窗格的边上：标签 id、目标窗格所在组、投放区。返回 true = 接住了。
    /// 本窗口自己的标签拖过来由模型自己并进去（`mergeTab`），不走它。
    @ObservationIgnored var onTabDroppedOnPane: ((_ tabID: UUID, _ groupID: UUID, _ zone: UPaneGroups.PaneDropZone) -> Bool)?
    /// 当前标签换了（切标签、关掉当前标签、开新标签）。
    @ObservationIgnored var onActiveTabChanged: (() -> Void)?

    init() {}

    // MARK: 查询

    var activeTab: Tab? {
        if let id = activeTabID, let tab = tabs.first(where: { $0.id == id }) { return tab }
        return tabs.first
    }
    /// 当前标签的活动窗格。
    var activePane: UPaneTab<Payload>? { activeTab?.groups.activeTab }
    /// 全部窗格：标签按顺序，标签里按分屏树（左 / 上在前）。
    var panes: [UPaneTab<Payload>] { tabs.flatMap(\.groups.allTabs) }
    var isEmpty: Bool { tabs.isEmpty }
    var paneCount: Int { tabs.reduce(0) { $0 + $1.groups.allTabs.count } }

    func pane(_ id: UUID) -> UPaneTab<Payload>? {
        for tab in tabs { if let hit = tab.groups.tab(id) { return hit } }
        return nil
    }

    /// 窗格所在的标签与组。
    func locate(_ paneID: UUID) -> (tab: Tab, groupID: UUID)? {
        for tab in tabs { if let at = tab.groups.locateTab(paneID) { return (tab, at.groupID) } }
        return nil
    }

    func tab(_ id: UUID) -> Tab? { tabs.first { $0.id == id } }

    /// 组所在的标签（组 id 全模型唯一）。
    func tab(containingGroup groupID: UUID) -> Tab? { tabs.first { $0.groups.groups[groupID] != nil } }

    /// 窗格所在的标签 id。
    func tabID(ofPane paneID: UUID) -> UUID? { locate(paneID)?.tab.id }

    // MARK: 开 / 切 / 关

    /// 开一个只有这一个窗格的新标签并切过去，排在 `after` 那个标签后面（默认当前标签后面，没有就排最后）。
    /// 返回新标签的 id。窗格 id 已在模型里时只切过去。
    @discardableResult
    func openPane(_ pane: UPaneTab<Payload>, after: UUID? = nil) -> UUID {
        if let existing = locate(pane.id) {
            activatePane(pane.id)
            return existing.tab.id
        }
        let tab = makeTab(id: UUID())
        tab.groups.openTab({ pane })
        let anchor = after ?? activeTab?.id
        let index = anchor.flatMap { id in tabs.firstIndex { $0.id == id } }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        activeTabID = tab.id
        return tab.id
    }

    /// 把窗格放进 `paneID` 所在的标签、贴在它的 `zone` 一侧（`center` 按右侧）。找不到 `paneID` 时开成新标签。
    func insertPane(_ pane: UPaneTab<Payload>, nextTo paneID: UUID, zone: UPaneGroups.PaneDropZone) {
        guard let at = locate(paneID) else {
            openPane(pane)
            return
        }
        at.tab.groups.insertTab(pane, toGroup: at.groupID, zone: zone == .center ? .trailing : zone)
        activeTabID = at.tab.id
    }

    func activateTab(_ tabID: UUID) {
        guard tabs.contains(where: { $0.id == tabID }), activeTabID != tabID else { return }
        activeTabID = tabID
    }

    /// 切到窗格所在的标签，并让它成为那棵树里的活动窗格。
    func activatePane(_ paneID: UUID) {
        guard let at = locate(paneID) else { return }
        at.tab.groups.focusGroup(at.groupID)
        activateTab(at.tab.id)
    }

    /// 第 `index` 个标签（⌘1…⌘8）；越界时什么都不做。
    func activateTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        activateTab(tabs[index].id)
    }

    /// ⌘9：最后一个标签。
    func activateLastTab() {
        if let last = tabs.last { activateTab(last.id) }
    }

    /// ⇧⌘] / ⇧⌘[：相邻标签，首尾相接。
    func activateAdjacentTab(offset: Int) {
        guard !tabs.isEmpty, let current = activeTab, let index = tabs.firstIndex(where: { $0.id == current.id }) else {
            return
        }
        let next = ((index + offset) % tabs.count + tabs.count) % tabs.count
        activateTab(tabs[next].id)
    }

    /// 关一个窗格（真的关：走 `onPaneRemoved`）。标签里没有窗格了就连标签一起去掉。返回 false = 没有这个窗格。
    @discardableResult
    func closePane(_ paneID: UUID) -> Bool {
        guard let at = locate(paneID), let index = at.tab.groups.locateTab(paneID)?.index else { return false }
        at.tab.groups.closeTab(groupID: at.groupID, index: index)
        return true
    }

    /// 关一整个标签（里面每个窗格都走 `onPaneRemoved`）。
    func closeTab(_ tabID: UUID) {
        guard let tab = tab(tabID) else { return }
        for pane in tab.groups.allTabs { closePane(pane.id) }
    }

    /// 在当前标签的活动窗格旁边分屏。`makePaneForSplit` 返回 nil 时不分。
    func splitActivePane(direction: SplitDirection) {
        guard let tab = activeTab, let groupID = tab.groups.activeGroupID ?? tab.groups.root.firstLeafID else { return }
        tab.groups.splitGroup(groupID, direction: direction)
    }

    /// 把标签挪到落位（标签条上拖动排序）。不在本模型里的 id 不动（由调用方先 `adoptTab`）。
    func moveTab(_ tabID: UUID, to slot: UPaneReorderSlot) {
        guard let from = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = tabs.remove(at: from)
        switch slot {
        case .before(let target):
            let index = tabs.firstIndex(where: { $0.id == target }) ?? tabs.count
            tabs.insert(tab, at: index)
        case .end:
            tabs.append(tab)
        }
        activeTabID = tabID
    }

    /// 把标签 `tabID` 的窗格并进 `groupID` 所在的标签、贴在那一格的 `zone` 一侧（`center` 按右侧）：同浏览器把标签拖到
    /// 另一个标签的内容上合成分屏。窗格原样搬过去（会话不断），源标签空了就没了。拖到自己身上不动。
    /// 源标签分过屏的，各格依次排在落点那一侧（原来的分屏比例不保留）。返回动没动。
    @discardableResult
    func mergeTab(_ tabID: UUID, intoGroup groupID: UUID, zone: UPaneGroups.PaneDropZone) -> Bool {
        guard let source = tab(tabID), let target = tab(containingGroup: groupID), source.id != target.id else {
            return false
        }
        let moving = source.groups.allTabs
        guard !moving.isEmpty, let index = tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        tabs.remove(at: index)
        var anchor = groupID
        let side = zone == .center ? UPaneGroups.PaneDropZone.trailing : zone
        for (offset, pane) in moving.enumerated() {
            _ = source.groups.detachTab(pane.id)
            target.groups.insertTab(pane, toGroup: anchor, zone: offset == 0 ? side : .trailing)
            if let at = target.groups.locateTab(pane.id) { anchor = at.groupID }
        }
        activeTabID = target.id
        return true
    }

    /// 全部丢掉，**不**调 `onPaneRemoved`（调用方自己先处理窗格）。
    func reset() {
        tabs = []
        activeTabID = nil
    }

    // MARK: 换窗口（拖到别的窗口、拖出成新窗口）

    /// 把整个标签摘出来交给别的窗口：窗格不关，不调 `onPaneRemoved`。
    func detachTab(_ tabID: UUID) -> Tab? {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let tab = tabs.remove(at: index)
        if activeTabID == tabID {
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
        return tab
    }

    /// 收下别的窗口摘来的标签，放到落位并切过去。钩子换成本模型的。
    func adoptTab(_ tab: Tab, at slot: UPaneReorderSlot = .end) {
        guard !tabs.contains(where: { $0.id == tab.id }) else { return }
        wire(tab)
        tabs.append(tab)
        moveTab(tab.id, to: slot)
    }

    // MARK: 内部

    fileprivate func makeTab(id: UUID) -> Tab {
        let tab = Tab(id: id, groups: UPaneGroupsModel<Payload>(policy: Self.policy))
        wire(tab)
        return tab
    }

    /// 一个组只装一个窗格，保活档位因此无所谓；分屏树里的窗格都挂着。
    static var policy: UPaneGroupsPolicy {
        UPaneGroupsPolicy(
            splitButtonMaxGroups: nil,
            collapsesEmptyGroups: true,
            allowsLastGroupEmpty: false,
            releasesHiddenEditorFocusOnTabSwitch: true,
            keepAlive: .allTabs)
    }

    /// 一棵树的钩子都转到本模型（换窗口时重接）。
    private func wire(_ tab: Tab) {
        let tabID = tab.id
        let groups = tab.groups
        groups.policy = Self.policy
        groups.onTabRemoved = { [weak self] removed, _ in
            guard let self else { return }
            self.onPaneRemoved?(removed, self.panes)
        }
        groups.onAreaEmptied = { [weak self] in self?.removeEmptyTab(tabID) }
        // 一个组只装一个窗格：没有组标签条，拖不出「拖到自己边上」，克隆用不上。
        groups.cloneTab = nil
        groups.makeTabForNewGroup = { [weak self, weak groups] in
            self?.makePaneForSplit?(groups?.activeTab)
        }
        groups.onExternalTabDrop = { [weak self] id, groupID, zone in
            guard let self else { return false }
            if self.tab(id) != nil { return self.mergeTab(id, intoGroup: groupID, zone: zone) }
            return self.onTabDroppedOnPane?(id, groupID, zone) ?? false
        }
    }

    private func removeEmptyTab(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }), tabs[index].groups.isEmpty else { return }
        tabs.remove(at: index)
        if activeTabID == tabID || activeTabID == nil {
            // 关掉当前标签：切到它右边那个（没有就左边），同浏览器。
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }
}

// MARK: - 快照

/// 终端区的布局快照：每个标签一棵 `UPaneGroupsSnapshot`。
nonisolated struct TerminalTabsSnapshot<P: Codable & Sendable>: Codable, Sendable {
    var tabs: [UPaneGroupsSnapshot<P>]
    var activeTab: Int?

    init(tabs: [UPaneGroupsSnapshot<P>], activeTab: Int?) {
        self.tabs = tabs
        self.activeTab = activeTab
    }

    /// 全部窗格的先后：标签按顺序，标签里按分屏树。远控按它给接入的设备排标签。
    var paneOrder: [P] { tabs.flatMap(\.tabOrder) }

    /// 旧格式（一棵 VSCode 编辑组树）的写法：每个标签的窗格依次排进同一个组。给更早的版本读
    /// （它们按旧字段接回会话，分屏丢掉、顺序不丢）。
    var legacyTree: UPaneGroupsSnapshot<P> {
        let order = paneOrder
        guard !order.isEmpty else { return .empty }
        let activeTabOrderStart = activeTab.map { index in
            tabs.prefix(index).reduce(0) { $0 + $1.tabOrder.count }
        } ?? 0
        return UPaneGroupsSnapshot(root: .leaf(groupIndex: 0),
                                   groups: [.init(tabs: order, activeIndex: min(activeTabOrderStart, order.count - 1))],
                                   activeGroupIndex: 0)
    }

    /// 旧格式迁移：旧树里每个窗格（每个组里的每个标签）变成一个标签，按旧的先后。旧的分屏一次性丢掉。
    /// 旧的活动组的前台标签成为当前标签。
    init(legacy tree: UPaneGroupsSnapshot<P>) where P: Equatable {
        let order = tree.tabOrder
        tabs = order.map { pane in
            UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: [pane], activeIndex: 0)],
                                activeGroupIndex: 0)
        }
        let activeGroup = tree.activeGroupIndex.flatMap { tree.groups.indices.contains($0) ? tree.groups[$0] : nil }
        let activePane = activeGroup.flatMap { $0.tabs.indices.contains($0.activeIndex) ? $0.tabs[$0.activeIndex] : nil }
        activeTab = activePane.flatMap { order.firstIndex(of: $0) }
    }
}

extension TerminalTabsSnapshot: Equatable where P: Equatable {}

extension TerminalTabsModel {
    /// `encode` 返回 nil 的窗格（文件预览）不进快照；一个窗格都不剩的标签整个不进。
    func snapshot<P: Codable & Sendable>(_ encode: (UPaneTab<Payload>) -> P?) -> TerminalTabsSnapshot<P> {
        var out: [UPaneGroupsSnapshot<P>] = []
        var active: Int?
        for tab in tabs {
            let snap = tab.groups.snapshot(encode)
            guard !snap.tabOrder.isEmpty else { continue }
            if tab.id == activeTab?.id { active = out.count }
            out.append(snap)
        }
        return TerminalTabsSnapshot(tabs: out, activeTab: active ?? (out.isEmpty ? nil : 0))
    }

    /// 照快照把标签放回来，接在已有标签后面。`make` 返回 nil 的窗格不开（会话已经不在），整棵树都开不出来的标签不留。
    /// 返回放回来的窗格 id。
    @discardableResult
    func restore<P: Codable & Sendable>(_ snapshot: TerminalTabsSnapshot<P>,
                                        make: (P) -> UPaneTab<Payload>?) -> [UUID] {
        var restored: [UUID] = []
        var activeID: UUID?
        for (index, snap) in snapshot.tabs.enumerated() {
            let tab = makeTab(id: UUID())
            tab.groups.restore(snap, make: make)
            guard !tab.groups.isEmpty else { continue }
            tabs.append(tab)
            restored.append(contentsOf: tab.groups.allTabs.map(\.id))
            if index == snapshot.activeTab { activeID = tab.id }
        }
        if let activeID { activeTabID = activeID } else if activeTabID == nil { activeTabID = tabs.first?.id }
        return restored
    }
}
