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

    /// 标签的先后与当前标签。默认本模型独占一条；终端窗口里 SSH 与本机两个模型共用一条（`share(_:)`），两种标签混排。
    private(set) var strip = TerminalTabStrip()
    /// 本模型的标签（先后在 `strip` 里）。
    private var store: [UUID: Tab] = [:]

    /// 本模型的标签，按标签条上的先后。
    var tabs: [Tab] { strip.order.compactMap { store[$0] } }

    /// 当前标签。标签条上当前的是别的模型的标签时为 nil。设置别的模型的 id 无效。
    var activeTabID: UUID? {
        get { strip.activeID.flatMap { store[$0] == nil ? nil : $0 } }
        set { if let newValue, store[newValue] != nil { strip.activeID = newValue } }
    }

    /// 和别的模型共用一条标签条（终端窗口：SSH 标签与本机标签混排）。只能在还没有标签时调用。
    func share(_ strip: TerminalTabStrip) {
        precondition(store.isEmpty, "share(_:) 要在开标签之前调用")
        self.strip = strip
    }

    // MARK: 钩子（`@ObservationIgnored`：接线不是状态）

    /// 窗格被关掉（不是换窗口）：`remaining` 是剩下的全部窗格。
    @ObservationIgnored var onPaneRemoved: ((_ removed: UPaneTab<Payload>, _ remaining: [UPaneTab<Payload>]) -> Void)?
    /// 分屏时新窗格里放什么。nil = 不分（例如 Code 标签页旁边不开）。参数是分屏起点那个窗格。
    @ObservationIgnored var makePaneForSplit: ((_ origin: UPaneTab<Payload>?) -> UPaneTab<Payload>?)?
    /// **别的窗口**的标签拖到本窗口某个窗格的边上：标签 id、目标窗格所在组、投放区。返回 true = 接住了。
    /// 本窗口自己的标签拖过来由模型自己并进去（`mergeTab`），不走它。
    @ObservationIgnored var onTabDroppedOnPane: ((_ tabID: UUID, _ groupID: UUID, _ zone: UPaneGroups.PaneDropZone) -> Bool)?
    init() {}

    // MARK: 查询

    var activeTab: Tab? { strip.activeID.flatMap { store[$0] } }
    /// 当前标签的活动窗格。
    var activePane: UPaneTab<Payload>? { activeTab?.groups.activeTab }
    /// 全部窗格：标签按顺序，标签里按分屏树（左 / 上在前）。
    var panes: [UPaneTab<Payload>] { tabs.flatMap(\.groups.allTabs) }
    var isEmpty: Bool { store.isEmpty }
    var paneCount: Int { store.values.reduce(0) { $0 + $1.groups.allTabs.count } }

    func pane(_ id: UUID) -> UPaneTab<Payload>? {
        for tab in tabs { if let hit = tab.groups.tab(id) { return hit } }
        return nil
    }

    /// 窗格所在的标签与组。
    func locate(_ paneID: UUID) -> (tab: Tab, groupID: UUID)? {
        for tab in tabs { if let at = tab.groups.locateTab(paneID) { return (tab, at.groupID) } }
        return nil
    }

    func tab(_ id: UUID) -> Tab? { store[id] }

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
        store[tab.id] = tab
        strip.insert(tab.id, after: after ?? strip.activeID)
        strip.activeID = tab.id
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
        guard store[tabID] != nil, strip.activeID != tabID else { return }
        strip.activeID = tabID
    }

    /// 切到窗格所在的标签，并让它成为那棵树里的活动窗格。
    func activatePane(_ paneID: UUID) {
        guard let at = locate(paneID) else { return }
        at.tab.groups.focusGroup(at.groupID)
        activateTab(at.tab.id)
    }

    /// 第 `index` 个标签（⌘1…⌘8，数整条标签条）；越界时什么都不做。
    func activateTab(at index: Int) { strip.activate(at: index) }

    /// ⌘9：最后一个标签。
    func activateLastTab() { strip.activateLast() }

    /// ⇧⌘] / ⇧⌘[：相邻标签，首尾相接。
    func activateAdjacentTab(offset: Int) { strip.activateAdjacent(offset: offset) }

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
        guard store[tabID] != nil else { return }
        strip.move(tabID, to: slot)
        strip.activeID = tabID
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
        guard !moving.isEmpty else { return false }
        store[tabID] = nil
        strip.remove(tabID)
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
        let ids = Array(store.keys)
        store = [:]
        for id in ids { strip.remove(id) }
    }

    // MARK: 换窗口（拖到别的窗口、拖出成新窗口）

    /// 整个模型换到另一条标签条上（终端窗口之间搬一整台配对的 Mac）：本模型的标签从旧条上摘下、按原来的先后放到新条的
    /// `slot`，切到原来的当前标签（没有就第一个）。窗格不动、不调 `onPaneRemoved`。
    func moveAll(to newStrip: TerminalTabStrip, at slot: UPaneReorderSlot) {
        guard newStrip !== strip else { return }
        let ids = tabs.map(\.id)
        let active = activeTabID
        for id in ids { strip.remove(id) }
        strip = newStrip
        for id in ids {
            newStrip.append(id)
            newStrip.move(id, to: slot)
        }
        if let first = active ?? ids.first { newStrip.activeID = first }
    }

    /// 把整个标签摘出来交给别的窗口：窗格不关，不调 `onPaneRemoved`。
    func detachTab(_ tabID: UUID) -> Tab? {
        guard let tab = store.removeValue(forKey: tabID) else { return nil }
        strip.remove(tabID)
        return tab
    }

    /// 收下别的窗口摘来的标签，放到落位并切过去。钩子换成本模型的。
    func adoptTab(_ tab: Tab, at slot: UPaneReorderSlot = .end) {
        guard store[tab.id] == nil else { return }
        wire(tab)
        store[tab.id] = tab
        strip.insert(tab.id, after: nil)
        moveTab(tab.id, to: slot)
    }

    /// 接回 / 恢复的标签排到标签条最后，不切过去（`restore`、`adoptHeldSessions`）。
    fileprivate func append(_ tab: Tab) {
        store[tab.id] = tab
        strip.append(tab.id)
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
        guard let tab = store[tabID], tab.groups.isEmpty else { return }
        store[tabID] = nil
        // 关掉当前标签：标签条切到它右边那个（没有就左边，哪个模型的都行），同浏览器。
        strip.remove(tabID)
    }
}

/// 一个窗口的标签条：标签的先后与当前标签，只有 id。终端窗口里 SSH 与本机两个 `TerminalTabsModel` 共用一条，
/// 两种标签混排、⌘1…⌘9 数整条、关掉当前标签切到右边那个不管是谁的。
@MainActor
@Observable
final class TerminalTabStrip {
    private(set) var order: [UUID] = []
    /// 当前标签。有标签时总指着其中一个。
    var activeID: UUID?

    init() {}

    /// 插在 `anchor` 后面；`anchor` 不在条上时排最后。
    func insert(_ id: UUID, after anchor: UUID?) {
        guard !order.contains(id) else { return }
        let index = anchor.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? order.count
        order.insert(id, at: index)
        if activeID == nil { activeID = id }
    }

    func append(_ id: UUID) { insert(id, after: nil) }

    /// 去掉一个标签。它是当前的就切到它右边那个（没有就左边）。
    func remove(_ id: UUID) {
        guard let index = order.firstIndex(of: id) else { return }
        order.remove(at: index)
        if activeID == id || activeID.map({ !order.contains($0) }) ?? true {
            activeID = order.isEmpty ? nil : order[min(index, order.count - 1)]
        }
    }

    func move(_ id: UUID, to slot: UPaneReorderSlot) {
        guard let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        switch slot {
        case .before(let target):
            order.insert(id, at: order.firstIndex(of: target) ?? order.count)
        case .end:
            order.append(id)
        }
    }

    /// 按 `rank` 排（数小的在前）：有名次的标签在它们原来占的那几个位置之间换，没有名次的（nil）原地不动。
    func arrange(by rank: (UUID) -> Int?) {
        let keyed = order.map { (id: $0, rank: rank($0)) }
        var ranked = keyed.filter { $0.rank != nil }.enumerated()
            .sorted { $0.element.rank! == $1.element.rank! ? $0.offset < $1.offset : $0.element.rank! < $1.element.rank! }
            .map(\.element.id).makeIterator()
        let arranged = keyed.map { $0.rank == nil ? $0.id : ranked.next()! }
        if arranged != order { order = arranged }
    }

    func activate(at index: Int) {
        guard order.indices.contains(index) else { return }
        activeID = order[index]
    }

    func activateLast() {
        if let last = order.last { activeID = last }
    }

    func activateAdjacent(offset: Int) {
        guard !order.isEmpty, let current = activeID, let index = order.firstIndex(of: current) else { return }
        activeID = order[((index + offset) % order.count + order.count) % order.count]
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
            append(tab)
            restored.append(contentsOf: tab.groups.allTabs.map(\.id))
            if index == snapshot.activeTab { activeID = tab.id }
        }
        if let activeID { strip.activeID = activeID }
        return restored
    }
}
