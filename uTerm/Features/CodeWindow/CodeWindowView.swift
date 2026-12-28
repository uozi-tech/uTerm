import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups

/// Code 窗口的外壳：从环境里取几样东西交给 `CodeWindowPage`。
struct CodeWindowView: View {
    let windowID: CodeWindowID?
    private let isCatalog: Bool
    @State private var model: TerminalWindowModel

    @Environment(\.modelContext) private var context
    @Environment(\.closeWindow) private var closeWindow
    @Environment(\.preferencesStore) private var store
    @Environment(ForwardingCoordinator.self) private var forwarding
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(RemoteMacDirectory.self) private var remoteMacs

    /// 默认尺寸比终端窗口略大；最小要放得下侧栏加右边的对话。
    static let minimumWidth = CodeTabModel.defaultSidebarWidth + AgentHistoryBrowser.minimumDetailWidth + 40
    static let minimumHeight = 420.0

    /// `catalogModel`：界面画廊注入搭好的 Code 窗口模型（Code 窗格、假后端都已接好）：不接回、不登记、关时不释放。
    init(windowID: CodeWindowID?, catalogModel: TerminalWindowModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        _model = State(initialValue: catalogModel ?? TerminalWindowModel(role: .code(windowID?.host ?? .local)))
    }

    var body: some View {
        AppKitHost {
            CodeWindowPage(windowID: windowID, model: model,
                           services: WindowServices(context: context, forwarding: forwarding, registry: registry, remoteMacs: remoteMacs, store: store, close: { closeWindow() }), isCatalog: isCatalog)
        }
        .windowPageFrame(minWidth: Self.minimumWidth, minHeight: Self.minimumHeight)
    }
}

/// Code 窗口：一台主机一扇（本机、一台 SSH 主机、一台配对的 Mac），里面整块是那台主机的 Code（`CodeTabPage`，会话列表、
/// 记录、在跑的终端），旁边可以分出它开的文件，没有标签条。模型是 `.code` 角色的 `TerminalWindowModel`
///（`TerminalWindowModel+Code`），路由见 `CodeWindowRouter`。
///
/// 自绘标题栏只写「Code · 主机」（纯展示，不挡拖动与双击）。⌘W：右边显示着会话时结束那个会话，焦点在旁边的文件格上时关那
/// 一格，否则关窗口；关窗口（红灯、⌘W）时里面还在跑的会话先问（`TerminalCloseGuardView`）。
final class CodeWindowPage: WindowPage {
    @MainActor @Observable
    final class State {
        var didOpen = false
        /// 等了一会儿主机还是查不到：当它已经删了（旧布局带回来的、删主机时窗口正要出来的）。
        var serverMissing = false
    }

    private enum Shown: Equatable { case opening, missing, local, server, remote(String) }

    private let windowID: CodeWindowID?
    private let model: TerminalWindowModel
    private let services: WindowServices
    private let isCatalog: Bool
    private let state = State()
    private let profiles: ModelQuery<ServerProfile>
    private let panes: TerminalPaneContext
    private var followers: RemoteMacFollowers?

    private var host: CodeWindowHost { model.codeHost ?? .local }

    private var server: ServerProfile? {
        guard case .server(let id) = host else { return nil }
        return panes.profile(id)
    }

    init(windowID: CodeWindowID?, model: TerminalWindowModel, services: WindowServices, isCatalog: Bool) {
        self.windowID = windowID
        self.model = model
        self.services = services
        self.isCatalog = isCatalog
        state.didOpen = isCatalog
        profiles = ModelQuery(services.context)
        panes = TerminalPaneContext(context: services.context, profiles: profiles, store: services.store)
        super.init()
        let title = WindowTitleLabel(monospaced: true), titleBar = NSView().pinned(height: TerminalTabBar.height), content = PageSlot()
        titleBar.fill(with: WindowDragHandle.DragView(fill: WS.canvasNSColor))
        titleBar.fill(with: title, insets: NSEdgeInsets(top: 0, left: 80, bottom: 0, right: 80))
        layOut(titleBar: titleBar, content: content)
        observe { [weak self] in title.text = self?.title ?? "" }
        observe(distinct: { [weak self] in self?.shown ?? .opening }, apply: { [weak self] in content.show(self?.view($0)) })
        connect()
    }

    /// 窗口里写的主机名：本机、SSH 主机的名字、配对的 Mac 的名字。
    private var title: String {
        let name = switch host {
        case .local: LocalShellIdentity.serverName
        case .server: server?.name ?? model.code?.hostName ?? ""
        case .pairedMac(let macID): model.remote(macID)?.client.macName ?? services.remoteMacs?.mac(id: macID)?.name ?? ""
        }
        return TerminalArea.codeTabTitle(hostName: name, showsHost: true)
    }

    // MARK: - 内容

    private var shown: Shown {
        switch host {
        case .local: model.codePaneID == nil ? .opening : .local
        case .server where server == nil: state.didOpen || state.serverMissing ? .missing : .opening
        case .server: model.codePaneID == nil ? .opening : .server
        case .pairedMac(let macID): model.remote(macID) == nil ? .opening : .remote(macID)
        }
    }

    private func view(_ shown: Shown) -> NSView? {
        switch shown {
        case .opening: CenteredView(RemoteMacProgress(String(localized: "正在打开 Code…")))
        case .missing: StatusMessage.view(symbol: "server.rack", title: String(localized: "主机已删除"))
        case .local: LocalShellAreaPage(model: model.local, store: services.store)
        case .server: TerminalAreaPage(workspace: model.ssh, host: { [weak self] in self?.server.map { TerminalArea.Host(id: $0.id, name: $0.name) } }, context: panes)
        case .remote(let macID): model.remote(macID).map { RemoteMacAreaPage(model: $0, macID: macID, store: services.store) }
        }
    }

    // MARK: - 接线

    private func connect() {
        let model = model, services = services
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor),
              CloseShortcutMonitor { window in model.handleCloseShortcut(window: window) { window.performClose(nil) } },
              HeldWindowTrackerProbe(tracker: model.ssh.windowTracker), HeldWindowTrackerProbe(tracker: model.local.windowTracker),
              // 关窗前先存旁边文件格里改了没存的，再问还有程序在跑的会话。
              EditorCloseGuardView { [model.ssh.filePreviewModel, model.local.filePreviewModel] }, TerminalCloseGuardView { model.sessions },
              HostWindowProbe { [weak model, windowID, isCatalog] window in
                  model?.hostWindow = window
                  if let windowID, !isCatalog { CodeWindowRouter.shared.update(windowID: windowID.id, window: window) }
              }])
        // 本机的 shell 算进接回、退出、最近目录，但新开的本机 shell 不送进来。
        if let windowID, windowID.host == .local, !isCatalog { addSubview(LocalShellWindowRouterProbe(windowID: windowID.id, model: model.local, acceptsNewTabs: false)) }
        bindTitle { [weak self] in self?.title ?? "" }
        followers = RemoteMacFollowers(model: model, in: self)
        observe(changes: { model.focusedSessionID }, apply: { _ in model.syncFocus() })
        // Code 窗格没了（关窗口之外不会发生）就关窗口。
        observe(changes: { model.isEmpty }, apply: { [weak self] in if $0, self?.state.didOpen == true, self?.isCatalog == false { services.close() } })
        // SSH 主机的窗口等主机查得到再开（打开 store 的瞬间可能短暂查不到）。
        observe(distinct: { [weak self] in self?.canOpen ?? false }, apply: { [weak self] in if $0 { self?.openIfReady() } })
    }

    override func appeared() {
        openIfReady()
        guard !canOpen else { return }
        Task { [weak self] in
            // 一直查不到就是删了：不停在「正在打开」，放掉等着这扇窗口的事。
            try? await Task.sleep(for: .seconds(2))
            guard let self, !canOpen, let windowID else { return }
            state.serverMissing = true
            CodeWindowRouter.shared.abandon(host: windowID.host, windowID: windowID.id)
        }
    }

    override func closed() {
        guard !isCatalog, let windowID else { return }
        CodeWindowRouter.shared.unregister(windowID: windowID.id)
        CodeWindowRouter.shared.abandon(host: windowID.host, windowID: windowID.id)
        model.dispose(registry: services.registry, windowID: windowID.id)
    }

    override func keyChanged() {
        guard let windowID, !isCatalog else { return }
        services.registry.setKeyWindow(windowID: windowID.id, isKey: isKey)
        guard isKey else { return }
        CodeWindowRouter.shared.markActive(windowID: windowID.id)
        LocalShellWindowRouter.shared.markActive(windowID: windowID.id)
    }

    // MARK: - 打开

    /// 本机、配对的 Mac 马上开；SSH 主机等它查得到。
    private var canOpen: Bool {
        guard case .server(let id) = windowID?.host else { return true }
        return panes.profile(id) != nil
    }

    /// 仅首次：接进注册表，接回上次 Code 里的会话（恢复器交过来的，`HeldCodeWindowSplit`），开出 Code 窗格，登记进路由，
    /// 做等着它的那些事。
    private func openIfReady() {
        guard window != nil, canOpen, !state.didOpen else { return }
        guard let windowID else {
            // 系统恢复的空窗口（值还没到就关）：会话由保持进程接回。
            services.close()
            return
        }
        state.didOpen = true
        state.serverMissing = false
        Task { [weak self] in await self?.open(windowID) }
    }

    private func open(_ windowID: CodeWindowID) async {
        let container = services.context.container, profiles = profiles
        model.ssh.makeFileProvider = WorkspaceModel.liveFileProvider(container: container)
        model.ssh.connectCodeRun = WorkspaceModel.liveCodeRunConnector(container: container)
        model.attach(registry: services.registry, windowID: windowID.id)
        await Self.adoptPending(windowID.id, into: model, profiles: profiles.items, container: container)
        switch windowID.host {
        case .local:
            model.openCode(directory: windowID.directory)
        case .server:
            guard let server else {
                CodeWindowRouter.shared.abandon(host: windowID.host, windowID: windowID.id)
                return
            }
            model.ssh.bindDefaultServer(id: server.id, title: server.name)
            model.openCode(directory: windowID.directory, hostName: server.name)
        case .pairedMac(let macID):
            openPairedMac(macID)
        }
        let steps = CodeWindowRouter.shared.register(windowID: windowID.id, host: windowID.host, window: model.hostWindow, model: model, adoptPending: { [model] id in
            Task { await Self.adoptPending(id, into: model, profiles: profiles.items, container: container) }
        })
        for step in steps { step(model) }
    }

    /// 领走恢复器为窗口 id `id` 留下的 Code 会话（本机的、SSH 主机的），几处 Code 并成一个（`consolidateCode`）。
    private static func adoptPending(_ id: UUID, into model: TerminalWindowModel, profiles: [ServerProfile], container: ModelContainer) async {
        switch model.codeHost {
        case .local:
            LocalShellRestorer.shared.adoptPendingCode(windowID: id, into: model.local)
        case .server:
            let held = await SSHSessionRestorer.shared.claimCode(windowID: id)
            guard !held.isEmpty else { break }
            model.ssh.adoptHeldSessions(held, knownServerIDs: Set(profiles.map(\.id)))
            model.ssh.reattachHeldSessions(held, profiles: profiles, modelContainer: container)
        case .pairedMac, nil:
            break
        }
        model.consolidateCode()
    }

    /// 配对的 Mac：借它的连接（同终端窗口），连上、确认它认得 Code 之后开出 Code 窗格（`RemoteMacWindowModel.followCode`）。
    /// 这台 Mac 已被忘记时只显示占位。
    private func openPairedMac(_ macID: String) {
        guard let macs = services.remoteMacs else { return }
        if !macs.isActivated { macs.activate() }
        guard let mac = macs.mac(id: macID) else { return }
        let remote = model.addRemote(macID: macID, client: macs.acquireClient(for: mac))
        remote.macID = macID
        model.onRemoteDropped = { macs.releaseClient(macID: $0) }
        remote.takeOver()
        Task { await remote.client.connectInteractively() }
    }
}
