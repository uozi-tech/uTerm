import UPaneGroups
import UPaneTree
import AgentKit
import AppKit
import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 终端区标签的载荷就是 `PaneModel` —— 一条终端会话与一个标签 1:1，不可共享。
typealias TerminalTab = UPaneTab<PaneModel>

/// `UPaneGroups` 的 5 投放区。app 自己也有一个同名 `PaneDropZone`
/// （`Views/PaneDropZone.swift`，预览区仍在用），同模块类型会遮蔽导入的同名类型，
/// 故终端区一律用这个别名指组件那一个。
typealias GroupDropZone = UPaneGroups.PaneDropZone

/// 终端区那一套 `UPaneGroups` 参数里**唯一需要反复权衡**的一项，单独拎出来，
/// 免得散落在多处。
enum TerminalPaneAreaTuning {
    /// 终端区的保活策略。
    ///
    /// **暂定 `.activeTabPerGroup`，待 Release 构建复测确认。** 曾有一轮实测说
    /// 「隐藏但挂载的终端在全速重绘、拍平挂载太贵」，但那轮跑的是 **Debug** 构建，
    /// 而 VT 解析成本 Debug 与 Release 实测差 9.4×，绘制的加速比未知 —— 结论可能
    /// 反转成「可以用 `.allTabs`」。见 uAppKit `docs/pane-groups-design.md` §3.1
    /// 与「未确认清单」第 2 条。
    ///
    /// 改成 `.allTabs` 只需要动这一行：切标签会从「重挂 NSView」变成「纯透明度
    /// 翻转」，scrollback 两种取法都不丢（`GhosttyHostView` 本来就复用
    /// `TerminalSession` 持有的那个 NSView，重挂只是 attach/detach）。
    static let keepAlive: UPaneGroupsPolicy.KeepAlive = .activeTabPerGroup
}

/// 整个终端工作区：终端区的标签 + 三栏 UI 状态 + 左/右栏的内置 model。
///
/// 终端区是浏览器 / iTerm2 的模型：一条标签条，**每个标签里一棵分屏树**（`TerminalTabsModel`），
/// 树里每格一个窗格。终端窗口把标签条画在标题栏里，工作区窗口画在终端区顶上。
@MainActor
@Observable
final class WorkspaceModel {
    /// 终端区的标签。所有开 / 关 / 切 / 分屏 / 拖拽都走它。
    let terminalTabs = TerminalTabsModel<PaneModel>()
    /// 终端区里由终端打开的文件格归哪个会话（Code 标签页按显示的会话收起 / 放回）。
    @ObservationIgnored let filePaneOwners = TerminalFilePaneOwners<PaneModel> { $0.isTerminal ? $0.id : nil }
    /// 终端区标签条的身份（拖拽状态按它认「同一条标签条」）。
    @ObservationIgnored let tabStripID = UUID()

    /// 本窗口绑定的服务器。没有活动标签时（区域空掉、或分屏按钮开在空组上）的
    /// 回落来源，由 `TerminalArea` 注入。
    /// `@ObservationIgnored`：是接线不是状态，改它不该让任何视图失效。
    @ObservationIgnored private(set) var defaultServerProfileID: UUID?
    @ObservationIgnored private(set) var defaultServerTitle: String = String(localized: "终端", comment: "终端标签页的默认标题")

    /// 三栏 UI 状态：sidebar 折叠 / inspector 显隐 / 预览-终端比例。持久化进 snapshot。
    var uiState = WorkspaceUIState()

    /// 拖动分栏时的现值（见 `WorkspaceLayoutDrag`）。`let`：变的是它里面的值，只有读那几项的视图跟着重算。
    let layoutDrag = WorkspaceLayoutDrag()

    /// 松手：拖动中的现值写回 `uiState`（持久化），清空现值。没在拖就什么都不做。
    func commitLayoutDrag() {
        var ui = uiState
        if let width = layoutDrag.sidebarWidth { ui.sidebarWidth = width }
        if let width = layoutDrag.inspectorWidth { ui.inspectorWidth = width }
        if let ratio = layoutDrag.previewRatio { ui.previewTerminalRatio = ratio }
        if ui != uiState { uiState = ui }
        if layoutDrag.sidebarWidth != nil { layoutDrag.sidebarWidth = nil }
        if layoutDrag.inspectorWidth != nil { layoutDrag.inspectorWidth = nil }
        if layoutDrag.previewRatio != nil { layoutDrag.previewRatio = nil }
    }

    /// 左 sidebar 的 SFTP 浏览器 model；与 workspace 同生命周期。
    let fileBrowserModel: FileBrowserModel

    /// 右 inspector 的 AI 助手 model；与 workspace 同生命周期，
    /// 避免 inspector toggle 时丢失 chat 历史。
    let assistantModel = AssistantModel()

    /// 预览/编辑区的 model；与 workspace 同生命周期。Spec 2A §1.3。
    let filePreviewModel: FilePreviewModel

    /// 底部状态栏的远程遥测 model；与 workspace 同生命周期。复用 SFTP 连接轮询
    /// /proc 等，不碰终端 PTY。
    let telemetryModel: TelemetryModel

    /// 远端文件「在本机打开」：数据库交给 uTable，其余下载后交外部应用并监听回传。
    let externalOpen: ExternalOpenCoordinator

    /// 当前 workspace 内正在拖拽的源。用于 drop 时同步分发，避免依赖
    /// `NSItemProvider.loadDataRepresentation` 的异步回调决定 UI 是否更新。
    private(set) var dragSource: WorkspaceDragSource?

    @ObservationIgnored private var dragEndPollTask: Task<Void, Never>?
    @ObservationIgnored private var agentBackgroundRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var agentRefreshGeneration = UUID()

    /// `dispose()` 时冻结的最后一份快照。窗口拆除时 `.onDisappear` 会同时触发
    /// 「释放资源」与「保存快照」两条路径，SwiftUI 不保证先后；先跑 dispose 会把
    /// `TabModel.panes` 清空，之后再取快照就丢掉了整棵布局树 —— 历史上还会给每个
    /// 叶子写进一个随机 `serverProfileID`，于是下次打开工作区恢复出一个永远
    /// 「服务器配置已被删除」的终端。dispose 前冻结一份，之后一律返回它。
    @ObservationIgnored private var frozenSnapshot: WorkspaceSnapshot?
    @ObservationIgnored private var layoutWriter: HeldLayoutWriter?
    /// 终端窗口的位置跟布局一起存；接回时照它还原（工作区窗口由系统恢复，不挂它）。
    @ObservationIgnored let windowTracker = HeldWindowTracker()
    /// 终端标签的会话 id（`PaneModel.id`，不是标签 id）；文件标签、Code 标签页不是会话，为 nil。
    /// 手机远控的标签顺序按它（`setTabOrder` / `setArranger`）。
    static let heldSessionID: (TerminalTab) -> UUID? = { $0.payload.isTerminal ? $0.payload.id : nil }

    /// 写进保持进程布局的标签 id：终端标签是会话 id，Code 标签页是它自己的 id（`PaneModel.id`；它是什么、里面跑着
    /// 哪些会话记在 `HeldSessionLayout.codeTabs`），重启后都在原位接回。文件标签不进布局。
    static let layoutTabID: (TerminalTab) -> UUID? = {
        $0.payload.isTerminal || $0.payload.codeTab != nil ? $0.payload.id : nil
    }

    /// `tabStrip`：和别的标签模型共用的标签条（终端窗口里 SSH 与本机标签混排，`TerminalWindowModel`）。
    init(windowID: WorkspaceWindowID? = nil,
         fileBrowserModel: FileBrowserModel = FileBrowserModel(),
         tabStrip: TerminalTabStrip? = nil) {
        self.fileBrowserModel = fileBrowserModel
        // 分屏按钮不限组数（uTerm 一向无上限，与 uTable 的 3 组封顶不同）；
        // 组丢掉最后一个标签就塌缩，但整棵树的最后一个组留着显示
        // 「没有打开的终端标签」空态 —— 那正是旧 `TerminalArea` 的空态。
        // 按 windowID 命名 recents 文件；windowID 为 nil（测试）走临时目录。
        let store: RecentFilesStore
        if let wid = windowID {
            store = RecentFilesStore(windowID: wid)
        } else {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("uTermTests-\(UUID().uuidString)", isDirectory: true)
            store = RecentFilesStore(rootDirectory: tmp,
                                     fileName: "recents-\(UUID().uuidString).json")
        }
        // FilePreviewModel 取 SFTP provider 走 fileBrowserModel —— 用 closure 延迟
        // 取（fileBrowserModel 在 init 中先初始化，对 self 不可用直到 init 完成；
        // 但 RecentFilesStore 与 sftpProvider closure 都不需要立即捕获 self。）
        self.filePreviewModel = FilePreviewModel(
            recentsStore: store,
            sftpProvider: { [weak fileBrowserModel] in fileBrowserModel?.sftpProvider })
        // 遥测复用 SFTP 的连接（同 FilePreviewModel 的延迟取法）。
        self.telemetryModel = TelemetryModel(
            provider: { [weak fileBrowserModel] in fileBrowserModel?.sftpProvider })
        self.externalOpen = ExternalOpenCoordinator(
            provider: { [weak fileBrowserModel] in fileBrowserModel?.sftpProvider },
            host: { [weak fileBrowserModel] in fileBrowserModel?.connectedHost })

        // Agent 的 run_command 可以通过任意 shell 语法改动远端文件。命令结算后先
        // 刷新左侧目录（也负责断线重连），再重读已打开的安全 buffer。
        assistantModel.onCommandExecutionFinished = { [weak self] in
            await self?.refreshAfterAgentCommandAttempt()
        }
        if let tabStrip { terminalTabs.share(tabStrip) }
        wireTerminalGroups()
    }

    /// 标签模型的钩子。组件对载荷零操作，会话生命周期全在这里收口。
    private func wireTerminalGroups() {
        // 窗格被移出模型 = 那条会话该关（关 PTY + 解 host-key relay）。
        // 文件窗格的 `dispose()` 自带 no-op 守卫：buffer 归 FilePreviewModel 所有，
        // 关掉一个引用它的终端标签不该把它释放掉。
        terminalTabs.onPaneRemoved = { [weak self] removed, remaining in
            removed.payload.dispose()
            guard let self else { return }
            self.filePaneOwners.forget(removed.id)
            // Code 标签页关掉：它收着的别的会话的文件一起放掉。
            if removed.payload.codeTab != nil {
                self.releaseFilePanes(self.filePaneOwners.closeCodeTab(removed.id), savingFirst: true)
            }
            // 终端区里由终端打开的文件：最后一个引用它的窗格关掉时放掉文档（要存的关之前已经问过）。
            self.releaseFilePanes([removed], savingFirst: false)
        }
        // 分屏（⌘D）开的新格里放一条新会话，连分屏起点那个窗格的主机（文件窗格、Code 标签页也算它那台）。
        terminalTabs.makePaneForSplit = { [weak self] origin in
            guard let self, let seed = self.splitSeedServer(origin: origin?.payload) else { return nil }
            return TerminalTab(payload: self.makePane(serverProfileID: seed.id, tabTitle: seed.title))
        }
        // 布局写进每条 SSH 会话的 holder 归属：重启后没有工作区快照可用时（纯终端窗口、关了自动恢复）
        // 按它放回标签的顺序与分屏。文件标签不是会话，不进布局。
        // Code 标签页记成它自己的 id，里面跑着哪些会话记在 `codeTabs`：重启后它和里面的会话回到原位。
        let layoutWriter = HeldLayoutWriter(tabs: terminalTabs, id: Self.layoutTabID, codeTabs: { [weak self] in
            self?.codeTabRecords() ?? []
        }) { [weak self] layout in
            // Code 标签页里跑着的会话也各存一份：窗口里只剩它们时也接得回来。
            for pane in self?.terminalPanes ?? [] { pane.updateLayout(layout) }
        }
        windowTracker.onChange = { [weak layoutWriter] in layoutWriter?.noteWindow($0) }
        self.layoutWriter = layoutWriter
    }

    /// 分屏时新会话连哪台服务器：跟随分屏起点那个窗格，没有时回落到本窗口绑定的服务器。
    private func splitSeedServer(origin: PaneModel?) -> (id: UUID, title: String)? {
        if let origin {
            return (origin.serverProfileID, origin.tabTitle ?? defaultServerTitle)
        }
        guard let id = defaultServerProfileID else { return nil }
        return (id, defaultServerTitle)
    }

    /// 由 `TerminalArea` 注入本窗口绑定的服务器。
    func bindDefaultServer(id: UUID, title: String) {
        defaultServerProfileID = id
        defaultServerTitle = title
    }

    private func refreshAfterAgentCommandAttempt() async {
        let expectedGeneration = agentRefreshGeneration
        // 关键顺序保持：文件树原始列表先发布，再重读当前可见文件，最后才允许 Agent 续轮。
        await fileBrowserModel.refreshListingAfterRemoteCommand()
        guard agentRefreshGeneration == expectedGeneration else { return }
        let generation = await filePreviewModel.refreshVisibleAfterRemoteCommand()
        guard agentRefreshGeneration == expectedGeneration else { return }

        // owner/group 补全由 FileBrowserModel 自己后台完成；非活动 buffer 也不阻塞续轮。
        agentBackgroundRefreshTask?.cancel()
        agentBackgroundRefreshTask = Task { [weak preview = filePreviewModel] in
            await preview?.refreshInactiveAfterRemoteCommand(generation: generation)
        }
    }

    /// 从持久化快照重建工作区。便利构造器 —— 内部走 restore(from:) 走同一条路径。
    /// 不接 windowID（测试场景多用），recents 走临时目录。生产代码用 init(windowID:) +
    /// 后续 restore(from:)。
    convenience init(snapshot: WorkspaceSnapshot) {
        self.init(windowID: nil)
        restore(from: snapshot)
    }

    /// 把快照恢复到当前实例：替换 tabs、activeTabID、uiState。
    /// 不替换 fileBrowserModel/assistantModel —— 让 SFTPSidebar/AgentSidebar
    /// 的 .task(id:) 持有的引用始终稳定，避免「窗口实例换了但 view 的 task
    /// 不重启」的卡死。
    ///
    /// `knownServerIDs` 非空时用作白名单：指向不存在服务器的标签直接丢弃，标签被
    /// 丢光的组也一并丢弃。旧版本写坏的快照（叶子是随机 UUID）会在这里被清掉，
    /// 调用方随后靠「没有标签就开一个」兜底出一个真正可用的终端，而不是恢复出一个
    /// 永远卡在「服务器配置已被删除」的窗格。传空集合表示跳过校验（测试场景，或
    /// ServerProfile 尚未载入时不做误判）。
    func restore(from snapshot: WorkspaceSnapshot, knownServerIDs: Set<UUID> = []) {
        agentRefreshGeneration = UUID()
        agentBackgroundRefreshTask?.cancel()
        agentBackgroundRefreshTask = nil
        // 先 dispose 旧标签的资源（实践中 restore 通常在空 model 上调用，但保留
        // 正确语义供未来「重连 / 切换布局」复用）。整体替换不走 `onPaneRemoved`，所以这里手动 dispose。
        for tab in terminalTabs.panes { tab.payload.dispose() }
        terminalTabs.reset()

        // 终端区：新快照直接吃 `terminalTabs`；更早的两种格式迁移过来，见 `WorkspaceSnapshot.terminalTabsForRestore`。
        //
        // 白名单剪枝在下面这个 `make` 闭包里，对各种格式一视同仁：返回 nil 的窗格丢掉 → 分屏只剩一侧就把那一侧上提
        // → 整个标签都没剩下就不留，由调用方「没有标签就开一个」兜底。
        // **绝不给缺失项回落一个随机 UUID。**
        terminalTabs.restore(snapshot.terminalTabsForRestore) { tabSnap in
            guard knownServerIDs.isEmpty || knownServerIDs.contains(tabSnap.serverProfileID)
            else { return nil }
            return TerminalTab(payload: self.makePane(id: tabSnap.sessionID, serverProfileID: tabSnap.serverProfileID,
                                                      tabTitle: tabSnap.title))
        }

        if let ui = snapshot.uiState {
            self.uiState = ui
        }
        if let path = snapshot.fileBrowserPath {
            fileBrowserModel.restoreCurrentPath(path)
        }
        filePreviewModel.restoreOpenFiles(snapshot.openFiles, activeIndex: snapshot.activeFileIndex)
        assistantModel.restore(from: snapshot.agentState)
    }

    /// 窗口关闭时调用：释放 tab 内所有窗格 + 左 sidebar 的 SFTP 会话 +
    /// 预览 buffers，同时停止 Agent 的模型请求和自动续轮。
    func dispose() {
        layoutWriter?.stop(flushingPending: TerminalQuitPolicy.shared.isQuitting)
        agentRefreshGeneration = UUID()
        // 拆资源之前先把快照冻结：之后 tab.disposeAll() 会清空 panes 映射，
        // 再取快照就只剩空布局（见 `frozenSnapshot`）。
        if frozenSnapshot == nil {
            frozenSnapshot = makeSnapshot(agentState: assistantModel.snapshot())
        }
        endDrag()
        assistantModel.dispose()
        agentBackgroundRefreshTask?.cancel()
        agentBackgroundRefreshTask = nil
        for tab in terminalTabs.panes { tab.payload.dispose() }
        // 窗格各自注销了会话；这里再把本窗口的 key/focus 状态从注册表里抹掉。
        if let registrar = sessionRegistrar {
            registrar.registry.forgetWindow(registrar.windowID)
        }
        externalOpen.dispose()
        fileBrowserModel.dispose()
        filePreviewModel.dispose()
        // 终端区开文件用的 SFTP 会话（共享连接池里的租约）一并归还。
        let providers = Array(fileProviders.values)
        fileProviders.removeAll()
        makeFileProvider = nil
        Task { for provider in providers { await provider.close() } }
        telemetryModel.stop()
    }

    /// 每次向工作区 Agent 发送消息时使用的实时上下文。活动文件来自预览模型，因而
    /// 切换编辑标签或分屏焦点后，Agent 能直接定位当前窗口对应的远端绝对路径。
    func assistantContext(for server: ServerProfile) -> String {
        var lines = [String(localized: "主机：\(server.name)（\(server.displayEndpoint)）",
                            comment: "附给 Agent 的上下文：当前主机名与地址")]
        if let path = filePreviewModel.activeBuffer?.remotePath {
            lines.append(String(localized: "当前文件：\(path)", comment: "附给 Agent 的上下文：当前打开的远端文件"))
        }
        return lines.joined(separator: "\n")
    }

    /// 折叠/展开左 sidebar —— 任何非 `.detailOnly` 状态都归到 `.detailOnly`；
    /// `.detailOnly` 归到 `.all`。这样窗口被 SwiftUI 自动 reflow 成 `.doubleColumn`
    /// 等中间态时，切换仍能可靠地隐藏/展开（Fix #5）。
    func toggleLeftSidebar() {
        uiState.leftSidebarVisibility = (uiState.leftSidebarVisibility == .detailOnly) ? .all : .detailOnly
    }

    /// 折叠/展开右 inspector。
    func toggleRightInspector() {
        uiState.rightInspectorPresented.toggle()
    }

    /// 当前标签里活动窗格的终端会话；没有则返回 nil。工具栏徽标与状态栏按此决定要不要渲染。
    func focusedTerminalSession() -> TerminalSession? {
        guard let pane = terminalTabs.activePane?.payload else { return nil }
        // Code 标签页：右边正显示的那个终端；看着记录时没有。
        if let code = pane.codeTab { return (code.displayedTerminal as? PaneModel)?.session }
        return pane.session
    }

    // MARK: - 跨窗口会话注册表（CLI 的 terminals / terminal-read / terminal-send）

    /// 本窗口发给旗下窗格的登记凭条。窗口视图注入注册表后才有值 ——
    /// 单测 / 预览里为 nil，注册全链路是 no-op。
    /// `@ObservationIgnored`：是接线不是状态。
    @ObservationIgnored private(set) var sessionRegistrar: TerminalSessionRegistrar?

    /// 由 `TerminalRegistryBinding`（窗口视图上挂的 ViewModifier）调用。
    ///
    /// 幂等：重复注入同一份凭条只会把现有窗格再 stamp 一遍。之所以要 stamp
    /// **已存在**的窗格，是因为窗口视图的 `.task` 与窗格自己的建连 `.task` 谁先跑
    /// SwiftUI 不保证 —— 晚到的凭条要能把已经连上的窗格补登记（`PaneModel.adopt`）。
    func attachSessionRegistry(
        _ registry: TerminalSessionRegistry,
        windowID: UUID,
        windowKind: String
    ) {
        let registrar = TerminalSessionRegistrar(
            registry: registry, windowID: windowID, windowKind: windowKind,
            customTitle: { [weak self] paneID in self?.tabTitle(paneID: paneID) })
        sessionRegistrar = registrar
        for pane in terminalPanes { pane.adopt(registrar: registrar) }
        // 手机远控关标签时「同时关闭 Mac 上的终端」走这里。
        registry.setCloser(forWindow: windowID) { [weak self] paneID in
            self?.closeTerminal(paneID: paneID) ?? false
        }
        // 点系统通知回到标签走这里。
        registry.setRevealer(forWindow: windowID) { [weak self] paneID in
            self?.revealTerminal(paneID: paneID) ?? false
        }
        // 手机远控按 Mac 上的标签顺序排标签：取写进 holder 的同一份布局。
        registry.setTabOrder(forWindow: windowID) { [weak self] in
            self?.terminalTabs.paneOrder(id: Self.heldSessionID) ?? []
        }
        // 手机远控上亲手排过 Mac 的标签：这个窗口跟着排。
        registry.setArranger(forWindow: windowID) { [weak self] order in
            self?.terminalTabs.arrangeTabs(by: order, id: Self.heldSessionID)
        }
        // 一台主机只开一个 Code 标签页：别的窗口要开这台主机的，切到这里的那个。
        registry.setCodeTabFocuser(forWindow: windowID) { [weak self] host, directory in
            guard let self, let id = self.focusCodeTab(host: host, directory: directory) else { return nil }
            (self.hostWindow ?? self.terminalPanes.lazy.compactMap { $0.session.ghostty.view.window }.first)?
                .bringToFront()
            return id
        }
        // 手机远控把这个窗口的 Code 标签页（SSH 主机的）镜像过去（63 号消息），请 Mac 在里面做事时在这里找（64 号）。
        registry.setCodeTabs(forWindow: windowID) { [weak self] in self?.remoteCodeTabs() ?? [] }
        registry.setCodeTabWorkspace(forWindow: windowID, self)
        syncTerminalTitles()
    }

    /// 关掉某个终端窗格所在的标签（`onTabRemoved` 会 dispose 它、断开连接）。返回 false = 没有这个窗格。
    @discardableResult
    func closeTerminal(paneID: UUID) -> Bool {
        if let (_, code) = codeTab(running: paneID) { return code.end(paneID) }
        guard let tab = terminalTabs.panes.first(where: { $0.payload.id == paneID }) else { return false }
        return terminalTabs.closePane(tab.id)
    }

    /// 把某个终端窗格的标签切到前台并带出窗口。返回 false = 没有这个窗格。
    /// 窗口要在切标签前取：目标标签的视图这时可能还没挂上去，组里正显示的那些才在窗口里。
    @discardableResult
    func revealTerminal(paneID: UUID) -> Bool {
        let window = terminalPanes.lazy.compactMap { $0.session.ghostty.view.window }.first
        // Code 标签页里跑着的会话：切到那个标签页，右边换成它的终端。
        if let (tab, code) = codeTab(running: paneID) {
            terminalTabs.activatePane(tab.id)
            code.selectRun(paneID)
            window?.bringToFront()
            return true
        }
        guard let tab = terminalTabs.panes.first(where: { $0.payload.id == paneID }) else { return false }
        terminalTabs.activatePane(tab.id)
        window?.bringToFront()
        return true
    }

    /// 某个窗格所在标签打开时定下的名字（`PaneModel.tabTitle`），没有则 nil。
    /// `TerminalSessionRegistrar` 的 title 钩子就查它。
    func tabTitle(paneID: UUID) -> String? {
        terminalPanes.first { $0.id == paneID }?.tabTitle
    }

    /// 把每条终端标签**当前**的名字推给注册表（`title` = `PaneModel.tabTitle`，没有就服务器名）。
    /// shell 设的标题不进注册表：它可能每秒变很多次，而注册表每变一次都要推给接入的手机。
    ///
    /// 登记发生在窗格连上的那一刻，而标签的名字可能在那之后才定下来
    ///（窗口视图的 `.task` 晚于窗格建连、标签在组树里被换、恢复出来的标题）——
    /// 所以注入注册表、开新标签、切前台标签这三处都补一次同步。
    /// 注册表里没有的窗格自动 no-op。
    func syncTerminalTitles() {
        guard let registrar = sessionRegistrar else { return }
        for pane in terminalPanes {
            guard let title = pane.tabTitle ?? pane.connectedServerName else { continue }
            registrar.registry.update(id: pane.id, title: title)
        }
    }

    /// 当前前台的**终端**会话 id（文件窗格不算，返回 nil）。
    /// `TerminalRegistryBinding` 用它做 `onChange` 的观察源 —— 那边不想 import
    /// `UPaneGroups` 只为拿一个 `activeTab`。
    var focusedTerminalSessionID: UUID? {
        guard let pane = terminalTabs.activePane?.payload else { return nil }
        if let code = pane.codeTab {
            guard case .terminal(let id) = code.detail else { return nil }
            return id
        }
        return pane.fileBuffer == nil ? pane.id : nil
    }

    /// 当前前台**终端**标签连的服务器（文件窗格不算，返回 nil）。终端窗口的标签可连不同
    /// 主机，标题栏 / 端口转发 / Agent 按它跟随活动标签。
    /// Code 标签页算它那台主机。
    var focusedTerminalServerID: UUID? {
        terminalTabs.activePane.flatMap { $0.payload.fileBuffer == nil ? $0.payload.serverProfileID : nil }
    }

    /// 把当前活动的终端标签同步给注册表（喂 `isKeyWindowFocused`）。
    /// 文件窗格不是终端会话，视作「本窗口没有终端在前台」。
    /// 和本机标签共用标签条、当前的是本机标签时不报（由那一边报，免得两边抢着写同一个窗口）。
    func syncFocusedTerminalSession() {
        guard let registrar = sessionRegistrar else { return }
        guard terminalTabs.activeTab != nil || terminalTabs.strip.activeID == nil else { return }
        registrar.registry.setFocusedSession(focusedTerminalSessionID, inWindow: registrar.windowID)
        syncTerminalTitles()
    }

    /// 新建窗格的唯一入口：建出来立刻打上登记凭条。
    /// 组树的三个钩子（clone / 新组 / restore）与所有 `openXxx` 都必须走它，
    /// 否则那条会话对 CLI 永远不可见。
    private func makePane(id: UUID? = nil, serverProfileID: UUID, fileBuffer: FileBuffer? = nil,
                          codeTab: CodeTabModel? = nil, tabTitle: String? = nil,
                          sessionOrder: Double? = nil) -> PaneModel {
        let pane = PaneModel(id: id ?? UUID(), serverProfileID: serverProfileID, fileBuffer: fileBuffer, codeTab: codeTab,
                             tabTitle: tabTitle, sessionOrder: sessionOrder ?? Date().timeIntervalSince1970)
        stamp(pane)
        return pane
    }

    private func stamp(_ pane: PaneModel) {
        pane.registrar = sessionRegistrar
        let serverID = pane.serverProfileID, paneID = pane.id
        pane.session.onFilePreviewRequest = { [weak self] path in
            self?.terminalRequestedPreview(path, serverID: serverID, fromPane: paneID)
        }
    }

    /// 本窗口有预览区（工作区窗口）：侧栏连着的那台主机上的终端请求打开的文件开在预览区。
    @ObservationIgnored var acceptsTerminalFilePreviews = false

    /// 按主机建一条 SFTP 会话，给终端区里由终端打开的文件读写用（窗口视图注入：要 ModelContainer；走共享连接池，
    /// 和那台主机的终端共用一条 SSH 连接）。没注入时终端区不开文件。
    @ObservationIgnored var makeFileProvider: ((UUID) async throws -> any SFTPProviding)?
    @ObservationIgnored private var fileProviders: [UUID: any SFTPProviding] = [:]

    /// 终端里的程序请在旁边预览一个文件（`TerminalFilePreview`），或用户 ⌘ 点了终端里的路径。
    ///
    /// - 工作区窗口、终端连的正是侧栏那台主机：文件开在预览区的预览标签，目录在侧栏打开。
    /// - 其余情况（纯终端窗口；工作区里连别的主机的终端）：文件以临时标签开在终端区，放在发起那个终端旁边的组里
    ///   （只有一组就往右分出一组），按那个终端自己的主机读。目录不处理。
    ///
    /// 都不抢键盘焦点（用户还在终端里和程序对话）；不存在的不理（链接正则会把正文里像路径的词也认成链接）。
    func terminalRequestedPreview(_ rawPath: String, serverID: UUID, fromPane paneID: UUID? = nil) {
        // 终端给的是服务器上的原样文字；主机的文件 provider（`SFTPSession`）认的是 `RemoteName` 写法，换过去，
        // 名字里本来就有 U+2060 的文件才不会被还原成别的字节。
        let path = RemoteName.display(rawPath.utf8)
        if acceptsTerminalFilePreviews, fileBrowserModel.connectedHost?.id == serverID,
           let sftp = fileBrowserModel.sftpProvider {
            Task {
                guard let stat = try? await sftp.stat(path) else { return }
                switch TerminalLinkTarget.kind(stat) {
                case .directory: await fileBrowserModel.load(path)
                case .file: await filePreviewModel.reveal(path: path)
                case .other: return   // FIFO、设备：读了会卡住侧栏共用的 SFTP 会话
                }
            }
            return
        }
        guard makeFileProvider != nil else { return }
        Task { await openInTerminalArea(path, serverID: serverID, besidePane: paneID) }
    }

    /// `makeFileProvider` 的正式实现：按主机 id 取已保存的主机，经共享连接池建 SFTP 会话。主机密钥这时早已信任过
    /// （终端连得上）；对不上就失败，不在这里弹信任框。
    static func liveFileProvider(container: ModelContainer) -> (UUID) async throws -> any SFTPProviding {
        { serverID in
            let descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == serverID })
            guard let profile = try container.mainContext.fetch(descriptor).first else {
                throw CancellationError()
            }
            return try await SFTPSession.make(profile: profile, container: container, approver: { _ in false },
                                              approvesInteractively: false)
        }
    }

    /// `connectCodeRun` 的正式实现：按主机 id 取已保存的主机去连（同终端标签页的面板）。主机被删了就标成失败。
    static func liveCodeRunConnector(container: ModelContainer) -> (PaneModel) -> Void {
        { pane in
            let serverID = pane.serverProfileID
            let descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == serverID })
            guard let profile = try? container.mainContext.fetch(descriptor).first else {
                pane.markServerMissing()
                return
            }
            Task { await pane.connect(profile: profile, modelContainer: container) }
        }
    }

    private func fileProvider(for serverID: UUID) async -> (any SFTPProviding)? {
        if let cached = fileProviders[serverID] { return cached }
        guard let make = makeFileProvider, let provider = try? await make(serverID) else { return nil }
        if let raced = fileProviders[serverID] {
            await provider.close()
            return raced
        }
        fileProviders[serverID] = provider
        return provider
    }

    /// 终端区里开文件，见 `terminalRequestedPreview`。
    func openInTerminalArea(_ path: String, serverID: UUID, besidePane paneID: UUID?) async {
        guard let sftp = await fileProvider(for: serverID) else { return }
        // 不存在时到 Claude Code 的 worktree 里找（回复里的相对路径常是相对那个 worktree 的）。
        guard let path = await TerminalLinkWorktree.locate(path, provider: sftp) else { return }
        // 发起的那一格：终端标签；Code 标签页里跑着的会话不在标签里，按它所在的 Code 标签页摆。
        let sourceTabID = paneID.flatMap { id in
            terminalTabs.panes.first { $0.payload.id == id }?.id ?? codeTab(running: id)?.tab.id
        }
        // 文件格归发起的那个会话：已经开着、要顶替的都只认它自己开的，不跨会话。
        let owned = paneID.flatMap { owner in
            sourceTabID.map { filePaneOwners.visiblePanes(ownedBy: owner, besides: $0, in: terminalTabs) }
        } ?? []

        // 已经开着：切过去并重读（程序刚改过它）。收着的（Code 标签页右边没在显示这个会话）只重读，不放出来。
        let parked = paneID.map(filePaneOwners.parkedPanes(ownedBy:)) ?? []
        if let existing = (owned + parked).first(where: {
            $0.payload.serverProfileID == serverID && $0.payload.fileBuffer?.remotePath.remoteKey == path.remoteKey
        }), let buffer = existing.payload.fileBuffer {
            if owned.contains(where: { $0.id == existing.id }) { terminalTabs.activatePane(existing.id) }
            restoreFocus(to: sourceTabID)
            await filePreviewModel.reloadDetached(buffer)
            return
        }

        let buffer = await filePreviewModel.openDetached(path: path, provider: sftp)
        // 在发起那个终端所在的标签里往右分出一格；那个会话已经有一格临时打开的文件就顶替它。
        let fileTab = TerminalTab(payload: makePane(serverProfileID: serverID, fileBuffer: buffer), isTransient: true)
        // Code 标签页里跑着的会话：先按它摆（右边没在显示它时，它收着的文件格先放出来，好照常顶替），摆完再按右边
        // 显示的那个会话收回去——没在显示的会话开的文件直接收着，切到它时才出来。
        let host = paneID.flatMap { codeTab(running: $0) }
        if let paneID, let host {
            releaseFilePanes(filePaneOwners.show(paneID, isAlive: host.code.hasRun, codePane: host.tab.id,
                                                 in: terminalTabs), savingFirst: true)
        }
        if let paneID {
            let owned = sourceTabID.map { filePaneOwners.visiblePanes(ownedBy: paneID, besides: $0, in: terminalTabs) } ?? []
            filePaneOwners.record(fileTab.id, owner: paneID)
            place(fileTab, besides: sourceTabID, replacing: owned.first { $0.isTransient && $0.payload.fileBuffer != nil })
        } else {
            place(fileTab, besides: sourceTabID, replacing: nil)
        }
        if let host { codeTabShowsSession(host.code, codePane: host.tab.id) }
        restoreFocus(to: sourceTabID)
    }

    /// 在 `sourceTabID` 那一格所在的标签里往右分出一格放文件；`transient` 是那个会话临时打开的那一格，就地顶替它。
    /// 没有发起的那一格时开成新标签。
    private func place(_ fileTab: TerminalTab, besides sourceTabID: UUID?, replacing transient: TerminalTab?) {
        guard let sourceTabID, let at = terminalTabs.locate(sourceTabID) else {
            terminalTabs.openPane(fileTab)
            return
        }
        guard let transient, let slot = at.tab.groups.locateTab(transient.id) else {
            terminalTabs.insertPane(fileTab, nextTo: sourceTabID, zone: .trailing)
            return
        }
        // 就地顶替那一格（组件不发 `onTabRemoved`）：它的文档在这里放掉。
        at.tab.groups.openTab({ fileTab }, asTransient: true, in: slot.groupID)
        filePaneOwners.forget(transient.id)
        releaseFilePanes([transient], savingFirst: false)
    }

    /// 文件格离开了终端区（关掉、被顶替、收着时会话没了）：别处（另一格、收着的、预览区）不再引用的文档放掉。
    /// `savingFirst`：先存改过没存的（收着的文件格没经过关闭时的确认）。
    private func releaseFilePanes(_ panes: [TerminalTab], savingFirst: Bool) {
        let live = terminalTabs.panes + filePaneOwners.parkedPanes
        for pane in panes {
            guard let buffer = pane.payload.fileBuffer, !live.contains(where: { $0.payload.fileBuffer === buffer }),
                  !filePreviewModel.panes.allTabs.contains(where: { $0.payload === buffer }) else { continue }
            let release: @MainActor () -> Void = { [weak self] in self?.filePreviewModel.releaseDetached(buffer.id) }
            if savingFirst { filePreviewModel.closeAfterSaving(buffer, close: release) } else { release() }
        }
    }

    /// Code 标签页右边显示的会话换了：终端区里只留这个会话开的文件格（`TerminalFilePaneOwners.show`）。
    func codeTabShowsSession(_ code: CodeTabModel, codePane tabID: UUID) {
        let released = filePaneOwners.show(code.displayedSessionID, isAlive: code.hasRun, codePane: tabID,
                                           in: terminalTabs)
        releaseFilePanes(released, savingFirst: true)
    }

    /// 发起的那个终端回到前台（键盘焦点、标题栏跟着它）。
    private func restoreFocus(to tabID: UUID?) {
        guard let tabID else { return }
        terminalTabs.activatePane(tabID)
    }

    func connectSharedSFTP(profile: ServerProfile, modelContainer: ModelContainer) async {
        await fileBrowserModel.connect(profile: profile, modelContainer: modelContainer)
    }

    /// 新开一个标签连指定服务器（排在当前标签后面）并切过去，返回窗格的标签 id（`TerminalTab.id`）。⌘T 同。
    /// `paneID`：会话 id 预先定好（命令行按它等会话登记）。
    @discardableResult
    func openServer(profileID: UUID, title: String, paneID: UUID? = nil) -> UUID {
        let tab = TerminalTab(payload: makePane(id: paneID, serverProfileID: profileID, tabTitle: title))
        terminalTabs.openPane(tab)
        syncTerminalTitles()
        return tab.id
    }

    /// ⌘D / ⇧⌘D / 分屏按钮：在当前窗格旁边分出一格，放一条新会话（同一台主机）。
    func splitActivePane(direction: SplitDirection) {
        terminalTabs.splitActivePane(direction: direction)
    }

    /// 关当前窗格（不问）。返回 false = 终端区没东西可关，调用方回落到关窗口。
    @discardableResult
    func closeActiveTerminalTab() -> Bool {
        guard let pane = terminalTabs.activePane else { return false }
        return terminalTabs.closePane(pane.id)
    }

    /// 标签条上的 ×：关一整个标签。只有一格时同 `requestCloseTerminalTab`；分了屏的，里面有程序在跑时一起问一次，
    /// 改过没存的文件各自先存。
    func requestCloseWindowTab(_ windowTabID: UUID, window: NSWindow? = NSApp.keyWindow) {
        guard let tab = terminalTabs.tab(windowTabID) else { return }
        let panes = tab.groups.allTabs
        if panes.count == 1, let only = panes.first {
            requestCloseTerminalTab(only.id)
            return
        }
        let sessions = panes.flatMap { tab -> [TerminalSession] in
            let pane = tab.payload
            if let code = pane.codeTab { return code.terminals.compactMap { ($0 as? PaneModel)?.session } }
            return pane.isTerminal ? [pane.session] : []
        }
        TerminalCloseGuard.requestClose(sessions, tabName: nil, window: window) { [weak self] in
            guard let self else { return }
            for pane in panes {
                if let buffer = pane.payload.fileBuffer,
                   !self.terminalTabs.panes.contains(where: { $0.id != pane.id && $0.payload.fileBuffer === buffer }),
                   !self.filePreviewModel.panes.allTabs.contains(where: { $0.payload === buffer }) {
                    self.filePreviewModel.closeAfterSaving(buffer) { [weak self] in _ = self?.terminalTabs.closePane(pane.id) }
                } else {
                    self.terminalTabs.closePane(pane.id)
                }
            }
        }
    }

    /// 用户要关一个窗格（`tabID` 是窗格的 `TerminalTab.id`）：前台还有程序在跑时先确认。程序化的关闭（手机远控、CLI）走
    /// `closeTerminal(paneID:)`，那边已经由发起方确认过。
    func requestCloseTerminalTab(_ tabID: UUID) {
        guard let tab = terminalTabs.pane(tabID) else { return }
        let close: @MainActor () -> Void = { [weak self] in _ = self?.terminalTabs.closePane(tabID) }
        if let code = tab.payload.codeTab {
            // Code 标签页：里面跑着的会话有前台程序时问一次，确认后一起结束（`onPaneRemoved` → `CodeTabModel.close`）。
            TerminalCloseGuard.requestClose(code.terminals.compactMap { ($0 as? PaneModel)?.session },
                                            tabName: TerminalArea.codeTabBaseTitle, close: close)
            return
        }
        if let buffer = tab.payload.fileBuffer {
            // 文件标签：没有程序要问，要问的是改过没存的内容。别处（另一个窗格、预览区）还开着同一个文档就直接关。
            let elsewhere = terminalTabs.panes.contains { $0.id != tabID && $0.payload.fileBuffer === buffer }
                || filePreviewModel.panes.allTabs.contains { $0.payload === buffer }
            if elsewhere { close() } else { filePreviewModel.closeAfterSaving(buffer, close: close) }
            return
        }
        let pane = tab.payload
        let tabName = pane.session.shellTitle ?? pane.tabTitle ?? pane.connectedServerName
        // 确认期间窗格可能被拖走、或已经被关掉，`closePane` 到时再定位。
        TerminalCloseGuard.requestClose(pane.session, tabName: tabName, close: close)
    }

    /// 终端区前台的文件标签的文档（终端窗口里 ⌘S 没带文档 id 时存它）。
    var activeTerminalFileBufferID: UUID? { terminalTabs.activePane?.payload.fileBuffer?.id }

    /// ⌘W / 命令面板：关当前窗格（先问）。
    func requestCloseActiveTerminalTab() {
        if let tab = terminalTabs.activePane { requestCloseTerminalTab(tab.id) }
    }

    /// ⌘W 落在工作区窗口的终端区：前台是 Code 标签页、右边显示着它里面的会话时只结束那个会话
    /// （`CodeTabModel.closeShortcut`），否则关活动标签页（终端区空掉也不关窗口）。
    func handleTerminalCloseShortcut(window: NSWindow? = NSApp.keyWindow) {
        if endDisplayedCodeSession(window: window) { return }
        requestCloseActiveTerminalTab()
    }

    /// ⌘W 落在终端窗口（终端模式）：同上，只是只剩最后一个窗格时关窗口（纯终端窗口没有「空终端区」这个有意义的状态）。
    func handleTerminalWindowCloseShortcut(window: NSWindow? = NSApp.keyWindow, closeWindow: () -> Void) {
        if endDisplayedCodeSession(window: window) { return }
        guard terminalTabs.paneCount > 1, let tab = terminalTabs.activePane else {
            closeWindow()
            return
        }
        requestCloseTerminalTab(tab.id)
    }

    private func endDisplayedCodeSession(window: NSWindow?) -> Bool {
        TerminalCloseGuard.endDisplayedSession(of: terminalTabs.activePane?.payload.codeTab, window: window) {
            ($0 as? PaneModel)?.session
        }
    }

    /// 记录一次 workspace 内拖拽源。`.onDrag` 没有结束回调，因此与 pane
    /// drag state 一样轮询鼠标释放兜底清理。
    func beginDrag(_ source: WorkspaceDragSource) {
        dragSource = source
        dragEndPollTask?.cancel()
        dragEndPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
                if Task.isCancelled { return }
                if (NSEvent.pressedMouseButtons & 1) == 0 {
                    // Give SwiftUI/AppKit's drop target a brief chance to run
                    // `performDrop` before clearing the in-process source.
                    // Successful drops still clear immediately via
                    // `dropDragSource`.
                    try? await Task.sleep(for: .milliseconds(120))
                    if Task.isCancelled { return }
                    self?.endDrag()
                    return
                }
            }
        }
    }

    /// 清除当前 workspace 拖拽源。幂等。
    func endDrag() {
        dragSource = nil
        dragEndPollTask?.cancel()
        dragEndPollTask = nil
    }

    /// 外来拖拽落到终端区的某个组（组件的 `onForeignDrop`）。
    /// 终端区自己的标签拖拽由 `UPaneGroups` 全权处理（真移动，不复制、不关源），
    /// 这里只剩「预览标签的文件 buffer → 终端组」这一种外来载荷。
    ///
    /// **同步拖拽源优先**：不依赖 `NSItemProvider.loadDataRepresentation` 的异步
    /// 回调决定 UI 是否更新；provider 只作兜底。
    @discardableResult
    func dropForeignPayload(_ providers: [NSItemProvider], ontoGroup groupID: UUID,
                            zone: GroupDropZone) -> Bool {
        if case .fileBuffer(let bufferID)? = dragSource {
            endDrag()
            return dropFileBuffer(bufferID, ontoGroup: groupID, zone: zone)
        }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.utermFileBufferID.identifier)
        }) else { return false }
        endDrag()
        FileBufferDragPayload.load(from: provider) { [weak self] bufferID in
            guard let bufferID else { return }
            Task { @MainActor in
                _ = self?.dropFileBuffer(bufferID, ontoGroup: groupID, zone: zone)
            }
        }
        return true
    }

    /// 把一个预览 buffer 作为新标签投放到终端区的某个组。
    /// `center` = 并入该组；边缘 = 在那一侧开一个新组装它。
    @discardableResult
    /// `id` 可能是预览**标签** id（`UPaneGroupArea` 写进拖拽载荷的就是它），也可能是
    /// buffer id（旧路径 / 测试），由 `buffer(forDragPayloadID:)` 统一解析。只按 buffer id
    /// 查的话，从预览区拖标签到终端组会静默失败。
    func dropFileBuffer(_ id: UUID, ontoGroup groupID: UUID, zone: GroupDropZone) -> Bool {
        guard let buffer = filePreviewModel.buffer(forDragPayloadID: id) else { return false }
        return dropFileBuffer(buffer, ontoGroup: groupID, zone: zone)
    }

    /// 测试与内部调用用重载：允许直接传入已持有的 FileBuffer。
    @discardableResult
    func dropFileBuffer(_ buffer: FileBuffer, ontoGroup groupID: UUID,
                        zone: GroupDropZone) -> Bool {
        guard let tab = terminalTabs.tab(containingGroup: groupID),
              let target = tab.groups.groups[groupID]?.activeTab else { return false }
        // 文件窗格跟着落点那一格的服务器走。
        let pane = TerminalTab(payload: makePane(serverProfileID: target.payload.serverProfileID, fileBuffer: buffer))
        // 落在一格的正中 = 放在它右边（一格只装一个窗格）。
        terminalTabs.insertPane(pane, nextTo: target.id, zone: zone == .center ? .trailing : zone)
        return true
    }

    /// 把上次留下的 SSH 会话放回来（窗格 id 就是会话 id，连接时接回）。已经在标签树里的（快照恢复的）跳过。
    ///
    /// 布局里记着的 Code 标签页也开回来（里面没有会话在跑的也开），记在它名下、还活着的会话回到它里面，不再各开一个
    /// 终端标签页；工具认不出来的照普通终端标签页接回，不丢。`knownServerIDs` 非空时，主机已经删了的 Code 标签页不开
    ///（会话本身由 `SSHSessionRestorer` 按同一张表筛过）。
    func adoptHeldSessions(_ sessions: [SSHSessionRestorer.Session], knownServerIDs: Set<UUID> = []) {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func makeSessionPane(_ id: UUID) -> PaneModel {
            let session = byID[id]!
            return makePane(id: session.id, serverProfileID: session.serverID, tabTitle: session.title,
                            sessionOrder: session.order)
        }
        func tab(_ id: UUID) -> TerminalTab { TerminalTab(payload: makeSessionPane(id)) }
        // 工作区快照已经放好了布局的话，快照为准（Code 标签页插到它在布局里的邻居旁边）；否则（纯终端窗口、
        // 关了自动恢复）按会话自己存的布局放回。
        let layout = HeldSessionLayout.newest(sessions.map(\.layout))
        let present = Set(terminalPanes.map(\.id))
        let codeTabs = (layout?.codeTabs ?? []).filter { record in
            guard let host = record.host else { return false }
            return knownServerIDs.isEmpty || knownServerIDs.contains(host)
        }
        let codeRuns = CodeTabRecord.adoptableRuns(codeTabs, live: Set(byID.keys).subtracting(present))
        let inCodeTabs = Set(codeRuns.values.flatMap { $0.map(\.session) })
        let records = Dictionary(codeTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func codeTab(_ id: UUID) -> TerminalTab? {
            guard let record = records[id], let host = record.host else { return nil }
            let tab = makeCodeTab(id: id, serverID: host, hostName: record.hostName ?? "", directory: record.directory)
            var terminals: [UUID: any CodeTabTerminal] = [:]
            for run in codeRuns[id] ?? [] { terminals[run.session] = makeSessionPane(run.session) }
            tab.payload.codeTab?.restore(record, terminals: terminals)
            return tab
        }
        let applied = terminalTabs.adoptHeldSessions(
            sessions.map(\.id).filter { !inCodeTabs.contains($0) && !present.contains($0) }, layout: layout,
            id: Self.layoutTabID, make: tab,
            // 接回的会话排到最后（不是当前标签后面）：保持它们之间的先后。
            append: { id in terminalTabs.openPane(tab(id), after: terminalTabs.tabs.last?.id) },
            extras: codeTabs.map(\.id), makeExtra: codeTab)
        // 窗口只有挂了 `HeldWindowTrackerBinding`（纯终端窗口）才会被摆；工作区窗口的位置归系统恢复。
        if applied { windowTracker.restore(layout?.window) }
        syncTerminalTitles()
        onHeldSessionsAdopted?(layout)
    }

    /// 接回了上次留下的会话（终端窗口按布局里整条标签条的先后把 SSH 与本机标签排回去）。
    @ObservationIgnored var onHeldSessionsAdopted: ((HeldSessionLayout?) -> Void)?

    /// 整个窗口标签条的先后，跟布局一起写进保持进程（`HeldSessionLayout.windowOrder`）。
    func setHeldWindowOrder(_ order: @escaping @MainActor () -> [UUID]?) {
        layoutWriter?.windowOrder = order
    }

    /// 窗格平时要等显示出来才连接，后台标签就一直不连。接回不一样：不握手，几乎没有成本，而且没接回之前
    /// 手机和 CLI 看不到这条会话，退出时「全部结束」也关不到它。所以恢复时不等显示，立刻接回。
    func reattachHeldSessions(_ sessions: [SSHSessionRestorer.Session], profiles: [ServerProfile], modelContainer: ModelContainer) {
        // Code 标签页里接回的会话也在这里连（`terminalPanes` 含它们）。
        for session in sessions {
            guard let pane = terminalPanes.first(where: { $0.id == session.id }),
                  let profile = profiles.first(where: { $0.id == session.serverID }) else { continue }
            Task { await pane.connect(profile: profile, modelContainer: modelContainer) }
        }
    }

    // MARK: - Code 标签页

    /// 窗口里所有的终端会话：终端标签页，加上 Code 标签页里跑着的（它们不在标签树里）。
    var terminalPanes: [PaneModel] {
        terminalTabs.panes.flatMap { tab -> [PaneModel] in
            if let code = tab.payload.codeTab { return code.runs.compactMap { $0.terminal as? PaneModel } }
            return tab.payload.isTerminal ? [tab.payload] : []
        }
    }

    /// 关窗口前要问的那些终端会话。
    var terminalSessions: [TerminalSession] { terminalPanes.map(\.session) }

    /// Code 标签页里的会话连主机（窗口视图注入：要 ModelContainer）。没注入（测试、画廊）时由右边的面板显示出来时去连。
    @ObservationIgnored var connectCodeRun: ((PaneModel) -> Void)?

    /// 本窗口（`TerminalRegistryBinding` 交进来）：别的窗口切到这里的 Code 标签页时带到前台。
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// 打开 `serverID` 的 Code 标签页并设为前台。一台主机只开一个（整个 App，同 iOS）：本窗口或别的窗口里已经有了就切过去
    /// （`focusCodeTab`），没有才新开一个标签。`directory` 是「＋」新会话默认的目录。返回那个窗格的 id。
    @discardableResult
    func openCodeTab(serverID: UUID, hostName: String, directory: String?) -> UUID {
        if let id = focusCodeTab(host: serverID, directory: directory) { return id }
        if let registrar = sessionRegistrar,
           let id = registrar.registry.focusCodeTab(host: serverID, directory: directory, notInWindow: registrar.windowID) {
            return id
        }
        let code = makeCodeTab(serverID: serverID, hostName: hostName, directory: directory)
        terminalTabs.openPane(code)
        return code.id
    }

    /// 本窗口里 `host` 的 Code 标签页（这条规则之前存下的布局里可能有几个，取第一个）：切过去；`directory` 同新开时，
    /// 记成「新会话」的目录、列表定位到它（右边正看的会话不动）。返回它的 id，本窗口没有为 nil。
    @discardableResult
    func focusCodeTab(host: UUID, directory: String?) -> UUID? {
        guard let tab = terminalTabs.panes.first(where: { Self.isCodeTab($0, of: host) }),
              let code = tab.payload.codeTab else { return nil }
        if let directory {
            code.newSessionDirectory = directory
            code.requestReveal(directory: directory)
        }
        terminalTabs.activatePane(tab.id)
        return tab.id
    }

    /// 「＋」菜单里的 Code / ⌘K：开当前窗格所在主机的 Code 标签页；一个窗格都没有时开 `fallbackServerID`（本窗口绑定的那台）。
    /// 目录取当前终端的当前目录。`hostName` 由主机 id 查名字。
    @discardableResult
    func openCodeTabFromActivePane(fallbackServerID: UUID, hostName: (UUID) -> String) -> UUID {
        let front = terminalTabs.activePane?.payload
        let serverID = front?.serverProfileID ?? fallbackServerID
        return openCodeTab(serverID: serverID, hostName: hostName(serverID),
                           directory: front.flatMap { Self.codeDirectory(of: $0) })
    }

    /// 终端标签页右键「历史会话…」：这台主机已经有 Code 标签页就切过去，没有就在这个组新开一个；列表定位到那个终端所在目录的那一组。
    func showCodeTab(for pane: PaneModel, hostName: String) {
        guard terminalTabs.panes.contains(where: { $0.payload === pane }) else { return }
        let directory = Self.codeDirectory(of: pane)
        let existed = terminalTabs.panes.contains { Self.isCodeTab($0, of: pane.serverProfileID) }
        let id = openCodeTab(serverID: pane.serverProfileID, hostName: hostName, directory: directory)
        // 新开的：起始目录已经是它，列表照样定位过去（切过去的那个 `focusCodeTab` 已经定位过）。
        if !existed { terminalTabs.pane(id)?.payload.codeTab?.requestReveal(directory: directory) }
    }

    private static func isCodeTab(_ tab: TerminalTab, of host: UUID) -> Bool {
        tab.payload.codeTab != nil && tab.payload.serverProfileID == host
    }

    /// 「移到新标签页」：把 Code 标签页里跑着的一个会话开成普通终端标签页，排在 Code 标签页后面（同一条会话，不重开）。
    func moveCodeRunToTab(_ runID: UUID, fromCodeTab tabID: UUID) {
        guard let code = terminalTabs.pane(tabID)?.payload.codeTab,
              let pane = code.detach(runID) as? PaneModel else { return }
        terminalTabs.openPane(TerminalTab(id: pane.id, payload: pane), after: terminalTabs.tabID(ofPane: tabID))
        // 它开的文件（显示着的、收着的）跟着过去。
        filePaneOwners.follow(runID, from: tabID, to: pane.id, in: terminalTabs)
        syncTerminalTitles()
    }

    /// 跑着 `paneID` 这个会话的 Code 标签页。
    func codeTab(running paneID: UUID) -> (tab: TerminalTab, code: CodeTabModel)? {
        for tab in terminalTabs.panes {
            if let code = tab.payload.codeTab, code.runs.contains(where: { $0.id == paneID }) { return (tab, code) }
        }
        return nil
    }

    private func makeCodeTab(id: UUID = UUID(), serverID: UUID, hostName: String, directory: String?) -> TerminalTab {
        let code = CodeTabModel(hostName: hostName, directory: directory,
                                makeTerminal: codeRunFactory(serverID: serverID, hostName: hostName))
        return TerminalTab(payload: makePane(id: id, serverProfileID: serverID, codeTab: code, tabTitle: hostName))
    }

    private func codeRunFactory(serverID: UUID, hostName: String) -> @MainActor (String) -> (any CodeTabTerminal)? {
        { [weak self] _ in self?.makeCodeRun(serverID: serverID, hostName: hostName) }
    }

    // MARK: 换窗口

    /// 把一整个标签交给别的窗口（拖到别的窗口的标签条或窗格上、拖出成新窗口），放在 `slot`。会话不断，开着的文件、
    /// Code 标签页里跑着的会话一起过去，之后由那个窗口登记、写保持进程的归属。返回 false = 没有这个标签。
    @discardableResult
    func handOver(_ tabID: UUID, to target: WorkspaceModel, at slot: UPaneReorderSlot) -> Bool {
        guard target !== self, let tab = terminalTabs.detachTab(tabID) else { return false }
        // 文件格的归属、Code 标签页收着的别的会话的文件一起过去。
        let parked = filePaneOwners.handOver(tab.groups.allTabs.map(\.id), to: target.filePaneOwners)
        for pane in tab.groups.allTabs.map(\.payload) + parked.map(\.payload) {
            if let buffer = pane.fileBuffer { filePreviewModel.handOverDetached(buffer.id, to: target.filePreviewModel) }
            target.rebind(pane)
        }
        target.terminalTabs.adoptTab(tab, at: slot)
        target.syncTerminalTitles()
        return true
    }

    /// 别的窗口交过来的窗格：本窗口的打开文件入口、注册表凭条（换成本窗口登记、改写保持进程的归属）、Code 标签页的会话工厂。
    private func rebind(_ pane: PaneModel) {
        stamp(pane)
        if let registrar = sessionRegistrar { pane.adopt(registrar: registrar) }
        guard let code = pane.codeTab else { return }
        code.rebind(makeTerminal: codeRunFactory(serverID: pane.serverProfileID, hostName: code.hostName))
        for run in code.runs { if let terminal = run.terminal as? PaneModel { rebind(terminal) } }
    }

    /// 存进布局的 Code 标签页（`HeldSessionLayout.codeTabs`），id 是它的 `PaneModel.id`（同 `layoutTabID`）。
    func codeTabRecords() -> [CodeTabRecord] {
        terminalTabs.panes.compactMap { tab in
            tab.payload.codeTab?.record(id: tab.payload.id, host: tab.payload.serverProfileID)
        }
    }

    /// Code 标签页里继续 / 新开一个会话的终端：和普通标签页一样登记、写保持进程的归属，只是不进标签树。
    /// SSH 的新终端从主目录起，命令自己带 `cd`，所以不用目录。
    private func makeCodeRun(serverID: UUID, hostName: String) -> PaneModel {
        let pane = makePane(serverProfileID: serverID, tabTitle: hostName)
        connectCodeRun?(pane)
        syncTerminalTitles()
        return pane
    }

    /// 终端标签页的当前目录。shell 没报过（没有 OSC 7）、不是终端标签页为 nil（前台就是 Code 标签页时只切过去，
    /// 不拿它记着的目录再定位一次列表）。
    private static func codeDirectory(of pane: PaneModel) -> String? {
        guard pane.isTerminal else { return nil }
        return ClaudeProjectPath.directory(fromOSC7: pane.session.shadow.workingDirectory)
    }

    // MARK: 快照

    func snapshot() -> WorkspaceSnapshot {
        if let frozenSnapshot { return frozenSnapshot }
        return makeSnapshot(agentState: assistantModel.snapshot())
    }

    /// 自动保存的结构变化签名。草稿单独由轻量 `onChange(input)` 监听，避免每次按键
    /// 都遍历标签布局、打开文件并构造完整快照；真正写盘前再调用 `snapshot()` 取最新值。
    func autosaveStructureSnapshot() -> WorkspaceSnapshot {
        if let frozenSnapshot { return frozenSnapshot }
        return makeSnapshot(agentState: AgentSnapshot(
            currentSessionID: assistantModel.currentSession?.id,
            input: ""))
    }

    /// 终端区**写三份**：
    ///
    /// - `terminalTabs`：标签条 + 每个标签的分屏树，恢复时逐项还原。
    /// - `terminalGroups`：上一版的一棵编辑组树，给上一版读（每个窗格依次排进一个组，分屏丢掉、会话一条不丢）。
    /// - `tabs` + `activeTabIndex`：更早的格式，同样一个窗格一条，降级回滚通道。
    ///
    /// 都**绝不给缺失项回落随机 UUID** —— 那会写进一个不存在的 serverProfileID，恢复出永远「服务器配置已被删除」的终端。
    /// 文件窗格返回 nil 直接丢掉（buffer 由 `openFiles` 单独持久化）。
    private func makeSnapshot(agentState: AgentSnapshot) -> WorkspaceSnapshot {
        let tabs = terminalTabs.snapshot { tab -> TerminalTabSnapshot? in
            guard tab.payload.isTerminal else { return nil }
            return TerminalTabSnapshot(serverProfileID: tab.payload.serverProfileID,
                                       title: tab.payload.tabTitle ?? String(localized: "终端", comment: "终端标签页的默认标题"),
                                       sessionID: tab.payload.id)
        }

        var activeIdx: Int?
        var tabSnaps: [TabSnapshot] = []
        let activeTabID = terminalTabs.activePane?.id
        for tab in terminalTabs.panes {
            guard tab.payload.isTerminal else { continue }
            if tab.id == activeTabID {
                activeIdx = tabSnaps.count
            }
            tabSnaps.append(TabSnapshot(
                title: tab.payload.tabTitle ?? String(localized: "终端", comment: "终端标签页的默认标题"),
                layout: .leaf(serverProfileID: tab.payload.serverProfileID)))
        }
        let (openFiles, activeFileIndex) = filePreviewModel.openFileSnapshots()
        return WorkspaceSnapshot(
            tabs: tabSnaps,
            activeTabIndex: activeIdx,
            terminalGroups: tabs.legacyTree,
            terminalTabs: tabs,
            uiState: uiState,
            fileBrowserPath: fileBrowserModel.snapshotCurrentPath,
            openFiles: openFiles,
            activeFileIndex: activeFileIndex,
            agentState: agentState)
    }
}
