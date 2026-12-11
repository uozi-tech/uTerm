import Foundation
import UPaneGroups

/// 终端区里由终端打开的文件格（程序请求预览、⌘ 点路径）各归开它的那个会话，不跨会话。
///
/// - 普通终端：顶替、复用只认同一个会话开的那一格；分屏里两个终端各开各的，不互相顶掉。
/// - Code 标签页：好几个会话共用一个窗口标签、右边只显示其中一个。显示的会话换了（`show`），别的会话开的文件格收起来
///  （从分屏树里摘下，文档不放、不存），换回那个会话时放回 Code 标签页右边。会话移到新标签页时它的文件格跟过去
///  （`follow`），会话结束、Code 标签页关掉时收着的交给调用方放掉。
///
/// 没登记归属的文件格（从预览区拖进来的、换窗口交过来以前就开着的）不收起。会话 id 是终端会话的 id
/// （SSH 是 `PaneModel.id`，本机是 `LocalShellPane.id`；Code 标签页里跑着的会话同 `CodeTabModel.Run.id`）。
@MainActor
final class TerminalFilePaneOwners<Payload> {
    /// 窗格的载荷是哪条终端会话（不是终端的为 nil）。用来认 Code 标签页旁边分屏开着的普通终端：它开的文件格不收。
    private let sessionOf: (Payload) -> UUID?
    /// 文件格（`UPaneTab.id`）→ 开它的会话。
    private var owners: [UUID: UUID] = [:]
    /// 收起来的文件格：Code 标签页（窗格 id）→ 会话 → 从左到右。
    private var parked: [UUID: [UUID: [UPaneTab<Payload>]]] = [:]

    init(sessionOf: @escaping (Payload) -> UUID?) {
        self.sessionOf = sessionOf
    }

    // MARK: 归属

    func record(_ paneID: UUID, owner: UUID) { owners[paneID] = owner }

    func owner(of paneID: UUID) -> UUID? { owners[paneID] }

    /// 文件格关掉了。
    func forget(_ paneID: UUID) { owners[paneID] = nil }

    /// `anchor` 那一格所在的标签里，`owner` 开着的文件格（看得见的）。
    func visiblePanes(ownedBy owner: UUID, besides anchor: UUID,
                      in tabs: TerminalTabsModel<Payload>) -> [UPaneTab<Payload>] {
        guard let at = tabs.locate(anchor) else { return [] }
        return at.tab.groups.allTabs.filter { owners[$0.id] == owner }
    }

    /// 收着的文件格，全部（判断文档还有没有别处引用时算上它们）。
    var parkedPanes: [UPaneTab<Payload>] { parked.values.flatMap { $0.values.flatMap { $0 } } }

    /// `owner` 收着的文件格（右边没在显示它时它又要开同一个文件：重读收着的那一格，不另开）。
    func parkedPanes(ownedBy owner: UUID) -> [UPaneTab<Payload>] {
        parked.values.flatMap { $0[owner] ?? [] }
    }

    // MARK: Code 标签页

    /// Code 标签页 `codePane` 右边显示的会话换成了 `shown`（nil = 不是哪个会话：记录、起始页、空着）。
    /// 同一个标签里其余会话开的文件格收起来，`shown` 收着的放回 Code 标签页右边；焦点留在原来那一格。
    /// `isAlive`：会话还在不在 Code 标签页里（跑着的会话、控制台）。收着的、属于已经不在了的会话的文件格交还调用方
    /// 放掉文档。
    @discardableResult
    func show(_ shown: UUID?, isAlive: (UUID) -> Bool, codePane: UUID,
              in tabs: TerminalTabsModel<Payload>) -> [UPaneTab<Payload>] {
        guard let at = tabs.locate(codePane) else { return [] }
        let groups = at.tab.groups
        let focused = groups.activeGroupID
        let sessionsHere = Set(groups.allTabs.compactMap { sessionOf($0.payload) })
        var stash = parked[codePane] ?? [:]

        for pane in groups.allTabs where pane.id != codePane {
            // 旁边分屏的普通终端开的不收：它一直在那儿显示着。
            guard let owner = owners[pane.id], owner != shown, !sessionsHere.contains(owner),
                  let detached = groups.detachTab(pane.id) else { continue }
            stash[owner, default: []].append(detached)
        }

        var released: [UPaneTab<Payload>] = []
        for (owner, panes) in stash where owner != shown && !isAlive(owner) {
            stash[owner] = nil
            released += panes
        }
        released.forEach { owners[$0.id] = nil }

        if let shown, let back = stash.removeValue(forKey: shown) {
            insert(back, besides: codePane, in: groups)
        }
        parked[codePane] = stash.isEmpty ? nil : stash
        if let focused, groups.groups[focused] != nil { groups.focusGroup(focused) }
        return released
    }

    /// 会话从 Code 标签页 `codePane` 移成了自己的标签 `sessionPane`：它开的文件格（显示着的、收着的）跟过去，排在它右边。
    func follow(_ session: UUID, from codePane: UUID, to sessionPane: UUID, in tabs: TerminalTabsModel<Payload>) {
        guard let target = tabs.locate(sessionPane) else { return }
        var moving: [UPaneTab<Payload>] = []
        if let at = tabs.locate(codePane) {
            for pane in at.tab.groups.allTabs where owners[pane.id] == session {
                if let detached = at.tab.groups.detachTab(pane.id) { moving.append(detached) }
            }
        }
        moving += parked[codePane]?.removeValue(forKey: session) ?? []
        if parked[codePane]?.isEmpty == true { parked[codePane] = nil }
        insert(moving, besides: sessionPane, in: target.tab.groups)
        target.tab.groups.focusGroup(target.groupID)
    }

    /// Code 标签页关掉了：收着的文件格交还调用方放掉文档。
    func closeCodeTab(_ codePane: UUID) -> [UPaneTab<Payload>] {
        let panes = (parked.removeValue(forKey: codePane) ?? [:]).values.flatMap { $0 }
        panes.forEach { owners[$0.id] = nil }
        return panes
    }

    // MARK: 换窗口

    /// 这些窗格整个标签交给了别的窗口：归属与 Code 标签页收着的文件格一起交过去。返回交过去的收着的文件格
    ///（调用方把它们的文档也交过去）。
    @discardableResult
    func handOver(_ paneIDs: [UUID], to target: TerminalFilePaneOwners<Payload>) -> [UPaneTab<Payload>] {
        var moved: [UPaneTab<Payload>] = []
        for id in paneIDs {
            if let owner = owners.removeValue(forKey: id) { target.owners[id] = owner }
            guard let stash = parked.removeValue(forKey: id) else { continue }
            target.parked[id] = stash
            for pane in stash.values.flatMap({ $0 }) {
                if let owner = owners.removeValue(forKey: pane.id) { target.owners[pane.id] = owner }
                moved.append(pane)
            }
        }
        return moved
    }

    // MARK: 内部

    /// 依次排在 `anchor` 那一格右边：第一格贴着它，后面的贴着前一格。
    private func insert(_ panes: [UPaneTab<Payload>], besides anchor: UUID, in groups: UPaneGroupsModel<Payload>) {
        guard var groupID = groups.locateTab(anchor)?.groupID else { return }
        for pane in panes {
            groups.insertTab(pane, toGroup: groupID, zone: .trailing)
            if let at = groups.locateTab(pane.id) { groupID = at.groupID }
        }
    }
}
