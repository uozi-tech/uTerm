import SwiftUI
import SwiftData
import Observation

/// 主标签（对齐设计稿 `shared.jsx` 的 `TABS`）。终端与文件浏览不占标签：从「主机」进入，
/// 在盖住标签栏的全屏工作区里打开（多态标签 + 分屏，见 `MobileWorkspace` / `WorkspaceScreen`）。
/// Code 是单独的一页（`CodeScreen`）：一台主机一份，状态在 `MobileWorkspace.codes`。
enum MTab: String, CaseIterable, Identifiable {
    case hosts, code, provider, commands, settings
    var id: String { rawValue }
    var label: String {
        switch self {
        case .hosts: return String(localized: "tab.hosts", defaultValue: "主机", comment: "底部标签与主机页标题（复数：Hosts）")
        // 产品里的名字，各语言都不译。
        case .code: return "Code"
        // 专有名词，各语言都不译；和设置里那一组共用一个键。
        case .provider: return String(localized: "Provider", comment: "设置分组：提供远程目标的服务")
        case .commands: return String(localized: "命令", comment: "底部标签")
        case .settings: return String(localized: "设置", comment: "底部标签")
        }
    }
    var icon: String {
        switch self {
        case .hosts: return "grid"
        case .code: return "code"
        case .provider: return "display"
        case .commands: return "bolt"
        case .settings: return "gear"
        }
    }
}

/// 连接目标：终端会话 / SFTP 文件浏览。
enum MConnectKind: Hashable { case terminal, sftp }

/// 一次「在工作区打开主机」的请求。`token` 让同一台主机的连续请求也能被 `onChange` 看到。
struct MOpenTarget: Equatable {
    let hostID: PersistentIdentifier
    let kind: MConnectKind
    /// 总是新开一个会话（终端「+」新建、「继续这个会话」）：即便已有同主机同类型的标签。
    var allowDuplicate = false
    /// 终端连上、行编辑器起来之后打进去的命令（「继续这个会话」）。
    var command: String? = nil
    let token = UUID()
}

/// 一次「看 Mac 屏幕」的请求（远程桌面，全屏覆盖呈现）。
/// 「浏览这台 Mac 的文件」的请求，等工作区消费。
struct MRemoteFilesRequest: Equatable {
    let client: RemoteMacClient
    /// 让同一台 Mac 的连续请求也能被 `onChange` 看到。
    let token = UUID()

    static func == (lhs: MRemoteFilesRequest, rhs: MRemoteFilesRequest) -> Bool { lhs.token == rhs.token }
}

/// 打开 Provider 目标的终端或文件（Provider 页的卡片发起），等工作区消费：终端开成标签、文件开成文件标签。
struct MProviderEntryRequest: Equatable {
    /// `ProviderDirectory.Row.hostID`。
    let hostID: UUID
    let name: String
    /// `.terminal` 或 `.files`（屏幕走 `providerViewer`）。
    let entry: ProviderEntryPoint
    var readOnly = false
    let token = UUID()
}

struct MRemoteDesktopRequest: Identifiable {
    let id = UUID()
    let client: RemoteMacClient
    /// 用户点「查看并控制屏幕」的时刻（读数：开屏时间线记下从点按钮到真正开流隔了多久）。
    var tappedAt: ContinuousClock.Instant? = nil
    /// 点按钮时就已经开流的会话（知道这块屏幕上次要多大时，见 `RemoteDesktopRequestSizeMemory`）。
    var session: RemoteDesktopSession? = nil
    /// 一进去就只看这个窗口（在 Mac 的面板里直接点了某个窗口）。nil = 整个屏幕。
    var windowID: UInt32? = nil
}

/// 一次打开 Provider 的目标（Provider 页的卡片发起），用远程桌面的全屏页呈现。会话由发起处建好但不开始
/// （`ProviderDesktopSource.session`），全屏页出现时开始、消失时由远程桌面页 `stop()`。
struct MProviderViewerRequest: Identifiable {
    let id = UUID()
    let target: ProviderTarget
    let session: RemoteDesktopSession
}

/// 打开了一个添加 Provider 的链接、用户也同意了：Provider 页把管理页推出来，在那里开始添加。
struct MProviderLinkRequest: Hashable {
    let id = UUID()
    let endpoint: ProviderEndpoint

    static func == (lhs: MProviderLinkRequest, rhs: MProviderLinkRequest) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// 全局 UI 状态（Pinia 等价物）。导航、当前标签、活动会话目标。
/// `@Observable` —— SwiftUI 自动追踪读取依赖。
@MainActor
@Observable
final class MobileStore {
    var tab: MTab = .hosts

    /// 会话工作区是否盖在标签之上。返回主机列表时只是收起，会话不断。
    var showWorkspace = false

    /// Code 页上「其他主机…」的选主机抽屉开着（键盘归属要让开，见 `WorkspaceScreen.keyboardOwner`）。
    var codeHostPickerShown = false

    /// 切到 Code 页：收起工作区（会话不断），底部标签换到 Code。看哪台主机由调用方在 `MobileWorkspace` 里先定好。
    func showCodePage() {
        showWorkspace = false
        tab = .code
    }

    /// 待工作区消费的打开请求（终端或文件浏览）。从主机列表 / 命令面板「连接」时写入。
    var openTarget: MOpenTarget?

    /// 待工作区消费的接管请求（Mac 面板、新建终端抽屉发起）。
    var remoteTakeover: MRemoteTakeover?

    /// iPad regular 布局下侧栏选中的主机（详情面板）。
    var inspectedHost: PersistentIdentifier?

    /// 命令面板（⌘K）是否展开。由根视图在所有标签之上呈现（设计稿 `CommandPalette`）。
    var showPalette = false

    /// 命令面板里「新建主机」触发：切到主机标签并弹出新建表单。
    var requestNewServer = false

    /// 并行执行：每次「运行」一个会话，关掉全屏页也继续跑（标签栏上方的「正在运行」条可回来看）。
    /// 跑完且看过 / 划掉之后才移除。
    var parallelSessions: [ParallelRunSession] = []
    /// 正在全屏呈现的那一次。
    var presentedParallel: ParallelRunSession?
    /// 切到别的 App 后让运行继续（iOS 26 系统后台继续处理；更早的系统短暂延时）。
    @ObservationIgnored
    lazy var parallelKeeper = ParallelBackgroundKeeper { [weak self] in self?.parallelSessions ?? [] }

    /// 浏览一台 Mac 的文件（Mac 面板「文件」发起）。工作区开一个文件标签。
    var remoteFiles: MRemoteFilesRequest?

    /// 远程桌面（Mac 面板「屏幕」发起）。根视图以全屏覆盖呈现。
    var remoteDesktop: MRemoteDesktopRequest?

    /// Provider 的目标（Provider 页的卡片发起）。根视图以全屏覆盖呈现，与 `remoteDesktop` 互不相干。
    /// 只经 `openProviderViewer` 写入（它过订阅门禁）；根视图的绑定只用来在关掉时清空。
    var providerViewer: MProviderViewerRequest?

    /// Provider 目标的终端或文件，等工作区消费。只经 `openProviderEntry` 写入（它过订阅门禁）。
    var providerEntry: MProviderEntryRequest?

    /// 待 Provider 页消费的添加链接（`ProviderLinkHandler` 写入，Provider 页推出管理页后清掉）。
    var providerLink: MProviderLinkRequest?

    /// 打开添加 Provider 的链接：切到 Provider 标签，由它在自己的栈里推出管理页。
    func openProviderLink(_ endpoint: ProviderEndpoint) {
        showWorkspace = false
        tab = .provider
        providerLink = MProviderLinkRequest(endpoint: endpoint)
    }

    /// 打开体验主机（主机页的体验卡发起）。工作区消费：已有同类标签就带到前台。
    var demoRequest: MDemoRequest?

    /// 订阅门禁（根视图接上 App 的那一份）。nil = 不设防（测试里单独建的 store）。
    @ObservationIgnored weak var subscription: SubscriptionStore?

    /// 「开始用」的门：订阅中就放行；否则弹订阅页，买成功后再跑一次 `retry`。
    private func admits(_ retry: @escaping () -> Void) -> Bool {
        guard let subscription, !subscription.isEntitled else { return true }
        subscription.require(retry)
        return false
    }

    /// 要求工作区关掉并移除这些会话标签（断开整台 Mac 时写入）。
    var teardownTabIDs: Set<UUID> = []

    /// 只把真正能下发的主机交给并行执行（剔除已删除 / 仅 SFTP、去重），一台都没有就不开。
    func runCommand(_ cmd: QuickCommand, hosts: [ServerProfile]) {
        guard admits({ [weak self] in self?.runCommand(cmd, hosts: hosts) }) else { return }
        let targets = QuickCommandTargets.runnable(cmd.serverIDs, in: hosts)
        guard !targets.isEmpty else { return }
        let session = ParallelRunSession(request: ParallelRunRequest(
            commandID: cmd.id, name: cmd.name, command: cmd.command,
            intent: cmd.intent, aiAssisted: cmd.aiAssisted, serverIDs: targets.map(\.id)))
        parallelSessions.append(session)
        presentedParallel = session
        ParallelBackgroundKeeper.requestProvisionalNotifications()
        parallelKeeper.runStarted(title: cmd.name)
    }

    /// 回到某一次运行（「正在运行」条）。
    func showParallel(_ session: ParallelRunSession) {
        presentedParallel = session
    }

    /// 全屏页关掉：还在跑就留着（转到后台）；跑完了就一并移除。
    func closeParallel(_ session: ParallelRunSession) {
        if presentedParallel?.id == session.id { presentedParallel = nil }
        if !session.isRunning { removeParallel(session) }
    }

    /// 划掉一次已结束的运行。
    func removeParallel(_ session: ParallelRunSession) {
        parallelSessions.removeAll { $0.id == session.id }
    }

    /// 全屏页里点了「重新运行」：后台保活重新算起。
    func parallelRerun(_ session: ParallelRunSession) {
        parallelKeeper.runStarted(title: session.title)
    }

    /// 所有「连接主机」入口都走这里：展开工作区，交给它开（或带出已有的）标签。
    /// 没有中间的「连接中」页：标签当场出来，连接中 / 失败由标签自己显示（终端顶上的状态条、失败页）。
    /// `typing`：新开的终端连上、行编辑器起来之后打进这行命令（「继续这个会话」，配 `allowDuplicate`）。
    func requestConnect(_ host: ServerProfile, kind: MConnectKind, allowDuplicate: Bool = false,
                        typing command: String? = nil) {
        guard admits({ [weak self] in
            self?.requestConnect(host, kind: kind, allowDuplicate: allowDuplicate, typing: command)
        }) else { return }
        // 仅 SFTP 主机无法开终端：自动改走文件浏览。
        let resolved: MConnectKind = (kind == .terminal && host.sftpOnly) ? .sftp : kind
        openTarget = MOpenTarget(hostID: host.persistentModelID, kind: resolved, allowDuplicate: allowDuplicate,
                                 command: resolved == .terminal ? command : nil)
        showWorkspace = true
    }

    func openTerminal(_ host: ServerProfile) { requestConnect(host, kind: .terminal) }

    /// 接管一台 Mac：它上面的全部终端各开一个标签，`focus` 放到前台。`focus` 可以是列表还没推到的
    /// 新终端（刚在 Mac 上开的本机 shell）。
    /// `typing`：`focus` 接上、行编辑器起来之后打进这行命令（「继续这个会话」）。
    /// `revealingCode`：接管完切到 Code 页、看那台 Mac 上这台主机的 Code（`RemoteCodeTabInfo.serverID`；Mac 面板里点的是
    /// Code 那一行，或者在 Code 页里请 Mac 开会话）。这时不展开工作区，由工作区屏接管完再切（找不到那台主机才展开工作区）。
    func takeOver(_ client: RemoteMacClient, focus: UUID, typing command: String? = nil, revealingCode server: UUID? = nil) {
        guard admits({ [weak self] in
            self?.takeOver(client, focus: focus, typing: command, revealingCode: server)
        }) else { return }
        var sessionIDs = client.sessions.map(\.id)
        if !sessionIDs.contains(focus) { sessionIDs.append(focus) }
        remoteTakeover = MRemoteTakeover(client: client, sessionIDs: sessionIDs, focus: focus,
                                         order: client.sessions.macTabOrder, focusCommand: command,
                                         revealsCode: server)
        if server == nil { showWorkspace = true }
    }
    func openSFTP(_ host: ServerProfile) { requestConnect(host, kind: .sftp) }

    /// 浏览一台 Mac 的文件：工作区里开（或带出已有的）它的文件标签。标签自己显示连接中 / 失败。
    func openRemoteFiles(_ client: RemoteMacClient) {
        guard admits({ [weak self] in self?.openRemoteFiles(client) }) else { return }
        remoteFiles = MRemoteFilesRequest(client: client)
        showWorkspace = true
    }

    /// 体验主机：模拟的 shell 与内存文件系统，没有要等的连接，也不受订阅限制。
    func openDemo(_ kind: MConnectKind) {
        demoRequest = MDemoRequest(kind: kind)
        showWorkspace = true
    }

    /// 看 Mac 的屏幕（远程桌面，全屏覆盖呈现）。没订阅时先弹订阅页；早开的流随之关掉。
    func openRemoteDesktop(_ request: MRemoteDesktopRequest) {
        guard admits({ [weak self] in
            self?.openRemoteDesktop(MRemoteDesktopRequest(client: request.client, tappedAt: request.tappedAt,
                                                          windowID: request.windowID))
        }) else {
            request.session?.stop()
            return
        }
        remoteDesktop = request
    }

    /// 看 Provider 的目标（全屏覆盖呈现）。和看 Mac 的屏幕一样要订阅：没订阅时先弹订阅页，买成功后再跑一次。
    /// `prepare` 在放行之后才跑（本机验证、建会话）；返回 nil = 没通过验证或建不出来，什么都不打开。
    /// 门禁排在本机验证前面：没订阅的人不该先被要一次面容 ID 再看到订阅页。
    func openProviderViewer(_ prepare: @escaping @MainActor () async -> MProviderViewerRequest?) {
        guard admits({ [weak self] in self?.openProviderViewer(prepare) }) else { return }
        Task { [weak self] in
            guard let request = await prepare() else { return }
            self?.providerViewer = request
        }
    }

    /// 打开 Provider 目标的终端或文件：门禁同 `openProviderViewer`，`prepare`（本机验证）通过后展开工作区。
    func openProviderEntry(_ prepare: @escaping @MainActor () async -> MProviderEntryRequest?) {
        guard admits({ [weak self] in self?.openProviderEntry(prepare) }) else { return }
        Task { [weak self] in
            guard let request = await prepare(), let self else { return }
            self.providerEntry = request
            self.showWorkspace = true
        }
    }
}
