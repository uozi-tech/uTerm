import AgentKit
import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

/// 终端窗口内容区两态：纯终端窗格 ⇄ Agent 自然语言。编码工具的历史会话在每台主机的 Code 窗口里（`CodeWindowView`），不是一档模式。
enum TerminalWindowContentMode: Hashable, CaseIterable { case terminal, agent }

/// 终端窗口：SSH 标签、本机 shell 标签与配对的 Mac 的标签混在一条标签条上（`TerminalWindowModel`，同浏览器），
/// 标签条在标题栏里，每个标签里可以分屏。「在终端中打开」把主机作为新标签送进最近活跃的终端窗口（`TerminalWindowRouter`），
/// 新开本机终端、打开配对的 Mac 同理（`LocalShellWindowRouter`、`RemoteMacTabRouter`），没有窗口才新开。
///
/// 标题栏右端的端口转发、Agent 跟着当前标签的主机走，当前是本机标签时不出；状态栏只在 SSH 标签时有。
/// Agent 模式只对 SSH 标签：切到本机标签时内容区照常显示终端。
final class TerminalWindowPage: WindowPage {
    @MainActor @Observable
    final class State {
        var mode: TerminalWindowContentMode = .terminal
        /// 最近一次活动 SSH 标签连的主机。前台不是 SSH 标签时 Agent、⌘T 之外的地方回落到它。
        var lastServerID: UUID?
    }

    /// SSH 那一边的标签连的：已保存的主机，或 Provider 的目标（只有终端，没有端口转发、Agent、状态栏）。
    private enum AreaHost {
        case server(ServerProfile)
        case provider(TerminalArea.Host)
    }

    private enum Shown: Equatable { case local, remote(String), ssh, agent, missing, empty }

    private let windowID: TerminalWindowID?
    private let model: TerminalWindowModel
    private let services: WindowServices
    private let isCatalog: Bool
    private let state = State()
    private let profiles: ModelQuery<ServerProfile>
    private let panes: TerminalPaneContext
    private let palette = CommandPaletteModel()
    private let openWindow = AppWindowOpener()
    /// 第一次切到 Agent 时才接：它一接上就去各服务拉模型列表。
    private lazy var agent = AgentPanelLink(model: workspace.assistantModel, context: services.context, store: services.store, serverContext: { [weak self] in
        self?.currentServer.map { String(localized: "主机：\($0.name)（\($0.displayEndpoint)）", comment: "附给 Agent 的上下文：当前主机名与地址") } ?? ""
    }, serverName: { [weak self] in self?.currentServer?.displayEndpoint ?? "" })
    private var followers: RemoteMacFollowers?
    private var didOpen: Bool

    private var workspace: WorkspaceModel { model.ssh }
    private var isStandaloneCLI: Bool { windowID?.isTransientCLIWindow == true }

    init(windowID: TerminalWindowID?, model: TerminalWindowModel, services: WindowServices, isCatalog: Bool, mode: TerminalWindowContentMode) {
        self.windowID = windowID
        self.model = model
        self.services = services
        self.isCatalog = isCatalog
        didOpen = isCatalog
        state.mode = mode
        profiles = ModelQuery(services.context)
        panes = TerminalPaneContext(context: services.context, profiles: profiles, providers: services.providers, store: services.store)
        super.init()
        let content = PageSlot()
        layOut(titleBar: titleBar(), content: content, footer: StatusBarView(workspace: workspace, profiles: profiles))
        observe(distinct: { [weak self] in self?.shown ?? .empty }, apply: { [weak self] in content.show(self?.view($0)) })
        fill(with: CommandPaletteLayer(model: palette) { [weak self] in self?.commandItems() ?? [] })
        connect()
    }

    // MARK: - 当前是谁

    /// 当前 SSH 标签连的 → 最近一次的那台 → 窗口第一次开的那台。都被删了为 nil。
    private var currentHost: AreaHost? {
        for case let id? in [workspace.focusedTerminalServerID, state.lastServerID, windowID?.serverID] {
            if ProviderHostID.isProviderTarget(id) { return .provider(providerHost(id)) }
            if let profile = panes.profile(id) { return .server(profile) }
        }
        return nil
    }

    private var currentServer: ServerProfile? {
        if case .server(let profile) = currentHost { return profile }
        return nil
    }

    /// 目标的名字：目录里的；账户移除了、目标没了时用开标签时记下的。
    private func providerHost(_ id: UUID) -> TerminalArea.Host {
        let name = services.providers?.row(hostID: id)?.target.name ?? workspace.terminalTabs.panes.first { $0.payload.serverProfileID == id }?.payload.tabTitle
        return TerminalArea.Host(id: id, name: name ?? String(localized: "终端", comment: "终端标签页的默认标题"))
    }

    private var areaHost: TerminalArea.Host? {
        switch currentHost {
        case .server(let server): TerminalArea.Host(id: server.id, name: server.name)
        case .provider(let host): host
        case nil: nil
        }
    }

    /// 当前标签是 SSH 标签时它的主机（标题栏按钮、Agent、状态栏）。
    private var activeServer: ServerProfile? { model.activeKind == .ssh ? currentServer : nil }
    /// 内容区显示着 Agent（只有已保存的主机有）。
    private var showsAgent: Bool { state.mode == .agent && activeServer != nil }
    override var showsFooter: Bool { activeServer != nil }

    // MARK: - 标题栏

    private func titleBar() -> NSView {
        func button(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> WindowIconButton { WindowIconButton(symbol, help, onPress: action) }
        let remote = SlotView()
        let code = button(CodeTabButton.icon, CodeTabButton.title) { [weak self] in self?.openCode() }
        let forwarding = button("arrow.left.arrow.right", String(localized: "端口转发")) { [weak self] in
            if let self, let server = activeServer { openWindow(value: PortForwardWindowID(id: UUID(), serverID: server.id)) }
        }
        // 「Agent」是名字，五种语言都不翻译。
        let agent = button("sparkles", "Agent") { [state] in state.mode = state.mode == .agent ? .terminal : .agent }
        let split = button("rectangle.split.2x1", String(localized: "向右分屏")) { [weak self] in self?.split(.horizontal) }
        observe(distinct: { [model] in model.activeRemote?.0 }, apply: { [model] macID in
            remote.show(macID.flatMap { id in model.remote(id).map { RemoteMacTitleButtons(model: $0, macID: id) } })
        })
        observe { [weak self] in
            guard let self else { return }
            let server = activeServer
            code.isHidden = model.activeKind != .local && server == nil
            for view in [forwarding, agent] { view.isHidden = server == nil }
            forwarding.badgeCount = server.map { services.forwarding.activeCount(forServer: $0.id) } ?? 0
            agent.isSelected = state.mode == .agent
        }
        let directories = LocalDirectories()
        let newTab = NewTabButton.menu(help: String(localized: "新建标签页")) { [weak self] in self?.newTabMenu(directories.items) ?? NSMenu() }
        observe({ LocalShellWindowRouter.shared.openDirectories + LocalShellWorkspaces.shared.recent }, apply: { _ in directories.reload() })
        let strip = model.strip
        return TerminalTabBar(windowID: windowID?.id ?? UUID(), strip: strip, descriptor: { [weak self] id in
            guard let self else { return UPaneTabDescriptor(title: "") }
            return TerminalWindowTabs.descriptor(id, model: model, profiles: profilesByID)
        }, onRequestCloseTab: { [model] in model.requestCloseTab($0) }, onReceiveTab: { [model] in TerminalTabHub.shared.moveTab($0, into: model, at: $1) },
        // 没有落点接住（松在窗口外、桌面上）：拖出成新窗口，同浏览器。
        onDragEnded: { [weak self] tabID, point, accepted in if !accepted { self?.tearOff(tabID, at: point) } },
        newTab: newTab, trailing: UDDialogStack.row([remote, code, forwarding, agent, split], spacing: 4), tabMenu: { [weak self] in self?.tabMenu($0) })
    }

    private var profilesByID: [UUID: ServerProfile] { Dictionary(profiles.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }

    private func tabMenu(_ tabID: UUID) -> NSMenu? {
        let moveOut: (() -> Void)? = model.strip.order.count > 1 ? { [weak self] in self?.tearOff(tabID, at: nil) } : nil
        switch model.kind(of: tabID) {
        case .ssh: return TerminalTabMenu.ssh(model.ssh, tabID, profiles: profilesByID, onMoveToNewWindow: moveOut)
        case .local: return TerminalTabMenu.local(model.local, tabID, onMoveToNewWindow: moveOut)
        case .remote(let macID): return model.remote(macID).flatMap { TerminalTabMenu.remote($0, macID: macID, tabID, onMoveToNewWindow: moveOut) }
        case nil: return nil
        }
    }

    /// 「＋」点一下出的菜单（⌘T 仍是和当前标签同一台机器开新标签）。从上到下：本机终端、最近的工作区、Code；
    /// 主机（多了按分组收进子菜单，见 `TerminalNewTabMenuLayout`）；配对的 Mac。
    private func newTabMenu(_ directories: [String]) -> NSMenu {
        let menu = NSMenu(), local = model.local
        menu.addItem(.run(String(localized: "本机终端"), symbol: "laptopcomputer") { local.addTab() })
        func submenu(_ title: String, _ symbol: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let item = NSMenuItem.run(title, symbol: symbol) {}
            item.submenu = NSMenu()
            item.submenu?.items = items
            return item
        }
        if !directories.isEmpty {
            menu.addItem(submenu(String(localized: "最近的工作区"), "clock", directories.map { directory in
                .run(RemoteLocalWorkspaces.displayPath(directory, home: LocalShellWorkspaces.home)) { local.addTab(directory: directory) }
            }))
        }
        menu.addItem(.run(CodeTabButton.title, symbol: CodeTabButton.icon) { [weak self] in self?.openCode() })
        let layout = TerminalNewTabMenuLayout(hosts: profiles.items.map(TerminalNewTabMenuLayout.Host.init)), byID = profilesByID
        func hosts(_ ids: [UUID]) -> [NSMenuItem] {
            ids.compactMap { byID[$0] }.map { profile in .run(profile.name, symbol: profile.isPinned ? "pin" : "server.rack") { [weak self] in self?.openTab(serverID: profile.id) } }
        }
        if !layout.topLevel.isEmpty || !layout.groups.isEmpty {
            menu.items += [.separator(), .sectionHeader(title: String(localized: "主机"))] + hosts(layout.topLevel)
            menu.items += layout.groups.map { submenu($0.name ?? String(localized: "未分组"), "folder", hosts($0.hostIDs)) }
        }
        let macs = services.remoteMacs?.macs.filter { $0.source == .paired } ?? []
        if !macs.isEmpty {
            menu.items += [.separator(), .sectionHeader(title: String(localized: "配对的 Mac"))]
            menu.items += macs.map { mac in .run(mac.name, symbol: "desktopcomputer") { [weak self] in self?.openRemote(macID: mac.id) } }
        }
        return menu
    }

    // MARK: - 内容

    private var shown: Shown {
        switch model.activeKind {
        case .local: .local
        case .remote(let macID): model.remote(macID) == nil ? .empty : .remote(macID)
        case .ssh: currentHost == nil ? .missing : showsAgent ? .agent : .ssh
        case nil: .empty
        }
    }

    private func view(_ shown: Shown) -> NSView? {
        switch shown {
        case .local: return LocalShellAreaPage(model: model.local, store: services.store)
        case .remote(let macID): return model.remote(macID).map { RemoteMacAreaPage(model: $0, macID: macID, store: services.store) }
        case .ssh: return TerminalAreaPage(workspace: workspace, host: { [weak self] in self?.areaHost }, context: panes)
        case .agent:
            return TerminalAgentPage(model: workspace.assistantModel, input: agent.input, feed: AgentChatFeed(model: workspace.assistantModel), context: services.context,
                                     onOpenSettings: { [openWindow] in openWindow(id: SettingsWindow.id) })
        case .missing: return StatusMessage.view(symbol: "server.rack", title: String(localized: "主机已删除"))
        case .empty: return nil
        }
    }

    // MARK: - 接线

    private func connect() {
        let model = model, workspace = workspace, services = services
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor),
              CloseShortcutMonitor { [weak self] in self?.handleCloseShortcut(window: $0) },
              HeldWindowTrackerProbe(tracker: model.ssh.windowTracker), HeldWindowTrackerProbe(tracker: model.local.windowTracker),
              // 关窗前先存文件标签里改了没存的（自动保存还没到点的那一秒也算），再问还有程序在跑的终端。
              EditorCloseGuardView { [model.ssh.filePreviewModel, model.local.filePreviewModel] }, TerminalCloseGuardView { model.sessions },
              HostWindowProbe { [weak model, windowID] window in
                  model?.hostWindow = window
                  if let window, let windowID { TerminalTabHub.shared.placeIfPending(windowID: windowID.id, window: window) }
              },
              // ⌘1…⌘9、⇧⌘[ / ⇧⌘]、⌃⇥、⇧⌘W：切标签、关整个标签（数整条标签条）。
              TerminalTabShortcutMonitor { shortcut, window in model.perform(shortcut, window: window) }])
        bindTitle { [weak self] in self.map { Self.windowTitle(model, serverName: $0.areaHost?.name, groupName: $0.currentServer?.group) } ?? "" }
        // 登记成「新开本机终端」「在终端中打开」「打开配对的 Mac」的落点：作为新标签送进来。CLI 独立临时窗不参与共享路由。
        if !isStandaloneCLI { addSubview(LocalShellWindowRouterProbe(windowID: windowID?.id, model: model.local, acceptsNewTabs: true)) }
        if let windowID, !isStandaloneCLI {
            addSubview(TerminalWindowRouterProbe(windowID: windowID.id) { [weak self] request in
                guard !model.queueUntilReady(request) else { return }
                self?.openTab(serverID: request.serverID, paneID: request.paneID)
            })
            if !isCatalog { addSubview(RemoteMacTabRouterProbe(windowID: windowID.id, hosts: { [weak model] in model?.remote($0) != nil }) { [weak self] in self?.openRemote(macID: $0) }) }
        }
        // 窗口里的配对的 Mac：各自跟着那台 Mac 走；标签都关了的拿掉、放掉连接。
        followers = RemoteMacFollowers(model: model, in: self)
        observe(changes: { model.strip.order }, apply: { _ in model.pruneRemotes() })
        if !isCatalog, let macs = services.remoteMacs {
            model.onRemoteDropped = { macID in
                macs.releaseClient(macID: macID)
                ClaudeHistoryResumeRouter.shared.unregisterRemote(macID)
            }
        }
        observe(distinct: { workspace.focusedTerminalServerID }, apply: { [state] in if let id = $0 { state.lastServerID = id } })
        observe(changes: { model.focusedSessionID }, apply: { _ in model.syncFocus() })
        // 最后一个标签关掉（点 ×，或手机远控连 Mac 上的一起关）就关窗口，同浏览器。
        // 刚建好还没开标签时也是空的，不算。
        var hadTabs = false
        observe(distinct: { model.isEmpty }, apply: { [isCatalog] isEmpty in
            if isEmpty, hadTabs, !isCatalog { services.close() }
            hadTabs = !isEmpty
        })
        // 等开窗口带来的那台主机查得到再开：打开 store / CloudKit 导入的瞬间主机可能短暂查不到，这时开不出标签。
        observe(distinct: { [weak self] in self?.canOpen ?? false }, apply: { [weak self] in if $0 { self?.openIfReady() } })
        // Agent run_command 真实执行器：每台主机解析一次认证材料并注入。失败（缺密码 / 私钥等）时执行器留 nil，Agent 退化为纯文本对话。
        if !isCatalog {
            observe(distinct: { [weak self] in self?.currentServer?.id }, apply: { [weak self] _ in
                guard let server = self?.currentServer else { return }
                workspace.assistantModel.executor = (try? WorkspaceCommandExecutorFactory.make(server: server, container: services.context.container))?.executor
            })
        }
        onCommand(.newTerminalTab) { [weak self] in self?.newTabLikeActive() }
        onCommand(.splitFocusedPaneHorizontal) { [weak self] in if self?.showsAgent == false { model.splitActivePane(direction: .horizontal) } }
        onCommand(.splitFocusedPaneVertical) { [weak self] in if self?.showsAgent == false { model.splitActivePane(direction: .vertical) } }
        // ⌘S：文件标签（⌘ 点的路径、程序请求预览的文件）。编辑器聚焦时通知里带着正在编辑的文档。
        onKeyNotification(.savePreviewBuffer) { info in
            let requested = info[SavePreviewBufferKey.bufferID] as? UUID
            for (preview, active) in [(model.ssh.filePreviewModel, model.ssh.activeTerminalFileBufferID), (model.local.filePreviewModel, model.local.activeFileBufferID)] {
                guard let id = requested ?? active, preview.owns(id) else { continue }
                Task { await preview.saveInteractively(id) }
                return
            }
        }
    }

    override func appeared() { openIfReady() }

    override func closed() {
        guard !isCatalog else { return }
        if let windowID { TerminalTabHub.shared.unregister(windowID: windowID.id) }
        model.dispose(registry: services.registry, windowID: windowID?.id)
    }

    override func keyChanged() {
        guard let windowID, !isCatalog else { return }
        services.registry.setKeyWindow(windowID: windowID.id, isKey: isKey)
        guard isKey, !isStandaloneCLI else { return }
        TerminalWindowRouter.shared.markActive(windowID: windowID.id)
        LocalShellWindowRouter.shared.markActive(windowID: windowID.id)
        RemoteMacTabRouter.shared.markActive(windowID: windowID.id)
    }

    /// 窗口标题跟着当前标签走（Dock 菜单、「窗口」菜单里分得清）：SSH 标签「主机 · 分组 — 终端」，本机标签「shell 标题 — 本机终端」。
    static func windowTitle(_ model: TerminalWindowModel, serverName: String?, groupName: String?) -> String {
        if let (_, remote) = model.activeRemote { return ServerChromeTitle.terminalWindowTitle(serverName: remote.client.macName, groupName: nil) }
        if model.activeKind == .local {
            guard let pane = model.local.active else { return ServerChromeTitle.localShellWindowTitle(tabTitle: nil) }
            return ServerChromeTitle.localShellWindowTitle(tabTitle: (pane.isTerminal ? pane.session.shellTitle.map(TerminalArea.clippedTabTitle) : nil) ?? pane.defaultTitle)
        }
        // 还没有标签（刚开、接回中）时只写窗口类型「终端」。
        guard model.activeKind == .ssh else { return ServerChromeTitle.terminalWindowTitle(serverName: "", groupName: nil) }
        return ServerChromeTitle.terminalWindowTitle(serverName: serverName ?? "", groupName: groupName)
    }

    // MARK: - 打开

    /// 窗口可以开第一个标签了：系统恢复的窗口（没有 id，马上关掉）、不带主机的，或带的主机已经查得到。
    private var canOpen: Bool {
        guard let serverID = windowID?.serverID else { return true }
        return ProviderHostID.isProviderTarget(serverID) || panes.profile(serverID) != nil
    }

    /// 仅首次：接进注册表、接回上次留下的会话（SSH 与本机两边），都没有就按窗口身份开第一个标签。
    private func openIfReady() {
        guard window != nil, canOpen, !didOpen else { return }
        guard let windowID else {
            // 系统恢复的空窗口。关掉：会话由保持进程接回。
            if !isCatalog { services.close() }
            return
        }
        didOpen = true
        Task { [weak self] in
            guard let self else { return }
            await openFirstTabs(windowID)
            for request in model.markReady() { openTab(serverID: request.serverID, paneID: request.paneID) }
        }
    }

    private func openFirstTabs(_ windowID: TerminalWindowID) async {
        // 终端里 ⌘ 点的路径 / 程序请求预览的文件开在终端区，按那个终端的主机读（Provider 的目标经它的文件通道）。
        let container = services.context.container, sshFiles = WorkspaceModel.liveFileProvider(container: container), providers = services.providers
        workspace.makeFileProvider = { id in
            guard ProviderHostID.isProviderTarget(id) else { return try await sshFiles(id) }
            guard let providers else { throw ProviderEntryError.targetGone }
            return try await providers.openFiles(hostID: id)
        }
        workspace.connectCodeRun = WorkspaceModel.liveCodeRunConnector(container: container)
        model.attach(registry: services.registry, windowID: windowID.id)
        TerminalTabHub.shared.register(windowID: windowID.id, model: model)
        // 从别的窗口拖出来的：接过那个标签就是全部内容。
        if TerminalTabHub.shared.claimTearOff(windowID: windowID.id, into: model) { return }
        if !windowID.isTransientCLIWindow {
            let held = await SSHSessionRestorer.shared.claim(windowID: windowID.id)
            if !held.isEmpty {
                workspace.adoptHeldSessions(held, knownServerIDs: Set(profiles.items.map(\.id)))
                workspace.reattachHeldSessions(held, profiles: profiles.items, modelContainer: container)
            }
            LocalShellRestorer.shared.adoptPending(windowID: windowID.id, into: model.local)
        }
        // 按标签数，不按会话数。Code 里的会话恢复器已经交给了 Code 窗口（`HeldCodeWindowSplit`），不会领到这里来。
        guard model.isEmpty else { return }
        if let serverID = windowID.serverID {
            openTab(serverID: serverID, paneID: windowID.firstPaneID)
        } else if let macID = windowID.macID {
            openRemote(macID: macID)
        } else {
            model.local.addTab(id: windowID.firstPaneID ?? UUID(), directory: windowID.directory)
        }
    }

    /// 开一个连 `serverID` 的新标签并切回终端模式。主机已被删除、Provider 的目标没有终端则忽略。
    private func openTab(serverID: UUID, paneID: UUID? = nil) {
        if ProviderHostID.isProviderTarget(serverID) {
            guard let row = services.providers?.row(hostID: serverID), row.offers(.terminal) else { return }
            workspace.openServer(profileID: serverID, title: row.target.name, paneID: paneID)
        } else {
            guard let profile = panes.profile(serverID) else { return }
            workspace.openServer(profileID: profile.id, title: profile.name, paneID: paneID)
        }
        state.mode = .terminal
    }

    /// 打开一台配对的 Mac：已经在这个窗口里就切到它的标签；否则加进来（先是占位标签，连上之后接管它的全部终端）。
    /// 这台 Mac 已被忘记时什么也不做。
    private func openRemote(macID: String) {
        state.mode = .terminal
        if let remote = model.remote(macID) {
            model.addRemote(macID: macID, client: remote.client)
            return
        }
        guard let macs = services.remoteMacs else { return }
        if !macs.isActivated { macs.activate() }
        guard let mac = macs.mac(id: macID) else { return }
        let remote = model.addRemote(macID: macID, client: macs.acquireClient(for: mac))
        // Claude 历史会话里的「继续这个会话」：在这台 Mac 上新开终端，开在这个窗口里。
        ClaudeHistoryResumeRouter.shared.registerRemote(macID) { [weak remote] directory, command in
            try await remote?.resumeAgentSession(directory: directory, command: command)
        }
        Task { await remote.client.connectInteractively() }
    }

    /// ⌘T：和当前标签同一种——SSH 标签连同一台主机，本机标签开本机 shell（主目录），配对的 Mac 的标签
    /// 在那台 Mac 上新开一个终端。
    private func newTabLikeActive() {
        if let (_, remote) = model.activeRemote {
            remote.newShell.start(remote)
        } else if model.activeKind == .ssh, let host = areaHost {
            workspace.openServer(profileID: host.id, title: host.name)
            state.mode = .terminal
        } else {
            model.local.addTab()
        }
    }

    private func split(_ direction: SplitDirection) {
        state.mode = .terminal
        model.splitActivePane(direction: direction)
    }

    /// 把标签拖出成新窗口（拖到窗口外松手、右键「移到新窗口」）。拖出来的摆在松手的地方（标签大致落在光标下），
    /// 菜单里点的错开一点摆在本窗口旁边。
    private func tearOff(_ tabID: UUID, at point: NSPoint?) {
        let topLeft = point.map { NSPoint(x: $0.x - 120, y: $0.y + 19) } ?? model.hostWindow.map { NSPoint(x: $0.frame.minX + 32, y: $0.frame.maxY - 32) }
        guard let id = TerminalTabHub.shared.prepareTearOff(tabID, from: model, topLeft: topLeft) else { return }
        openWindow(value: TerminalWindowID(id: id))
    }

    /// 当前标签是哪台主机就开哪台主机的 Code 窗口（每台主机一扇，开着就带到前台），「新会话」的目录、列表定位到当前终端的
    /// 当前目录。配对的 Mac 太旧开不了 Code 的开它的历史会话窗口。
    private func openCode() {
        if let (macID, remote) = model.activeRemote {
            RemoteMacTabs.codeAction(model: remote, macID: macID, openWindow: openWindow)?()
        } else if model.activeKind == .ssh, let server = currentServer {
            WorkspaceCodeEntry.open(workspace: workspace, fallback: server, profiles: profiles.items)
        } else {
            CodeWindowRouter.shared.showCode(.local, directory: model.local.active.flatMap(LocalShellWindowModel.codeDirectory))
        }
    }

    /// ⌘W：Agent 模式关窗口；终端模式见 `TerminalWindowModel.handleCloseShortcut`。
    private func handleCloseShortcut(window: NSWindow) {
        if showsAgent { window.performClose(nil) } else { model.handleCloseShortcut(window: window) { window.performClose(nil) } }
    }

    // MARK: - 命令面板

    private func commandItems() -> [CommandPaletteItem] {
        func command(_ id: String, _ title: String, detail: String = "", hint: String = "", _ run: @escaping @MainActor () -> Void) -> CommandPaletteItem {
            CommandPaletteItem(id: id, kind: .command, title: title, detail: detail, hint: hint, group: nil, run: run)
        }
        var items = [
            command("term.splitH", String(localized: "向右分屏"), hint: "⌘D") { [weak self] in self?.split(.horizontal) },
            command("term.splitV", String(localized: "向下分屏"), hint: "⇧⌘D") { [weak self] in self?.split(.vertical) },
            command("term.closePane", String(localized: "关闭当前终端标签页"), detail: model.paneCount <= 1 ? String(localized: "仅一个窗格") : "", hint: "⌘W") { [weak self] in
                if let self, let window { model.handleCloseShortcut(window: window) { window.performClose(nil) } }
            },
            command("term.newTab", String(localized: "新建终端标签页"), hint: "⌘T") { [weak self] in self?.newTabLikeActive() },
            command("term.local", String(localized: "新建本机终端")) { [model] in model.local.addTab() },
            command("term.code", CodeTabButton.title, detail: String(localized: "查看这台主机上编码工具的历史会话")) { [weak self] in self?.openCode() },
        ]
        if activeServer != nil {
            items.append(command("term.agent", String(localized: "切换到 Agent 模式"), detail: String(localized: "用自然语言操作")) { [state] in state.mode = .agent })
        }
        // 主机：选中即在本窗口开一个连它的新标签。
        return items + profiles.items.filter { !$0.sftpOnly }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { profile in
            let id = profile.id
            return CommandPaletteItem(id: "host.\(id.uuidString)", kind: .host, title: profile.name.isEmpty ? profile.host : profile.name, detail: profile.displayEndpoint,
                                      hint: String(localized: "新标签页", comment: "命令面板提示：在新标签页中打开这台主机"), group: profile.group) { [weak self] in self?.openTab(serverID: id) }
        }
    }
}

/// 「＋」菜单里列的本机目录。查目录在不在要碰文件系统，放在主线程外、只在候选变了时重查。
@MainActor
private final class LocalDirectories {
    private(set) var items: [String] = []
    private var task: Task<Void, Never>?

    func reload() {
        task?.cancel()
        task = Task { [weak self] in
            let listed = await LocalShellWorkspaces.shared.listOffMain(open: LocalShellWindowRouter.shared.openDirectories)
            if !Task.isCancelled { self?.items = listed }
        }
    }
}

@MainActor
enum TerminalWindowTabs {
    /// 一个标签的样子：SSH 的取 `TerminalArea.descriptor`，本机的取 `LocalShellTerminalArea.descriptor`。窗口里两种都有时，
    /// 本机终端标签带一个电脑图标，一眼分得清。
    static func descriptor(_ id: UUID, model: TerminalWindowModel, profiles: [UUID: ServerProfile]) -> UPaneTabDescriptor {
        if let ssh = model.ssh.terminalTabs.stripDescriptor(id, pane: { TerminalArea.descriptor(for: $0, profiles: profiles, showsHost: true) }) { return ssh }
        if case .remote(let macID)? = model.kind(of: id), let remote = model.remote(macID),
           let descriptor = remote.tabs.stripDescriptor(id, pane: { RemoteMacTabs.descriptor(for: $0.payload, model: remote) }) { return descriptor }
        guard var local = model.local.tabs.stripDescriptor(id, pane: { LocalShellTerminalArea.descriptor(for: $0.payload) }) else { return UPaneTabDescriptor(title: "") }
        if case .none = local.icon, !model.ssh.terminalTabs.isEmpty, model.local.tabs.tab(id)?.groups.activeTab?.payload.isTerminal == true { local.icon = .system("laptopcomputer") }
        return local
    }
}

/// 把终端窗口登记进 `TerminalWindowRouter`：挂上窗口时登记（带上 `NSWindow`，好在送标签时把它带到前台），离开窗口时注销。
private final class TerminalWindowRouterProbe: NSView {
    private let windowID: UUID
    private let openTab: @MainActor (TerminalWindowRouter.Request) -> Void

    init(windowID: UUID, openTab: @escaping @MainActor (TerminalWindowRouter.Request) -> Void) {
        self.windowID = windowID
        self.openTab = openTab
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            TerminalWindowRouter.shared.register(windowID: windowID, window: window) { [openTab] in openTab($0) }
        } else {
            TerminalWindowRouter.shared.unregister(windowID: windowID)
        }
    }
}

/// 当前标签是配对的 Mac 的：标题栏右端的「Code」「浏览文件」「查看屏幕」（各开一扇窗口），前面写着 Mac 的名字。
///
/// 接管一台 Mac 时不自动弹出它的 Code 窗口，在这里点了才开（那台 Mac 的 Code 里有会话在跑时带着个数）。老 Mac 开不了 Code 的
/// 开它的历史会话窗口；连文件请求都不认的不出。
final class RemoteMacTitleButtons: SettingsSectionView {
    init(model: RemoteMacWindowModel, macID: String) {
        super.init()
        let client = model.client, openWindow = AppWindowOpener()
        let name = UDLabel(style: UDTextStyle(size: 12, line: 16, isMonospaced: true), color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let code = WindowIconButton(CodeTabButton.icon, CodeTabButton.title) { RemoteMacTabs.codeAction(model: model, macID: macID, openWindow: openWindow)?() }
        let files = WindowIconButton("folder", String(localized: "在新窗口里浏览这台 Mac 的文件")) { openWindow(value: RemoteMacFilesWindowID(macID: macID)) }
        let screen = WindowIconButton("display", String(localized: "在新窗口里查看这台 Mac 的屏幕")) { openWindow(value: RemoteDesktopWindowID(macID: macID)) }
        let row = UDDialogStack.row([name, code, files, screen], spacing: 4)
        row.setCustomSpacing(8, after: name)
        fill(with: row)
        observe {
            let running = model.runningCodeSessions
            name.text = client.macName
            code.isHidden = RemoteMacTabs.codeAction(model: model, macID: macID, openWindow: openWindow) == nil
            code.badgeCount = running
            code.help = running > 0 ? String(localized: "\(running) 个会话正在运行", comment: "Code 入口的提示：在跑的会话个数") : CodeTabButton.title
            files.isHidden = !client.supportsFiles
            screen.isHidden = !client.supportsDesktop
            for view in [code, files, screen] { view.button.isEnabled = client.state == .connected }
        }
    }
}
