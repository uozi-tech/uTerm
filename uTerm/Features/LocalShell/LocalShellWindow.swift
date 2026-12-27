import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

/// 存在 holder 里的会话归属：App 重启后据此把标签放回原来的窗口、原来的位置。holder 只当它是不透明的数据。
///
/// 会跨版本读：加的字段一律可选。旧版写的没有 `layout`，按 `ordinal` 排成一组；旧版读到新版写的也照样解得开
/// （不认识的键被忽略）。
nonisolated struct LocalShellSessionAttributes: Codable, Equatable, Sendable {
    var windowID: UUID
    /// 默认标题的序号（「zsh 2」），不是位置：标签拖来拖去名字不变。
    var ordinal: Int
    /// 写入时整个窗口的布局。位置以它为准。
    var layout: HeldSessionLayout?
    /// 旧版 Code 在这个终端里跑着的会话（`CodeRunRecord`），没有为 nil。
    var agentRun: CodeRunRecord?

    init(windowID: UUID, ordinal: Int, layout: HeldSessionLayout? = nil, agentRun: CodeRunRecord? = nil) {
        self.windowID = windowID
        self.ordinal = ordinal
        self.layout = layout
        self.agentRun = agentRun
    }

    /// 布局是别的版本写的、解不开时当没有，不连累整条归属：否则这个会话会被单独开进一个新窗口。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        windowID = try container.decode(UUID.self, forKey: .windowID)
        ordinal = try container.decode(Int.self, forKey: .ordinal)
        layout = try? container.decodeIfPresent(HeldSessionLayout.self, forKey: .layout)
        agentRun = try? container.decodeIfPresent(CodeRunRecord.self, forKey: .agentRun)
    }
}

/// 本机 shell 在会话注册表里的身份。不对应任何 `ServerProfile`：`serverID` 用固定的哨兵值，
/// 手机据此认出「这是 Mac 本机」，不去自己的主机列表里找。
nonisolated enum LocalShellIdentity {
    static var serverID: UUID { RemoteConstants.localShellServerID }
    static var serverName: String { String(localized: "本机", comment: "本机终端在会话列表里显示的主机名") }
}

/// 一个本机 shell 的会话：起 shell、登记到注册表、结束。`id` 就是注册表里的会话 id。
@MainActor
@Observable
final class LocalShellPane: Identifiable {
    let id: UUID
    let session = TerminalSession()
    /// 登录 shell 的名字（zsh / bash …），标题用。
    let shellName = (LocalShellPane.userShell() as NSString).lastPathComponent
    /// 窗口里的序号。开标签时定下、不随位置变：标签可以拖来拖去，名字不该跟着改。
    let ordinal: Int
    /// shell 现在所在的目录；还没问到时是开标签时要的那个。重新启动时从这里接着。
    private(set) var workingDirectory: String?
    /// 所在窗口最近一次的布局，跟归属一起存进 holder。
    @ObservationIgnored private(set) var layout: HeldSessionLayout?
    /// 旧版 Code 在这个终端里跑着的会话（`trackAgent`）。
    @ObservationIgnored private(set) var agentRun: CodeRunRecord?
    @ObservationIgnored private var registrar: TerminalSessionRegistrar?
    @ObservationIgnored private var directoryTracking: Task<Void, Never>?
    @ObservationIgnored private(set) var isDisposed = false
    /// Code（`CodeTabModel`，只在 Code 窗口里有）：不是 shell，不起、不登记。
    let codeTab: CodeTabModel?
    /// 文件标签：⌘ 点的 Markdown、程序请求预览的文件，在终端旁边打开、能改、自动保存（同 SSH 终端窗口的文件标签）。
    /// 不是 shell；文档归窗口的 `FilePreviewModel`，最后一个引用它的标签关掉时由窗口放掉。
    let fileBuffer: FileBuffer?
    /// 会话放在 holder 的哪个命名空间。缺省是本机终端的那个（重启时 `LocalShellRestorer` 接回）。
    let namespace: String

    /// `cd` 没有事件可等，只能隔一阵问一次。只是一次系统调用，开销可以忽略；短暂路过的目录也不会被记进最近列表。
    private static let directoryPollInterval: Duration = .seconds(3)

    /// 同名 shell 多开时名字带序号（zsh、zsh 2……），手机列表里分得清；shell 没设标题时标签也显示它。
    var defaultTitle: String {
        if codeTab != nil { return TerminalArea.codeTabBaseTitle }
        if let fileBuffer { return fileBuffer.displayName }
        return ordinal > 1 ? "\(shellName) \(ordinal)" : shellName
    }

    /// 是 shell 标签（不是 Code、文件标签）。
    var isTerminal: Bool { codeTab == nil && fileBuffer == nil }

    init(id: UUID = UUID(), ordinal: Int = 1, directory: String? = nil, codeTab: CodeTabModel? = nil,
         fileBuffer: FileBuffer? = nil, namespace: String = LocalShellNamespace.current) {
        self.id = id
        self.ordinal = ordinal
        self.codeTab = codeTab
        self.fileBuffer = fileBuffer
        self.namespace = namespace
        workingDirectory = directory
        session.onConnectionStateChange = { [weak self] state in
            self?.syncRegistration(state)
        }
    }

    func attach(_ registrar: TerminalSessionRegistrar) {
        guard isTerminal else { return }
        self.registrar = registrar
        syncRegistration(session.connectionState)
    }

    func start() async {
        guard isTerminal, session.connectionState != .connected, session.connectionState != .connecting else { return }
        await session.close()
        let size = session.currentProcessSize
        let backend = LocalShellBackend(client: LocalShellService.shared.client, namespace: namespace, sessionID: id,
                                        directory: workingDirectory, columns: Int(size.cols), rows: Int(size.rows),
                                        ownsResponsibility: LocalShellNetworkPolicy.keepsLANConnections())
        await session.connect(using: backend)
        if session.backend === backend, let attributes = encodedAttributes() {
            await backend.setAttributes(attributes)
        }
        trackWorkingDirectory(backend)
    }

    /// 存进 holder 的归属。窗口还没把凭条发下来时是 nil。
    var attributes: LocalShellSessionAttributes? {
        guard let windowID = registrar?.windowID else { return nil }
        return LocalShellSessionAttributes(windowID: windowID, ordinal: ordinal, layout: layout, agentRun: agentRun)
    }

    private func encodedAttributes() -> Data? {
        attributes.flatMap { try? JSONEncoder().encode($0) }
    }

    /// 窗口布局变了。已经连着的会话立刻改写 holder 里的归属；还没连上的等 `start()` 连上时一起写。
    func updateLayout(_ layout: HeldSessionLayout) {
        guard isTerminal else { return }
        self.layout = layout
        guard !isDisposed, session.connectionState == .connected,
              let backend = session.backend as? LocalShellBackend, let attributes = encodedAttributes() else { return }
        backend.sendAttributes(attributes)
    }

    private func trackWorkingDirectory(_ backend: LocalShellBackend) {
        directoryTracking?.cancel()
        directoryTracking = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.session.connectionState == .connected else { return }
                if let directory = await backend.workingDirectory(), directory != self.workingDirectory {
                    self.workingDirectory = directory
                    LocalShellWorkspaces.shared.note(directory)
                }
                try? await Task.sleep(for: Self.directoryPollInterval)
            }
        }
    }

    /// 关标签 / 关窗口：结束 shell。退出 App 时只断开，shell 留着下次接回（见 `TerminalQuitPolicy`）。
    func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        if let codeTab {
            codeTab.close()
            return
        }
        guard isTerminal else { return }
        directoryTracking?.cancel()
        registrar?.unregister(paneID: id)
        session.closeForDisposal()
    }

    private func syncRegistration(_ state: TerminalSession.ConnectionState) {
        guard let registrar else { return }
        guard state == .connected else {
            registrar.unregister(paneID: id)
            return
        }
        registrar.register(paneID: id, serverID: LocalShellIdentity.serverID,
                           serverName: LocalShellIdentity.serverName, session: session)
    }

    /// 主程序在沙盒里读不到目录服务也没关系：只用来起标题，真正起哪个 shell 由辅助程序决定。
    nonisolated static func userShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        return "/bin/zsh"
    }
}

/// 旧版 Code 在终端里跑着的会话，接回成了普通终端：它没退出之前，Code 里不能再接着同一份记录。
extension LocalShellPane: AgentTerminalActivity {
    var agentHasExited: Bool { session.agentHasExited }

    func trackAgent(_ run: CodeRunRecord) {
        agentRun = run
        session.trackRestoredAgent(marker: run.marker, startedAt: run.startedAt)
        if let key = run.key { AgentSessionWriters.shared.noteTerminal(self, writing: .init(key)) }
    }
}

/// 一个本机终端窗口的布局：一条标签条、标签里套分屏（`TerminalTabsModel`），与 SSH 终端窗口同一套。
/// 窗格 id 就是 `LocalShellPane.id`，也就是注册表里的会话 id。本机的 Code 窗口也是它（里面只有 Code 窗格和它开的文件，
/// 见 `TerminalWindowModel+Code`）。
@MainActor
@Observable
final class LocalShellWindowModel {
    let tabs = TerminalTabsModel<LocalShellPane>()
    /// 终端旁边开着的文件格归哪个会话（Code 按显示的会话收起 / 放回）。
    @ObservationIgnored let filePaneOwners = TerminalFilePaneOwners<LocalShellPane> { $0.isTerminal ? $0.id : nil }
    @ObservationIgnored private var registrar: TerminalSessionRegistrar?
    @ObservationIgnored private var layoutWriter: HeldLayoutWriter?
    /// 窗口的位置跟布局一起存；接回时照它还原。
    @ObservationIgnored let windowTracker = HeldWindowTracker()
    /// 文件标签的文档：读写经辅助程序（App 在沙盒里，读不到主目录），⌘S、自动保存、关窗前存都同 SSH 终端窗口。
    let filePreviewModel: FilePreviewModel
    private let fileProvider: @MainActor () -> any SFTPProviding
    private let startShell: @MainActor (LocalShellPane) -> Void

    /// 窗口里所有的 shell。
    var panes: [LocalShellPane] { tabs.panes.map(\.payload).filter(\.isTerminal) }
    /// 当前标签里的活动窗格（可能是 Code）。
    var active: LocalShellPane? { tabs.activePane?.payload }

    /// shell 标签的会话 id；Code 不是会话，为 nil。手机远控的标签顺序按它（`setTabOrder` / `setArranger`）。
    static let heldSessionID: (UPaneTab<LocalShellPane>) -> UUID? = { $0.payload.isTerminal ? $0.payload.id : nil }

    /// 写进保持进程布局的标签 id：shell 标签是会话 id。Code、文件标签不进布局：重启后没有会话可接。
    static let layoutTabID: (UPaneTab<LocalShellPane>) -> UUID? = { $0.payload.isTerminal ? $0.payload.id : nil }

    /// 按会话 id 找 shell。
    func pane(_ id: UUID) -> LocalShellPane? { panes.first { $0.id == id } }

    /// `tabStrip`：和别的标签模型共用的标签条（终端窗口里 SSH 与本机标签混排，`TerminalWindowModel`）。
    init(fileProvider: @escaping @MainActor () -> any SFTPProviding = { RemoteMacFileProvider.localShellAgent() },
         startShell: @escaping @MainActor (LocalShellPane) -> Void = { pane in
        Task { await pane.start() }
    },
         tabStrip: TerminalTabStrip? = nil) {
        self.startShell = startShell
        self.fileProvider = fileProvider
        // 文档都是游离的（`openDetached`），不进最近打开：给一份用完即弃的记录文件。
        let recents = FileManager.default.temporaryDirectory
            .appendingPathComponent("uTerm-local-files-\(UUID().uuidString)", isDirectory: true)
        filePreviewModel = FilePreviewModel(recentsStore: RecentFilesStore(rootDirectory: recents, fileName: "recents.json"),
                                            sftpProvider: { nil })
        if let tabStrip { tabs.share(tabStrip) }
        tabs.onPaneRemoved = { [weak self] removed, _ in
            removed.payload.dispose()
            guard let self else { return }
            self.filePaneOwners.forget(removed.id)
            // Code 窗格关掉：它收着的别的会话的文件一起放掉。
            if let code = removed.payload.codeTab {
                self.releasePanelFiles(of: code) { _ in true }
                self.releaseFilePanes(self.filePaneOwners.closeCodeTab(removed.id), savingFirst: true)
            }
            // 最后一个引用这份文档的标签关掉时放掉它（克隆出来的标签共用同一个；要存的关之前已经问过）。
            self.releaseFilePanes([removed], savingFirst: false)
        }
        // 分屏（⌘D）开的新窗格放一个新 shell，开在分屏起点那个 shell 的当前目录。
        tabs.makePaneForSplit = { [weak self] origin in
            self?.makeTab(directory: origin.flatMap { $0.payload.isTerminal ? $0.payload.workingDirectory : nil })
        }
        // 重启后按它放回标签的顺序和分屏（`LocalShellRestorer`）。
        let layoutWriter = HeldLayoutWriter(tabs: tabs, id: Self.layoutTabID) { [weak self] layout in
            for pane in self?.panes ?? [] { pane.updateLayout(layout) }
        }
        windowTracker.onChange = { [weak layoutWriter] in layoutWriter?.noteWindow($0) }
        self.layoutWriter = layoutWriter
    }

    func attach(_ registrar: TerminalSessionRegistrar) {
        self.registrar = registrar
        for pane in panes { pane.attach(registrar) }
        syncFocus()
    }

    /// 新开一个标签（排在当前标签后面）并切过去，返回它的会话 id（可以预先指定）。
    @discardableResult
    func addTab(id: UUID = UUID(), ordinal: Int? = nil, directory: String? = nil) -> UUID {
        tabs.openPane(makeTab(id: id, ordinal: ordinal, directory: directory))
        return id
    }

    /// 关掉一个标签（连同它的 shell）。返回 false = 没有这个标签。
    @discardableResult
    func close(_ id: UUID) -> Bool {
        return tabs.closePane(id)
    }

    /// 用户要关一个标签：前台还有程序在跑时先确认。手机远控关闭走 `close(_:)`，手机上已经确认过。
    func requestClose(_ id: UUID, window: NSWindow? = NSApp.keyWindow) {
        if let buffer = tabs.pane(id)?.payload.fileBuffer {
            // 文件标签：要问的是改过没存的内容。另一个标签还开着同一份文档就直接关。
            let close: @MainActor () -> Void = { [weak self] in _ = self?.close(id) }
            if tabs.panes.contains(where: { $0.id != id && $0.payload.fileBuffer === buffer }) {
                close()
            } else {
                filePreviewModel.closeAfterSaving(buffer, close: close)
            }
            return
        }
        if tabs.pane(id)?.payload.codeTab != nil {
            close(id)
            return
        }
        guard let pane = tabs.pane(id)?.payload else { return }
        TerminalCloseGuard.requestClose(pane.session, tabName: pane.session.shellTitle ?? pane.defaultTitle,
                                        window: window) { [weak self] in
            self?.close(id)
        }
    }

    /// 关一整个标签（标签条上的 ×、⇧⌘W）：只有一个窗格时同 `requestClose`；分了屏的，里面有程序在跑时一起问一次。
    func requestCloseTab(_ tabID: UUID, window: NSWindow? = NSApp.keyWindow) {
        guard let tab = tabs.tab(tabID) else { return }
        let panes = tab.groups.allTabs
        if panes.count == 1, let only = panes.first {
            requestClose(only.id, window: window)
            return
        }
        // 分屏里的文件标签各自先存（存不了的留着），终端一起确认。
        let sessions = panes.flatMap { tab -> [TerminalSession] in
            let pane = tab.payload
            return pane.isTerminal ? [pane.session] : []
        }
        TerminalCloseGuard.requestClose(sessions, tabName: nil, window: window) { [weak self] in
            guard let self else { return }
            for pane in panes {
                if let buffer = pane.payload.fileBuffer {
                    self.filePreviewModel.closeAfterSaving(buffer) { [weak self] in _ = self?.close(pane.id) }
                } else {
                    self.close(pane.id)
                }
            }
        }
    }

    /// ⌘W：只剩一个窗格时关窗口，否则只关活动窗格（分了屏的关掉这一格，标签里最后一格关掉标签跟着没了）。
    /// `window` 是按 ⌘W 的那个窗口（确认框落在它上面）。
    func handleCloseShortcut(window: NSWindow? = NSApp.keyWindow, closeWindow: () -> Void) {
        guard tabs.paneCount > 1 else {
            closeWindow()
            return
        }
        if let active { requestClose(active.id, window: window) }
    }

    /// 把一个标签切到前台并带出窗口。返回 false = 没有这个标签。
    /// 窗口要在切标签前取：目标标签的视图这时可能还没挂上去，组里正显示的那些才在窗口里。
    @discardableResult
    func reveal(_ id: UUID) -> Bool {
        let window = panes.lazy.compactMap { $0.session.ghostty.view.window }.first
        guard tabs.pane(id) != nil else { return false }
        tabs.activatePane(id)
        window?.bringToFront()
        return true
    }

    func splitActivePane(direction: SplitDirection) {
        tabs.splitActivePane(direction: direction)
    }

    func disposeAll() {
        layoutWriter?.stop(flushingPending: TerminalQuitPolicy.shared.isQuitting)
        for tab in tabs.panes { tab.payload.dispose() }
        tabs.reset()
    }

    /// 接回上次留下的会话（`LocalShellRestorer`）：窗口还空着时按布局放回原位，其余按序号接在活动组末尾。
    /// 旧版 Code 里跑着的也在这里，照普通标签接回，记着它是哪个会话（`agentRun`）。
    func adopt(_ restored: [LocalShellRestorer.Restored], layout: HeldSessionLayout?) {
        let byID = Dictionary(restored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let present = Set(panes.map(\.id))
        func make(_ id: UUID) -> UPaneTab<LocalShellPane> {
            let tab = makeTab(id: id, ordinal: byID[id]?.ordinal)
            if let run = byID[id]?.agentRun { tab.payload.trackAgent(run) }
            return tab
        }
        let applied = tabs.adoptHeldSessions(
            restored.map(\.id).filter { !present.contains($0) }, layout: layout, id: Self.layoutTabID, make: make,
            // 接回的会话排到最后（不是当前标签后面）：保持它们之间的先后。
            append: { tabs.openPane(make($0), after: tabs.tabs.last?.id) })
        if applied { windowTracker.restore(layout?.window) }
        onHeldSessionsAdopted?(layout)
    }

    /// 接回了上次留下的会话（终端窗口按布局里整条标签条的先后把 SSH 与本机标签排回去）。
    @ObservationIgnored var onHeldSessionsAdopted: ((HeldSessionLayout?) -> Void)?

    /// 整个窗口标签条的先后，跟布局一起写进保持进程（`HeldSessionLayout.windowOrder`）。
    func setHeldWindowOrder(_ order: @escaping @MainActor () -> [UUID]?) {
        layoutWriter?.windowOrder = order
    }

    /// 和 SSH 标签共用标签条、当前的是 SSH 标签时不报（由那一边报）。
    func syncFocus() {
        guard let registrar else { return }
        guard tabs.activeTab != nil || tabs.strip.activeID == nil else { return }
        registrar.registry.setFocusedSession(focusedSessionID, inWindow: registrar.windowID)
    }

    /// 前台的 shell 会话。
    var focusedSessionID: UUID? { active.flatMap { $0.isTerminal ? $0.id : nil } }

    // MARK: Code

    /// 打开这台 Mac 的 Code 并设为前台：本窗口已经有了就切过去（`focusCodeTab`），没有才新开一个窗格。只在 Code 窗口里用
    ///（每台主机一扇，见 `CodeWindowRouter`）。`directory` 是「＋」新会话默认的目录。返回那个窗格的 id。
    @discardableResult
    func openCodeTab(directory: String?) -> UUID {
        if let id = focusCodeTab(directory: directory) { return id }
        let code = makeCodeTab(directory: directory)
        tabs.openPane(code)
        return code.id
    }

    /// 本窗口里的 Code：切过去；`directory` 同新开时，记成「新会话」
    /// 的目录、列表定位到它（右边正看的会话不动）。返回它的 id，本窗口没有为 nil。
    @discardableResult
    func focusCodeTab(directory: String?) -> UUID? {
        guard let tab = tabs.panes.first(where: { $0.payload.codeTab != nil }), let code = tab.payload.codeTab else {
            return nil
        }
        if let directory {
            code.newSessionDirectory = directory
            code.requestReveal(directory: directory)
        }
        tabs.activatePane(tab.id)
        return tab.id
    }

    private func makeCodeTab(id: UUID = UUID(), directory: String?) -> UPaneTab<LocalShellPane> {
        // 起始页的候选接上本机终端最近待过的目录（同标签条「＋」菜单那一份：开着的标签所在的目录在前）；
        // 「选择文件夹…」用系统的文件夹面板。
        let code = CodeTabModel(hostName: LocalShellIdentity.serverName, directory: directory,
                                directoryChooser: .localFolder,
                                recentDirectories: {
                                    LocalShellWorkspaces.shared.list(open: LocalShellWindowRouter.shared.openDirectories)
                                })
        code.chatHost = .live
        code.bots = .live
        code.openTerminal = { [weak self] directory in _ = self?.registrar?.registry.openLocalShell?(directory, .local) }
        let pane = LocalShellPane(id: id, ordinal: 0, codeTab: code)
        return UPaneTab(id: pane.id, payload: pane)
    }

    // MARK: 换窗口

    /// 把一整个标签交给别的窗口（拖到别的窗口的标签条或窗格上、拖出成新窗口），放在 `slot`。shell 不断，
    /// 开着的文件一起过去，之后由那个窗口登记、写保持进程的归属。返回 false = 没有这个标签。
    @discardableResult
    func handOver(_ tabID: UUID, to target: LocalShellWindowModel, at slot: UPaneReorderSlot) -> Bool {
        guard target !== self, let tab = tabs.detachTab(tabID) else { return false }
        // 文件格的归属、Code 收着的别的会话的文件一起过去。
        let parked = filePaneOwners.handOver(tab.groups.allTabs.map(\.id), to: target.filePaneOwners)
        for pane in tab.groups.allTabs.map(\.payload) + parked.map(\.payload) {
            if let buffer = pane.fileBuffer { filePreviewModel.handOverDetached(buffer.id, to: target.filePreviewModel) }
            target.rebind(pane)
        }
        target.tabs.adoptTab(tab, at: slot)
        return true
    }

    /// 别的窗口交过来的 shell：本窗口的打开文件入口、注册表凭条。
    private func rebind(_ pane: LocalShellPane) {
        wireFileOpening(pane)
        if let registrar { pane.attach(registrar) }
    }

    /// shell 的当前目录（打开 Code 时「新会话」的目录、列表定位到哪）。还没问到时、不是 shell 为 nil。
    static func codeDirectory(_ pane: LocalShellPane) -> String? {
        guard pane.codeTab == nil else { return nil }
        return pane.workingDirectory.flatMap(ClaudeProjectPath.normalized)
    }

    private func makeTab(id: UUID = UUID(), ordinal: Int? = nil, directory: String? = nil) -> UPaneTab<LocalShellPane> {
        let pane = LocalShellPane(id: id, ordinal: ordinal ?? nextOrdinal(), directory: directory)
        if let registrar { pane.attach(registrar) }
        wireFileOpening(pane)
        startShell(pane)
        return UPaneTab(id: id, payload: pane)
    }

    // MARK: 文件标签

    /// shell 标签里 ⌘ 点的 Markdown、程序请求预览的文件（OSC 6975）开在旁边
    ///（`TerminalSession.openTerminalLink`）。
    private func wireFileOpening(_ pane: LocalShellPane) {
        pane.session.onFilePreviewRequest = { [weak self, weak pane] path in
            guard let self, let pane else { return }
            Task { await self.openFile(path, besidePane: pane.id) }
        }
    }

    /// 终端旁边打开一个本机文件（同 SSH 终端窗口的 `WorkspaceModel.openInTerminalArea`）：在发起的那个窗格所在的标签里
    /// 往右分出一格；发起的那个会话已经有一格临时打开的文件就顶替它；焦点留在发起的终端上。已经开着就带到前台并重读
    ///（程序刚改过它）。不是普通文件（目录、不存在，worktree 里也没有）不开。
    ///
    /// 文件格归发起的那个会话（`TerminalFilePaneOwners`）：复用、顶替都只认它自己开的；Code 里右边没在显示的会话
    /// 开的直接收着，切到它时才出来。`paneID` 是 Code 窗格本身时（控制台里点的）归右边此刻显示的那个控制台。
    func openFile(_ path: String, besidePane paneID: UUID?) async {
        let provider = fileProvider()
        // 不存在时到 Claude Code 的 worktree 里找（回复里的相对路径常是相对那个 worktree 的）。
        guard let path = await TerminalLinkWorktree.locate(path, provider: provider) else { return }
        let host: (tab: UPaneTab<LocalShellPane>, code: CodeTabModel)? = paneID.flatMap(tabs.pane).flatMap { tab in
            tab.payload.codeTab.map { (tab, $0) }
        }
        // Code 里的会话打开的在右侧面板的「文件」标签里，不另分一格。
        if let host, host.tab.id == paneID, let scope = host.code.panelScope {
            return await openInPanel(path, scope: scope, code: host.code, provider: provider)
        }
        let owner = paneID.flatMap { id in host?.tab.id == id ? host?.code.displayedSessionID : id }
        let anchor = host?.tab.id ?? paneID

        // 已经开着：切过去并重读。收着的（Code 右边没在显示这个会话）只重读，不放出来。
        let owned = owner.flatMap { owner in anchor.map { filePaneOwners.visiblePanes(ownedBy: owner, besides: $0, in: tabs) } } ?? []
        let parked = owner.map(filePaneOwners.parkedPanes(ownedBy:)) ?? []
        if let existing = (owned + parked).first(where: { $0.payload.fileBuffer?.remotePath == path }),
           let buffer = existing.payload.fileBuffer {
            if owned.contains(where: { $0.id == existing.id }) { tabs.activatePane(existing.id) }
            restoreFocus(to: anchor)
            await filePreviewModel.reloadDetached(buffer)
            return
        }

        let buffer = await filePreviewModel.openDetached(path: path, provider: provider)
        let file = LocalShellPane(ordinal: 0, fileBuffer: buffer)
        let fileTab = UPaneTab(id: file.id, payload: file, isTransient: true)
        // Code 里的会话：先按它摆（它收着的文件格先放出来，好照常顶替），摆完再按右边显示的那个会话收回去。
        if let owner, let host { showFilePanes(of: owner, in: host.code, codePane: host.tab.id) }
        if let owner {
            let owned = anchor.map { filePaneOwners.visiblePanes(ownedBy: owner, besides: $0, in: tabs) } ?? []
            filePaneOwners.record(fileTab.id, owner: owner)
            place(fileTab, besides: anchor, replacing: owned.first { $0.isTransient && $0.payload.fileBuffer != nil })
        } else {
            place(fileTab, besides: anchor, replacing: nil)
        }
        if let host { codeTabShowsSession(host.code, codePane: host.tab.id) }
        restoreFocus(to: anchor)
    }

    private func openInPanel(_ path: String, scope: AgentOverviewScope, code: CodeTabModel, provider: any SFTPProviding) async {
        let item = CodePanelItem.file(path)
        if let open = code.panel.files.buffer(at: path, in: scope) {
            code.panel.open(item, in: scope)
            return await filePreviewModel.reloadDetached(open)
        }
        let buffer = await filePreviewModel.openDetached(path: path, provider: provider)
        code.panel.files.add(buffer, in: scope)
        // 读的这一会儿里换了项目：开在它名下，不打断现在看的。
        if code.panelScope?.id == scope.id { code.panel.open(item, in: scope) } else { code.panel.select(item, in: scope) }
    }

    /// 重开之后第一次看到这个标签：读回来。没有这个文件了为 false。
    func restorePanelFile(_ path: String, scope: AgentOverviewScope, in code: CodeTabModel) async -> Bool {
        let provider = fileProvider()
        guard let stat = try? await provider.stat(path), TerminalLinkTarget.isOpenableFile(stat) else { return false }
        if code.panel.files.buffer(at: path, in: scope) == nil {
            code.panel.files.add(await filePreviewModel.openDetached(path: path, provider: provider), in: scope)
        }
        return true
    }

    /// 「＋ › 文件…」。
    private func choosePanelFile(in code: CodeTabModel, codePane: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        if case .project(.directory(let path)) = code.panelScope { panel.directoryURL = URL(fileURLWithPath: path) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await openFile(url.path, besidePane: codePane) }
    }

    func panelFileHost(for code: CodeTabModel, codePane: UUID) -> CodePanelFileHost {
        CodePanelFileHost(content: { [filePreviewModel] buffer in
            AnyView(PreviewBufferBody(buffer: buffer, onLoadMarkdownImage: { source, buffer in
                try await filePreviewModel.loadMarkdownImage(source: source, referencedBy: buffer)
            }))
        }, close: { [weak self] in self?.closePanelFile($0, in: code) },
        choose: { [weak self] in self?.choosePanelFile(in: code, codePane: codePane) },
        restore: { [weak self] in await self?.restorePanelFile($0, scope: $1, in: code) ?? false })
    }

    func closePanelFile(_ buffer: FileBuffer, in code: CodeTabModel) {
        filePreviewModel.closeAfterSaving(buffer) { [weak self] in
            code.panel.forgetFile(buffer)
            self?.filePreviewModel.releaseDetached(buffer.id)
        }
    }

    /// bot 删了、Code 关掉了：面板里开的文件存好放掉。
    private func releasePanelFiles(of code: CodeTabModel, where isGone: (_ scope: String) -> Bool = { _ in true }) {
        for buffer in code.panel.files.removeAll(where: isGone) {
            filePreviewModel.closeAfterSaving(buffer) { [weak self] in self?.filePreviewModel.releaseDetached(buffer.id) }
        }
    }

    /// 在 `anchor` 那一格所在的标签里往右分出一格放文件；`transient` 是那个会话临时打开的那一格，就地顶替它。
    /// 没有发起的那一格时开成新标签。
    private func place(_ fileTab: UPaneTab<LocalShellPane>, besides anchor: UUID?,
                       replacing transient: UPaneTab<LocalShellPane>?) {
        guard let anchor, let at = tabs.locate(anchor) else {
            tabs.openPane(fileTab)
            return
        }
        guard let transient, let slot = at.tab.groups.locateTab(transient.id) else {
            tabs.insertPane(fileTab, nextTo: anchor, zone: .trailing)
            return
        }
        // 就地顶替那一格（组件不发 `onTabRemoved`）：它的文档在这里放掉。
        at.tab.groups.openTab({ fileTab }, asTransient: true, in: slot.groupID)
        filePaneOwners.forget(transient.id)
        releaseFilePanes([transient], savingFirst: false)
    }

    /// Code 右边显示的会话换了：终端旁边只留这个会话开的文件格（`TerminalFilePaneOwners.show`）。
    func codeTabShowsSession(_ code: CodeTabModel, codePane: UUID) {
        showFilePanes(of: code.displayedSessionID, in: code, codePane: codePane)
    }

    private func showFilePanes(of session: UUID?, in code: CodeTabModel, codePane: UUID) {
        let bots = CodeTabBots.live.store
        releasePanelFiles(of: code) { scope in
            scope.hasPrefix("bot:") && UUID(uuidString: String(scope.dropFirst(4))).map { bots.profile($0) == nil } ?? true
        }
        let released = filePaneOwners.show(session, isAlive: { code.hasSession($0) || bots.profile($0) != nil },
                                           codePane: codePane, in: tabs)
        releaseFilePanes(released, savingFirst: true)
    }

    /// 文件格离开了终端区（关掉、被顶替、收着时会话没了）：别处（另一格、收着的）不再引用的文档放掉。
    /// `savingFirst`：先存改过没存的（收着的文件格没经过关闭时的确认）。
    private func releaseFilePanes(_ panes: [UPaneTab<LocalShellPane>], savingFirst: Bool) {
        let live = tabs.panes + filePaneOwners.parkedPanes
        for pane in panes {
            guard let buffer = pane.payload.fileBuffer, !live.contains(where: { $0.payload.fileBuffer === buffer })
            else { continue }
            let release: @MainActor () -> Void = { [weak self] in self?.filePreviewModel.releaseDetached(buffer.id) }
            if savingFirst { filePreviewModel.closeAfterSaving(buffer, close: release) } else { release() }
        }
    }

    /// 活动组前台的文件标签的文档（⌘S 没带文档 id 时存它）。
    var activeFileBufferID: UUID? { active?.fileBuffer?.id ?? panelFile?.buffer.id }

    /// Code 右侧面板里正显示着的文件。
    var panelFile: (buffer: FileBuffer, code: CodeTabModel)? {
        guard let code = active?.codeTab, let scope = code.panelScope, let item = code.shownPanelItem, item.kind == .file,
              let buffer = code.panel.files.buffer(at: item.ref, in: scope) else { return nil }
        return (buffer, code)
    }

    private func restoreFocus(to paneID: UUID?) {
        guard let paneID else { return }
        tabs.activatePane(paneID)
    }

    /// 最小的没人用的序号。
    private func nextOrdinal() -> Int {
        let used = Set(panes.map(\.ordinal))
        return (1...).first { !used.contains($0) } ?? 1
    }
}

/// 本机终端「开标签」的路由：手机远控新建的 shell 送进最近活跃的本机终端窗口；没有窗口时由调用方开新窗口
///（`LocalShellWindowID` 只能在 Scene 环境里开）。同 `TerminalWindowRouter`。
///
/// 本机的 Code 窗口也在这里登记（`acceptsNewTabs` 为 false）：它的 shell 照样算进接回、退出、最近目录，只是新开的 shell
/// 不送进去。
@MainActor
final class LocalShellWindowRouter {
    static let shared = LocalShellWindowRouter()

    private struct Entry {
        weak var window: NSWindow?
        weak var model: LocalShellWindowModel?
        var acceptsNewTabs = true
    }

    private var entries: [UUID: Entry] = [:]
    /// 按最近成为 key 的先后排列，最后一个最新。
    private var activationOrder: [UUID] = []

    private init() {}

    func register(windowID: UUID, window: NSWindow?, model: LocalShellWindowModel, acceptsNewTabs: Bool = true) {
        let previous = entries[windowID]?.window
        entries[windowID] = Entry(window: window ?? previous, model: model, acceptsNewTabs: acceptsNewTabs)
        if !activationOrder.contains(windowID) { activationOrder.append(windowID) }
    }

    func unregister(windowID: UUID) {
        entries[windowID] = nil
        activationOrder.removeAll { $0 == windowID }
    }

    func model(forWindow windowID: UUID) -> LocalShellWindowModel? {
        entries[windowID]?.model
    }

    func window(forWindow windowID: UUID) -> NSWindow? {
        entries[windowID]?.window
    }

    /// 本机终端窗口（含 Code 窗口）的 model，最近活跃的在前。
    var modelsByRecency: [LocalShellWindowModel] {
        activationOrder.reversed().compactMap { entries[$0]?.model }
    }

    /// 哪个窗口里有这个 shell（含 Code 里跑着的）。
    func model(containing paneID: UUID) -> LocalShellWindowModel? {
        modelsByRecency.first { $0.pane(paneID) != nil }
    }

    /// 所有本机终端窗口里的会话，退出流程用。
    var allPanes: [LocalShellPane] {
        entries.values.flatMap { $0.model?.panes ?? [] }
    }

    /// 开着的标签所在的目录：最近活跃的窗口在前，窗口里当前标签在前。
    var openDirectories: [String] {
        activationOrder.reversed().flatMap { id -> [String] in
            guard let model = entries[id]?.model else { return [] }
            let panes = model.panes
            return (panes.filter { $0.id == model.active?.id } + panes.filter { $0.id != model.active?.id })
                .compactMap(\.workingDirectory)
        }
    }

    func markActive(windowID: UUID) {
        guard entries[windowID] != nil else { return }
        activationOrder.removeAll { $0 == windowID }
        activationOrder.append(windowID)
    }

    /// 新开一个本机 shell：有本机终端窗口就加一个标签进去，没有才开窗口。返回预先定好的会话 id。
    @discardableResult
    func openShell(directory: String? = nil, openWindow: (LocalShellWindowID) -> Void) -> UUID {
        let paneID = UUID()
        if !openTabInExistingWindow(paneID: paneID, directory: directory) {
            openWindow(LocalShellWindowID(id: UUID(), firstPaneID: paneID, directory: directory))
        }
        return paneID
    }

    /// 在最近活跃的本机终端窗口里开一个标签（会话 id = `paneID`）并带到前台。
    /// 返回 false = 当前没有本机终端窗口，调用方应开新窗口。
    func openTabInExistingWindow(paneID: UUID, directory: String? = nil) -> Bool {
        for id in activationOrder.reversed() {
            guard let entry = entries[id], entry.acceptsNewTabs, let model = entry.model else { continue }
            model.addTab(id: paneID, directory: directory)
            if let window = entry.window {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            return true
        }
        return false
    }
}

extension OpenWindowAction {
    /// 用户自己新开本机终端（欢迎页、菜单、Dock）：第一次先问局域网连接要不要保住，这只能在 shell 起来之前定。
    @MainActor
    @discardableResult
    func newLocalShellAskingFirst() -> UUID {
        LocalShellNetworkPolicy.askIfNeeded()
        return newLocalShell()
    }

    /// 手机、命令行发起的直接走这里：Mac 前可能没有人，不能弹框挡住。
    @MainActor
    @discardableResult
    func newLocalShell(directory: String? = nil, forRemote: Bool = false) -> UUID {
        LocalShellWindowRouter.shared.openShell(directory: directory) { windowID in
            // 替远端开的窗口应用锁着也挂内容（盖着锁屏），不然 shell 要等这台 Mac 前有人解锁才起来。
            if forRemote { AppLockRemoteAccess.shared.admit(windowID.id) }
            self(value: windowID)
        }
    }
}

/// 本机终端窗口现在就是终端窗口（`TerminalWindowView`）：本机 shell 标签和 SSH 标签混在一条标签条上。
/// 这个名字留给界面画廊与测试注入现成的本机模型。
struct LocalShellWindowView: View {
    let windowID: LocalShellWindowID?
    let catalogModel: LocalShellWindowModel?

    init(windowID: LocalShellWindowID?, catalogModel: LocalShellWindowModel? = nil) {
        self.windowID = windowID
        self.catalogModel = catalogModel
    }

    var body: some View {
        TerminalWindowView(windowID: windowID, catalogLocal: catalogModel)
    }
}

/// 本机终端窗口的终端区。拖放分屏、分隔条、按下即激活都在组件里，参数与 SSH 终端窗口的 `TerminalArea` 一致。
struct LocalShellTerminalArea: View {
    let model: LocalShellWindowModel

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let background = SwiftUI.Color(
            nsColor: TerminalColorScheme.resolve(dark: colorScheme == .dark).backgroundColor)
        TerminalTabsArea(
            tabs: model.tabs,
            background: background,
            content: { tab, _ in
                if let code = tab.payload.codeTab {
                    codeTab(code, tabID: tab.id)
                } else if let buffer = tab.payload.fileBuffer {
                    PreviewBufferBody(buffer: buffer, onLoadMarkdownImage: { source, buffer in
                        try await model.filePreviewModel.loadMarkdownImage(source: source, referencedBy: buffer)
                    })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // 组标签条藏着，这一格自己带关闭（改过没存的先存，同 ⌘W）。
                    .environment(\.previewPaneClose, PreviewPaneClose { model.requestClose(tab.id) })
                } else {
                    LocalShellPaneView(pane: tab.payload, background: background) { model.close(tab.id) }
                }
            },
            onRequestClose: { tab in model.requestClose(tab.id) },
            // Code 铺满卡片：侧栏的分隔线接到底边，输入框的投影不被凹槽的边裁掉（2026-11-29 用户报）。
            usesWells: { panes in panes.allSatisfy { $0.codeTab == nil } },
            placeholder: { background })
    }

    /// Code：读这台 Mac 上的记录（App 带沙盒，经包内的辅助程序读，同独立历史窗口）。
    private func codeTab(_ code: CodeTabModel, tabID: UUID) -> some View {
        CodeTabView(
            code: code,
            makeConnection: {
                AgentHistoryConnection(preferredDirectory: code.newSessionDirectory, tools: AgentHistoryTool.allCases,
                                       followsCurrentProject: false, pinHost: { .local },
                                       connect: { _ in RemoteMacFileProvider.localShellAgent() })
            },
            bots: .live)
        // bot 的聊天里点的 Markdown、图片（附件、消息里的路径）开在右侧面板（`ConsoleFileOpening`）。
        .environment(\.consoleOpenFile, ConsoleFileOpener { path in Task { await model.openFile(path, besidePane: tabID) } })
        .environment(\.codePanelFileHost, model.panelFileHost(for: code, codePane: tabID))
        // 旁边开着的文件跟着右边显示的会话换，不跨会话。
        .onChange(of: code.displayedSessionID, initial: true) { _, _ in
            model.codeTabShowsSession(code, codePane: tabID)
        }
    }

    /// 在每个 chip 自己的 body 里求值：`shellTitle` 可能高频变化，只让这一枚标签跟着重算。
    static func descriptor(for pane: LocalShellPane) -> UPaneTabDescriptor {
        if let buffer = pane.fileBuffer {
            return UPaneTabDescriptor(title: buffer.displayName, icon: .system("doc.text"), isDirty: buffer.isDirty,
                                      help: buffer.remotePath)
        }
        if pane.codeTab != nil {
            // Code 窗口不画标签条，这一枚只在窗口标题之类的地方用到名字。
            return UPaneTabDescriptor(title: TerminalArea.codeTabBaseTitle, leadingDot: UD.success)
        }
        let session = pane.session
        let controlled = session.remoteController != nil
        let shellTitle = session.shellTitle
        let status = session.programStatus
        return UPaneTabDescriptor(
            title: shellTitle.map(TerminalArea.clippedTabTitle) ?? pane.defaultTitle,
            icon: controlled ? .system(session.remoteControllerSymbol) : .none,
            leadingDot: status?.tabDot ?? (session.connectionState == .connected ? UD.success : UD.text4),
            help: session.remoteController.map { String(localized: "\($0) 正在接管") } ?? status?.tabHelp ?? shellTitle ?? pane.defaultTitle)
    }
}

/// 一个标签的面板内容。单独成视图：连接状态只让它自己重算。
private struct LocalShellPaneView: View {
    let pane: LocalShellPane
    let background: SwiftUI.Color
    let onClose: () -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(background)
    }

    @ViewBuilder private var content: some View {
        switch pane.session.connectionState {
        case .idle, .connecting:
            VStack(spacing: 10) {
                UDIndeterminateBar().frame(width: 140)
                Text("正在启动本机 shell…").font(UD.caption).foregroundStyle(UD.text3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .connected:
            RemoteControlledTerminal(session: pane.session)
        case .failed(let message):
            stateView(systemImage: "exclamationmark.triangle", title: String(localized: "本机终端未能启动"), detail: message)
        case .disconnected:
            stateView(systemImage: "checkmark.circle", title: String(localized: "shell 已退出"), detail: "")
        }
    }

    private func stateView(systemImage: String, title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage).font(.largeTitle).foregroundStyle(UD.text3)
            Text(title).font(.headline).foregroundStyle(UD.text)
            if !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(UD.text3)
                    .multilineTextAlignment(.center).textSelection(.enabled)
                    .frame(maxWidth: 420)
            }
            HStack(spacing: 10) {
                UDButton(title: String(localized: "重新启动")) { Task { await pane.start() } }
                UDButton(title: String(localized: "关闭标签页"), style: .secondary, action: onClose)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// 把窗口登记进 `LocalShellWindowRouter`（拿到 NSWindow 才能带到前台）。同 `TerminalWindowRouterBinding`。
/// Code 窗口登记时 `acceptsNewTabs` 为 false：新开的本机 shell 不送进去。
struct LocalShellWindowRouterBinding: NSViewRepresentable {
    let windowID: UUID?
    let model: LocalShellWindowModel
    var acceptsNewTabs = true

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(windowID: windowID, model: model, acceptsNewTabs: acceptsNewTabs)
    }

    func updateNSView(_ nsView: ProbeView, context: Context) { nsView.registerIfNeeded() }

    final class ProbeView: NSView {
        let windowID: UUID?
        let model: LocalShellWindowModel
        let acceptsNewTabs: Bool

        init(windowID: UUID?, model: LocalShellWindowModel, acceptsNewTabs: Bool) {
            self.windowID = windowID
            self.model = model
            self.acceptsNewTabs = acceptsNewTabs
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let windowID else { return }
            if window == nil {
                LocalShellWindowRouter.shared.unregister(windowID: windowID)
            } else {
                registerIfNeeded()
            }
        }

        func registerIfNeeded() {
            guard let windowID, let window else { return }
            LocalShellWindowRouter.shared.register(windowID: windowID, window: window, model: model,
                                                   acceptsNewTabs: acceptsNewTabs)
        }
    }
}
