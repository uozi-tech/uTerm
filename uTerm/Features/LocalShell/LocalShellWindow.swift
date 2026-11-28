import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import UPaneTree

/// 本机终端窗口的身份。一个窗口一棵分屏树，每个标签一个 shell；手机远控「新建终端」优先把标签加进
/// 最近活跃的本机终端窗口（见 `LocalShellWindowRouter`），没有才开新窗口。
nonisolated struct LocalShellWindowID: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    /// 第一个标签的会话 id。手机远控开窗口时预先定好，好按它等会话登记；为 nil 时窗口自己开一个。
    var firstPaneID: UUID?
    /// 第一个标签的工作目录，nil = 主目录。
    var directory: String?
}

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

    init(windowID: UUID, ordinal: Int, layout: HeldSessionLayout? = nil) {
        self.windowID = windowID
        self.ordinal = ordinal
        self.layout = layout
    }

    /// 布局是别的版本写的、解不开时当没有，不连累整条归属：否则这个会话会被单独开进一个新窗口。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        windowID = try container.decode(UUID.self, forKey: .windowID)
        ordinal = try container.decode(Int.self, forKey: .ordinal)
        layout = try? container.decodeIfPresent(HeldSessionLayout.self, forKey: .layout)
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
    @ObservationIgnored private var registrar: TerminalSessionRegistrar?
    @ObservationIgnored private var directoryTracking: Task<Void, Never>?
    @ObservationIgnored private(set) var isDisposed = false
    /// Code 标签页（`CodeTabModel`）：不是 shell，不起、不登记；里面跑着的会话各有自己的 `LocalShellPane`，不在标签树里。
    let codeTab: CodeTabModel?
    /// 文件标签：⌘ 点的 Markdown、程序请求预览的文件，在终端旁边打开、能改、自动保存（同 SSH 终端窗口的文件标签）。
    /// 不是 shell；文档归窗口的 `FilePreviewModel`，最后一个引用它的标签关掉时由窗口放掉。
    let fileBuffer: FileBuffer?
    /// 会话放在 holder 的哪个命名空间。缺省是本机终端的那个（重启时 `LocalShellRestorer` 接回）；控制台
    ///（`ConsoleRuntime`）用自己的，免得被当成普通标签开进窗口。
    let namespace: String

    /// `cd` 没有事件可等，只能隔一阵问一次。只是一次系统调用，开销可以忽略；短暂路过的目录也不会被记进最近列表。
    private static let directoryPollInterval: Duration = .seconds(3)

    /// 同名 shell 多开时名字带序号（zsh、zsh 2……），手机列表里分得清；shell 没设标题时标签也显示它。
    var defaultTitle: String {
        if codeTab != nil { return TerminalArea.codeTabBaseTitle }
        if let fileBuffer { return fileBuffer.displayName }
        return ordinal > 1 ? "\(shellName) \(ordinal)" : shellName
    }

    /// 是 shell 标签（不是 Code 标签页、文件标签）。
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
        return LocalShellSessionAttributes(windowID: windowID, ordinal: ordinal, layout: layout)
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

/// Code 标签页里跑着会话的终端就是一个不在标签树里的本机 shell（见 `LocalShellWindowModel.makeCodeRun`）。
extension LocalShellPane: CodeTabTerminal {
    func runCodeCommand(_ command: String) { session.startCodeCommand(command) }
    var codeCommandHasEnded: Bool { session.codeCommandHasEnded }
    var codeProgramStatus: ProgramStatusRecord? { session.programReport }
    var codeCommandMarker: String? { session.codeCommandMarker }
    func restoreCodeCommand(marker: String?, startedAt: Date) {
        session.restoreCodeCommand(marker: marker, startedAt: startedAt)
    }
}

/// 一个本机终端窗口的布局：一条标签条、标签里套分屏（`TerminalTabsModel`），与 SSH 终端窗口同一套。
/// 窗格 id 就是 `LocalShellPane.id`，也就是注册表里的会话 id。
@MainActor
@Observable
final class LocalShellWindowModel {
    let tabs = TerminalTabsModel<LocalShellPane>()
    @ObservationIgnored private var registrar: TerminalSessionRegistrar?
    @ObservationIgnored private var layoutWriter: HeldLayoutWriter?
    /// 窗口的位置跟布局一起存；接回时照它还原。
    @ObservationIgnored let windowTracker = HeldWindowTracker()
    /// 文件标签的文档：读写经辅助程序（App 在沙盒里，读不到主目录），⌘S、自动保存、关窗前存都同 SSH 终端窗口。
    let filePreviewModel: FilePreviewModel
    private let fileProvider: @MainActor () -> any SFTPProviding
    private let startShell: @MainActor (LocalShellPane) -> Void

    /// 窗口里所有的 shell：shell 标签，加上 Code 标签页里跑着的（它们不在标签树里）。
    var panes: [LocalShellPane] {
        tabs.panes.flatMap { tab -> [LocalShellPane] in
            if let code = tab.payload.codeTab { return code.runs.compactMap { $0.terminal as? LocalShellPane } }
            return tab.payload.fileBuffer == nil ? [tab.payload] : []
        }
    }
    /// 当前标签里的活动窗格（可能是 Code 标签页）。
    var active: LocalShellPane? { tabs.activePane?.payload }

    /// shell 标签的会话 id；Code 标签页不是会话，为 nil。手机远控的标签顺序按它（`setTabOrder` / `setArranger`）。
    static let heldSessionID: (UPaneTab<LocalShellPane>) -> UUID? = { $0.payload.isTerminal ? $0.payload.id : nil }

    /// 写进保持进程布局的标签 id：shell 标签是会话 id，Code 标签页是它自己的 id（它是什么、里面跑着哪些会话记在
    /// `HeldSessionLayout.codeTabs`），重启后都在原位接回。
    /// 文件标签不进布局：重启后不开回来（没有会话可接）。
    static let layoutTabID: (UPaneTab<LocalShellPane>) -> UUID? = { $0.payload.fileBuffer == nil ? $0.payload.id : nil }

    /// 按会话 id 找 shell（含 Code 标签页里跑着的）。
    func pane(_ id: UUID) -> LocalShellPane? { panes.first { $0.id == id } }

    init(fileProvider: @escaping @MainActor () -> any SFTPProviding = { RemoteMacFileProvider.localShellAgent() },
         startShell: @escaping @MainActor (LocalShellPane) -> Void = { pane in
        Task { await pane.start() }
    }) {
        self.startShell = startShell
        self.fileProvider = fileProvider
        // 文档都是游离的（`openDetached`），不进最近打开：给一份用完即弃的记录文件。
        let recents = FileManager.default.temporaryDirectory
            .appendingPathComponent("uTerm-local-files-\(UUID().uuidString)", isDirectory: true)
        filePreviewModel = FilePreviewModel(recentsStore: RecentFilesStore(rootDirectory: recents, fileName: "recents.json"),
                                            sftpProvider: { nil })
        tabs.onPaneRemoved = { [weak self] removed, remaining in
            removed.payload.dispose()
            // 最后一个引用这份文档的标签关掉时放掉它（克隆出来的标签共用同一个）。
            if let buffer = removed.payload.fileBuffer,
               !remaining.contains(where: { $0.payload.fileBuffer === buffer }) {
                self?.filePreviewModel.releaseDetached(buffer.id)
            }
        }
        // 分屏（⌘D）开的新窗格放一个新 shell，开在分屏起点那个 shell 的当前目录。
        tabs.makePaneForSplit = { [weak self] origin in
            self?.makeTab(directory: origin.flatMap { $0.payload.isTerminal ? $0.payload.workingDirectory : nil })
        }
        // 重启后按它放回标签的顺序和分屏、Code 标签页和里面跑着的会话（`LocalShellRestorer`）。
        // Code 标签页里跑着的 shell 也各存一份：窗口里只剩它们时也接得回来。
        let layoutWriter = HeldLayoutWriter(tabs: tabs, id: Self.layoutTabID, codeTabs: { [weak self] in
            self?.codeTabRecords() ?? []
        }) { [weak self] layout in
            for pane in self?.panes ?? [] { pane.updateLayout(layout) }
        }
        windowTracker.onChange = { [weak layoutWriter] in layoutWriter?.noteWindow($0) }
        self.layoutWriter = layoutWriter
    }

    func attach(_ registrar: TerminalSessionRegistrar) {
        self.registrar = registrar
        for pane in panes { pane.attach(registrar) }
        // 这台 Mac 只开一个 Code 标签页：别的窗口（另一个本机终端窗口）要开的时候切到这里的那个。
        let windowID = registrar.windowID
        registrar.registry.setCodeTabFocuser(forWindow: windowID) { [weak self] host, directory in
            guard host == LocalShellIdentity.serverID, let self,
                  let id = self.focusCodeTab(directory: directory) else { return nil }
            (LocalShellWindowRouter.shared.window(forWindow: windowID)
                ?? self.panes.lazy.compactMap { $0.session.ghostty.view.window }.first)?.bringToFront()
            return id
        }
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
        if let (_, code) = codeTab(running: id) { return code.end(id) }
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
        if let code = tabs.pane(id)?.payload.codeTab {
            // Code 标签页：里面跑着的会话有前台程序时问一次，确认后一起结束（`onTabRemoved` → `dispose`）。
            TerminalCloseGuard.requestClose(code.terminals.compactMap { ($0 as? LocalShellPane)?.session },
                                            tabName: TerminalArea.codeTabBaseTitle, window: window) { [weak self] in
                self?.close(id)
            }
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
            if let code = pane.codeTab { return code.terminals.compactMap { ($0 as? LocalShellPane)?.session } }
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

    /// ⌘W：前台是 Code 标签页、右边显示着它里面的会话时只结束那个会话（`CodeTabModel.closeShortcut`）；
    /// 否则只剩一个窗格时关窗口，再否则只关活动窗格（分了屏的关掉这一格，标签里最后一格关掉标签跟着没了）。
    /// `window` 是按 ⌘W 的那个窗口（确认框落在它上面）。
    func handleCloseShortcut(window: NSWindow? = NSApp.keyWindow, closeWindow: () -> Void) {
        if TerminalCloseGuard.endDisplayedSession(of: active?.codeTab, window: window,
                                                  session: { ($0 as? LocalShellPane)?.session }) {
            return
        }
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
        // Code 标签页里跑着的会话：切到那个标签页，右边换成它的终端。
        if let (tab, code) = codeTab(running: id) {
            tabs.activatePane(tab.id)
            code.selectRun(id)
            window?.bringToFront()
            return true
        }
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
        // Code 标签页的 `dispose` 连带结束它里面跑着的 shell。
        for tab in tabs.panes { tab.payload.dispose() }
        tabs.reset()
    }

    /// 接回上次留下的会话（`LocalShellRestorer`）：窗口还空着时按布局放回原位，其余按序号接在活动组末尾。
    ///
    /// 布局里记着的 Code 标签页照原位开回来（里面没有会话在跑的也开），记在它名下、还活着的 shell 回到它里面，
    /// 不再各开一个标签页；工具认不出来的（以后删掉的工具）照普通标签页接回，不丢。
    func adopt(_ restored: [(id: UUID, ordinal: Int)], layout: HeldSessionLayout?) {
        let ordinals = Dictionary(restored.map { ($0.id, $0.ordinal) }, uniquingKeysWith: { first, _ in first })
        let present = Set(panes.map(\.id))
        let live = Set(restored.map(\.id)).subtracting(present)
        let codeTabs = layout?.codeTabs ?? []
        let codeRuns = CodeTabRecord.adoptableRuns(codeTabs, live: live)
        let inCodeTabs = Set(codeRuns.values.flatMap { $0.map(\.session) })
        let records = Dictionary(codeTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let applied = tabs.adoptHeldSessions(
            restored.map(\.id).filter { !inCodeTabs.contains($0) && !present.contains($0) }, layout: layout,
            id: Self.layoutTabID,
            make: { makeTab(id: $0, ordinal: ordinals[$0]) },
            // 接回的会话排到最后（不是当前标签后面）：保持它们之间的先后。
            append: { tabs.openPane(makeTab(id: $0, ordinal: ordinals[$0]), after: tabs.tabs.last?.id) },
            extras: codeTabs.map(\.id),
            makeExtra: { id in
                records[id].map { makeRestoredCodeTab($0, runs: codeRuns[id] ?? [], ordinals: ordinals) }
            })
        if applied { windowTracker.restore(layout?.window) }
    }

    /// 存进布局的 Code 标签页（`HeldSessionLayout.codeTabs`）。
    func codeTabRecords() -> [CodeTabRecord] {
        tabs.panes.compactMap { tab in tab.payload.codeTab?.record(id: tab.payload.id) }
    }

    func syncFocus() {
        guard let registrar else { return }
        registrar.registry.setFocusedSession(focusedSessionID, inWindow: registrar.windowID)
    }

    /// 前台的 shell 会话：Code 标签页取右边正显示的那个终端，看着记录时没有。
    var focusedSessionID: UUID? {
        guard let active, active.fileBuffer == nil else { return nil }
        guard let code = active.codeTab else { return active.id }
        guard case .terminal(let id) = code.detail else { return nil }
        return id
    }

    // MARK: Code 标签页

    /// 打开这台 Mac 的 Code 标签页并设为前台。这台 Mac 只开一个（所有本机终端窗口算一台，同 iOS）：本窗口或别的本机终端窗口
    /// 里已经有了就切过去（`focusCodeTab`），没有才新开一个标签。`directory` 是「＋」新会话默认的目录。
    /// 返回那个窗格的 id。
    @discardableResult
    func openCodeTab(directory: String?) -> UUID {
        if let id = focusCodeTab(directory: directory) { return id }
        if let registrar, let id = registrar.registry.focusCodeTab(host: LocalShellIdentity.serverID, directory: directory,
                                                                  notInWindow: registrar.windowID) {
            return id
        }
        let code = makeCodeTab(directory: directory)
        tabs.openPane(code)
        return code.id
    }

    /// 「＋」菜单里的「打开 Code 标签页」：目录取当前窗格 shell 的当前目录。
    @discardableResult
    func openCodeTabFromActivePane() -> UUID {
        openCodeTab(directory: active.flatMap(Self.codeDirectory))
    }

    /// 本窗口里的 Code 标签页（这条规则之前存下的布局里可能有几个，取第一个）：切过去；`directory` 同新开时，记成「新会话」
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

    /// 标签页右键「历史会话…」：已经有 Code 标签页就切过去，没有就新开；列表定位到这个 shell 所在目录的那一组。
    func showCodeTab(for pane: LocalShellPane) {
        guard tabs.pane(pane.id) != nil else { return }
        let directory = Self.codeDirectory(pane)
        let existed = tabs.panes.contains { $0.payload.codeTab != nil }
        let id = openCodeTab(directory: directory)
        // 新开的：起始目录已经是它，列表照样定位过去（切过去的那个 `focusCodeTab` 已经定位过）。
        if !existed { tabs.pane(id)?.payload.codeTab?.requestReveal(directory: directory) }
    }

    /// 「移到新标签页」：把 Code 标签页里跑着的一个 shell 开成一个普通标签，排在 Code 标签页后面（同一个 shell，不重开）。
    func moveCodeRunToTab(_ runID: UUID, fromCodeTab tabID: UUID) {
        guard let code = tabs.pane(tabID)?.payload.codeTab, let pane = code.detach(runID) as? LocalShellPane else { return }
        wireFileOpening(pane)
        tabs.openPane(UPaneTab(id: pane.id, payload: pane), after: tabs.tabID(ofPane: tabID))
    }

    /// 跑着 `id` 这个 shell 的 Code 标签页。
    func codeTab(running id: UUID) -> (tab: UPaneTab<LocalShellPane>, code: CodeTabModel)? {
        for tab in tabs.panes {
            if let code = tab.payload.codeTab, code.runs.contains(where: { $0.id == id }) { return (tab, code) }
        }
        return nil
    }

    private func makeCodeTab(id: UUID = UUID(), directory: String?) -> UPaneTab<LocalShellPane> {
        // 起始页的候选接上本机终端最近待过的目录（同标签条「＋」菜单那一份：开着的标签所在的目录在前）；
        // 「选择文件夹…」用系统的文件夹面板。
        let code = CodeTabModel(hostName: LocalShellIdentity.serverName, directory: directory,
                                directoryChooser: .localFolder,
                                recentDirectories: {
                                    LocalShellWorkspaces.shared.list(open: LocalShellWindowRouter.shared.openDirectories)
                                }) { [weak self] directory in
            self?.makeCodeRun(directory: directory)
        }
        let pane = LocalShellPane(id: id, ordinal: 0, codeTab: code)
        return UPaneTab(id: pane.id, payload: pane)
    }

    /// 重启后开回一个 Code 标签页（同一个 id），记在它名下的 shell 按会话 id 接回保持进程、放回它里面。
    private func makeRestoredCodeTab(_ record: CodeTabRecord, runs: [CodeRunRecord],
                                     ordinals: [UUID: Int]) -> UPaneTab<LocalShellPane> {
        let tab = makeCodeTab(id: record.id, directory: record.directory)
        var terminals: [UUID: any CodeTabTerminal] = [:]
        for run in runs {
            terminals[run.session] = makeCodeRun(id: run.session, ordinal: ordinals[run.session], directory: run.directory)
        }
        tab.payload.codeTab?.restore(record, terminals: terminals)
        return tab
    }

    /// Code 标签页里继续 / 新开一个会话的 shell：开在会话的目录里，和普通标签一样登记、写保持进程的归属，只是不进标签树。
    /// 重启后接回时带着原来的会话 id 与序号（`makeRestoredCodeTab`）。
    private func makeCodeRun(id: UUID = UUID(), ordinal: Int? = nil, directory: String) -> LocalShellPane {
        let pane = LocalShellPane(id: id, ordinal: ordinal ?? nextOrdinal(), directory: directory)
        if let registrar { pane.attach(registrar) }
        wireFileOpening(pane)
        startShell(pane)
        return pane
    }

    /// shell 的当前目录。还没问到时、Code 标签页为 nil（前台就是 Code 标签页时只切过去，不拿它记着的目录再定位一次列表）。
    private static func codeDirectory(_ pane: LocalShellPane) -> String? {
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

    /// shell 标签（含 Code 标签页里跑着的）里 ⌘ 点的 Markdown、程序请求预览的文件（OSC 6975）开在旁边
    ///（`TerminalSession.openTerminalLink`）。
    private func wireFileOpening(_ pane: LocalShellPane) {
        pane.session.onFilePreviewRequest = { [weak self, weak pane] path in
            guard let self, let pane else { return }
            Task { await self.openFile(path, besidePane: pane.id) }
        }
    }

    /// 终端旁边打开一个本机文件（同 SSH 终端窗口的 `WorkspaceModel.openInTerminalArea`）：在发起的那个窗格所在的标签里
    /// 往右分出一格；那个标签里已经有一格临时打开的文件就顶替它；焦点留在发起的终端上。已经开着就带到前台并重读
    ///（程序刚改过它）。不是普通文件（目录、不存在）不开。
    func openFile(_ path: String, besidePane paneID: UUID?) async {
        let provider = fileProvider()
        guard let stat = try? await provider.stat(path), TerminalLinkTarget.isOpenableFile(stat) else { return }
        // Code 标签页里跑着的 shell 不在标签里：按它所在的 Code 标签页摆。
        let paneID = paneID.map { id in tabs.pane(id) == nil ? codeTab(running: id)?.tab.id ?? id : id }

        if let existing = tabs.panes.first(where: { $0.payload.fileBuffer?.remotePath == path }),
           let buffer = existing.payload.fileBuffer {
            tabs.activatePane(existing.id)
            restoreFocus(to: paneID)
            await filePreviewModel.reloadDetached(buffer)
            return
        }

        let buffer = await filePreviewModel.openDetached(path: path, provider: provider)
        let file = LocalShellPane(ordinal: 0, fileBuffer: buffer)
        let fileTab = UPaneTab(id: file.id, payload: file, isTransient: true)
        if let paneID, let at = tabs.locate(paneID) {
            let transient = at.tab.groups.allTabs.first { $0.isTransient && $0.payload.fileBuffer != nil }
            if let transient, let slot = at.tab.groups.locateTab(transient.id) {
                // 就地顶替那一格（组件不发 `onTabRemoved`）：它的文档在这里放掉。
                at.tab.groups.openTab({ fileTab }, asTransient: true, in: slot.groupID)
                if let old = transient.payload.fileBuffer, !tabs.panes.contains(where: { $0.payload.fileBuffer === old }) {
                    filePreviewModel.releaseDetached(old.id)
                }
            } else {
                tabs.insertPane(fileTab, nextTo: paneID, zone: .trailing)
            }
        } else {
            tabs.openPane(fileTab)
        }
        restoreFocus(to: paneID)
    }

    /// 活动组前台的文件标签的文档（⌘S 没带文档 id 时存它）。
    var activeFileBufferID: UUID? { active?.fileBuffer?.id }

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
@MainActor
final class LocalShellWindowRouter {
    static let shared = LocalShellWindowRouter()

    private struct Entry {
        weak var window: NSWindow?
        weak var model: LocalShellWindowModel?
    }

    private var entries: [UUID: Entry] = [:]
    /// 按最近成为 key 的先后排列，最后一个最新。
    private var activationOrder: [UUID] = []

    private init() {}

    func register(windowID: UUID, window: NSWindow?, model: LocalShellWindowModel) {
        let previous = entries[windowID]?.window
        entries[windowID] = Entry(window: window ?? previous, model: model)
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

    /// 本机终端窗口的 model，最近活跃的在前（设备请 Mac 在它的 Code 标签页里开会话时按它找窗口）。
    var modelsByRecency: [LocalShellWindowModel] {
        activationOrder.reversed().compactMap { entries[$0]?.model }
    }

    /// 哪个窗口里有这个 shell（含 Code 标签页里跑着的）。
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

    /// 「打开控制台」（⌥⌘K）：控制台在这台 Mac 的 Code 标签页里（侧栏顶上一组）。切到 Code 标签页（有 Code 标签页的窗口
    /// 优先，都没有就在最近活跃的窗口里开），选中 `consoleID`（缺省第一个控制台）。一个本机终端窗口都没有时开一个，
    /// 等它搭起来，开出 Code 标签页后关掉它起的那个 shell，窗口里只留 Code 标签页（同设备请 Mac 开 Code 标签页）。
    func showConsole(_ consoleID: UUID? = nil, openWindow: @escaping (LocalShellWindowID) -> Void) {
        let target = consoleID ?? ConsoleProfileStore.shared.profiles.first?.id
        let ordered = activationOrder.reversed().compactMap { entries[$0] }
        if let entry = ordered.first(where: { $0.model?.hasCodeTab == true }) ?? ordered.first(where: { $0.model != nil }),
           let model = entry.model {
            show(target, in: model, window: entry.window)
            return
        }
        let paneID = UUID()
        openWindow(LocalShellWindowID(id: UUID(), firstPaneID: paneID, directory: nil))
        Task { @MainActor in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                if let model = self.model(containing: paneID) {
                    self.show(target, in: model, window: nil)
                    if model.hasCodeTab, model.tabs.pane(paneID) != nil { model.close(paneID) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func show(_ consoleID: UUID?, in model: LocalShellWindowModel, window: NSWindow?) {
        let tabID = model.hasCodeTab ? model.focusCodeTab(directory: nil) : model.openCodeTab(directory: nil)
        if let consoleID, let tabID, let code = model.tabs.pane(tabID)?.payload.codeTab { code.selectConsole(consoleID) }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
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
            guard let entry = entries[id], let model = entry.model else { continue }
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
    func newLocalShell(directory: String? = nil) -> UUID {
        LocalShellWindowRouter.shared.openShell(directory: directory) { self(value: $0) }
    }
}

/// 窗口标题跟着活动标签走，多个本机终端窗口在 Dock 菜单里才分得清。单独成视图：`shellTitle`
/// 可能高频变化，只让这里跟着重算，不牵动整个窗口的 body。
struct LocalShellWindowTitleBinding: View {
    let model: LocalShellWindowModel

    var body: some View {
        WindowTitleBinding(title: ServerChromeTitle.localShellWindowTitle(tabTitle: activeTabTitle))
    }

    private var activeTabTitle: String? {
        guard let pane = model.active else { return nil }
        if pane.codeTab != nil { return pane.defaultTitle }
        return pane.session.shellTitle.map(TerminalArea.clippedTabTitle) ?? pane.defaultTitle
    }
}

struct LocalShellWindowView: View {
    let windowID: LocalShellWindowID?

    @State private var model = LocalShellWindowModel()
    /// 标签条的身份。系统恢复的空窗口（`windowID` 为 nil，马上就关）用一个临时的。
    @State private var fallbackStripID = UUID()
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.dismiss) private var dismiss
    /// 界面画廊注入的现成模型（标签、假后端都已接好）：不登记、不接回会话、不开新标签、关时不释放。
    private let isCatalog: Bool

    init(windowID: LocalShellWindowID?, catalogModel: LocalShellWindowModel? = nil) {
        self.windowID = windowID
        isCatalog = catalogModel != nil
        if let catalogModel { _model = State(initialValue: catalogModel) }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            LocalShellTerminalArea(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .udCard()
                .padding(.horizontal, UD.Layout.cardInset)
                .padding(.bottom, UD.Layout.cardInset)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(UD.pageBg)
        .uPaneSharedDragState(TerminalTabDrag.state)
        .background(WorkspaceWindowChrome(serverName: "", background: WS.canvasNSColor))
        .background(LocalShellWindowTitleBinding(model: model))
        .background(LocalShellWindowRouterBinding(windowID: windowID?.id, model: model))
        .background(HeldWindowTrackerBinding(tracker: model.windowTracker))
        .background(WorkspaceCloseShortcutInstaller { window in
            model.handleCloseShortcut(window: window) { window.performClose(nil) }
        })
        // 关窗前先存文件标签里改了没存的（自动保存还没到点的那一秒也算）。
        .background(EditorWindowCloseGuardInstaller(models: { [model.filePreviewModel] }))
        .background(TerminalWindowCloseGuardInstaller(sessions: { model.panes.map(\.session) }))
        .frame(minWidth: 560, minHeight: 360)
        .task {
            // 这是系统恢复的窗口（值要过几十毫秒才到，我们请求打开的窗口第一次就有值）。关掉：会话由
            // `LocalShellRestorer` 接回。要在这里就决定，等值到了再关的话，已经接上的会话会随窗口一起结束。
            guard let windowID else {
                dismiss()
                return
            }
            guard !isCatalog else { return }
            // 凭条与关闭入口都存进别处（model 自己 / 注册表），只弱引用 model，免得互相持有。
            let windowModel = model
            model.attach(TerminalSessionRegistrar(
                registry: registry, windowID: windowID.id, windowKind: TerminalWindowKind.terminal,
                customTitle: { [weak windowModel] paneID in
                    windowModel?.pane(paneID)?.defaultTitle
                }))
            // 手机远控「同时关闭 Mac 上的终端」走这里。
            registry.setCloser(forWindow: windowID.id) { [weak windowModel] paneID in
                windowModel?.close(paneID) ?? false
            }
            // 点系统通知回到标签走这里。
            registry.setRevealer(forWindow: windowID.id) { [weak windowModel] paneID in
                windowModel?.reveal(paneID) ?? false
            }
            // 手机远控按 Mac 上的标签顺序排标签：取写进 holder 的同一份布局。
            registry.setTabOrder(forWindow: windowID.id) { [weak windowModel] in
                windowModel?.tabs.paneOrder(id: LocalShellWindowModel.heldSessionID) ?? []
            }
            // 手机远控上亲手排过 Mac 的标签：这个窗口跟着排。
            registry.setArranger(forWindow: windowID.id) { [weak windowModel] order in
                windowModel?.tabs.arrangeTabs(by: order, id: LocalShellWindowModel.heldSessionID)
            }
            // 手机远控把这个窗口的 Code 标签页镜像成设备上的 Code 标签页（63 号消息）。
            registry.setCodeTabs(forWindow: windowID.id) { [weak windowModel] in
                windowModel?.remoteCodeTabs() ?? []
            }
            registry.setKeyWindow(windowID: windowID.id, isKey: controlActiveState == .key)
            LocalShellRestorer.shared.adoptPending(windowID: windowID.id, into: model)
            // 按标签页数，不按 shell 数：接回的可能只有一个 Code 标签页（里面的会话这时可能还没接回）。
            if model.tabs.isEmpty {
                model.addTab(id: windowID.firstPaneID ?? UUID(), directory: windowID.directory)
            }
        }
        .onChange(of: controlActiveState) { _, state in
            guard let windowID else { return }
            registry.setKeyWindow(windowID: windowID.id, isKey: state == .key)
            if state == .key { LocalShellWindowRouter.shared.markActive(windowID: windowID.id) }
        }
        // 最后一个标签关掉（Mac 上点 ×，或手机远控连 Mac 上的一起关）就关窗口。
        .onChange(of: model.tabs.isEmpty) { _, empty in
            if empty, !isCatalog { dismiss() }
        }
        .onChange(of: model.focusedSessionID) { _, _ in model.syncFocus() }
        // 全局 CommandGroup 的通知广播到所有窗口，只让前台窗口响应。
        // ⌘S：文件标签。编辑器聚焦时通知里带着正在编辑的文档。
        .onReceive(NotificationCenter.default.publisher(for: .savePreviewBuffer)) { note in
            guard controlActiveState == .key else { return }
            let requested = note.userInfo?[SavePreviewBufferKey.bufferID] as? UUID
            guard let id = requested ?? model.activeFileBufferID, model.filePreviewModel.owns(id) else { return }
            Task { await model.filePreviewModel.saveInteractively(id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTerminalTab)) { _ in
            if controlActiveState == .key { model.addTab() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitFocusedPaneHorizontal)) { _ in
            if controlActiveState == .key { model.splitActivePane(direction: .horizontal) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .splitFocusedPaneVertical)) { _ in
            if controlActiveState == .key { model.splitActivePane(direction: .vertical) }
        }
        .onDisappear {
            guard !isCatalog else { return }
            model.disposeAll()
            if let windowID { registry.forgetWindow(windowID.id) }
        }
    }

    // MARK: - 标题栏 = 标签条

    private var tabBar: some View {
        TerminalWindowTabBar(
            windowID: windowID?.id ?? fallbackStripID,
            tabs: model.tabs,
            descriptor: { LocalShellTerminalArea.descriptor(for: $0.payload) },
            onRequestCloseTab: { model.requestCloseTab($0) },
            newTab: { LocalShellNewTabButton(model: model) },
            trailing: {
                WSIconButton(systemName: "rectangle.split.2x1", help: String(localized: "向右分屏")) {
                    model.splitActivePane(direction: .horizontal)
                }
            },
            tabMenu: { tabID in
                if let pane = model.tabs.tab(tabID)?.groups.activeTab?.payload {
                    TerminalTabContextMenu(
                        title: pane.isTerminal ? pane.session.shellTitle ?? pane.defaultTitle : pane.defaultTitle,
                        directory: pane.isTerminal ? pane.workingDirectory : nil,
                        onOpenClaudeHistory: pane.isTerminal ? { model.showCodeTab(for: pane) } : nil,
                        onClose: { model.requestCloseTab(tabID) })
                }
            })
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
                    codeTab(code, tabID: tab.id, background: background)
                } else if let buffer = tab.payload.fileBuffer {
                    PreviewBufferBody(buffer: buffer, onLoadMarkdownImage: { source, buffer in
                        try await model.filePreviewModel.loadMarkdownImage(source: source, referencedBy: buffer)
                    })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LocalShellPaneView(pane: tab.payload, background: background) { model.close(tab.id) }
                }
            },
            onRequestClose: { tab in model.requestClose(tab.id) },
            placeholder: { background })
    }

    /// Code 标签页：读这台 Mac 上的记录（App 带沙盒，经包内的辅助程序读，同独立历史窗口），右边的终端是本机 shell 的面板。
    private func codeTab(_ code: CodeTabModel, tabID: UUID, background: SwiftUI.Color) -> some View {
        CodeTabView(
            code: code,
            makeConnection: {
                AgentHistoryConnection(preferredDirectory: code.newSessionDirectory, tools: AgentHistoryTool.allCases,
                                       followsCurrentProject: false, pinHost: { .local },
                                       connect: { _ in RemoteMacFileProvider.localShellAgent() })
            },
            terminal: { terminal, ended in
                guard let pane = terminal as? LocalShellPane else { return AnyView(EmptyView()) }
                // 程序已经退出、留着最后的画面：只画终端本身（shell 也退出了的，面板会换成「shell 已退出」那一页）。
                if ended { return AnyView(RemoteControlledTerminal(session: pane.session).background(background)) }
                return AnyView(LocalShellPaneView(pane: pane, background: background) { _ = code.end(pane.id) })
            },
            onMoveToTab: { runID in model.moveCodeRunToTab(runID, fromCodeTab: tabID) },
            onEndRun: { runID in TerminalCloseGuard.requestEndSession(runID, in: code) { ($0 as? LocalShellPane)?.session } },
            consoles: .live)
    }

    /// 在每个 chip 自己的 body 里求值：`shellTitle` 可能高频变化，只让这一枚标签跟着重算。
    static func descriptor(for pane: LocalShellPane) -> UPaneTabDescriptor {
        if let buffer = pane.fileBuffer {
            return UPaneTabDescriptor(title: buffer.displayName, icon: .system("doc.text"), isDirty: buffer.isDirty,
                                      help: buffer.remotePath)
        }
        if let code = pane.codeTab {
            let running = code.runningCount
            // 不放图标（同 SSH 终端区的 Code 标签）。绿点一直在：和旁边终端标签的圆点对齐，也不因会话结束而跳。
            return UPaneTabDescriptor(
                title: TerminalArea.codeTabBaseTitle,
                leadingDot: UD.success,
                help: running > 0
                    ? String(localized: "\(running) 个会话正在运行", comment: "Code 标签页收起的侧栏上：在跑的会话个数")
                    : TerminalArea.codeTabBaseTitle)
        }
        let session = pane.session
        let controlled = session.remoteController != nil
        let shellTitle = session.shellTitle
        let status = session.programStatus
        return UPaneTabDescriptor(
            title: shellTitle.map(TerminalArea.clippedTabTitle) ?? pane.defaultTitle,
            icon: controlled ? .system("iphone") : .none,
            leadingDot: status?.tabDot ?? (session.connectionState == .connected ? UD.success : UD.text4),
            help: controlled ? String(localized: "正在被手机接管") : status?.tabHelp ?? shellTitle ?? pane.defaultTitle)
    }
}

/// 标签条上的「＋」：一个菜单，开主目录、打开 Code 标签页，有最近的工作区时也列在里面。⌘T 总是直接开主目录。
struct LocalShellNewTabButton: View {
    let model: LocalShellWindowModel

    var body: some View {
        let directories = LocalShellWorkspaces.shared.list(open: LocalShellWindowRouter.shared.openDirectories)
        Menu {
            Button("主目录") { model.addTab() }
            Button { model.openCodeTabFromActivePane() } label: {
                Label(CodeTabButton.title, systemImage: CodeTabButton.icon)
            }
            if !directories.isEmpty {
                Section("最近的工作区") {
                    ForEach(directories, id: \.self) { directory in
                        Button(RemoteLocalWorkspaces.displayPath(directory, home: LocalShellWorkspaces.home)) {
                            model.addTab(directory: directory)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 26)
        .contentShape(Rectangle())
        .iconButtonHover(cornerRadius: 6)
        .help("新建本机终端")
        .accessibilityLabel(Text("新建本机终端"))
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
private struct LocalShellWindowRouterBinding: NSViewRepresentable {
    let windowID: UUID?
    let model: LocalShellWindowModel

    func makeNSView(context: Context) -> ProbeView { ProbeView(windowID: windowID, model: model) }

    func updateNSView(_ nsView: ProbeView, context: Context) { nsView.registerIfNeeded() }

    final class ProbeView: NSView {
        let windowID: UUID?
        let model: LocalShellWindowModel

        init(windowID: UUID?, model: LocalShellWindowModel) {
            self.windowID = windowID
            self.model = model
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
            LocalShellWindowRouter.shared.register(windowID: windowID, window: window, model: model)
        }
    }
}
