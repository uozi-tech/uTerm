import UDesignKit
import SwiftUI
import SwiftData
import Observation
import UIKit

/// 「Code」标签页：左边一台主机（或一台配对过的 Mac）上编码工具（Claude Code、Codex、Antigravity）在命令行里的
/// 会话列表，右边看记录（只读）或继续聊天。连接、列表、分组、翻页都在两端共用的 `AgentHistoryConnection` /
/// `AgentHistoryModel` / `AgentHistoryListing` 里，这里只是标签与画面。
///
/// 直连的主机上「继续这个会话」「＋新会话」就在这个标签页里起一个活终端（`runs`，见 `ClaudeHistoryTab+Runs`）；
/// 配对的 Mac 认得 `codeTabAction` 时请它在它自己的 Code 窗口里开，再经镜像出现在这里（`ClaudeHistoryTab+MacActions`）；
/// 老 Mac 照旧经接管开终端标签页（接管会把那台 Mac 的终端都镜像成标签页，放进这里会重复）。
/// 直连主机的 Code 还可以镜像接管着的那台 Mac 上这台主机的 Code（`mirrorClient`）：镜像过来的会话和这边起的
/// 放在一起，Mac 认得 `code-tab-hosts` 时「继续」「＋」请 Mac 做，否则照旧在这边起。
///
/// 列表与记录只在内存里：不落盘、不进 iCloud。直连主机的 Code 连同里面跑着的会话记进归档
/// （`MobileTerminalTabArchive`，只记是哪台主机、哪些会话、看着哪一个），App 被系统结束后照原样开回来、会话接回它里面
/// （`restoreRuns`）；配对的 Mac 的不记（归档只管直连主机）。一台主机（一台 Mac）至多一个，再开就带到前台。
@MainActor
@Observable
final class ClaudeHistoryTab: Identifiable {
    let id = UUID()
    /// 直连的主机；配对的 Mac 是不入库的临时主机（`RemoteMacClient.filesTabHost`），只用来显示名字。
    let host: ServerProfile
    /// 开的时候的主机名：主机被删（本机 / 同步）后、关掉前的那一次渲染用它兜底（`displayHostName`）。
    let hostName: String
    /// 显示的主机名：主机已被删除（等着被 `MobileWorkspace.closeSessions(ofHost:)` 关掉）、或者是不入库的临时主机时
    /// 用开的时候的快照，不去读已删除模型的属性。
    var displayHostName: String {
        host.isDeleted || host.modelContext == nil ? hostName : host.name
    }
    /// 读的是这台配对过的 Mac（远控链路），不是 SSH 主机。
    let remoteMac: RemoteMacClient?
    let connection: AgentHistoryConnection
    /// 打开它的那个终端当时所在的目录（终端标签长按打开的）；「+」菜单开的没有终端，为 nil。
    /// 「＋」新会话开在这里；没有就说明原因（同 Mac 的独立历史窗口）。
    private(set) var directory: String?
    /// 还没定位成功的「展开这个目录那一组并滚过去」：列表列出那一组之后由列表清掉。放在标签上而不是视图的 `@State` 里：
    /// Plus / Max 横竖屏切换会换外壳、重建视图，请求不能跟着丢。
    var pendingReveal: AgentHistoryReveal?
    /// 列表与详情并排时（横屏、iPad、Duo 展开）把列表收起来，详情占满整宽。放在标签上：横竖屏切换换外壳时不丢。
    var listCollapsed = false
    @ObservationIgnored private var revealGeneration = 0
    /// 「＋」弹出的新会话面板（选目录、选工具）。开着时不为 nil。放在标签上：横竖屏切换换外壳时面板不跟着丢。
    var newSessionDraft: CodeNewSessionDraft?

    // 在标签页里跑着的会话（`ClaudeHistoryTab+Runs`）。扩展里存不了属性，放在这里。
    /// 哪些会话正跑着活终端、详情看哪个（状态机，不沾界面）。
    let runs = CodeRunBoard<TermTab>()
    /// 新会话对上记录之后读到的标题（继续的会话标题在 `history.metadata` 里）。
    var runTitles: [UUID: String] = [:]
    /// 建 run 的终端（测试换成接假传输的）。
    @ObservationIgnored var runTerminalFactory: @MainActor (ServerProfile) -> TermTab = { TermTab(host: $0) }
    /// 每个 run 要打进去的命令与在途的打字任务（重试时作废旧的，免得打两遍）。
    @ObservationIgnored var runCommands: [UUID: String] = [:]
    /// 每个 run 起的时候的命令（不带后面接的 `; exit`）：「重新开始」照原样再起一次。重新打开后接回的没有（按记录现算）。
    @ObservationIgnored var runStartCommands: [UUID: String] = [:]
    /// 对新会话记录时在主机上看到的记录（列表里可能还没有），按路径。
    @ObservationIgnored var matchedFiles: [String: AgentHistorySessionFile] = [:]
    @ObservationIgnored var runTyping: [UUID: Task<Void, Never>] = [:]
    /// 有会话在跑时隔一会儿去主机上看一眼（新会话认记录、跑着的会话的标题，见 `pollNewSessionsIfNeeded`）。
    @ObservationIgnored var newSessionPoll: Task<Void, Never>?
    /// 建 run 连接用的容器与主机密钥裁决（第一次起 run 时由界面交进来，重试沿用）。
    @ObservationIgnored var runContainer: ModelContainer?
    @ObservationIgnored var runRelay: HostKeyChallengeRelay?
    /// App 重新打开后要还原的「详情看的是哪一个」：列表读出来之后还原（`applyRestoredState`），用户先点了别的就作废。
    var restoredSelection: CodeRestoredSelection?
    /// 镜像着接管的那台 Mac 上的哪个 Code（`ClaudeHistoryTab+Mirror`）；nil = 没在镜像。
    var mirroredMacTabID: UUID?
    /// 是接管时为了镜像才开出来的：Mac 上那个 Code 没了就跟着关。用户自己开的（「＋」、终端标签长按）不关。
    var opensForMirror = false
    /// 镜像着哪台 Mac 的 Code 窗口（`ClaudeHistoryTab+Mirror`）。配对的 Mac 的标签页就是 `remoteMac`；直连主机的标签页
    /// 镜像那台 Mac 上这台主机的 Code 时是那台 Mac（记录照旧经这边自己的 SSH 读，见 `remoteMac`），不镜像时为 nil。
    @ObservationIgnored weak var mirrorClient: RemoteMacClient?
    /// 接管时在后台开出来、还没露出来过：等第一次露出来再连（`startIfDeferred`），接管时不去连一台用户不一定看的主机。
    @ObservationIgnored var startsWhenShown = false
    /// 镜像着的会话上点了「结束会话」：请那台 Mac 结束它（`RemoteMacClient.closeSessionOnMac`，消息 8）。测试换成记下来的。
    @ObservationIgnored var endOnMac: @MainActor (UUID) -> Void = { _ in }
    /// 请那台 Mac 在它的 Code 窗口里做一件事（`RemoteMacClient.performCodeTabAction`，消息 64），返回做完之后的会话 id。
    /// 测试换成假的（`ClaudeHistoryTab+MacActions`）。
    @ObservationIgnored var macCodeTabAction: @MainActor (RemoteCodeTabAction) async throws -> UUID = { _ in
        throw RemoteProtocolError.closed
    }
    /// 那台 Mac 认不认得 `codeTabAction`（`RemoteMacClient.supportsCodeTabActions`，握手时定）。测试换成固定的。
    @ObservationIgnored var macSupportsCodeTabActions: @MainActor () -> Bool = { false }
    /// 那台 Mac 能不能在 SSH 主机的 Code 里做事（`RemoteMacClient.supportsCodeTabHosts`）。测试换成固定的。
    @ObservationIgnored var macSupportsCodeTabHosts: @MainActor () -> Bool = { false }
    /// 有一个请 Mac 做的事还没回复：这时再点不再发（`ClaudeHistoryTab+MacActions`）。
    var macActionInFlight = false
    /// 请 Mac 做完了、回复里的那个会话还没出现在这里（Mac 推来的 Code 列表晚于回复到）：出现时选上它。
    var pendingMacFocus: UUID?
    @ObservationIgnored var pendingMacFocusExpiry: Task<Void, Never>?
    /// 详情看着配对的 Mac 上的哪个控制台（`ClaudeHistoryTab+Consoles`）；nil = 没在看。看控制台时不看记录、不看跑着的会话。
    /// 换了、放下了就收掉露着的那个控制台的终端（回到记录、返回列表、点了跑着的会话……都经这里）。
    var selectedConsoleID: UUID? {
        didSet { if consoleTerminal != nil, consoleTerminal?.console != selectedConsoleID { closeConsoleTerminal() } }
    }
    /// 看过的控制台的聊天（同步状态留着，切回来不用重取）。
    @ObservationIgnored var consoleChats: [UUID: ConsoleRemoteChat] = [:]
    /// 看着的控制台露出来的终端（Mac 上那个 shell 的镜像，`ClaudeHistoryTab+Consoles`）：只在打开「终端」时有，
    /// 关掉、换控制台、Mac 那边换了 shell 就收掉（接着就会把 Mac 上的终端钉成手机的尺寸）。
    var consoleTerminal: (console: UUID, session: UUID, term: TermTab)?
    /// 控制台等着在终端里确认时自动打开的那个 shell（`followConsoleStartup`）：Claude 连上聊天后收掉它、回到聊天。
    /// 用户自己开的终端不记，不替用户收掉。
    @ObservationIgnored var consoleTerminalOpenedForStartup: UUID?

    init(host: ServerProfile, connection: AgentHistoryConnection, remoteMac: RemoteMacClient? = nil) {
        self.host = host
        self.hostName = host.name
        self.remoteMac = remoteMac
        self.connection = connection
        reveal(directory: connection.preferredDirectory)
    }

    /// 已保存的主机（经 SFTP，与同主机的终端共用一条 SSH 连接）。`directory` 是终端当前目录：列表按项目分组，定位到它那一组。
    /// 几种工具都读、一直列全部项目（同 Mac 的 Code 模式）。
    convenience init(server host: ServerProfile, directory: String?, container: ModelContainer) {
        self.init(host: host, connection: AgentHistoryConnection(
            preferredDirectory: directory, allowsCommands: { !host.sftpOnly }, tools: AgentHistoryTool.allCases,
            followsCurrentProject: false, pinHost: { [id = host.id] in .server(id) },
            hostName: { [name = host.installPromptName] in name },
            connect: AgentHistoryAccess.server(host, container: container)))
    }

    /// 配对过的 Mac：读它上面的记录。远控协议里没有终端的当前目录，不定位。
    convenience init(pairedMac client: RemoteMacClient) {
        self.init(host: client.filesTabHost,
                  connection: AgentHistoryConnection(preferredDirectory: nil, tools: AgentHistoryTool.allCases,
                                                     followsCurrentProject: false,
                                                     // 握手后才知道那台 Mac 的设备 ID（同 Mac 那头按它记置顶）。
                                                     pinHost: { client.macDeviceID.map(AgentHistoryPinHost.pairedMac) },
                                                     hostName: { client.macName },
                                                     connect: AgentHistoryAccess.pairedMac(client)),
                  remoteMac: client)
        attachMirror(client)
    }

    /// 镜像起这台 Mac 的 Code 窗口：「结束会话」、请 Mac 做的事都发给它。配对的 Mac 开标签页时就接上；直连主机的标签页
    /// 由工作区在第一次接上那台 Mac 上这台主机的 Code 时接上（`MobileWorkspace.follow`）。
    func attachMirror(_ client: RemoteMacClient) {
        mirrorClient = client
        endOnMac = { [weak client] session in client?.closeSessionOnMac(session) }
        macCodeTabAction = { [weak client] action in
            guard let client else { throw RemoteProtocolError.closed }
            return try await client.performCodeTabAction(action)
        }
        macSupportsCodeTabActions = { [weak client] in client?.supportsCodeTabActions ?? false }
        macSupportsCodeTabHosts = { [weak client] in client?.supportsCodeTabHosts ?? false }
    }

    /// 能不能「继续这个会话」「＋新会话」：要在那台主机上开终端。仅 SFTP 的主机开不了；配对的 Mac 要认得「新建本机终端」。
    var canResume: Bool {
        if let remoteMac { return remoteMac.supportsLocalShell || runsOnMacCodeTab }
        return !host.sftpOnly
    }

    /// 从终端标签再来一次（标签已经开着）：记下终端现在的目录，列表定位到它那一组。不知道目录就什么都不做。
    func reveal(directory: String?) {
        guard let directory else { return }
        self.directory = directory
        revealGeneration += 1
        pendingReveal = AgentHistoryReveal(directory: directory, generation: revealGeneration)
    }

    /// 「＋」：弹出新会话面板。候选目录现算（`AgentHistoryNewSessionPlaces.candidates`：这个标签页的目录、记录的项目目录、
    /// 主目录）；配对的 Mac 再问它最近的工作区（老 Mac 不认就没有），问回来补进去。
    func presentNewSession() {
        let draft = CodeNewSessionDraft(directory: directory, choices: newSessionChoices(recent: []),
                                        home: connection.homeDirectory)
        newSessionDraft = draft
        guard let remoteMac, remoteMac.supportsLocalShell else { return }
        Task { [weak self, weak draft] in
            guard let workspaces = await remoteMac.localWorkspaces(), let self, let draft,
                  self.newSessionDraft === draft else { return }
            draft.home = draft.home ?? workspaces.home
            draft.choices = self.newSessionChoices(recent: workspaces.directories, home: draft.home)
        }
    }

    func newSessionChoices(recent: [String], home: String? = nil) -> [String] {
        AgentHistoryNewSessionPlaces.candidates(current: directory, files: connection.history?.files ?? [],
                                                metadata: connection.history?.metadata ?? [:], recent: recent,
                                                home: home ?? connection.homeDirectory)
    }

    /// 面板里选好、点了「开始」：之后「＋」默认开在这个目录（写回 `directory`，随归档存着）。不改列表的定位。
    func chooseNewSessionDirectory(_ directory: String) {
        self.directory = ClaudeProjectPath.normalized(directory) ?? directory
    }

    /// 在这台主机上新开一个终端标签页，连上、行编辑器起来之后打进 `command`（「继续这个会话」「＋新会话」）。
    /// 直连主机新开一个终端标签页（同「新建终端」）；配对的 Mac 先请它开一个本机终端（开在 `directory`），
    /// 再整台接管、把那个终端放到前台。开不成（那台 Mac 不能新建终端等）抛出来，由界面提示。
    func runInNewTerminal(_ command: String, directory: String, store: MobileStore) async throws {
        guard canResume else { return }
        if let remoteMac {
            let sessionID = try await remoteMac.openLocalShell(directory: directory)
            store.takeOver(remoteMac, focus: sessionID, typing: command)
        } else {
            store.requestConnect(host, kind: .terminal, allowDuplicate: true, typing: command)
        }
    }

    /// 接管时在后台开出来的（`startsWhenShown`）第一次露出来：这时才连。
    func startIfDeferred() {
        guard startsWhenShown else { return }
        startsWhenShown = false
        start()
    }

    func start() {
        startsWhenShown = false
        Task {
            await connection.open()
            applyRestoredState()
        }
    }

    func close() {
        closeAllRuns()
        closeConsoleTerminal()
        consoleChats.removeAll()
        connection.close()
    }
}

/// 历史标签的主体：连接中 / 失败 / 会话列表与对话。
struct ClaudeHistorySessionBody: View {
    let tab: ClaudeHistoryTab
    /// 标签在前台、工作区没收起：打开着的对话才盯着文件末尾（实时跟随），露着的终端才算前台。
    var isActive = true
    /// 是聚焦格的前台（分屏时两格都在屏上，只有这一格的终端弹键盘）。
    var isFocused = true
    /// 用户点了这片终端（分屏时据此把焦点切到它所在的格）。
    var onInteract: (() -> Void)? = nil
    /// 请 Mac 在它的 Code 窗口里做的事没做成（`ClaudeHistoryTab+MacActions`）：由工作区屏提示。
    var onFailure: ((CodeActionFailure) -> Void)? = nil
    /// 配对的 Mac 上「继续这个会话」「＋」新会话：在那台 Mac 上开终端标签页跑这条命令（直连的主机就在这个标签页里跑）。
    /// Mac 认得 `codeTabAction` 时不走这里，请它在它的 Code 窗口里开。
    var onRun: (_ command: String, _ directory: String) -> Void

    @Environment(\.modelContext) private var context
    /// 可选：只挂列表的用例里没有注入。没有就退回 `onRun`。
    @Environment(HostKeyChallengeRelay.self) private var relay: HostKeyChallengeRelay?
    @Environment(MobileWorkspace.self) private var workspace: MobileWorkspace?
    @Environment(MobileStore.self) private var store: MobileStore?

    var body: some View {
        Group {
            switch tab.connection.phase {
            case .connecting:
                ClaudeHistoryProgress(text: String(localized: "正在连接…"))
            case .failed(let message):
                ClaudeHistoryState(icon: "warn", title: String(localized: "无法读取历史会话"), message: message,
                                   actionTitle: String(localized: "重试")) {
                    Task { await tab.connection.open() }
                }
            case .ready(let history):
                ClaudeHistoryBrowser(
                    history: history, canResume: tab.canResume, isActive: isActive,
                    // 「＋」不直接开：弹出新会话面板选目录、选工具（见 `CodeNewSessionPanel`）。
                    newSession: tab.canResume ? AgentHistoryNewSession(presenting: { tab.presentNewSession() }) : nil,
                    reveal: Bindable(tab).pendingReveal,
                    listCollapsed: Bindable(tab).listCollapsed,
                    code: codeRuns) { file in
                    resume(file, in: history)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(M.surface, ignoresSafeAreaEdges: .mSessionBody)
        // 接管时在后台开出来的直连主机标签页：第一次露出来才连那台主机。
        .onChange(of: isActive, initial: true) { _, active in if active { tab.startIfDeferred() } }
        .mBottomPanel(item: Bindable(tab).newSessionDraft) { draft in
            if let history = tab.connection.history {
                CodeNewSessionPanel(draft: draft, history: history, connection: tab.connection, hostName: tab.hostName) {
                    tool, directory in
                    startNewSession(tool, in: directory, history: history)
                }
            }
        }
    }

    /// 交给列表与详情的跑着的会话。「移到新标签页」：镜像那台 Mac 的请 Mac 挪（`moveMirroredRunToTab`），其余就地挪；
    /// 挪好了展开工作区看它。
    private var codeRuns: CodeTabRuns {
        let runs = CodeTabRuns(tab: tab, isFocused: isFocused, onInteract: onInteract, onFailure: onFailure)
        guard let workspace else { return runs }
        var withMove = runs
        let store = store
        withMove.onMoveToTab = { [weak workspace] id in
            guard let workspace else { return }
            if tab.runs.run(id: id)?.isMirrored == true {
                runs.perform(failureTitle: String(localized: "无法移到新标签页")) {
                    guard let source = try await tab.moveMirroredRunToTab(id, in: workspace) else { return }
                    // Mac 推来新的列表之后它才成了终端标签页：等它出现再展开工作区（空的工作区连返回都没有）。
                    let deadline = ContinuousClock.now + ClaudeHistoryTab.macFocusTimeout
                    while workspace.existing(remote: source) == nil, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    if workspace.existing(remote: source) != nil { store?.showWorkspace = true }
                }
            } else if tab.moveRunToTab(id, in: workspace) != nil {
                store?.showWorkspace = true
            }
        }
        return withMove
    }

    /// 面板里点了「开始」：收起面板，在选的目录里起选的工具（直连主机在这个标签页里，配对的 Mac 在它的 Code 窗口里
    /// 或者开终端标签页）。
    private func startNewSession(_ tool: AgentHistoryTool, in directory: String, history: AgentHistoryModel) {
        guard let launch = history.newSessionLaunch(tool: tool, directory: directory) else { return }
        tab.chooseNewSessionDirectory(directory)
        tab.newSessionDraft = nil
        startNew(tool, command: launch.command, directory: directory, presetSessionID: launch.sessionID)
    }

    /// 直连主机：就在这个标签页里起终端；配对的 Mac 认得 `codeTabAction` 就请它在它的 Code 窗口里开
    /// （`ClaudeHistoryTab+MacActions`），否则（或者没注入主机密钥裁决的用例）交给 `onRun` 开终端标签页。
    private func resume(_ file: AgentHistorySessionFile, in history: AgentHistoryModel) {
        // 这份记录正在那台 Mac 的 Code 窗口里跑着（镜像过来的）：回到它的终端，不在 Mac 上再开一个。
        if tab.focusRunningMirror(for: file) { return }
        guard let plan = history.resumeCommand(for: file) else { return }
        if tab.runsOnMacCodeTab {
            let (workspace, store) = (workspace, store)
            CodeTabRuns(tab: tab, onFailure: onFailure).perform(failureTitle: String(localized: "无法继续这个会话")) {
                try await tab.resumeOnMac(file, directory: plan.directory, workspace: workspace, store: store)
            }
        } else if tab.runsInPlace, let relay {
            tab.resumeInPlace(file, command: plan.command, directory: plan.directory,
                              container: context.container, relay: relay)
        } else {
            onRun(plan.command, plan.directory)
        }
    }

    /// `presetSessionID`：命令里定好的会话 ID（在这个标签页里跑的据此认记录；交给配对的 Mac 的由 Mac 自己定）。
    private func startNew(_ tool: AgentHistoryTool, command: String, directory: String, presetSessionID: String? = nil) {
        if tab.runsOnMacCodeTab {
            let (workspace, store) = (workspace, store)
            CodeTabRuns(tab: tab, onFailure: onFailure).perform(failureTitle: String(localized: "无法继续这个会话")) {
                try await tab.startOnMac(tool: tool, directory: directory, workspace: workspace, store: store)
            }
        } else if tab.runsInPlace, let relay {
            tab.startNewInPlace(tool: tool, command: command, directory: directory, presetSessionID: presetSessionID,
                                container: context.container, relay: relay)
        } else {
            onRun(command, directory)
        }
    }
}

/// Code 交给列表与详情的东西：在标签页里跑着的会话，和它们的终端怎么挂。只挂列表与记录（不在 Code 里）时为 nil。
struct CodeTabRuns {
    let tab: ClaudeHistoryTab
    var isFocused = true
    var onInteract: (() -> Void)? = nil
    /// 「移到新标签页」；nil = 不出这一项（没有工作区可放）。
    var onMoveToTab: ((UUID) -> Void)? = nil
    /// 请 Mac 做的事没做成（`ClaudeHistoryTab+MacActions`）。
    var onFailure: ((CodeActionFailure) -> Void)? = nil

    var board: CodeRunBoard<TermTab> { tab.runs }
}

/// 把「上下文」指到详情看着的那个会话的记录：控制台是它此刻那个 Claude 会话（Mac 报的最后一个会话 ID，同 Mac 的 Code 窗口），
/// 否则是露着的那个跑着的会话对上的记录。单独一层：找控制台的记录要读整张 `history.files`，列表一变只重算这一层。
private struct CodeContextSync: ViewModifier {
    let history: AgentHistoryModel
    let runPath: String?
    let consoleSession: String?
    /// 看着的会话是哪种工具的（控制台是 Claude Code，否则是露着的那个跑着的会话的）：记录还没写出来（新会话还没发过话）时
    /// 底部的额度靠它放对工具。
    let tool: AgentHistoryTool?

    func body(content: Content) -> some View {
        content
            .onChange(of: path, initial: true) { _, path in history.contextSessionPath = path }
            .onChange(of: tool, initial: true) { _, tool in history.contextSessionTool = tool }
    }

    private var path: String? {
        consoleSession.flatMap(history.path(forSessionID:)) ?? runPath
    }
}

/// 列表与详情。宽的格子（iPad、展开的 Duo 横屏）左边列表一直在、右边是详情；窄的先是列表，点一条进到详情，左上角返回列表。
/// 详情是一份记录（只读），或者在 Code 里继续着的会话的活终端（「终端 / 记录」切换）。
/// 对话里点进子代理的记录再一层层往里进，左上角一层层返回。
///
/// 列表与详情一直挂着、只按格子宽窄摆位置（看不见的移到屏外）：终端是 `UIViewRepresentable`，换一个父视图重建的话
/// SwiftUI 之后不再更新它的尺寸（分屏那次踩过），所以宽窄之间不能用 `if` 换两套视图树。
///
/// 只认 `AgentHistoryModel` 与几个回调（`code` 可以不给），不管自己被放在哪里。
struct ClaudeHistoryBrowser: View {
    let history: AgentHistoryModel
    let canResume: Bool
    var isActive = true
    /// 「＋」新会话；nil = 不出这个按钮（这台主机开不了终端）。
    var newSession: AgentHistoryNewSession? = nil
    /// 要列表定位到的目录（定位成功后由列表清掉）。
    var reveal: Binding<AgentHistoryReveal?> = .constant(nil)
    /// 并排时列表收起来了（详情顶上的按钮再展开）。只在看着一份记录或一个跑着的会话时收：什么都没选时收起来就只剩空白。
    var listCollapsed: Binding<Bool> = .constant(false)
    /// 在 Code 里跑着的会话。
    var code: CodeTabRuns? = nil
    let onResume: (AgentHistorySessionFile) -> Void

    /// 「展开会话列表」交给详情的那一个对象：一直是同一个，环境按身份比较，父视图每次重算时读它的不跟着更新。
    @State private var expandAction = CodeExpandListAction()

    /// 宽过这么多才左右并排：列表 300pt，详情至少还要 400pt 才读得下去。
    nonisolated static let sideBySideMinWidth: CGFloat = 700
    private static let listWidth: CGFloat = 300

    /// 窄屏上详情这一层露着：看着一份记录，或者看着一个跑着的会话。
    private var detailActive: Bool {
        history.transcript != nil || code?.board.focused != nil || code?.tab.selectedConsoleID != nil
    }
    /// 详情露着的是终端（而不是记录）。
    private var terminalShown: Bool { code?.board.focused?.showsTerminal ?? false }

    var body: some View {
        GeometryReader { geo in
            layout(size: geo.size)
        }
        // 实时跟随只在看得见时查：标签不在前台、工作区收起、App 进了后台就停（省电），回来马上查一次。
        .modifier(CodeTranscriptVisibility(history: history, active: isActive))
        // 正露着一个跑着的会话的终端、一个控制台：侧栏底部、Duo 那一列的上下文跟着它（它的记录不一定开着，镜像 Mac 的就不开）。
        .modifier(CodeContextSync(history: history, runPath: code?.board.focused?.sessionPath,
                                  consoleSession: code?.tab.selectedConsole?.sessionIDs?.last,
                                  tool: code?.tab.selectedConsoleID != nil ? .claude : code?.board.focused?.tool))
        // 控制台自己的会话（跑 Workflow 的那个）不在历史列表里重复出现：控制台在列表最顶上单独一组。
        .onChange(of: code?.tab.consoleSessionIDs ?? [], initial: true) { _, ids in
            history.hiddenSessionIDs = ids
        }
        // 跑着的会话已对上记录但因活跃时间较早落出当前分页窗口时，按真实时间保底留在列表里（不掉进 `leading` 强行提到第一）。
        .onChange(of: Set(code?.board.runs.compactMap(\.sessionPath) ?? []), initial: true) { _, paths in
            history.activeRunPaths = paths
        }
    }

    private func layout(size: CGSize) -> some View {
        let frames = CodeBrowserLayout(size: size, listWidth: Self.listWidth, sideBySideMinWidth: Self.sideBySideMinWidth,
                                       listCollapsed: listCollapsed.wrappedValue, detailActive: detailActive)
        let collapsed = frames.collapsed
        let wide = frames.wide
        let showsList = frames.showsList
        let showsDetail = frames.showsDetail
        var collapse: (() -> Void)?
        if wide && detailActive { collapse = { setListCollapsed(true) } }
        // 动作换成这一次的（不是可观察的属性，换了不引起重画）；交出去的对象不变。
        expandAction.run = { setListCollapsed(false) }
        let expand: CodeExpandListAction? = collapsed ? expandAction : nil
        return CodeBrowserColumns(frames: frames, size: size) {
            ClaudeHistoryList(history: history, newSession: newSession, reveal: reveal, code: code,
                              onResume: canResume ? onResume : nil, onCollapse: collapse)
                // 主机上在跑的会话、别的设备删掉 / 新起的会话：列表在屏上（窄屏上没被详情盖住）、标签在前台时才去看。
                .modifier(AgentHistoryListVisibility(history: history, active: isActive && showsList))
                // 不在屏上（标签不在前台、工作区收起、窄屏上被详情换下去）：定住，见 `MCoveredFreeze`。
                .mFreezesWhenCovered(!(isActive && showsList))
        } detail: {
            detail(showsBack: !wide, visible: showsDetail)
                .environment(\.codeExpandList, expand)
        }
        // 窄屏上详情盖住了列表：Code 页把导航栏和底部标签栏收起来（`CodeScreen`）。
        .preference(key: CodeDetailCoversList.self, value: showsDetail && !wide && !collapsed)
    }

    private func setListCollapsed(_ value: Bool) {
        withAnimation(.snappy(duration: 0.22)) { listCollapsed.wrappedValue = value }
    }

    /// 详情：记录（或「选择一个会话」）在下面，跑着的会话的终端各自一层盖在上面，只露出看着的那一个。
    private func detail(showsBack: Bool, visible: Bool) -> some View {
        ZStack {
            record(showsBack: showsBack)
                // 压在终端下面，或者整层不在屏上（标签不在前台、工作区收起、窄屏上被列表换下去），看不见：定住，
                // 不跟着系统的 scene 变化重排（末尾一百多行是整段排的，见 `MCoveredFreeze`）。
                .mFreezesWhenCovered(terminalShown || !(isActive && visible))
                .opacity(terminalShown ? 0 : 1)
                .allowsHitTesting(!terminalShown)
                .accessibilityHidden(terminalShown)
            if let code {
                ForEach(code.board.runs) { run in
                    let shown = visible && code.board.focusedID == run.id && run.showsTerminal
                    CodeRunPane(code: code, run: run, shown: shown, isActive: isActive && shown,
                                showsBack: showsBack)
                }
                // 配对的 Mac 上的控制台：盖在最上面（看控制台时没有选中的记录、跑着的会话）。
                if let id = code.tab.selectedConsoleID, let chat = code.tab.consoleChat(id) {
                    MobileConsoleView(tab: code.tab, consoleID: id, chat: chat, showsBack: showsBack,
                                      isActive: isActive && visible, isFocused: code.isFocused, onInteract: code.onInteract)
                        .id(id)
                }
            }
        }
    }

    @ViewBuilder private func record(showsBack: Bool) -> some View {
        if let transcript = history.transcript {
            // 主对话与点进去的一层层子代理记录都挂着，只露出最里面那层：返回时滚动位置、展开的块都还在。
            let levels = [transcript] + history.subagentStack
            let top = levels.last?.path
            ZStack {
                ForEach(levels, id: \.path) { level in
                    let isTop = level.path == top
                    ClaudeTranscriptView(transcript: level,
                                         metadata: history.metadata[level.file.path],
                                         canResume: canResume && history.resumeCommand(for: level.file) != nil,
                                         onBack: back(for: level, showsBack: showsBack),
                                         onResume: { onResume(level.file) },
                                         onOpenSubagent: { history.openSubagent($0) },
                                         onJumpToLatest: { history.jumpToLatest() },
                                         onBackToTerminal: level.subagent == nil ? backToTerminal(for: level.file) : nil,
                                         continuation: level.subagent == nil ? history.continuationLink(of: level.file) : nil,
                                         onOpenPart: { history.select($0) })
                        // 被里面那一层盖住的：同上，定住。
                        .mFreezesWhenCovered(!isTop)
                        .opacity(isTop ? 1 : 0)
                        .allowsHitTesting(isTop)
                        .accessibilityHidden(!isTop)
                }
            }
            // 换了一份对话（含「跳到最新」）就是新的视图。
            .id(ObjectIdentifier(transcript))
        } else {
            AgentHistoryStateView(icon: .conversation, title: String(localized: "选择一个会话"),
                                  detail: AgentHistoryText.selectSessionDetail(tools: listedTools))
        }
    }

    /// 这份记录正跑着（在 Code 里继续着）：记录顶上「继续这个会话」换成「返回终端」，一键回去。
    private func backToTerminal(for file: AgentHistorySessionFile) -> (() -> Void)? {
        guard let code, let run = code.board.run(forSession: file.path), run.isRunning else { return nil }
        return { code.tab.setShowsTerminal(run.id, true) }
    }

    /// 说明里点名的工具：这台主机上有记录的；一种都没有时是读了的那几种。同 Mac。
    private var listedTools: [AgentHistoryTool] {
        history.availableTools.isEmpty ? history.configuredTools : history.availableTools
    }

    /// 子代理的记录回上一层；主对话在窄屏回列表，宽屏没有返回。
    private func back(for level: AgentTranscriptModel, showsBack: Bool) -> (() -> Void)? {
        if level.subagent != nil { return { history.closeSubagent() } }
        guard showsBack else { return nil }
        if let code { return { code.tab.backToList() } }
        return { history.select(nil) }
    }
}

/// 告诉模型打开着的对话此刻看不看得见（`AgentHistoryModel.setTranscriptVisible`）。
///
/// 前后台在这里读，不在 `ClaudeHistoryBrowser` 的 `body` 里读：App 离开再回来一次前后台变四回，放在那里的话每一回
/// 整个浏览器重算——列表每一行、记录末尾整段排的一百多行的 `body` 都跟着重跑，而变的只是这一个布尔值。
private struct CodeTranscriptVisibility: ViewModifier {
    let history: AgentHistoryModel
    let active: Bool

    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: active && scenePhase != .background, initial: true) { _, visible in
                history.setTranscriptVisible(visible)
            }
            .onDisappear { history.setTranscriptVisible(false) }
    }
}

// MARK: - 会话列表

/// 会话列表：顶上「分组与显示」菜单、「＋」新会话、刷新，下面搜索框；再下面按分组列（组可以折起来），搜索时换成搜索结果。
/// 分组方式与「只看哪几种工具」和 Mac 同一对偏好键、同一套编解码（`AgentHistoryListPreferences`）。
private struct ClaudeHistoryList: View {
    let history: AgentHistoryModel
    let newSession: AgentHistoryNewSession?
    @Binding var reveal: AgentHistoryReveal?
    /// Code 里跑着的会话：不另起一块，就在它那份记录平常的那一行上（置顶了在「置顶」，否则在它那一组），
    /// 行上标它此刻的状态，点一下回到它的终端；列表里没有行的（还没对上记录的新会话）放在列表最顶上。
    /// 规则同 Mac（`AgentHistoryRunPlacement`）。
    var code: CodeTabRuns? = nil
    /// 继续一个会话（长按菜单里那一项）；nil = 这台主机继续不了，不出。
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    /// 并排着、详情露着一份记录或一个会话：顶上出「收起列表」。
    var onCollapse: (() -> Void)? = nil

    @AppStorage(DefaultsKey.agentHistoryGrouping) private var groupingRaw = AgentHistoryGrouping.default.rawValue
    @AppStorage(DefaultsKey.agentHistoryShownTools) private var shownToolsRaw = ""
    /// 看着的那个跑着的会话那份记录还没露出来（它那一组收着、还没列到）：列表变了再试，见 `tryRevealRun`。
    @State private var pendingRunReveal: String?
    /// 点了「删除会话…」、等确认的那一份。
    @State private var pendingDelete: AgentHistorySessionFile?
    /// 右键「重命名…」：那一行原地换成输入框（共用的 `AgentHistoryRenaming`）。
    @State private var renaming = AgentHistoryRenaming()

    private var grouping: AgentHistoryGrouping {
        AgentHistoryListPreferences.effectiveGrouping(groupingRaw, isMultiTool: history.isMultiTool)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 顶上那一行下面不画横线（同 Mac 的 Code 窗口）。
            header
            searchBar
            // 列表读出来之前（读取中、没有记录、读不出）控制台照样在最上面；读出来之后在列表里滚。
            if let code, history.phase != .ready {
                CodeConsoleListSection(tab: code.tab).padding(.horizontal, 8)
            }
            // 搜索结果盖在列表上，列表一直挂着：清空搜索后选中的会话、滚动位置都还在。
            ZStack {
                content
                    .opacity(history.search == nil ? 1 : 0)
                    .allowsHitTesting(history.search == nil)
                    .accessibilityHidden(history.search != nil)
                if let search = history.search {
                    AgentHistorySearchResults(history: history, search: search) { file in
                        // 点开的那份正跑着：看它的记录（停在命中那里），终端还在，切回去就是。
                        guard let code, let run = code.board.run(forSession: file.path) else { return }
                        code.board.focus(run.id)
                        code.board.setShowsTerminal(run.id, false)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { history.setShownTools(AgentHistoryListPreferences.decodeTools(shownToolsRaw)) }
        .onChange(of: shownToolsRaw) { _, raw in history.setShownTools(AgentHistoryListPreferences.decodeTools(raw)) }
        .onChange(of: history.pins?.keys) { _, _ in history.readPinnedMetadata() }
        .modifier(AgentHistoryDeletePrompt(history: history, file: $pendingDelete))
        .modifier(AgentHistoryRenameFailureAlert(renaming: renaming))
    }

    private var searchBar: some View {
        @Bindable var history = history
        return VStack(alignment: .leading, spacing: 4) {
            MSearchField(text: $history.searchText, placeholder: AgentHistoryText.searchPlaceholder)
                .submitLabel(.search)
                .onSubmit { history.submitSearch() }
            if let problem = history.searchProblem {
                Text(AgentHistoryText.searchProblem(problem))
                    .font(M.sans(12.5)).foregroundStyle(M.warning)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    /// 左边是「分组与显示」菜单（字是当前的分组方式，一眼看得出按什么分的），右边「＋」。刷新不单占一个按钮：
    /// 列表下拉刷新，菜单里也有一项（同 Mac 把刷新并进了菜单）。
    /// 放在搜索框上面一行而不是和它挤一行：窄的格子（Duo 分屏 330pt）里搜索框还要留得下提示字。
    private var header: some View {
        HStack(spacing: 2) {
            optionsMenu
            Spacer(minLength: 0)
            if let newSession { newSessionButton(newSession) }
            if let onCollapse {
                Button(action: onCollapse) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(M.text2)
                        .frame(width: M.minTarget, height: M.minTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MPressStyle())
                .accessibilityLabel(Text("收起会话列表", comment: "Code：列表与对话并排时把列表收起来"))
            }
        }
        .padding(.trailing, 4)
    }

    /// 刷新、分组方式、只看哪几种工具（不止一种工具时才有）、恢复默认。同 Mac。
    /// 「显示」里某种工具的勾。勾的是此刻实际显示的（没存过 = 全部）；点一下按 `toggling` 的规则算下一份
    /// （不会一种都不剩）再存，不是单纯的集合加减，所以不直接绑偏好。
    private func toolShownSwitch(_ tool: AgentHistoryTool, effective: Set<AgentHistoryTool>) -> Binding<Bool> {
        Binding(get: { effective.contains(tool) }, set: { _ in
            let next = AgentHistoryListing.toggling(tool, shown: history.shownTools, available: history.availableTools)
            shownToolsRaw = AgentHistoryListPreferences.encodeTools(next)
        })
    }

    private var optionsMenu: some View {
        MMenu {
            Button { Task { await history.reload() } } label: {
                Label(String(localized: "刷新"), systemImage: "arrow.clockwise")
            }
            Section {
                Picker(selection: $groupingRaw.resolved {
                    AgentHistoryListPreferences.effectiveGrouping($0, isMultiTool: history.isMultiTool)
                }) {
                    ForEach(AgentHistoryListPreferences.groupingChoices(isMultiTool: history.isMultiTool)) { choice in
                        Text(AgentHistoryText.groupingName(choice)).tag(choice)
                    }
                } label: {
                    Text("分组方式", comment: "历史会话列表菜单：按什么分组")
                }
                .pickerStyle(.inline)
            } header: {
                Text("分组方式", comment: "历史会话列表菜单：按什么分组")
            }
            if history.isMultiTool {
                Section(String(localized: "显示", comment: "历史会话列表菜单：只看哪几种编码工具")) {
                    let effective = history.effectiveTools
                    ForEach(history.availableTools) { tool in
                        Toggle(tool.displayName, isOn: toolShownSwitch(tool, effective: effective))
                        // 不许一种都不勾：只剩它时它点不掉。
                        .disabled(effective == [tool])
                    }
                }
            }
            Section {
                // 只管分组方式与「显示」，不清置顶。
                Button(String(localized: "恢复默认")) {
                    groupingRaw = AgentHistoryGrouping.default.rawValue
                    shownToolsRaw = ""
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(M.text2)
                Text(AgentHistoryText.groupingName(grouping))
                    .font(M.sans(14, weight: .semibold)).foregroundStyle(M.text)
                    .lineLimit(1)
                // 只看了其中几种：标签上带个数，免得以为别的工具没有记录。
                if history.isMultiTool, history.effectiveTools.count < history.availableTools.count {
                    Text(verbatim: "\(history.effectiveTools.count)/\(history.availableTools.count)")
                        .font(M.mono(11.5, weight: .medium)).foregroundStyle(M.text3)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(M.text3)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: M.minTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("分组与显示"))
        .accessibilityValue(Text(AgentHistoryText.groupingName(grouping)))
    }

    /// 「＋」：Code 里弹出新会话面板（在那里选目录、选工具）；只挂列表的地方照旧是菜单——能开的工具在里面选，
    /// 开不了（不知道目录、这台主机上的工具都不能新开）时菜单里说明原因，手机上没有悬停提示，灰掉的按钮说不清为什么。
    @ViewBuilder private func newSessionButton(_ newSession: AgentHistoryNewSession) -> some View {
        if let present = newSession.present {
            Button(action: present) {
                MIcon(name: "plus", size: 15, color: M.text2, weight: .semibold)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text(AgentHistoryText.newSession))
        } else {
            newSessionMenu(newSession)
        }
    }

    private func newSessionMenu(_ newSession: AgentHistoryNewSession) -> some View {
        let tools = history.newSessionTools(directory: newSession.directory)
        return MMenu {
            if let directory = newSession.directory, !tools.isEmpty {
                Section(AgentHistoryText.newSessionTitle(directory: directory)) {
                    ForEach(tools) { tool in
                        Button(tool.displayName) {
                            guard let command = history.newSessionCommand(tool: tool, directory: directory) else { return }
                            newSession.start(tool, command, directory)
                        }
                    }
                }
            } else {
                Text(newSession.directory == nil
                     ? AgentHistoryText.newSessionHelp(directory: nil)
                     : String(localized: "这台主机上的编码工具都不能在终端里新开会话"))
            }
        } label: {
            MIcon(name: "plus", size: 15, color: M.text2, weight: .semibold)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(AgentHistoryText.newSession))
    }

    private var content: some View {
        AgentHistoryListContent(history: history,
                                hasRuns: !(code?.board.runs.isEmpty ?? true) || !(code?.tab.consoles.isEmpty ?? true)) {
            list(history.listSnapshot)
        }
    }

    private func list(_ snapshot: AgentHistoryListSnapshot) -> some View {
        // 快照已按有效活跃时间排好序，分组结果由模型记忆化缓存（不在视图热路径重复 O(N) 排序与分组）。
        let listed = history.groups(by: grouping)
        // 跑着的会话（含已结束、留着画面的）不另起一块：有记录的在那一行上（置顶或它那一组）；还没有记录行的（刚开的
        // 新会话）在它那一组的最上面，哪一组都对不上的才在最顶上，它那一组排在前面（同 Mac）。
        let placement = AgentHistoryRunPlacement(runs: code?.board.runs ?? [], path: \.sessionPath, directory: \.directory,
                                                 tool: \.tool, groups: listed)
        // 主机上在跑的会话（在别处开的也算）行右端标状态，两路合起来（同 Mac）。
        let host = snapshot.hostRunStatuses
        // 只看结束了没有（`liftingNewRuns` 只分结束与否）：不在这里读 `programReport`，Claude 每报一次状态不重排整个列表。
        let groups = AgentHistoryListing.liftingNewRuns(listed, placement: placement, status: {
            $0.isRunning ? .unreported : .ended
        })
        let focusedRunPath = code?.board.focused?.sessionPath
        // 看着的新会话放在哪一组（它那一组收着就打开）。
        let focusedID = code?.board.focusedID
        let focusedLeadingGroup = placement.groupID(ofLeading: { $0.id == focusedID })
        // 拍平成一个数组：懒栈里一个 `ForEach`、每个元素一个视图（见 `AgentHistoryListRow`）。
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool,
                                            collapsed: history.collapsedGroups, isMultiTool: history.isMultiTool)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let code { CodeConsoleListSection(tab: code.tab) }
                    ForEach(rows) { item in
                        listRow(item, placement: placement, host: host)
                    }
                    AgentHistoryListFooter(history: history, listedCount: snapshot.visibleFiles.count)
                }
                .padding(8)
            }
            .mKeepsScrollContentInSafeArea()
            // 侧栏的行是懒加载的，内容高度边滚边估、边展开收起边变，滚动条的长短和位置一跳一跳的（用户报的）；
            // 同 Mac 侧栏不显示滚动条。
            .scrollIndicators(.never)
            // 下拉刷新：重新列项目与会话（读过的信息按缓存复用）。
            // 下拉刷新：列表不换成「正在读取…」（那样内容会消失一下、转圈跟着闪），安静地重列。
            .refreshable { await history.reload(showsLoading: false) }
            .onChange(of: reveal, initial: true) { _, _ in tryReveal(groups, proxy: proxy) }
            // 看着一个跑着的会话（新会话刚对上记录、重新打开后还原……）：它那一组收着就打开。
            .onChange(of: focusedRunPath, initial: true) { _, path in
                pendingRunReveal = path
                tryRevealRun(groups, proxy: proxy)
            }
            .onChange(of: focusedLeadingGroup, initial: true) { _, id in
                if let id { history.collapsedGroups.remove(id) }
            }
            .onChange(of: groups.map(\.id)) { _, _ in
                tryReveal(groups, proxy: proxy)
                tryRevealRun(groups, proxy: proxy)
            }
        }
    }

    /// 拍平后的一行。外面包一层 `VStack`：懒栈里每个元素是一个视图，不是裸 `switch`（裸的走慢路径）。
    /// 组标题上的状态点只在收起时、在组标题自己的闭包里读 `programReport`。
    private func listRow(_ item: AgentHistoryListRow<CodeRunBoard<TermTab>.Run>,
                         placement: AgentHistoryRunPlacement<CodeRunBoard<TermTab>.Run>,
                         host: [String: CodeRunStatus]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch item {
            case .run(let run, let showsTool):
                if let code { unlistedRunRow(run, code: code, showsTool: showsTool) }
            case .pinDropAnchor:
                EmptyView()
            case .header(let group, let collapsed):
                AgentHistoryGroupHeader(group: group, collapsed: collapsed, runs: {
                    guard collapsed else { return [] }
                    return placement.statuses(in: group, status: {
                        CodeRunStatus.of(isEnded: !$0.isRunning, report: $0.terminal.programReport)
                    }, host: { host[$0] })
                }) {
                    toggle(group.id)
                }
            case .file(let file, _, let showsTool):
                row(file, showsTool: showsTool, run: placement.inList[file.path], host: host[file.path])
            }
        }
    }

    /// 跑着、列表里没有它记录行的会话那一行（列表最顶上，或者它那一组的最上面）。
    private func unlistedRunRow(_ run: CodeRunBoard<TermTab>.Run, code: CodeTabRuns, showsTool: Bool) -> some View {
        Button { code.tab.focusRun(run.id) } label: {
            CodeUnlistedRunRow(code: code, run: run, showsTool: showsTool,
                               selected: code.board.focusedID == run.id && run.showsTerminal)
        }
        .buttonStyle(MPressStyle())
        .modifier(ClaudeHistoryRowMenu(pins: nil, file: nil, isRunning: run.isRunning) {
            code.tab.endRun(run.id)
        })
    }

    /// 一行会话：点一下看它；长按菜单「置顶」/「取消置顶」（iOS 不做拖动排序：会和滚动、标签拖动抢手势），在跑的还有「结束会话」。
    /// `run`：这份记录正在 Code 里跑着——行上写它此刻的状态，点一下回到它的终端（同最顶上那几行）。
    /// `host`：主机上那个会话此刻的状态（在别处开的也有）：只影响行右端的标记，操作照旧只对 `run` 有。
    private func row(_ file: AgentHistorySessionFile, showsTool: Bool,
                     run: CodeRunBoard<TermTab>.Run?, host: CodeRunStatus?) -> some View {
        let showsItsTerminal = run.map { code?.board.focusedID == $0.id && $0.showsTerminal } ?? false
        let label = AgentHistorySessionRow(
            history: history, file: file, metadata: history.metadata[file.path], showsTool: showsTool,
            isSelected: showsItsTerminal || history.selectedFile?.path == file.path,
            status: {
                CodeRunStatus.merging(run.map { CodeRunStatus.of(isEnded: !$0.isRunning, report: $0.terminal.programReport) },
                                      host: host)
            },
            renaming: renaming)
        return Group {
            // 正在原地改名的那一行不包在按钮里：点输入框是改字，不是打开会话。
            if renaming.editing?.path == file.path {
                label
            } else {
                Button {
                    if let code, let run {
                        code.tab.focusRun(run.id)
                    } else if let code {
                        code.tab.select(file)
                    } else {
                        history.select(file)
                    }
                } label: {
                    label
                }
                .buttonStyle(MPressStyle())
            }
        }
        .modifier(ClaudeHistoryRowMenu(history: history, pins: history.pins, file: file, isRunning: run?.isRunning == true,
                                       onResume: onResume, onDelete: { pendingDelete = $0 },
                                       onRename: { renaming.start($0) }) {
            if let code, let run { code.tab.endRun(run.id) }
        })
    }

    /// 看着的那个跑着的会话那一行在一个收着的组里：打开那一组、滚到它（不收着就不动）。那份记录还没列到的，等列表变了再试。
    private func tryRevealRun(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let path = pendingRunReveal, let id = AgentHistoryListing.groupID(ofRecord: path, in: groups) else { return }
        pendingRunReveal = nil
        guard history.collapsedGroups.contains(id) else { return }
        history.collapsedGroups.remove(id)
        // 行的 id 就是记录的路径（`AgentHistorySessionFile.id`）。
        Task { @MainActor in proxy.scrollTo(path) }
    }

    /// 定位到终端当前目录那一组：展开它并滚过去。还没列到它就等列表变了再试；不按项目分组时不动（同 Mac）。
    private func tryReveal(_ groups: [AgentHistoryGroup], proxy: ScrollViewProxy) {
        guard let request = reveal, grouping == .project,
              let id = AgentHistoryListing.groupID(containing: request.directory, in: groups) else { return }
        reveal = nil
        history.collapsedGroups.remove(id)
        Task { @MainActor in proxy.scrollTo(id, anchor: .top) }
    }

    private func toggle(_ id: String) {
        if history.collapsedGroups.contains(id) {
            history.collapsedGroups.remove(id)
        } else {
            history.collapsedGroups.insert(id)
        }
    }
}

/// 行的长按菜单：条目见共享的 `AgentHistorySessionMenuItem`，按钮是共享的 `AgentHistoryRowMenuContent`（同 Mac 的右键菜单）。
/// 菜单条目、标题与置顶态全部延迟到弹出菜单的闭包里再求值，滚动构建行体时零开销。一项都没有时没有菜单。
struct ClaudeHistoryRowMenu: ViewModifier {
    typealias Item = AgentHistorySessionMenuItem

    /// 供弹出菜单时懒查 `canDelete` / `canRename` / 标题；直接指定固定布尔值（测试等）时可为 nil。
    var history: AgentHistoryModel? = nil
    /// nil = 这个列表不能置顶（没有主机标识）。
    let pins: AgentHistoryPins?
    /// nil = 没有记录的行（列表最顶上还没对上记录的新会话），不能置顶。
    let file: AgentHistorySessionFile?
    /// 在 Code 里跑着（已结束的那一行上有「回到记录」「关闭」，不再出「结束会话」）。
    let isRunning: Bool
    /// 能不能删这一份（`history` 为 nil 时生效）。
    var canDelete = false
    /// 能不能改名（`history` 为 nil 时生效）。
    var canRename = false
    /// 这一行显示的名字（`history` 为 nil 时生效）。
    var title: String? = nil
    /// 继续这个会话；nil = 不出这一项。
    var onResume: ((AgentHistorySessionFile) -> Void)? = nil
    /// 点了「删除会话…」：交给列表去确认。
    var onDelete: (AgentHistorySessionFile) -> Void = { _ in }
    /// 点了「重命名…」：交给列表弹输入框。
    var onRename: (AgentHistorySessionFile) -> Void = { _ in }
    let onEnd: () -> Void

    func body(content: Content) -> some View {
        // 有记录的行至少包含「拷贝会话名」，不会为空；无记录的新会话只在运行中才有「结束会话」。
        if file == nil && !isRunning {
            content
        } else {
            content.agentHistoryRowMenu {
                menuContent()
            }
        }
    }

    @ViewBuilder
    private func menuContent() -> some View {
        let pinned = file.map { pins?.isPinned($0) ?? false } ?? false
        let allowDelete = file.flatMap { f in history?.canDelete(f) } ?? canDelete
        let allowRename = file.flatMap { f in history?.canRename(f) } ?? canRename
        let resolvedTitle = title ?? file.map { AgentHistoryText.sessionTitle($0, metadata: history?.metadata[$0.path]) } ?? ""
        let items = Item.items(hasRecord: file != nil, canResume: onResume != nil, canPin: pins != nil && file != nil,
                               isPinned: pinned, isRunning: isRunning, canDelete: allowDelete, canRename: allowRename)
        AgentHistoryRowMenuContent(items: items, file: file, title: resolvedTitle, pins: pins, onResume: onResume,
                                   onRename: onRename, onDelete: onDelete, onEnd: onEnd)
    }
}

/// 列表、搜索结果里的一句警示（某种工具读不出来、搜索出错）。
struct AgentHistoryWarningNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            MIcon(name: "warn", size: 12, color: M.warning, weight: .semibold)
            Text(verbatim: text)
                .font(M.sans(12.5)).foregroundStyle(M.text2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 对话

private struct ClaudeTranscriptView: View {
    let transcript: AgentTranscriptModel
    let metadata: AgentHistorySessionMetadata?
    let canResume: Bool
    /// 窄屏：回到列表；子代理的记录：回上一层。宽屏的主对话没有（列表一直在左边）。
    let onBack: (() -> Void)?
    let onResume: () -> Void
    let onOpenSubagent: (AgentSubagentLink) -> Void
    /// 从搜索命中处打开的：换回从末尾打开。
    var onJumpToLatest: () -> Void = {}
    /// 这份记录正在 Code 里继续着：「继续这个会话」换成「返回终端」。
    var onBackToTerminal: (() -> Void)? = nil
    /// 这份记录是「接着往下聊」串起来的几份之一：顶上给一条，能翻到之前 / 后来那段（同 Mac）。
    var continuation: AgentHistoryContinuation.Link? = nil
    var onOpenPart: (AgentHistorySessionFile) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            // 标题行下面不画横线（同 Mac 的 Code 窗口）。
            header
            AgentTranscriptBanners(transcript: transcript, continuation: continuation,
                                   onJumpToLatest: onJumpToLatest, onOpenPart: onOpenPart)
            // 整份记录画成一个 Metal 文档（同 Mac，`AgentTranscriptMetalMessages`）。
            AgentTranscriptMetalMessages(transcript: transcript, onOpenSubagent: onOpenSubagent)
        }
    }

    /// 放得下就一行（返回 · 标题 · 拷贝 · 继续）；窄的格子（Duo 分屏 330pt）标题一行、按钮另起一行，
    /// 不然标题只剩两三个字。
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                backButton
                titleBlock
                actions
            }
            // 子代理的记录只有拷贝一个按钮，窄的格子里也放得下一行。主对话的按钮短（「继续」/「返回终端」），
            // iPhone 竖屏（402–440pt）放得下一行；Duo 分屏的窄格子（330pt）标题会只剩几个字，仍分两行。
            // `ViewThatFits` 按理想宽度挑：标题块的理想宽度是整行路径 · 分支 · 时间（三百来点），不压下来 iPhone 上永远挑不中
            // 这一行。理想宽度定成门槛，放下之后标题自己截断。
            .frame(minWidth: transcript.subagent == nil ? 380 : 0, idealWidth: transcript.subagent == nil ? 380 : nil,
                   minHeight: 52)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    backButton
                    titleBlock
                }
                .frame(minHeight: 48)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    actions
                }
                .padding(.bottom, 8)
            }
        }
    }

    @Environment(\.codeExpandList) private var expandList

    @ViewBuilder private var backButton: some View {
        // 收起了列表的主对话：「返回」换成「展开列表」（子代理的记录照旧回上一层）。
        if transcript.subagent == nil, let expandList {
            CodeExpandListButton(action: expandList)
        } else if let onBack {
            Button(action: onBack) {
                MIcon(name: "back", size: 17, color: M.text2, weight: .semibold)
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel(Text(transcript.subagent == nil ? String(localized: "返回会话列表")
                                                                 : AgentHistoryText.backToParent))
        }
    }

    private var titleBlock: some View {
        AgentTranscriptTitleBlock(transcript: transcript, metadata: metadata)
            .padding(.leading, onBack == nil && expandList == nil ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            MMenu {
                AgentTranscriptCopyItems(transcript: transcript)
            } label: {
                MIcon(name: "copy", size: 15, color: M.text2)
                    .frame(width: 40, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("拷贝"))
            // 子代理的记录只读：不能单独继续。
            if let onBackToTerminal {
                MBtn(title: AgentHistoryText.backToTerminal, icon: "term", kind: .tinted, height: 34, action: onBackToTerminal)
                    .fixedSize()
                    .padding(.trailing, 10)
            } else if transcript.subagent == nil {
                // 按钮上只写「继续」，和标题收在一行（iPhone 竖屏也放得下）；读屏仍读全称。
                MBtn(title: String(localized: "code.resume.short", defaultValue: "继续",
                                   comment: "Code 对话顶上的按钮：继续这个会话（短，和标题放在同一行）"),
                     icon: "run", kind: .tinted, height: 34, disabled: !canResume, action: onResume)
                    .fixedSize()
                    .accessibilityLabel(Text(AgentHistoryText.resumeSession))
                    .padding(.trailing, 10)
            } else {
                Spacer().frame(width: 4)
            }
        }
    }
}

/// 派子代理的调用下面的入口：点进去看那个子代理自己的记录（Mac 是一行小标签，这里是整行、留够点按的高度）。
struct AgentSubagentEntry: View {
    let link: AgentSubagentLink
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right")
                    .flipsForRightToLeftLayoutDirection(true)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(M.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AgentHistoryText.subagentEntry)
                        .font(M.sans(13.5, weight: .medium)).foregroundStyle(M.accent)
                    let detail = AgentHistoryText.subagentEntryDetail(link)
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(M.sans(11.5)).foregroundStyle(M.text3)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                MIcon(name: "chev", size: 11, color: M.text4, weight: .semibold)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: M.minTarget)
            .background { RoundedRectangle(cornerRadius: MRadius.md, style: .continuous).fill(M.fillFaint) }
            .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// 往上翻着时末尾来了新内容：底部的「有新消息」，点了跳到底。同 Mac。
struct AgentNewMessagesPill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                Text(AgentHistoryText.newMessages).font(M.sans(13.5, weight: .medium))
            }
            .foregroundStyle(M.accent)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            // 浮层的底色（浅色下是白的），同 Mac。
            .background { Capsule().fill(M.overlay) }
            .overlay { Capsule().strokeBorder(M.border, lineWidth: 1) }
            // 淡而散的投影（2026-12-14 用户嫌原来的 0.18 / 5 太重）。
            .shadow(color: .black.opacity(0.08), radius: 12, y: 3)
            .contentShape(Capsule())
        }
        .buttonStyle(MPressStyle())
    }
}

// MARK: - 共用视图的平台一层（Mac 在 `AgentHistoryBrowser.swift` 里有同名的一份，见 `AgentHistoryListViews`）

/// 空状态。
struct AgentHistoryStateView: View {
    let icon: AgentHistoryStateIcon
    let title: String
    let detail: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        ClaudeHistoryState(icon: name, title: title, message: detail, actionTitle: actionTitle, action: action)
    }

    private var name: String {
        switch icon {
        case .warning: return "warn"
        case .search: return "search"
        case .empty, .conversation: return "clock"
        }
    }
}

/// 读取中（整块）。
struct AgentHistoryProgressView: View {
    let text: String

    var body: some View { ClaudeHistoryProgress(text: text) }
}

/// 读取中（列表里的一小块）。
struct AgentHistorySpinner: View {
    var body: some View { ProgressView() }
}

/// 横条、加载控件上的次要按钮。
struct AgentHistoryActionButton: View {
    let title: String
    let icon: AgentHistoryActionIcon
    let action: () -> Void

    var body: some View {
        MBtn(title: title, icon: name, kind: .secondary, height: 34, action: action)
            .fixedSize()
    }

    private var name: String {
        switch icon {
        case .up: return "upload"
        case .down, .toLatest: return "download"
        case .retry: return "refresh"
        }
    }
}

extension View {
    /// 长按「拷贝文字」（文字选择在手机上不好拖到整段）。文字点了才取。
    func agentTranscriptCopyMenu(_ text: @escaping () -> String) -> some View {
        mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.md, style: .continuous)) {
            Button { AgentHistoryPasteboard.copy(text()) } label: {
                Label("拷贝文字", systemImage: "doc.on.doc")
            }
        }
    }

    /// 可展开那一行的按钮：按下缩一点、轻震。
    func agentHistoryPressStyle() -> some View {
        buttonStyle(MPressStyle())
    }

    /// 列表一行的菜单（`AgentHistoryRowMenuContent`）：iOS 上是长按菜单。
    func agentHistoryRowMenu<Menu: View>(@ViewBuilder _ menu: () -> Menu) -> some View {
        mContextMenu(preview: RoundedRectangle(cornerRadius: MRadius.md, style: .continuous), items: menu)
    }

    /// 横屏时侧边安全区里点不到：滚动内容留在安全区内。
    func agentHistoryScrollChrome() -> some View {
        mKeepsScrollContentInSafeArea()
    }
}

// MARK: - 状态

private struct ClaudeHistoryProgress: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(text).font(M.sans(13.5)).foregroundStyle(M.text3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ClaudeHistoryState: View {
    let icon: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            MIcon(name: icon, size: 30, color: M.text4, weight: .light)
                .frame(width: 64, height: 64)
                .background(M.fillFaint)
                .clipShape(Circle())
            Text(title).font(M.sans(16, weight: .semibold)).foregroundStyle(M.text)
            Text(message).font(M.sans(13.5)).foregroundStyle(M.text3)
                .multilineTextAlignment(.center).lineSpacing(2)
                .frame(maxWidth: 320)
            if let actionTitle, let action {
                MBtn(title: actionTitle, icon: "refresh", kind: .tinted, height: 40, action: action)
                    .fixedSize()
                    .padding(.top, 4)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// App 重新打开后 Code 详情要还原的那一个（`ClaudeHistoryTab.restoredSelection`）。
nonisolated enum CodeRestoredSelection: Equatable, Sendable {
    /// 一个跑着的会话（`CodeRunBoard.Run.id`）；`showsTranscript`：看的是它的记录。
    case run(UUID, showsTranscript: Bool)
    /// 一份只读记录。
    case record(AgentHistoryPinKey)
}

/// 收起了列表时详情顶上「展开会话列表」（记录与跑着的会话的终端都用它）。
struct CodeExpandListButton: View {
    let action: CodeExpandListAction

    var body: some View {
        Button { action() } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(M.text2)
                .frame(width: M.minTarget, height: M.minTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MPressStyle())
        .accessibilityLabel(Text("展开会话列表", comment: "Code：把收起的会话列表重新展开"))
    }
}

/// 「展开会话列表」。放进环境的是类（按身份比较）：原来放闭包，每次写都是新的、比不出相等，读它的视图跟着全部更新。
@MainActor
final class CodeExpandListAction {
    var run: () -> Void = {}

    func callAsFunction() { run() }
}

extension EnvironmentValues {
    /// Code 并排时列表收起来了：详情顶上的按钮用它重新展开。没收起为 nil。
    @Entry var codeExpandList: CodeExpandListAction? = nil
}


/// Code 列表与详情的位置（纯算，`CodeBrowserLayoutTests` 核）。
///
/// 并排放得下时，收起的列表停在左边屏外紧挨着详情（-列表宽 - 1），列表宽度恒为列表宽、不随收起变宽：收起 / 展开是动画，
/// 列表和详情一起平移，中间不露缝。以前收起时把列表扔到 -100_000，动画里它一帧都看不见——收起时列表当场没了、详情过几帧
/// 才铺满；展开时详情先往右挪出一片空白，列表最后一帧才出现（2026-11-29 用户 Duo 录屏「侧边栏折叠时闪烁」）。
/// 窄屏（放不下并排）照旧：不露的那一层扔到很远（窄屏的切换不做平移动画）。
nonisolated struct CodeBrowserLayout: Equatable {
    static let offscreen: CGFloat = -100_000

    let collapsed: Bool
    let wide: Bool
    let showsList: Bool
    let showsDetail: Bool
    let listX: CGFloat
    let listWidth: CGFloat
    let dividerX: CGFloat
    let detailX: CGFloat
    let detailWidth: CGFloat

    init(size: CGSize, listWidth list: CGFloat, sideBySideMinWidth: CGFloat, listCollapsed: Bool, detailActive: Bool) {
        let canSideBySide = size.width >= sideBySideMinWidth
        // 收起了列表：同窄屏一样只露详情，只是详情顶上的按钮是「展开列表」而不是「返回」（选中的不丢）。
        collapsed = canSideBySide && listCollapsed && detailActive
        wide = canSideBySide && !collapsed
        showsList = wide || !detailActive
        showsDetail = wide || detailActive
        listWidth = canSideBySide ? list : size.width
        listX = showsList ? 0 : (canSideBySide ? -(list + 1) : Self.offscreen)
        dividerX = wide ? list : (canSideBySide ? -1 : Self.offscreen)
        let detailLeft: CGFloat = wide ? list + 1 : 0
        detailX = showsDetail ? detailLeft : Self.offscreen
        detailWidth = max(size.width - detailLeft, 0)
    }
}

/// 只裁左右、上下放开的裁剪形状（path 可以大过视图，SwiftUI 不和视图边界求交）。
/// Code 的两栏：列表、分隔线、详情按 `CodeBrowserLayout` 各自定宽、平移（收起 / 展开侧栏时一起滑）。
///
/// 外框钉成整个格子的大小再裁：`ZStack` 的大小只看最宽的那一层、不算平移，不钉的话它只有详情那么宽，
/// 裁剪框就把挪到列表右边的详情裁掉右边一截（列表多宽就裁多宽）——控制台的字、终端的行都在中间被截断
/// （2026-11-29 用户截图，`CodeBrowserColumnsTests`）。
struct CodeBrowserColumns<ListContent: View, DetailContent: View>: View {
    let frames: CodeBrowserLayout
    let size: CGSize
    @ViewBuilder let list: () -> ListContent
    @ViewBuilder let detail: () -> DetailContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            list()
                .frame(width: frames.listWidth, height: size.height)
                .offset(x: frames.listX)
                .allowsHitTesting(frames.showsList)
                .accessibilityHidden(!frames.showsList)
            // 列表一直滚到屏幕底边（Home 指示条下面），分隔线跟着画到底，不停在安全区上沿（2026-11-29 用户报）。
            Rectangle().fill(M.divider)
                .frame(width: 1)
                .frame(maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: .bottom)
                .offset(x: frames.dividerX)
            detail()
                .frame(width: frames.detailWidth, height: size.height)
                .offset(x: frames.detailX)
                .allowsHitTesting(frames.showsDetail)
                .accessibilityHidden(!frames.showsDetail)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // 收起的列表停在左边紧挨着：只裁左右（分屏时别画进旁边那一格），上下不裁（列表、分隔线画到 Home 指示条下面）。
        .clipShape(HorizontalClip())
    }
}

nonisolated private struct HorizontalClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 10_000, width: rect.width, height: rect.height + 20_000))
    }
}
