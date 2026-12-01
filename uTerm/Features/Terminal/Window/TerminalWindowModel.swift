import AppKit
import Foundation
import UPaneGroups
import UPaneTree

/// 一个终端窗口：SSH 标签（`WorkspaceModel`）、本机标签（`LocalShellWindowModel`）和配对的 Mac 的标签
///（`RemoteMacWindowModel`，一台 Mac 一个）混排在同一条标签条上（`TerminalTabStrip`，同浏览器）。各边各管各的会话、
/// Code 标签页、文件标签和保持进程里的布局；这里只管跨几边的事：标签是谁的、⌘W / 分屏落到哪边、注册表的窗口级入口、
/// 整条标签条的先后跟着布局存取。
///
/// 一个标签里只能分出同一种窗格（SSH、本机、某台 Mac 不能分在同一个标签里）：各边的会话、文件读写走不同的路。
/// 配对的 Mac 的终端不进本机的会话注册表、不进保持进程（跨重启不接回），关它的标签只断开接入。
@MainActor
@Observable
final class TerminalWindowModel {
    enum Kind: Equatable {
        case ssh, local
        /// 配对的 Mac（`RemoteMacDirectory.Mac.id`）。
        case remote(String)
    }

    let ssh: WorkspaceModel
    let local: LocalShellWindowModel
    var strip: TerminalTabStrip { ssh.terminalTabs.strip }
    /// 窗口里的配对的 Mac，按加进来的先后。
    private(set) var remotes: [(macID: String, model: RemoteMacWindowModel)] = []
    /// 一台 Mac 不在这个窗口里了（标签都关了、窗口关了）：放掉它的连接。
    @ObservationIgnored var onRemoteDropped: ((String) -> Void)?

    /// 本窗口（视图挂进窗口时交进来）：别的窗口切到这里的 Code 标签页时带到前台。
    @ObservationIgnored weak var hostWindow: NSWindow? {
        didSet { ssh.hostWindow = hostWindow }
    }
    /// 窗口出现到第一批标签开好之前送进来的主机（`TerminalWindowRouter`）。先开的话，窗口会以为自己已经有标签、
    /// 不再开它本来要开的那一个。nil = 已经开好，直接开。
    @ObservationIgnored private var queuedRequests: [TerminalWindowRouter.Request]? = []
    /// 接回会话时见过的最新一份「整条标签条的先后」（`HeldSessionLayout.windowOrder`）。
    @ObservationIgnored private var heldWindowOrder: (revision: Double, order: [UUID])?

    /// 两个参数至多给一个（界面画廊注入现成的模型）：另一个跟它共用标签条。
    init(ssh: WorkspaceModel? = nil, local: LocalShellWindowModel? = nil) {
        precondition(ssh == nil || local == nil, "只能注入一边，另一边要跟它共用标签条")
        if let ssh {
            self.ssh = ssh
            self.local = LocalShellWindowModel(tabStrip: ssh.terminalTabs.strip)
        } else if let local {
            self.local = local
            self.ssh = WorkspaceModel(tabStrip: local.tabs.strip)
        } else {
            let ssh = WorkspaceModel()
            self.ssh = ssh
            self.local = LocalShellWindowModel(tabStrip: ssh.terminalTabs.strip)
        }
        self.ssh.onHeldSessionsAdopted = { [weak self] in self?.noteAdopted($0) }
        self.local.onHeldSessionsAdopted = { [weak self] in self?.noteAdopted($0) }
        let order: @MainActor () -> [UUID]? = { [weak self] in self?.layoutOrder() }
        self.ssh.setHeldWindowOrder(order)
        self.local.setHeldWindowOrder(order)
    }

    // MARK: 查询

    func kind(of tabID: UUID) -> Kind? {
        if ssh.terminalTabs.tab(tabID) != nil { return .ssh }
        if local.tabs.tab(tabID) != nil { return .local }
        if let remote = remotes.first(where: { $0.model.tabs.tab(tabID) != nil }) { return .remote(remote.macID) }
        return nil
    }

    func remote(_ macID: String) -> RemoteMacWindowModel? { remotes.first { $0.macID == macID }?.model }

    /// 当前标签是某台 Mac 的时，那台 Mac 的标签。
    var activeRemote: (macID: String, model: RemoteMacWindowModel)? {
        guard case .remote(let macID) = activeKind, let model = remote(macID) else { return nil }
        return (macID, model)
    }

    /// 当前标签是哪种。没有标签为 nil。
    var activeKind: Kind? { strip.activeID.flatMap(kind(of:)) }
    var isEmpty: Bool { strip.order.isEmpty }
    var paneCount: Int {
        ssh.terminalTabs.paneCount + local.tabs.paneCount + remotes.reduce(0) { $0 + $1.model.tabs.paneCount }
    }
    /// 关窗口前要问的那些终端会话（含 Code 标签页里跑着的）。配对的 Mac 上的不算：关了只断开，那边照常运行。
    var sessions: [TerminalSession] { ssh.terminalSessions + local.panes.map(\.session) }

    /// 前台的终端会话 id（注册表的「哪个会话在前台」）。
    var focusedSessionID: UUID? {
        switch activeKind {
        case .ssh: ssh.focusedTerminalSessionID
        case .local: local.focusedSessionID
        case .remote, nil: nil
        }
    }

    // MARK: 第一批标签

    /// 第一批标签还没开好时记下这个标签、返回 true；已经开好返回 false，调用方直接开。
    func queueUntilReady(_ request: TerminalWindowRouter.Request) -> Bool {
        guard queuedRequests != nil else { return false }
        queuedRequests?.append(request)
        return true
    }

    /// 第一批标签开好了：返回等着的那些，之后送来的直接开。
    func markReady() -> [TerminalWindowRouter.Request] {
        defer { queuedRequests = nil }
        return queuedRequests ?? []
    }

    // MARK: 操作

    /// 标签条上的 ×：关一整个标签（分了屏的、有程序在跑的先问）。
    func requestCloseTab(_ tabID: UUID, window: NSWindow? = NSApp.keyWindow) {
        switch kind(of: tabID) {
        case .ssh: ssh.requestCloseWindowTab(tabID, window: window)
        case .local: local.requestCloseTab(tabID, window: window)
        case .remote(let macID): remote(macID)?.closeTab(tabID)
        case nil: break
        }
    }

    /// ⌘W：前台是 Code 标签页、右边显示着它里面的会话时只结束那个会话；否则整个窗口只剩一个窗格时关窗口，
    /// 再否则关当前窗格（分了屏的关掉这一格，标签里最后一格关掉标签跟着没了）。
    func handleCloseShortcut(window: NSWindow? = NSApp.keyWindow, closeWindow: @escaping () -> Void) {
        let last = paneCount <= 1
        switch activeKind {
        case .ssh:
            ssh.handleTerminalWindowCloseShortcut(window: window) { [ssh] in
                if last { closeWindow() } else { ssh.requestCloseActiveTerminalTab() }
            }
        case .local:
            local.handleCloseShortcut(window: window) { [local] in
                if last {
                    closeWindow()
                } else if let pane = local.active {
                    local.requestClose(pane.id, window: window)
                }
            }
        case .remote(let macID):
            guard let remote = remote(macID) else { return closeWindow() }
            // 前台是 Code 标签页、右边显示着它里面的会话：只结束那个会话。
            if let window, TerminalCloseGuard.endDisplayedSession(of: remote.active?.codeTab, window: window,
                                                                  session: { ($0 as? RemoteTerminalPane)?.session }) {
                return
            }
            if last {
                closeWindow()
            } else if let pane = remote.active {
                remote.close(pane.id)
            }
        case nil:
            closeWindow()
        }
    }

    /// ⌘D / ⇧⌘D：在当前窗格旁边分出一格，同一种（同一台主机 / 本机同一个目录 / 同一台 Mac 上新开一个终端）。
    func splitActivePane(direction: SplitDirection) {
        switch activeKind {
        case .ssh: ssh.splitActivePane(direction: direction)
        case .local: local.splitActivePane(direction: direction)
        case .remote(let macID):
            guard let remote = remote(macID) else { return }
            remote.newShell.split(remote, direction: direction)
        case nil: break
        }
    }

    // MARK: 配对的 Mac

    /// 把一台配对的 Mac 加进这个窗口（已经在就返回原来的）：先放一枚占位标签（连接中、配对、没有终端），连上之后由
    /// `RemoteMacFollower` 接管它的全部终端、顶替占位标签。`activate` 为 true 时切到它的标签。
    @discardableResult
    func addRemote(macID: String, client: RemoteMacClient, activate: Bool = true,
                   startTerminal: (@MainActor (RemoteTerminalPane) -> Void)? = nil) -> RemoteMacWindowModel {
        if let existing = remote(macID) {
            if activate, let first = existing.tabs.tabs.first, activeRemote?.macID != macID { strip.activeID = first.id }
            return existing
        }
        let model = startTerminal.map { RemoteMacWindowModel(client: client, tabStrip: strip, startTerminal: $0) }
            ?? RemoteMacWindowModel(client: client, tabStrip: strip)
        remotes.append((macID, model))
        model.showStatusTab(activate: activate)
        return model
    }

    /// 标签都关掉了的 Mac 从窗口里拿掉、放掉连接（标签条变了时调）。
    func pruneRemotes() {
        for entry in remotes where entry.model.tabs.isEmpty { dropRemote(entry.macID) }
    }

    private func dropRemote(_ macID: String) {
        guard let index = remotes.firstIndex(where: { $0.macID == macID }) else { return }
        let entry = remotes.remove(at: index)
        entry.model.disposeAll()
        onRemoteDropped?(macID)
    }

    /// 按会话 id 关掉（手机远控「同时关闭 Mac 上的终端」）。
    @discardableResult
    func closeSession(_ id: UUID) -> Bool {
        ssh.closeTerminal(paneID: id) || local.close(id)
    }

    /// 按会话 id 切到前台（点系统通知）。
    @discardableResult
    func revealSession(_ id: UUID) -> Bool {
        ssh.revealTerminal(paneID: id) || local.reveal(id)
    }

    func dispose(registry: TerminalSessionRegistry?, windowID: UUID?) {
        ssh.dispose()
        local.disposeAll()
        for macID in remotes.map(\.macID) { dropRemote(macID) }
        if let registry, let windowID { registry.forgetWindow(windowID) }
    }

    // MARK: 注册表

    /// 两边都接进跨窗口注册表，再把窗口级的入口（关、切、排序、Code 标签页）换成两边合起来的。
    func attach(registry: TerminalSessionRegistry, windowID: UUID) {
        ssh.attachSessionRegistry(registry, windowID: windowID, windowKind: TerminalWindowKind.terminal)
        let local = self.local
        local.attach(TerminalSessionRegistrar(
            registry: registry, windowID: windowID, windowKind: TerminalWindowKind.terminal,
            customTitle: { [weak local] paneID in local?.pane(paneID)?.defaultTitle }))
        registry.setCloser(forWindow: windowID) { [weak self] id in self?.closeSession(id) ?? false }
        registry.setRevealer(forWindow: windowID) { [weak self] id in self?.revealSession(id) ?? false }
        registry.setTabOrder(forWindow: windowID) { [weak self] in self?.sessionOrder() ?? [] }
        registry.setArranger(forWindow: windowID) { [weak self] order in self?.arrange(sessionOrder: order) }
        registry.setCodeTabs(forWindow: windowID) { [weak self] in self?.remoteCodeTabs() ?? [] }
        registry.setCodeTabFocuser(forWindow: windowID) { [weak self] host, directory in
            guard let self else { return nil }
            let id = host == LocalShellIdentity.serverID
                ? self.local.focusCodeTab(directory: directory)
                : self.ssh.focusCodeTab(host: host, directory: directory)
            if id != nil { self.hostWindow?.bringToFront() }
            return id
        }
        syncFocus()
    }

    /// 前台会话报给注册表。两边各自只在当前标签是自己的时候报。
    func syncFocus() {
        ssh.syncFocusedTerminalSession()
        local.syncFocus()
    }

    // MARK: 先后

    /// 一个标签里的窗格按两边各自的认法取 id（`nil` 的不算）。
    private func ids(inTab tabID: UUID, ssh sshID: (TerminalTab) -> UUID?,
                     local localID: (UPaneTab<LocalShellPane>) -> UUID?) -> [UUID] {
        if let tab = ssh.terminalTabs.tab(tabID) { return tab.groups.allTabs.compactMap(sshID) }
        if let tab = local.tabs.tab(tabID) { return tab.groups.allTabs.compactMap(localID) }
        return []
    }

    /// 手机远控排标签用的会话先后：整条标签条，标签里按分屏树。
    func sessionOrder() -> [UUID] {
        strip.order.flatMap { ids(inTab: $0, ssh: WorkspaceModel.heldSessionID, local: LocalShellWindowModel.heldSessionID) }
    }

    /// 写进保持进程布局的窗格先后（会话 + Code 标签页），两边混在一起。
    func layoutPaneOrder() -> [UUID] {
        strip.order.flatMap { ids(inTab: $0, ssh: WorkspaceModel.layoutTabID, local: LocalShellWindowModel.layoutTabID) }
    }

    /// 整条标签条的先后：每个标签记它第一个进布局的窗格（`HeldSessionLayout.windowOrder`）。
    func layoutOrder() -> [UUID] {
        strip.order.compactMap {
            ids(inTab: $0, ssh: WorkspaceModel.layoutTabID, local: LocalShellWindowModel.layoutTabID).first
        }
    }

    /// 照会话先后排标签（手机远控上亲手排过）：每个标签按它里面最靠前的那个会话排，排不上的原地不动。
    func arrange(sessionOrder order: [UUID]) {
        rearrange(by: order) { ids(inTab: $0, ssh: WorkspaceModel.heldSessionID, local: LocalShellWindowModel.heldSessionID) }
    }

    private func rearrange(by order: [UUID], ids: (UUID) -> [UUID]) {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let active = strip.activeID
        strip.arrange { tabID in ids(tabID).compactMap { rank[$0] }.min() }
        strip.activeID = active
    }

    /// 两边接回会话后，按布局里记着的整条标签条的先后把 SSH 与本机标签排回去（取见过的最新一份）。
    private func noteAdopted(_ layout: HeldSessionLayout?) {
        if let layout, let order = layout.windowOrder, layout.revision >= heldWindowOrder?.revision ?? -.infinity {
            heldWindowOrder = (layout.revision, order)
        }
        guard let order = heldWindowOrder?.order else { return }
        rearrange(by: order) { ids(inTab: $0, ssh: WorkspaceModel.layoutTabID, local: LocalShellWindowModel.layoutTabID) }
    }

    // MARK: Code 标签页

    /// 手机远控镜像的 Code 标签页：两边的都算，「排在它前面的会话」按整条标签条数。
    func remoteCodeTabs() -> [TerminalSessionRegistry.CodeTabPublication] {
        let published = ssh.remoteCodeTabs() + local.remoteCodeTabs()
        guard !published.isEmpty else { return [] }
        let codeIDs = Set(published.map(\.info.id))
        let order = layoutPaneOrder()
        return order.compactMap { id in
            guard let tab = published.first(where: { $0.info.id == id }) else { return nil }
            let preceding = order.prefix { $0 != id }.filter { !codeIDs.contains($0) }
            return .init(info: tab.info, precedingSessions: preceding)
        }
    }
}

// MARK: 换窗口

extension TerminalWindowModel {
    /// 把一整个标签交给 `target` 窗口，放在 `slot`（拖到别的窗口的标签条上、拖出成新窗口、「移到新窗口」）。
    /// 会话不断：交给同一种的那一边（SSH 交 SSH，本机交本机）。同一个窗口只挪位置。返回动没动。
    ///
    /// 配对的 Mac 的标签整台一起搬（这台 Mac 的标签都过去，连同跟着它走的接管状态、连接）：一台 Mac 在终端窗口里至多一处，
    /// 同一条连接上同一个会话不能接两次，新开的终端也只有一个落点。`target` 里已经有这台 Mac 时不搬。
    @discardableResult
    func moveTab(_ tabID: UUID, to target: TerminalWindowModel, at slot: UPaneReorderSlot) -> Bool {
        if target === self {
            guard strip.order.contains(tabID) else { return false }
            strip.move(tabID, to: slot)
            strip.activeID = tabID
            return true
        }
        switch kind(of: tabID) {
        case .ssh: return ssh.handOver(tabID, to: target.ssh, at: slot)
        case .local: return local.handOver(tabID, to: target.local, at: slot)
        case .remote(let macID):
            guard target.remote(macID) == nil, let index = remotes.firstIndex(where: { $0.macID == macID }) else {
                return false
            }
            let entry = remotes.remove(at: index)
            entry.model.tabs.moveAll(to: target.strip, at: slot)
            target.remotes.append(entry)
            return true
        case nil: return false
        }
    }

    /// 把 `source` 窗口的一个标签并进本窗口某一格的旁边（拖到窗格的边上 = 合成分屏）。只能并进同一种的标签里
    ///（SSH 的格子旁边不能放本机 shell）。返回接没接住。
    @discardableResult
    func mergeTab(_ tabID: UUID, from source: TerminalWindowModel, intoGroup groupID: UUID,
                  zone: UPaneGroups.PaneDropZone) -> Bool {
        let remoteTarget = remotes.first { $0.model.tabs.tab(containingGroup: groupID) != nil }
        let targetKind: Kind? = ssh.terminalTabs.tab(containingGroup: groupID) != nil ? .ssh
            : local.tabs.tab(containingGroup: groupID) != nil ? .local
            : remoteTarget.map { .remote($0.macID) }
        guard let targetKind, source.kind(of: tabID) == targetKind,
              source.moveTab(tabID, to: self, at: .end) else { return false }
        switch targetKind {
        case .ssh: return ssh.terminalTabs.mergeTab(tabID, intoGroup: groupID, zone: zone)
        case .local: return local.tabs.mergeTab(tabID, intoGroup: groupID, zone: zone)
        // 同一台 Mac 在两个窗口里不会同时有：搬不过来（`moveTab` 已经拒了），走不到这里。
        case .remote: return remoteTarget?.model.tabs.mergeTab(tabID, intoGroup: groupID, zone: zone) ?? false
        }
    }

    /// 别的窗口的标签拖到本窗口的窗格上：交给 `TerminalTabHub` 找来源、并进来。
    func acceptsTabsDroppedOnPanes(via hub: TerminalTabHub) {
        let handler: (UUID, UUID, UPaneGroups.PaneDropZone) -> Bool = { [weak self, weak hub] tabID, groupID, zone in
            guard let self, let hub, let source = hub.window(containing: tabID) else { return false }
            return self.mergeTab(tabID, from: source, intoGroup: groupID, zone: zone)
        }
        ssh.terminalTabs.onTabDroppedOnPane = handler
        local.tabs.onTabDroppedOnPane = handler
    }
}
