import AppKit
import SwiftData
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

/// 工作区窗口的外壳：从环境里取几样东西交给 `WorkspaceWindowPage`。
struct WorkspaceWindowView: View {
    let windowID: WorkspaceWindowID?
    /// 界面画廊（`UICatalog`）注入的、已经摆好标签与假连接的模型：不恢复布局、不建连、不起遥测与 Agent 执行器，
    /// 关窗也不释放（会话由画廊收尾）。App 里恒为 false。
    private let isCatalog: Bool
    @State private var workspace: WorkspaceModel

    @Environment(\.modelContext) private var context
    @Environment(\.closeWindow) private var closeWindow
    @Environment(\.preferencesStore) private var store
    @Environment(ForwardingCoordinator.self) private var forwarding
    @Environment(TerminalSessionRegistry.self) private var registry

    init(windowID: WorkspaceWindowID?, catalogModel: WorkspaceModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        let model = catalogModel ?? WorkspaceModel(windowID: windowID)
        if catalogModel == nil { model.acceptsTerminalFilePreviews = true }
        _workspace = State(initialValue: model)
    }

    var body: some View {
        AppKitHost {
            WorkspaceWindowPage(windowID: windowID, workspace: workspace,
                                services: WindowServices(context: context, forwarding: forwarding, registry: registry, store: store, close: { closeWindow() }), isCatalog: isCatalog)
        }
        // 最小宽度：文件树最宽 320 + 中栏至少 480 + Agent 最宽 420，加上卡片外边距和栏线，留一点余量。
        .windowPageFrame(minWidth: 1280, minHeight: 720)
    }
}

/// 一个工作区窗口：绑定一台主机（由 `WorkspaceWindowID` 指定）。三栏同在一张卡里：左边文件树，中间预览在上、终端在下，
/// 右边 Agent；标题栏、状态栏画在画布上。
final class WorkspaceWindowPage: WindowPage {
    private enum Shown: Equatable { case restoring, missing, server(UUID) }

    private let windowID: WorkspaceWindowID?
    private let workspace: WorkspaceModel
    private let services: WindowServices
    private let isCatalog: Bool
    private let profiles: ModelQuery<ServerProfile>
    private let palette = CommandPaletteModel()
    private let openWindow = AppWindowOpener()
    private var didRestore = false
    private var saving: Task<Void, Never>?

    init(windowID: WorkspaceWindowID?, workspace: WorkspaceModel, services: WindowServices, isCatalog: Bool) {
        self.windowID = windowID
        self.workspace = workspace
        self.services = services
        self.isCatalog = isCatalog
        profiles = ModelQuery(services.context)
        super.init()
        let slot = PageSlot()
        fill(with: slot)
        observe(distinct: { [weak self] in self?.shown ?? .restoring }, apply: { [weak self] in slot.show(self?.view($0)) })
        fill(with: ExternalOpenLayer(target: { ExternalOpenLayer.Target(coordinator: workspace.externalOpen, files: workspace.fileBrowserModel) }, all: { [workspace.externalOpen] }))
        fill(with: CommandPaletteLayer(model: palette, search: { await Self.searchFiles($0, workspace) }) { [weak self] in self?.commandItems() ?? [] })
        connect()
    }

    /// 本窗口绑定的主机；查不到就是已经删了。
    private var server: ServerProfile? { windowID.flatMap { id in profiles.items.first { $0.id == id.serverID } } }
    private var title: String { server.map { ServerChromeTitle.serverTitle(serverName: $0.name, groupName: $0.group) } ?? "" }

    private var shown: Shown {
        if windowID == nil { return .restoring }
        return server.map { .server($0.id) } ?? .missing
    }

    private func view(_ shown: Shown) -> NSView {
        switch shown {
        // 系统恢复窗口的那一瞬间还没有身份。
        case .restoring: return StatusMessage.view(symbol: "clock", title: String(localized: "正在恢复…"))
        case .missing: return StatusMessage.view(symbol: "server.rack", title: String(localized: "主机已删除"))
        case .server(let id): return WorkspaceContent(workspace: workspace, server: { [weak self] in self?.server }, serverID: id, title: { [weak self] in self?.title ?? "" }, profiles: profiles, services: services,
                                                      onRequestCloseTab: { [weak self] in self?.requestCloseTab($0) })
        }
    }

    // MARK: - 接线

    private func connect() {
        let workspace = workspace
        wire([WorkspaceWindowChrome.ChromeView(background: WS.canvasNSColor), CloseShortcutMonitor { [weak self] in self?.handleCloseShortcut(window: $0) },
              // 主机密钥征询挂在窗口上：文件树收着时也能弹。
              HostKeySheetPresenter(relay: workspace.fileBrowserModel.hostKeyRelay),
              // 关窗前先存编辑器里改了没存的文件（自动保存还没到点的那一秒也算），再问还有程序在跑的终端。
              EditorCloseGuardView { [workspace.filePreviewModel] }, TerminalCloseGuardView { workspace.terminalSessions },
              HostWindowProbe { [weak workspace] in workspace?.hostWindow = $0 }])
        bindTitle { [weak self] in self?.title ?? "" }
        observe(changes: { workspace.focusedTerminalSessionID }, apply: { _ in workspace.syncFocusedTerminalSession() })
        // 打开 store / CloudKit 导入的瞬间主机可能短暂查不到，查得到了再恢复、接 Agent。
        observe(distinct: { [weak self] in self?.server?.id }, apply: { [weak self] in if $0 != nil { self?.serverArrived() } })
        // 快捷命令「AI 介入」：欢迎页把命令入队并打开本窗口；窗口已经开着时靠序号变化接。
        observe({ QuickCommandInbox.shared.serial }, apply: { [weak self] _ in self?.takeQuickCommand() })
        // 布局、Agent 输入框变了，停半秒存一次快照。
        observe(changes: { workspace.autosaveStructureSnapshot() }, apply: { [weak self] _ in self?.scheduleSave() })
        observe(changes: { workspace.assistantModel.input }, apply: { [weak self] _ in self?.scheduleSave() })
        observe(changes: { workspace.fileBrowserModel.state == .browsing }, apply: { if $0 { Task { await workspace.filePreviewModel.loadRestoredBuffersIfNeeded() } } })

        onCommand(.splitFocusedPaneVertical) { workspace.splitActivePane(direction: .vertical) }
        onCommand(.splitFocusedPaneHorizontal) { workspace.splitActivePane(direction: .horizontal) }
        onCommand(.toggleLeftSidebar) { workspace.toggleLeftSidebar() }
        onCommand(.toggleRightInspector) { workspace.toggleRightInspector() }
        onCommand(.newTerminalTab) { [weak self] in if let server = self?.server { workspace.openServer(profileID: server.id, title: server.name) } }
        onKeyNotification(.openRemoteFile) { [weak self] in self?.openRemoteFile($0) }
        // 编辑器聚焦时通知里带着正在编辑的那个（分屏下精确保存它）；菜单点击时回落到当前标签。
        onKeyNotification(.savePreviewBuffer) { info in
            let requested = info[SavePreviewBufferKey.bufferID] as? UUID
            guard let id = requested ?? workspace.filePreviewModel.activeBufferID ?? workspace.activeTerminalFileBufferID, workspace.filePreviewModel.owns(id) else { return }
            Task { await workspace.filePreviewModel.saveInteractively(id) }
        }
    }

    override func appeared() {
        if let windowID { workspace.attachSessionRegistry(services.registry, windowID: windowID.id, windowKind: TerminalWindowKind.workspace) }
        workspace.syncFocusedTerminalSession()
        if !isCatalog { workspace.telemetryModel.start() }
        serverArrived()
    }

    override func keyChanged() {
        if let windowID { services.registry.setKeyWindow(windowID: windowID.id, isKey: isKey) }
    }

    override func closed() {
        saving?.cancel()
        // 拖着分栏关窗（没等到松手）：现值也存下来。
        workspace.commitLayoutDrag()
        save()
        if !isCatalog { workspace.dispose() }
    }

    private func serverArrived() {
        guard window != nil, let server, let windowID else { return }
        takeQuickCommand()
        guard !isCatalog, !didRestore else { return }
        didRestore = true
        // Agent run_command 真实执行器：解析一次认证材料并注入。解析失败（缺密码 / 私钥等）时留 nil，Agent 不提供工具。
        workspace.assistantModel.executor = (try? WorkspaceCommandExecutorFactory.make(server: server, container: services.context.container))?.executor
        Task { [weak self] in await self?.restore(server: server, windowID: windowID) }
    }

    /// 载入本窗口存下的布局，没有就开一个默认终端标签。在原来的模型上改，不换实例：文件树拿着它的 `fileBrowserModel`。
    private func restore(server: ServerProfile, windowID: WorkspaceWindowID) async {
        let container = services.context.container
        let held = await SSHSessionRestorer.shared.claim(windowID: windowID.id)
        let known = Set(profiles.items.map(\.id))
        // 指向已删除主机的窗格恢复时就剪掉，不会变成一个卡住的死窗格。关了「恢复布局」只是不载入，照样存。
        if services.store.object(forKey: DefaultsKey.restoreTerminalSession) as? Bool ?? true, let snapshot = WorkspaceStore(windowID: windowID).load() {
            workspace.restore(from: snapshot, knownServerIDs: known)
        }
        // 还活着的 SSH 会话不跟「恢复布局」这个开关走：里面的程序还在跑，不能丢。
        workspace.adoptHeldSessions(held, knownServerIDs: known)
        workspace.reattachHeldSessions(held, profiles: profiles.items, modelContainer: container)
        if workspace.terminalTabs.isEmpty { workspace.openServer(profileID: server.id, title: server.name) }
        // 连别的主机的终端里 ⌘ 点的路径开在终端区，按那个终端的主机读（侧栏那台的进预览区）。
        workspace.makeFileProvider = WorkspaceModel.liveFileProvider(container: container)
        workspace.connectCodeRun = WorkspaceModel.liveCodeRunConnector(container: container)
        await workspace.connectSharedSFTP(profile: server, modelContainer: container)
        if workspace.fileBrowserModel.state == .browsing { await workspace.filePreviewModel.loadRestoredBuffersIfNeeded() }
    }

    private func scheduleSave() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.save() }
        }
    }

    private func save() {
        guard let windowID else { return }
        let snapshot = workspace.snapshot(), store = WorkspaceStore(windowID: windowID)
        Task.detached(priority: .utility) { try? store.save(snapshot) }
    }

    /// 露出 Agent 并把命令填进输入框（用户看过再发）。不覆盖正在写的内容：有内容就换行追加。
    private func takeQuickCommand() {
        guard window != nil, let id = server?.id, let command = QuickCommandInbox.shared.take(for: id) else { return }
        workspace.uiState.rightInspectorPresented = true
        let existing = workspace.assistantModel.input
        workspace.assistantModel.input = existing.isEmpty ? command : existing + (existing.hasSuffix("\n") ? "" : "\n") + command
    }

    // MARK: - 打开远程文件

    /// 文件树里点了一个文件（或命令面板里选了一个）。
    private func openRemoteFile(_ info: [AnyHashable: Any]) {
        guard let path = info["path"] as? String else { return }
        let size = info["size"] as? Int64, modified = info["mtime"] as? Date, asPreview = info["preview"] as? Bool ?? false, files = workspace.filePreviewModel
        func open() { Task { await files.open(path: path, fileSize: size, mtime: modified, asPreview: asPreview) } }
        switch WorkspaceRemoteFileOpenGate.decision(forPath: path, size: size) {
        case .openDirectly:
            open()
        case .unsupportedType(let ext):
            // 单击只是在浏览目录，逐个文件弹框没法用：照旧开一个临时标签，由预览区写「不支持」。双击、命令面板是明确要打开它。
            guard !asPreview else { return open() }
            offerExternalOpen(path, size: nil, title: String(localized: "不支持的文件类型"),
                              message: String(localized: ".\(ext) 文件不是文本，无法预览。可以用本机应用打开（保存后自动上传回主机），或下载到本地。"))
        case .block:
            guard let size else { return }
            offerExternalOpen(path, size: size, title: String(localized: "文件太大"),
                              message: String(localized: "文件大小 \(UFormat.bytes(size))，超过 50 MB 预览上限。可以用本机应用打开（保存后自动上传回主机），或下载到本地。"))
        case .confirmLargeFile:
            guard let size else { return }
            confirm(String(localized: "文件较大，可能卡顿。继续打开？"), UFormat.bytes(size), action: String(localized: "继续")) { open() }
        }
    }

    /// 打不开的文件只剩「打开 / 下载… / 取消」（叫法见 `RemoteFileAction`）。「打开」对数据库文件会交给 uTable。
    private func offerExternalOpen(_ path: String, size: Int64?, title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in [String(localized: "打开"), String(localized: "下载…"), String(localized: "取消")] { alert.addButton(withTitle: button) }
        present(alert) { [workspace] in
            switch $0 {
            case .alertFirstButtonReturn: Task { await workspace.externalOpen.open(remotePath: path) }
            case .alertSecondButtonReturn: RemoteFileDownload.saveAs(remotePath: path, size: size, using: workspace.fileBrowserModel)
            default: break
            }
        }
    }

    // MARK: - 关闭

    /// 关闭一个文件标签（标签上的 ×、⌘W）。参数是**标签** id：同一个文件可以在两个组里各有一个标签，只有关掉最后一个
    /// 才会丢内容，所以只有那时才先存（自动保存开着）或问（关着）。
    private func requestCloseTab(_ tabID: UUID) {
        let model = workspace.filePreviewModel
        guard let (buffer, isLastReference) = model.closeContext(forTab: tabID) else { return }
        if isLastReference { model.closeAfterSaving(buffer) { model.closeTab(tabID) } } else { model.closeTab(tabID) }
    }

    /// ⌘W：按键盘焦点先关当前文件标签 / 终端活动标签；都没有可关时才关窗口。
    private func handleCloseShortcut(window: NSWindow) {
        switch workspace.closeIntent(focusedRegion: WorkspaceCloseShortcut.focusRegion(in: window)) {
        case .closeFileBuffer: workspace.filePreviewModel.activeTabID.map(requestCloseTab)
        // 前台是 Code 标签页、右边显示着它里面的会话时只结束那个会话；否则关活动组的前台标签。终端区空掉不关窗口。
        case .closeTerminalActiveTab: workspace.handleTerminalCloseShortcut(window: window)
        case .closeWindow: window.performClose(nil)
        }
    }

    // MARK: - 命令面板

    /// 主机（在本窗口开新标签）、最近文件、命令、设置。
    private func commandItems() -> [CommandPaletteItem] {
        guard let server else { return [] }
        let openWindow = openWindow, workspace = workspace, all = profiles.items
        return WorkspaceCommandPaletteFactory.items(profiles: all, workspace: workspace, actions: .init(
            openWelcome: { openWindow(id: "welcome") }, openGroups: { openWindow(id: "groups") }, openImport: { openWindow(id: "import") }, openSettings: { openWindow(id: SettingsWindow.id) },
            openCodeTab: { WorkspaceCodeEntry.open(workspace: workspace, fallback: server, profiles: all) }))
    }

    /// 按关键词在远端找文件：文件打开预览，目录进文件树。
    private static func searchFiles(_ query: String, _ workspace: WorkspaceModel) async -> [CommandPaletteItem] {
        let browser = workspace.fileBrowserModel
        guard let sftp = browser.sftpProvider else { return [] }
        // SFTP 把 "." 解析为会话起始目录（通常是家目录）；失败回落当前浏览路径。
        let home = (try? await sftp.realPath(".")) ?? browser.currentPath
        let hits = (try? await RemoteFileSearch.search(query: query, home: home, provider: sftp)) ?? []
        return hits.map { WorkspaceCommandPaletteFactory.mapHitToItem($0, workspace: workspace) }
    }
}

/// 工作区窗口里绑定着主机时的内容：标题栏、三栏、状态栏。
private final class WorkspaceContent: SettingsSectionView {
    /// Agent 第一次露出时才接：它一接上就去各服务拉模型列表。
    private var agent: AgentPanelLink?

    init(workspace: WorkspaceModel, server: @escaping () -> ServerProfile?, serverID: UUID, title: @escaping () -> String, profiles: ModelQuery<ServerProfile>, services: WindowServices,
         onRequestCloseTab: @escaping (UUID) -> Void) {
        let context = services.context
        super.init()
        let titleBar = WorkspaceTitleBar(workspace: workspace, title: title, forwardCount: { services.forwarding.activeCount(forServer: serverID) }) {
            AppWindowOpener()(value: PortForwardWindowID(id: UUID(), serverID: serverID))
        }
        let preview = PreviewArea(model: workspace.filePreviewModel, onRequestClose: onRequestCloseTab)
        let terminal = UDDialogStack.group([Self.terminalTabs(workspace, server: server, profiles: profiles),
                                            TerminalAreaPage(workspace: workspace, host: { server().map { TerminalArea.Host(id: $0.id, name: $0.name) } },
                                                             context: TerminalPaneContext(context: context, profiles: profiles, store: services.store))], spacing: 0)
        let columns = WorkspaceColumns(workspace: workspace, sidebar: {
            // 文件树第一次露出时才连。
            if let server = server() { Task { await workspace.fileBrowserModel.connect(profile: server, modelContainer: context.container) } }
            return FileSidebarPage(model: workspace.fileBrowserModel)
        }, center: WorkspaceCenter(workspace: workspace, preview: preview, terminal: terminal), inspector: { [weak self] in
            let link = AgentPanelLink(model: workspace.assistantModel, context: context, store: services.store, serverContext: { server().map(workspace.assistantContext) ?? "" }, serverName: { server()?.name ?? "" })
            self?.agent = link
            return AssistantPage(model: workspace.assistantModel, input: link.input, feed: AgentChatFeed(model: workspace.assistantModel), context: context)
        })
        let box = NSView()
        box.setContentHuggingPriority(.init(1), for: .vertical)
        box.fill(with: CardView(columns), insets: NSEdgeInsets(top: 0, left: UD.Layout.cardInset, bottom: 0, right: UD.Layout.cardInset))
        fill(with: FillView(UDNSColor.pageBg))
        fill(with: UDDialogStack.group([titleBar, box, StatusBarView(workspace: workspace, profiles: profiles)], spacing: 0))
    }

    /// 终端区卡片顶上的标签条。「＋」连本窗口绑定的那台。
    private static func terminalTabs(_ workspace: WorkspaceModel, server: @escaping () -> ServerProfile?, profiles: ModelQuery<ServerProfile>) -> NSView {
        func byID() -> [UUID: ServerProfile] { Dictionary(profiles.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        // 开当前窗格所在主机的 Code 窗口（一个窗格都没有就是本窗口绑定的那台）。
        let code = WindowIconButton(CodeTabButton.icon, CodeTabButton.title) { if let server = server() { WorkspaceCodeEntry.open(workspace: workspace, fallback: server, profiles: profiles.items) } }
        let split = WindowIconButton("rectangle.split.2x1", String(localized: "向右分屏")) { workspace.splitActivePane(direction: .horizontal) }
        return TerminalTabBar(placement: .card, windowID: workspace.tabStripID, strip: workspace.terminalTabs.strip, descriptor: { id in
            workspace.terminalTabs.stripDescriptor(id) { TerminalArea.descriptor(for: $0, profiles: byID()) } ?? UPaneTabDescriptor(title: "")
        }, onRequestCloseTab: { workspace.requestCloseWindowTab($0) },
        newTab: NewTabButton.make(String(localized: "新建终端标签页（⌘T）")) { if let server = server() { workspace.openServer(profileID: server.id, title: server.name) } },
        trailing: UDDialogStack.row([code, split], spacing: 4), tabMenu: { TerminalTabMenu.ssh(workspace, $0, profiles: byID()) })
    }
}
