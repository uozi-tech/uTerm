import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups

/// Code 窗口：一台主机一扇（本机、一台 SSH 主机、一台配对的 Mac），里面整块是那台主机的 Code（`CodeTabView`，会话列表、
/// 记录、在跑的终端），旁边可以分出它开的文件，没有标签条。模型是 `.code` 角色的 `TerminalWindowModel`
///（`TerminalWindowModel+Code`），路由见 `CodeWindowRouter`。
///
/// 自绘标题栏只写「Code · 主机」（纯展示，不挡拖动与双击）。⌘W：右边显示着会话时结束那个会话，焦点在旁边的文件格上时关那
/// 一格，否则关窗口；关窗口（红灯、⌘W）时里面还在跑的会话先问（`TerminalWindowCloseGuardInstaller`）。
struct CodeWindowView: View {
    let windowID: CodeWindowID?

    @Query private var profiles: [ServerProfile]
    @State private var model: TerminalWindowModel
    @State private var didOpen = false
    /// 等了一会儿主机还是查不到：当它已经删了（旧布局带回来的、删主机时窗口正要出来的）。
    @State private var serverMissing = false
    private let isCatalog: Bool

    @Environment(\.modelContext) private var modelContext
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.dismiss) private var dismiss
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(RemoteMacDirectory.self) private var remoteMacs

    /// 默认尺寸（`uTermApp` 的 `defaultSize`）比终端窗口略大；最小要放得下侧栏加右边的对话。
    static let minimumWidth = CodeTabModel.defaultSidebarWidth + AgentHistoryBrowser.minimumDetailWidth + 40
    static let minimumHeight = 420.0

    /// `catalogModel`：界面画廊注入搭好的 Code 窗口模型（Code 窗格、假后端都已接好）：不接回、不登记、关时不释放。
    init(windowID: CodeWindowID?, catalogModel: TerminalWindowModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        let host = windowID?.host ?? catalogModel?.codeHost ?? .local
        _model = State(initialValue: catalogModel ?? TerminalWindowModel(role: .code(host)))
        if isCatalog { _didOpen = State(initialValue: true) }
    }

    private var host: CodeWindowHost { model.codeHost ?? .local }

    private var server: ServerProfile? {
        guard case .server(let id) = host else { return nil }
        return profiles.first { $0.id == id }
    }

    /// 窗口里写的主机名：本机、SSH 主机的名字、配对的 Mac 的名字。
    private var hostName: String {
        switch host {
        case .local: return LocalShellIdentity.serverName
        case .server: return server?.name ?? model.code?.hostName ?? ""
        case .pairedMac(let macID):
            return model.remote(macID)?.client.macName ?? remoteMacs.mac(id: macID)?.name ?? ""
        }
    }

    private var title: String { TerminalArea.codeTabTitle(hostName: hostName, showsHost: true) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .udCard()
                .padding(.horizontal, UD.Layout.cardInset)
                .padding(.bottom, UD.Layout.cardInset)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .uPaneSharedDragState(TerminalTabDrag.state)
        .frame(minWidth: Self.minimumWidth, minHeight: Self.minimumHeight)
        .modifier(CodeWindowChromeBindings(model: model, windowID: windowID, title: title, isCatalog: isCatalog))
        .background {
            ForEach(model.remotes, id: \.macID) { entry in
                RemoteMacFollower(model: entry.model, macID: entry.macID)
            }
        }
        // SSH 主机的窗口等主机查得到再开（`@Query` 打开 store 的瞬间可能短暂查不到）。
        .task(id: canOpen) {
            guard canOpen else {
                // 一直查不到就是删了：不停在「正在打开」，放掉等着这扇窗口的事。
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let windowID else { return }
                serverMissing = true
                CodeWindowRouter.shared.abandon(host: windowID.host, windowID: windowID.id)
                return
            }
            serverMissing = false
            await open()
        }
        .onChange(of: controlActiveState, initial: true) { _, state in
            guard let windowID, !isCatalog else { return }
            registry.setKeyWindow(windowID: windowID.id, isKey: state == .key)
            if state == .key {
                CodeWindowRouter.shared.markActive(windowID: windowID.id)
                LocalShellWindowRouter.shared.markActive(windowID: windowID.id)
            }
        }
        .onChange(of: model.focusedSessionID) { _, _ in model.syncFocus() }
        // Code 窗格没了（关窗口之外不会发生）就关窗口。
        .onChange(of: model.isEmpty) { _, empty in
            if empty, didOpen, !isCatalog { dismiss() }
        }
        .onDisappear {
            guard !isCatalog, let windowID else { return }
            CodeWindowRouter.shared.unregister(windowID: windowID.id)
            CodeWindowRouter.shared.abandon(host: windowID.host, windowID: windowID.id)
            model.dispose(registry: registry, windowID: windowID.id)
        }
    }

    // MARK: 标题栏

    private var titleBar: some View {
        Text(title)
            .font(UD.mono(13))
            .windowTitleForeground()
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 80)
            .allowsHitTesting(false)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background { WindowDragHandle(fill: WS.canvasNSColor) }
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        switch host {
        case .local:
            if model.codePaneID != nil {
                LocalShellTerminalArea(model: model.local)
            } else {
                placeholder
            }
        case .server:
            if let server {
                if model.codePaneID != nil {
                    TerminalArea(workspace: model.ssh, server: server)
                } else {
                    placeholder
                }
            } else if didOpen || serverMissing {
                ContentUnavailableView("主机已删除", systemImage: "server.rack")
            } else {
                placeholder
            }
        case .pairedMac(let macID):
            if let remote = model.remote(macID) {
                RemoteMacTabArea(model: remote, macID: macID)
            } else {
                placeholder
            }
        }
    }

    private var placeholder: some View {
        RemoteMacProgressView(text: String(localized: "正在打开 Code…"))
    }

    // MARK: 打开

    /// 本机、配对的 Mac 马上开；SSH 主机等它查得到。
    private var canOpen: Bool {
        guard case .server(let id) = windowID?.host else { return true }
        return profiles.contains { $0.id == id }
    }

    /// 仅首次：接进注册表，接回上次 Code 里的会话（恢复器交过来的，`HeldCodeWindowSplit`），开出 Code 窗格，登记进路由，
    /// 做等着它的那些事。
    private func open() async {
        guard !didOpen else { return }
        guard let windowID else {
            // 系统恢复的空窗口（值还没到就关）：会话由保持进程接回。
            dismiss()
            return
        }
        didOpen = true
        let container = modelContext.container
        model.ssh.makeFileProvider = WorkspaceModel.liveFileProvider(container: container)
        model.ssh.connectCodeRun = WorkspaceModel.liveCodeRunConnector(container: container)
        model.attach(registry: registry, windowID: windowID.id)
        await adoptPending(windowID.id)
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
        let steps = CodeWindowRouter.shared.register(
            windowID: windowID.id, host: windowID.host, window: model.hostWindow, model: model,
            adoptPending: { [model, profiles, container] id in
                Task { await Self.adoptPending(id, into: model, profiles: profiles, container: container) }
            })
        for step in steps { step(model) }
    }

    private func adoptPending(_ id: UUID) async {
        await Self.adoptPending(id, into: model, profiles: profiles, container: modelContext.container)
    }

    /// 领走恢复器为窗口 id `id` 留下的 Code 会话（本机的、SSH 主机的），几处 Code 并成一个（`consolidateCode`）。
    private static func adoptPending(_ id: UUID, into model: TerminalWindowModel, profiles: [ServerProfile],
                                     container: ModelContainer) async {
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
        if !remoteMacs.isActivated { remoteMacs.activate() }
        guard let mac = remoteMacs.mac(id: macID) else { return }
        let remote = model.addRemote(macID: macID, client: remoteMacs.acquireClient(for: mac))
        remote.macID = macID
        model.onRemoteDropped = { [remoteMacs] macID in remoteMacs.releaseClient(macID: macID) }
        remote.takeOver()
        Task { await remote.client.connectInteractively() }
    }
}

/// Code 窗口外壳的接线（自绘标题栏、⌘W、窗口位置、关窗确认、路由登记、窗口标题）。同终端窗口的
/// `TerminalWindowChromeBindings`，只是不登记成「开标签」的落点。
private struct CodeWindowChromeBindings: ViewModifier {
    let model: TerminalWindowModel
    let windowID: CodeWindowID?
    let title: String
    let isCatalog: Bool

    func body(content: Content) -> some View {
        content
            .background(WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor))
            .background(WindowTitleBinding(title: title))
            .background(WorkspaceCloseShortcutInstaller { window in
                model.handleCloseShortcut(window: window) { window.performClose(nil) }
            })
            .background(HeldWindowTrackerBinding(tracker: model.ssh.windowTracker))
            .background(HeldWindowTrackerBinding(tracker: model.local.windowTracker))
            // 关窗前先存旁边文件格里改了没存的，再问还有程序在跑的会话。
            .background(EditorWindowCloseGuardInstaller(models: { [model.ssh.filePreviewModel, model.local.filePreviewModel] }))
            .background(TerminalWindowCloseGuardInstaller(sessions: { model.sessions }, others: {
                model.local.tabs.panes.flatMap { $0.payload.codeTab?.chats ?? [] }.map(\.activity)
            }))
            .background(HostWindowProbe { [weak model] window in
                model?.hostWindow = window
                if let windowID, !isCatalog { CodeWindowRouter.shared.update(windowID: windowID.id, window: window) }
            })
            .background {
                // 本机的 shell 算进接回、退出、最近目录，但新开的本机 shell 不送进来。
                if let windowID, windowID.host == .local, !isCatalog {
                    LocalShellWindowRouterBinding(windowID: windowID.id, model: model.local, acceptsNewTabs: false)
                }
            }
    }
}
