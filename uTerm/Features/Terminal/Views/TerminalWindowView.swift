import UPaneGroups
import UPaneTree
import UDesignKit
import SwiftUI
import SwiftData
import AppKit

/// 终端窗口内容区两态：纯终端窗格 ⇄ Agent 自然语言。编码工具的历史会话在每台主机的 Code 窗口里（`CodeWindowView`），不是一档模式。
enum TerminalWindowContentMode: Hashable, CaseIterable { case terminal, agent }

/// 终端窗口：SSH 标签、本机 shell 标签与配对的 Mac 的标签混在一条标签条上（`TerminalWindowModel`，同浏览器），
/// 标签条在标题栏里，每个标签里可以分屏。「在终端中打开」把主机作为新标签送进最近活跃的终端窗口（`TerminalWindowRouter`），
/// 新开本机终端、打开配对的 Mac 同理（`LocalShellWindowRouter`、`RemoteMacTabRouter`），没有窗口才新开。
///
/// 标题栏右端的端口转发、Agent 跟着当前标签的主机走，当前是本机标签时不出；状态栏只在 SSH 标签时有。
/// Agent 模式只对 SSH 标签：切到本机标签时内容区照常显示终端。
struct TerminalWindowView: View {
    let windowID: TerminalWindowID?

    @Query private var profiles: [ServerProfile]
    @Query(sort: \AIProvider.sortOrder) private var providers: [AIProvider]
    @AppStorage(DefaultsKey.activeProviderID) private var activeProviderIDString: String = ""
    @AppStorage(DefaultsKey.agentSafety) private var agentSafety: AgentSafety = .readAuto

    @State private var model: TerminalWindowModel
    @State private var mode: TerminalWindowContentMode = .terminal
    @State private var didOpen = false
    @State private var palette = CommandPaletteModel()
    /// 标签条的身份。系统恢复的空窗口（`windowID` 为 nil，马上就关）用一个临时的。
    @State private var fallbackStripID = UUID()
    /// 最近一次活动 SSH 标签连的主机。前台不是 SSH 标签时 Agent、⌘T 之外的地方回落到它。
    @State private var lastServerID: UUID?
    /// 界面画廊注入的现成模型（标签、假后端都已接好）：不恢复会话、不开新标签、不接真执行器、关时不释放。
    private let isCatalog: Bool

    /// `catalogWindow`：界面画廊注入搭好的整个窗口模型（SSH 与本机标签混排）；`catalogConfigure`：窗口模型建好之后
    /// 再往里加东西（例如配对的 Mac 的标签）。
    init(windowID: TerminalWindowID?, catalogModel: WorkspaceModel? = nil,
         catalogLocal: LocalShellWindowModel? = nil, catalogWindow: TerminalWindowModel? = nil,
         catalogMode: TerminalWindowContentMode = .terminal,
         catalogConfigure: ((TerminalWindowModel) -> Void)? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil || catalogLocal != nil || catalogWindow != nil || catalogConfigure != nil
        let model = catalogWindow ?? TerminalWindowModel(ssh: catalogModel, local: catalogLocal)
        catalogConfigure?(model)
        _model = State(initialValue: model)
        if isCatalog {
            _didOpen = State(initialValue: true)
            _mode = State(initialValue: catalogMode)
        }
    }

    @Environment(\.modelContext) private var modelContext
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(ForwardingCoordinator.self) private var forwarding
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(RemoteMacDirectory.self) private var remoteMacs
    /// Provider 目标的终端（SSH 那一边的标签，主机编号是 `ProviderHostID`）按它查目标。
    @Environment(ProviderDirectory.self) private var providerDirectory: ProviderDirectory?

    private var workspace: WorkspaceModel { model.ssh }
    private var isStandaloneCLI: Bool { windowID?.isTransientCLIWindow == true }

    /// SSH 那一边的标签连的：已保存的主机，或 Provider 的目标（只有终端，没有端口转发、Agent、状态栏）。
    private enum AreaHost {
        case server(ServerProfile)
        case provider(TerminalArea.Host)
    }

    /// 当前 SSH 标签连的 → 最近一次的那台 → 窗口第一次开的那台。都被删了为 nil。
    private var currentHost: AreaHost? {
        let candidates = [workspace.focusedTerminalServerID, lastServerID, windowID?.serverID]
        for case let id? in candidates {
            if ProviderHostID.isProviderTarget(id) { return .provider(providerHost(id)) }
            if let profile = profiles.first(where: { $0.id == id }) { return .server(profile) }
        }
        return nil
    }

    private var currentServer: ServerProfile? {
        if case .server(let profile) = currentHost { return profile }
        return nil
    }

    /// 目标的名字：目录里的；账户移除了、目标没了时用开标签时记下的。
    private func providerHost(_ id: UUID) -> TerminalArea.Host {
        let name = providerDirectory?.row(hostID: id)?.target.name
            ?? workspace.terminalTabs.panes.first { $0.payload.serverProfileID == id }?.payload.tabTitle
        return TerminalArea.Host(id: id, name: name ?? String(localized: "终端", comment: "终端标签页的默认标题"))
    }

    /// 内容区显示着 Agent（只有已保存的主机有）。
    private var showsAgent: Bool { mode == .agent && activeServer != nil }

    /// 当前标签是 SSH 标签时它的主机（标题栏按钮、Agent、状态栏）。
    private var activeServer: ServerProfile? {
        model.activeKind == .ssh ? currentServer : nil
    }

    /// 当前标签是 Provider 目标的终端时它的名字（窗口标题）。
    private var activeProviderName: String? {
        guard model.activeKind == .ssh, case .provider(let host) = currentHost else { return nil }
        return host.name
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .udCard()
                .padding(.horizontal, UD.Layout.cardInset)
                .padding(.bottom, activeServer == nil ? UD.Layout.cardInset : 0)
            if activeServer != nil { StatusBarView(workspace: workspace) }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .uPaneSharedDragState(TerminalTabDrag.state)
        .frame(minWidth: 560, minHeight: 360)
        .modifier(TerminalWindowChromeBindings(model: model, windowID: windowID, server: activeServer,
                                               providerName: activeProviderName,
                                               fallbackStripID: fallbackStripID) { window in
            handleCloseShortcut(window: window)
        })
        // ⌘1…⌘9、⇧⌘[ / ⇧⌘]、⌃⇥、⇧⌘W：切标签、关整个标签（数整条标签条）。
        .background(TerminalTabShortcutInstaller { [model] shortcut, window in
            model.perform(shortcut, window: window)
        })
        .commandPalette(model: palette) { terminalCommandItems() }
        // 登记成「在终端中打开」的落点：别处打开主机时作为新标签送进来。CLI 独立临时窗不参与共享路由。
        .background {
            if let windowID, !isStandaloneCLI {
                TerminalWindowRouterBinding(windowID: windowID.id) { request in
                    guard !model.queueUntilReady(request) else { return }
                    openTab(serverID: request.serverID, paneID: request.paneID)
                }
            }
        }
        // 窗口里的配对的 Mac：各自跟着那台 Mac 走；标签都关了的拿掉；登记成「打开配对的 Mac」的落点。
        .modifier(RemoteMacWindowBindings(model: model, windowID: windowID?.id, isCatalog: isCatalog,
                                          isStandaloneCLI: isStandaloneCLI) { macID in
            openRemote(macID: macID)
        })
        // 等开窗口带来的那台主机查得到再开：`@Query` 打开 store / CloudKit 导入的瞬间主机可能短暂查不到，
        // 这时开不出标签（`openTab` 找不到主机就不开）。
        .task(id: canOpen) {
            guard canOpen else { return }
            await open()
        }
        .onChange(of: controlActiveState, initial: true) { _, state in
            guard let windowID, !isCatalog else { return }
            registry.setKeyWindow(windowID: windowID.id, isKey: state == .key)
            if state == .key, !isStandaloneCLI {
                TerminalWindowRouter.shared.markActive(windowID: windowID.id)
                LocalShellWindowRouter.shared.markActive(windowID: windowID.id)
                RemoteMacTabRouter.shared.markActive(windowID: windowID.id)
            }
        }
        .onChange(of: workspace.focusedTerminalServerID) { _, id in
            if let id { lastServerID = id }
        }
        .onChange(of: model.focusedSessionID) { _, _ in model.syncFocus() }
        // 最后一个标签关掉（点 ×，或手机远控连 Mac 上的一起关）就关窗口，同浏览器。
        .onChange(of: model.isEmpty) { _, empty in
            if empty, !isCatalog { dismiss() }
        }
        // Agent run_command 真实执行器：每台服务器解析一次认证材料并注入。
        // 失败（缺密码 / 私钥等）→ try? 吞掉、executor 留 nil → Agent 退化为纯文本对话。
        .task(id: currentServer?.id) { installExecutor(for: currentServer) }
        .onDisappear {
            guard !isCatalog else { return }
            if let windowID { TerminalTabHub.shared.unregister(windowID: windowID.id) }
            model.dispose(registry: registry, windowID: windowID?.id)
        }
        .modifier(TerminalWindowCommandHandlers(
            model: model, isKey: controlActiveState == .key,
            newTab: { newTabLikeActive() },
            split: { direction in
                guard !showsAgent else { return }
                model.splitActivePane(direction: direction)
            }))
        .modifier(AssistantBindingModifier(
            assistant: workspace.assistantModel,
            providers: providers,
            activeProviderIDString: activeProviderIDString))
    }

    // MARK: 标题栏

    private var titleBar: some View {
        TerminalWindowTitleBar(
            model: model,
            windowID: windowID?.id ?? fallbackStripID,
            profiles: profiles,
            openServer: { openTab(serverID: $0) },
            openCodeTab: { openCode() },
            tearOff: { tabID, point in tearOff(tabID, at: point) },
            pairedMacs: remoteMacs.macs.filter { $0.source == .paired },
            openMac: { openRemote(macID: $0) }
        ) {
            if let (macID, remote) = model.activeRemote {
                RemoteMacTitleButtons(model: remote, macID: macID)
            }
            if model.activeKind == .local || activeServer != nil {
                WSIconButton(systemName: CodeTabButton.icon, help: CodeTabButton.title) { openCode() }
            }
            if let server = activeServer {
                TerminalWindowTitleButtons(
                    mode: $mode,
                    activeForwardCount: forwarding.activeCount(forServer: server.id),
                    onOpenForwarding: {
                        openWindow(value: PortForwardWindowID(id: UUID(), serverID: server.id))
                    })
            }
            WSIconButton(systemName: "rectangle.split.2x1", help: String(localized: "向右分屏")) {
                mode = .terminal
                model.splitActivePane(direction: .horizontal)
            }
        }
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        switch model.activeKind {
        case .local:
            LocalShellTerminalArea(model: model.local)
        case .remote(let macID):
            if let remote = model.remote(macID) { RemoteMacTabArea(model: remote, macID: macID) }
        case .ssh:
            switch currentHost {
            case .server(let server): sshContent(server: server)
            case .provider(let host): TerminalArea(workspace: workspace, host: host, allowsOtherHosts: true)
            case nil: ContentUnavailableView("主机已删除", systemImage: "server.rack")
            }
        case nil:
            Color.clear
        }
    }

    @ViewBuilder
    private func sshContent(server: ServerProfile) -> some View {
        switch mode {
        case .terminal:
            TerminalArea(workspace: workspace, server: server, allowsOtherHosts: true)
        case .agent:
            TerminalAgentView(
                model: workspace.assistantModel,
                host: server.displayEndpoint,
                serverContext: String(localized: "主机：\(server.name)（\(server.displayEndpoint)）",
                                      comment: "附给 Agent 的上下文：当前主机名与地址"),
                safety: $agentSafety,
                activeProviderIDString: $activeProviderIDString,
                onOpenSettings: { openWindow(id: SettingsWindow.id) })
        }
    }

    // MARK: 打开

    /// 仅首次：接进注册表、接回上次留下的会话（SSH 与本机两边），都没有就按窗口身份开第一个标签。
    private func open() async {
        guard let windowID else {
            // 系统恢复的窗口（值要过几十毫秒才到，我们请求打开的窗口第一次就有值）。关掉：会话由保持进程接回。
            dismiss()
            return
        }
        guard !didOpen else { return }
        didOpen = true
        await openFirstTabs(windowID)
        for request in model.markReady() { openTab(serverID: request.serverID, paneID: request.paneID) }
    }

    private func openFirstTabs(_ windowID: TerminalWindowID) async {
        // 终端里 ⌘ 点的路径 / 程序请求预览的文件开在终端区，按那个终端的主机读（Provider 的目标经它的文件通道）。
        let sshFiles = WorkspaceModel.liveFileProvider(container: modelContext.container)
        let providerDirectory = self.providerDirectory
        workspace.makeFileProvider = { id in
            guard ProviderHostID.isProviderTarget(id) else { return try await sshFiles(id) }
            guard let providerDirectory else { throw ProviderEntryError.targetGone }
            return try await providerDirectory.openFiles(hostID: id)
        }
        workspace.connectCodeRun = WorkspaceModel.liveCodeRunConnector(container: modelContext.container)
        model.attach(registry: registry, windowID: windowID.id)
        TerminalTabHub.shared.register(windowID: windowID.id, model: model)
        // 从别的窗口拖出来的：接过那个标签就是全部内容。
        if TerminalTabHub.shared.claimTearOff(windowID: windowID.id, into: model) { return }
        if !windowID.isTransientCLIWindow {
            let held = await SSHSessionRestorer.shared.claim(windowID: windowID.id)
            if !held.isEmpty {
                workspace.adoptHeldSessions(held, knownServerIDs: Set(profiles.map(\.id)))
                workspace.reattachHeldSessions(held, profiles: profiles, modelContainer: modelContext.container)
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

    /// 窗口可以开第一个标签了：系统恢复的窗口（没有 id，`open` 里关掉）、不带主机的，或带的主机已经查得到。
    private var canOpen: Bool {
        guard let serverID = windowID?.serverID else { return true }
        return ProviderHostID.isProviderTarget(serverID) || profiles.contains { $0.id == serverID }
    }

    /// Agent 的 run_command 执行器（单独成函数：写在修饰链的闭包里类型检查会超时）。
    private func installExecutor(for server: ServerProfile?) {
        guard !isCatalog, let server else { return }
        let made = try? WorkspaceCommandExecutorFactory.make(server: server, container: modelContext.container)
        workspace.assistantModel.executor = made?.executor
    }

    /// 开一个连 `serverID` 的新标签并切回终端模式。主机已被删除、Provider 的目标没有终端则忽略。
    private func openTab(serverID: UUID, paneID: UUID? = nil) {
        if ProviderHostID.isProviderTarget(serverID) {
            guard let row = providerDirectory?.row(hostID: serverID), row.offers(.terminal) else { return }
            workspace.openServer(profileID: serverID, title: row.target.name, paneID: paneID)
        } else {
            guard let profile = profiles.first(where: { $0.id == serverID }) else { return }
            workspace.openServer(profileID: profile.id, title: profile.name, paneID: paneID)
        }
        mode = .terminal
    }

    /// 打开一台配对的 Mac：已经在这个窗口里就切到它的标签；否则加进来（先是占位标签，连上之后接管它的全部终端）。
    /// 这台 Mac 已被忘记时什么也不做。
    private func openRemote(macID: String) {
        mode = .terminal
        if model.remote(macID) != nil {
            model.addRemote(macID: macID, client: model.remote(macID)!.client)
            return
        }
        if !remoteMacs.isActivated { remoteMacs.activate() }
        guard let mac = remoteMacs.mac(id: macID) else { return }
        let remote = model.addRemote(macID: macID, client: remoteMacs.acquireClient(for: mac))
        // Claude 历史会话里的「继续这个会话」：在这台 Mac 上新开终端，开在这个窗口里。
        ClaudeHistoryResumeRouter.shared.registerRemote(macID) { [weak remote] directory, command in
            try await remote?.resumeAgentSession(directory: directory, command: command)
        }
        Task { await remote.client.connectInteractively() }
    }

    /// ⌘T、「＋」点一下：和当前标签同一种——SSH 标签连同一台主机，本机标签开本机 shell（主目录），配对的 Mac 的标签
    /// 在那台 Mac 上新开一个终端。
    private func newTabLikeActive() {
        if let (_, remote) = model.activeRemote {
            remote.newShell.start(remote)
        } else if model.activeKind == .ssh, let host = currentHost {
            switch host {
            case .server(let server): openTab(serverID: server.id)
            case .provider(let host): workspace.openServer(profileID: host.id, title: host.name)
            }
            mode = .terminal
        } else {
            model.local.addTab()
        }
    }

    /// 把标签拖出成新窗口（拖到窗口外松手、右键「移到新窗口」）。拖出来的摆在松手的地方（标签大致落在光标下），
    /// 菜单里点的错开一点摆在本窗口旁边。
    private func tearOff(_ tabID: UUID, at point: NSPoint?) {
        let topLeft: NSPoint? = point.map { NSPoint(x: $0.x - 120, y: $0.y + 19) }
            ?? model.hostWindow.map { NSPoint(x: $0.frame.minX + 32, y: $0.frame.maxY - 32) }
        guard let id = TerminalTabHub.shared.prepareTearOff(tabID, from: model, topLeft: topLeft) else { return }
        openWindow(value: TerminalWindowID(id: id))
    }

    /// 「＋」菜单里的 Code / 命令面板：当前标签是哪台主机就开哪台主机的 Code 窗口（每台主机一扇，开着就带到前台），
    /// 「新会话」的目录、列表定位到当前终端的当前目录。配对的 Mac 太旧开不了 Code 的开它的历史会话窗口。
    private func openCode() {
        if let (macID, remote) = model.activeRemote {
            RemoteMacTabs.codeAction(model: remote, macID: macID, openWindow: openWindow)?()
        } else if model.activeKind == .ssh, let server = currentServer {
            let front = workspace.terminalTabs.activePane?.payload
            let serverID = front?.serverProfileID ?? server.id
            let name = profiles.first { $0.id == serverID }?.name ?? server.name
            CodeWindowRouter.shared.showCode(.server(serverID), directory: front.flatMap(WorkspaceModel.codeDirectory(of:)),
                                             hostName: name)
        } else {
            CodeWindowRouter.shared.showCode(.local,
                                             directory: model.local.active.flatMap(LocalShellWindowModel.codeDirectory))
        }
    }

    /// ⌘W：Agent 模式关窗口；终端模式见 `TerminalWindowModel.handleCloseShortcut`。
    @MainActor
    private func handleCloseShortcut(window: NSWindow) {
        guard !showsAgent else {
            window.performClose(nil)
            return
        }
        model.handleCloseShortcut(window: window) { window.performClose(nil) }
    }

    // MARK: 命令面板

    /// ⌘K 命令面板：终端布局相关命令（对齐设计稿 terminal.jsx 的命令面板）+ 主机列表。
    @MainActor
    private func terminalCommandItems() -> [CommandPaletteItem] {
        let single = model.paneCount <= 1
        var items = [
            CommandPaletteItem(id: "term.splitH", kind: .command,
                               title: String(localized: "向右分屏"), detail: "", hint: "⌘D", group: nil) {
                mode = .terminal
                model.splitActivePane(direction: .horizontal)
            },
            CommandPaletteItem(id: "term.splitV", kind: .command,
                               title: String(localized: "向下分屏"), detail: "", hint: "⇧⌘D", group: nil) {
                mode = .terminal
                model.splitActivePane(direction: .vertical)
            },
            CommandPaletteItem(id: "term.closePane", kind: .command,
                               title: String(localized: "关闭当前终端标签页"),
                               detail: single ? String(localized: "仅一个窗格") : "", hint: "⌘W", group: nil) {
                if let window = NSApp.keyWindow { model.handleCloseShortcut(window: window) { window.performClose(nil) } }
            },
            CommandPaletteItem(id: "term.newTab", kind: .command,
                               title: String(localized: "新建终端标签页"), detail: "", hint: "⌘T", group: nil) {
                newTabLikeActive()
            },
            CommandPaletteItem(id: "term.local", kind: .command,
                               title: String(localized: "新建本机终端"), detail: "", hint: "", group: nil) {
                model.local.addTab()
            },
            CommandPaletteItem(id: "term.code", kind: .command,
                               title: CodeTabButton.title,
                               detail: String(localized: "查看这台主机上编码工具的历史会话"),
                               hint: "", group: nil) {
                openCode()
            },
        ]
        if activeServer != nil {
            items.append(CommandPaletteItem(
                id: "term.agent", kind: .command,
                title: String(localized: "切换到 Agent 模式"), detail: String(localized: "用自然语言操作"),
                hint: "", group: nil) {
                    mode = .agent
                })
        }
        return items + hostCommandItems()
    }

    /// 命令面板里的主机：选中即在本窗口开一个连它的新标签。
    @MainActor
    private func hostCommandItems() -> [CommandPaletteItem] {
        profiles
            .filter { !$0.sftpOnly }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { profile in
                let id = profile.id
                return CommandPaletteItem(
                    id: "host.\(id.uuidString)", kind: .host,
                    title: profile.name.isEmpty ? profile.host : profile.name,
                    detail: profile.displayEndpoint,
                    hint: String(localized: "新标签页", comment: "命令面板提示：在新标签页中打开这台主机"), group: profile.group) {
                        openTab(serverID: id)
                    }
            }
    }
}

/// 窗口外壳的接线（自绘标题栏、⌘W、窗口位置、关窗确认、路由登记、窗口标题）。单独成 modifier：窗口 body 贴着类型检查上限。
private struct TerminalWindowChromeBindings: ViewModifier {
    let model: TerminalWindowModel
    let windowID: TerminalWindowID?
    let server: ServerProfile?
    let providerName: String?
    let fallbackStripID: UUID
    let onCloseShortcut: @MainActor (NSWindow) -> Void

    func body(content: Content) -> some View {
        content
            .background(WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor))
            .background(TerminalWindowTitleBinding(model: model, server: server, providerName: providerName))
            .background(WorkspaceCloseShortcutInstaller { window in onCloseShortcut(window) })
            .background(HeldWindowTrackerBinding(tracker: model.ssh.windowTracker))
            .background(HeldWindowTrackerBinding(tracker: model.local.windowTracker))
            // 关窗前先存文件标签里改了没存的（自动保存还没到点的那一秒也算），再问还有程序在跑的终端。
            .background(EditorWindowCloseGuardInstaller(models: { [model.ssh.filePreviewModel, model.local.filePreviewModel] }))
            .background(TerminalWindowCloseGuardInstaller(sessions: { model.sessions }))
            .background(HostWindowProbe { [weak model] window in
                model?.hostWindow = window
                if let window, let windowID { TerminalTabHub.shared.placeIfPending(windowID: windowID.id, window: window) }
            })
            // 登记成「新开本机终端」的落点：手机、命令行、菜单新开的本机 shell 作为新标签送进来。CLI 独立临时窗不参与共享路由。
            .background {
                if windowID?.isTransientCLIWindow != true {
                    LocalShellWindowRouterBinding(windowID: windowID?.id, model: model.local)
                }
            }
    }
}

/// 窗口标题跟着当前标签走（Dock 菜单、「窗口」菜单里分得清）：SSH 标签「主机 · 分组 — 终端」，本机标签
/// 「shell 标题 — 本机终端」。单独成视图：`shellTitle` 可能高频变化，只让这里跟着重算。
struct TerminalWindowTitleBinding: View {
    let model: TerminalWindowModel
    let server: ServerProfile?
    /// 当前标签是 Provider 目标的终端时它的名字。
    var providerName: String? = nil

    var body: some View {
        WindowTitleBinding(title: title)
    }

    private var title: String {
        if let (_, remote) = model.activeRemote {
            return ServerChromeTitle.terminalWindowTitle(serverName: remote.client.macName, groupName: nil)
        }
        if model.activeKind == .local {
            guard let pane = model.local.active else { return ServerChromeTitle.localShellWindowTitle(tabTitle: nil) }
            let tabTitle = pane.isTerminal ? pane.session.shellTitle.map(TerminalArea.clippedTabTitle) ?? pane.defaultTitle
                : pane.defaultTitle
            return ServerChromeTitle.localShellWindowTitle(tabTitle: tabTitle)
        }
        // 还没有标签（刚开、接回中）时只写窗口类型「终端」。
        return ServerChromeTitle.terminalWindowTitle(serverName: server?.name ?? providerName ?? "",
                                                     groupName: server?.group)
    }
}

/// 全局 CommandGroup 的通知（⌘S、⌘T、⌘D、⇧⌘D）广播到所有窗口，只让前台窗口响应。
private struct TerminalWindowCommandHandlers: ViewModifier {
    let model: TerminalWindowModel
    let isKey: Bool
    let newTab: () -> Void
    let split: (SplitDirection) -> Void

    func body(content: Content) -> some View {
        content
            // ⌘S：文件标签（⌘ 点的路径、程序请求预览的文件）。编辑器聚焦时通知里带着正在编辑的文档。
            .onReceive(NotificationCenter.default.publisher(for: .savePreviewBuffer)) { note in
                guard isKey else { return }
                let requested = note.userInfo?[SavePreviewBufferKey.bufferID] as? UUID
                for preview in [model.ssh.filePreviewModel, model.local.filePreviewModel] {
                    guard let id = requested ?? (preview === model.ssh.filePreviewModel
                        ? model.ssh.activeTerminalFileBufferID : model.local.activeFileBufferID),
                          preview.owns(id) else { continue }
                    Task { await preview.saveInteractively(id) }
                    return
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .newTerminalTab)) { _ in
                if isKey { newTab() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .splitFocusedPaneHorizontal)) { _ in
                if isKey { split(.horizontal) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .splitFocusedPaneVertical)) { _ in
                if isKey { split(.vertical) }
            }
    }
}

// MARK: - 路由登记

/// 把终端窗口登记进 `TerminalWindowRouter`：视图挂上窗口时登记（带上 `NSWindow`，
/// 好在送标签时把它带到前台），离开窗口时注销。
private struct TerminalWindowRouterBinding: NSViewRepresentable {
    let windowID: UUID
    let openTab: @MainActor (TerminalWindowRouter.Request) -> Void

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(windowID: windowID, openTab: openTab)
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.openTab = openTab
        nsView.registerIfNeeded()
    }

    final class ProbeView: NSView {
        let windowID: UUID
        var openTab: @MainActor (TerminalWindowRouter.Request) -> Void

        init(windowID: UUID, openTab: @escaping @MainActor (TerminalWindowRouter.Request) -> Void) {
            self.windowID = windowID
            self.openTab = openTab
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                TerminalWindowRouter.shared.unregister(windowID: windowID)
            } else {
                registerIfNeeded()
            }
        }

        /// 闭包每次 update 都可能换新（捕获的视图值变了），所以每次都重登一遍；
        /// 路由按 id 覆盖，不会重复。
        func registerIfNeeded() {
            guard let window else { return }
            TerminalWindowRouter.shared.register(windowID: windowID, window: window) { [weak self] request in
                self?.openTab(request)
            }
        }
    }
}

// MARK: - 标题栏

/// 终端窗口标题栏右端的按钮（标签条在左边，`TerminalAreaTabBar`）：端口转发（带在用的条数）、Agent。
/// 都跟着当前标签的主机走。
struct TerminalWindowTitleButtons: View {
    @Binding var mode: TerminalWindowContentMode
    let activeForwardCount: Int
    let onOpenForwarding: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            WSIconButton(systemName: "arrow.left.arrow.right",
                         help: String(localized: "端口转发"), action: onOpenForwarding)
            if activeForwardCount > 0 {
                UDCountBadge(activeForwardCount, accent: true)
                    .scaleEffect(0.72)
                    .offset(x: 6, y: -5)
                    .allowsHitTesting(false)
            }
        }
        // 「Agent」是名字，五种语言都不翻译。
        WSIconButton(systemName: "sparkles", help: "Agent", selected: mode == .agent) {
            mode = mode == .agent ? .terminal : .agent
        }
    }
}

// MARK: - 配对的 Mac

/// 窗口里的配对的 Mac 的接线：各自跟着那台 Mac 走（`RemoteMacFollower`）；标签都关了的拿掉、放掉连接；
/// 登记成「打开配对的 Mac」的落点（`RemoteMacTabRouter`）。单独成 modifier：窗口 body 贴着类型检查上限。
private struct RemoteMacWindowBindings: ViewModifier {
    let model: TerminalWindowModel
    let windowID: UUID?
    let isCatalog: Bool
    var isStandaloneCLI: Bool = false
    let open: @MainActor (String) -> Void

    @Environment(RemoteMacDirectory.self) private var remoteMacs

    func body(content: Content) -> some View {
        content
            .background {
                ForEach(model.remotes, id: \.macID) { entry in
                    RemoteMacFollower(model: entry.model, macID: entry.macID)
                }
                if let windowID, !isCatalog, !isStandaloneCLI {
                    RemoteMacTabRouterBinding(windowID: windowID, hosts: { [weak model] in model?.remote($0) != nil },
                                              open: open)
                }
            }
            .onChange(of: model.strip.order) { _, _ in model.pruneRemotes() }
            .onAppear {
                guard !isCatalog else { return }
                model.onRemoteDropped = { [remoteMacs] macID in
                    remoteMacs.releaseClient(macID: macID)
                    ClaudeHistoryResumeRouter.shared.unregisterRemote(macID)
                }
            }
    }
}

/// 当前标签是配对的 Mac 的：标题栏右端的「Code」「浏览文件」「查看屏幕」（各开一扇窗口），前面写着 Mac 的名字。
struct RemoteMacTitleButtons: View {
    let model: RemoteMacWindowModel
    let macID: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.client.macName)
            .font(UD.mono(12))
            .foregroundStyle(UD.text3)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.trailing, 4)
            .allowsHitTesting(false)
        RemoteMacCodeButton(model: model, macID: macID)
        if model.client.supportsFiles {
            WSIconButton(systemName: "folder", help: String(localized: "在新窗口里浏览这台 Mac 的文件")) {
                openWindow(value: RemoteMacFilesWindowID(macID: macID))
            }
            .disabled(model.client.state != .connected)
        }
        if model.client.supportsDesktop {
            WSIconButton(systemName: "display", help: String(localized: "在新窗口里查看这台 Mac 的屏幕")) {
                openWindow(value: RemoteDesktopWindowID(macID: macID))
            }
            .disabled(model.client.state != .connected)
        }
    }
}

/// 终端窗口里配对的 Mac 的「Code」入口：接管一台 Mac 时不自动弹出它的 Code 窗口，在这里点了才开（那台 Mac 的 Code 里
/// 有会话在跑时带着个数，悬停写「N 个会话正在运行」）。老 Mac 开不了 Code 的开它的历史会话窗口；连文件请求都不认的不出。
struct RemoteMacCodeButton: View {
    let model: RemoteMacWindowModel
    let macID: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let open = RemoteMacTabs.codeAction(model: model, macID: macID, openWindow: openWindow) {
            let running = model.runningCodeSessions
            ZStack(alignment: .topTrailing) {
                WSIconButton(systemName: CodeTabButton.icon,
                             help: running > 0
                                ? String(localized: "\(running) 个会话正在运行", comment: "Code 入口的提示：在跑的会话个数")
                                : CodeTabButton.title,
                             action: open)
                if running > 0 {
                    UDCountBadge(running, accent: true)
                        .scaleEffect(0.72)
                        .offset(x: 6, y: -5)
                        .allowsHitTesting(false)
                }
            }
            .disabled(model.client.state != .connected)
        }
    }
}
