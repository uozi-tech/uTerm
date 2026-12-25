import Foundation
import Observation

/// Code 标签页里跑着一个会话的那个终端：SSH 窗口里是 `PaneModel`，本机终端窗口里是 `LocalShellPane`。
/// 它是真的终端会话（登记进注册表、写保持进程的归属），只是不单独占一个标签页，挂在 Code 标签页的右边。
///
/// 只要这几样，不碰终端引擎与界面：`CodeTabModel` 因此不沾 AppKit / UIKit，两端以后可以共用一份（iOS 的终端换成它自己的实现）。
@MainActor
protocol CodeTabTerminal: CodeTabTerminalActivity {
    var id: UUID { get }
    /// 连上、行编辑器起来之后打进这条命令（继续 / 新开会话）。不包子 shell。
    func runCodeCommand(_ command: String)
    /// 结束这个终端（关 shell、注销）。
    func dispose()
    /// 那条命令起止标记的编号（存进保持进程的布局，重启后据此认出程序退出）。没有为 nil。
    var codeCommandMarker: String? { get }
    /// 程序经 OSC 7501 报的状态里最需要人处理的那条（工作中、等确认、空闲……），含空闲：取 `TerminalSession.programReport`，
    /// 不是终端标签用的 `programStatus`（空闲时为 nil，侧栏会把停在输入框的会话当成没报过）。没报过为 nil。
    /// 界面在每一行自己的视图里读它：状态变了只重画那一行。
    var codeProgramStatus: ProgramStatusRecord? { get }
    /// App 重启后接回：命令照「还在跑」接上，再判一次程序在 App 不在时是不是已经退出了（规则见
    /// `TerminalSession.restoreCodeCommand`）。
    func restoreCodeCommand(marker: String?, startedAt: Date)
}

extension CodeTabTerminal {
    var codeCommandMarker: String? { nil }
    var codeProgramStatus: ProgramStatusRecord? { nil }
    func restoreCodeCommand(marker: String?, startedAt: Date) {}
}

/// 一个 Code 标签页：左边这台主机上编码工具的历史会话，右边看选中那份记录，或者就在右边接着聊（一个跑着继续命令的终端）。
///
/// 被「继续」过的会话各自留着自己的终端（`runs`）：点侧栏里别的会话不打断正在跑的，点回去就回到它的终端。
/// 终端里的程序退出（用户退出了 Claude）：有对话记录可看的，结束那个终端，回到只读记录（重新读到最新）；没有的（新开了
/// 没说话就退出、记录没写出来或者是空的），终端留着（最后的画面），右边顶上一条「会话已结束」，由用户「重新开始」或「关闭」。
/// App 重启后整个标签页按保持进程里存的布局开回来（`record` 存、`restore` 接回），里面的会话回到它里面。
@MainActor
@Observable
final class CodeTabModel {
    /// 一个在这个标签页里跑着的会话。
    struct Run: Identifiable {
        let terminal: any CodeTabTerminal
        var id: UUID { terminal.id }
        let tool: AgentHistoryTool
        /// 在哪个目录里起的。
        let directory: String
        let startedAt: Date
        /// 对应的记录文件。「＋」新开的会话一开始没有（记录还没写出来或还没列到），对上之后填上（`matchNewSessions`）。
        var path: String?
        /// 起的时候列表里已经有的记录：新会话对记录时不考虑它们。重启后接回的新会话不知道（不存记录的路径），为空。
        let knownPaths: Set<String>
        /// 起的时候那份记录的标题（继续的会话）；新会话为 nil。镜像着另一台 Mac 的会话是那台 Mac 侧栏上的名字，跟着它改。
        var title: String?
        /// 右边现在看的是它的记录（「终端 / 记录」切到「记录」）。
        var showsTranscript = false
        /// 对应的是哪份记录（工具 + 会话 ID，同置顶的认法）：和 `path` 一起填上，存进布局的就是它。重启后接回的会话
        /// 先只有它，列表读出来之后再找回 `path`（`resolveRestoredRuns`）；找到之前不当新会话去对别的记录。
        var key: AgentHistoryPinKey?
        /// 起它时打的命令（「重新开始」照原样再打一次）。重启后接回的没有（按记录现算，见 `restart`）。
        var command: String?
        /// 是「继续」一份记录起的（不是「＋」新会话）。「重新开始」据此再继续同一份，还是在同一个目录里新开一个。
        var resumesRecord: Bool
        /// 程序已经退出、终端留着给人看（没有对话记录可显示）的时刻。还在跑为 nil。
        var endedAt: Date?
        /// 镜像着另一台 Mac 的 Code 标签页里的会话（`CodeTabModel+Mirror`）：起止、对上的记录、标题都照那台 Mac 报的，
        /// 这里不去认记录、不看程序退出；结束、重新开始请那台 Mac 做。
        var isMirrored = false
        /// 新会话起的时候就定好的会话 ID（Claude Code 的 `--session-id`，`AgentHistoryModel.newSessionLaunch`）：
        /// 对记录时按它认，不靠「同一个目录只有一个在等」去猜。收不了这个参数的工具、继续的会话、重启后接回的为 nil。
        /// 起的时候没定、事后从主机上在跑的进程认出来的也记在这里（`adoptLiveSessions`）。
        var presetSessionID: String?

        init(terminal: any CodeTabTerminal, tool: AgentHistoryTool, directory: String, startedAt: Date, path: String?,
             knownPaths: Set<String>, title: String?, showsTranscript: Bool = false, key: AgentHistoryPinKey? = nil,
             command: String? = nil, resumesRecord: Bool? = nil, presetSessionID: String? = nil) {
            self.presetSessionID = presetSessionID?.lowercased()
            self.command = command
            self.resumesRecord = resumesRecord ?? (title != nil)
            self.terminal = terminal
            self.tool = tool
            self.directory = directory
            self.startedAt = startedAt
            self.path = path
            self.knownPaths = knownPaths
            self.title = title
            self.showsTranscript = showsTranscript
            self.key = key
        }

        /// 还没对上任何记录的新会话（接回后等着找回记录的不算；镜像的由那台 Mac 去对）。
        var isUnmatched: Bool { path == nil && key == nil && !isMirrored }
        /// 程序已经退出（留着最后的画面）。
        var isEnded: Bool { endedAt != nil }
        /// 侧栏那一行上的状态（规则见 `CodeRunStatus`）。读终端的程序状态：在显示它的那一小块视图里读，变了只重画那一行。
        var status: CodeRunStatus { .of(isEnded: isEnded, report: terminal.codeProgramStatus) }
    }

    /// 右边显示什么。
    enum Detail: Equatable {
        /// 什么都没选：「新会话」起始页（选目录、选工具、开始）。侧栏顶上的「＋」也回到这里。
        case empty
        /// 选中那份记录的只读对话。
        case transcript
        /// 一个跑着的会话的终端。
        case terminal(UUID)
        /// 一个 bot（本机 Code 标签页侧栏顶上那一组，`CodeTabBots`）：聊天、计划卡片，终端可在右侧打开。
        case bot(UUID)
        /// 一个经 `agentd` 跑的会话（`CodeTabModel+Chat`），没有终端。
        case chat(UUID)
    }

    /// 主机名（标签页标题用）。
    let hostName: String
    /// 「新会话」开在哪：打开这个标签页时那个终端的当前目录，起始页上选了别的就是选的那个（随布局存着，重启后还在）。
    /// 不知道为 nil：起始页里选一个就能开。
    var newSessionDirectory: String?
    /// 起始页「选择文件夹…」怎么选：本机用系统的文件夹面板，SSH 主机输入路径。
    let directoryChooser: CodeTabDirectoryChooser
    /// 本机终端最近待过的目录（起始页的候选，接在记录的项目目录后面）。SSH 主机没有。
    @ObservationIgnored var recentDirectories: @MainActor () -> [String]
    private(set) var connection: AgentHistoryConnection?
    private(set) var runs: [Run] = [] {
        didSet { syncActiveRunPaths() }
    }
    /// 选中的是一个还没对上记录的新会话（它在列表里没有行）。选中有记录的会话走 `AgentHistoryModel.selectedFile`。
    private(set) var selectedRunID: UUID?
    /// 选中的 bot（只有本机的 Code 标签页有 bot）。选了别的会话、点了「＋」就清掉。
    private(set) var selectedBotID: UUID?
    /// 选中的会话（经 `agentd` 跑的，`CodeTabModel+Chat`）。和 `selectedBotID` 一样，选了别的就清掉。
    var selectedChatID: UUID?
    /// 正在核对能不能续接的会话：核对要一会儿，这期间再点不重复开。
    @ObservationIgnored var preparingChats: Set<AgentSessionWriters.Key> = []
    /// 怎么经 `agentd` 跑会话；nil = 这个标签页不支持（SSH 主机、镜像别的 Mac），在终端里跑。
    @ObservationIgnored var chatHost: CodeTabChatHost?
    @ObservationIgnored var isOfferingInstall = false
    /// 要弹给用户看的一句话（会话正被另一边占着）。
    var notice: String?
    /// 这个标签页带 bot（本机的 Code 标签页）：起始页与「≡」菜单里有「新建 bot…」。
    var allowsBots = false
    /// 正在新建 / 编辑的 bot（标签页里的编辑面板开着）。新建时它还不在列表里。
    var botEditor: BotProfile?
    /// bot 用过的会话 ID：它们派出的任务在 bot 下面，不在项目里出（视图从 `CodeTabBots` 同步过来）。
    var botSessionIDs: Set<String> = []

    /// 「新建 bot…」：开编辑面板，目录默认是新会话的目录。
    func newBot() {
        let directory = newSessionDirectory ?? ""
        botEditor = BotProfile(name: "", directory: directory)
    }
    /// 要列表定位到哪个目录（标签页右键「历史会话…」）。
    private(set) var reveal: AgentHistoryReveal?
    /// 拖过的列表宽度。
    var sidebarWidth = CodeTabModel.defaultSidebarWidth
    /// 用户在宽窗口里收起了侧栏。
    var sidebarHidden = false
    /// 窄的时候侧栏点开了：占满整个标签页，右边先让开（选了会话就收回去）。只在窄的时候有意义。
    var sidebarOverlayShown = false

    /// 列表默认宽度（独立历史窗口是 300）。
    nonisolated static let defaultSidebarWidth = 280.0
    /// 多久看一次各个终端的状态（`codeCommandHasEnded`）。Mac 上命令的起止标记（`TerminalTrackedRun`）不参与观察、
    /// 连接状态的回调又被宿主占着，所以轮询；只在有会话在跑时转。
    nonisolated static let checkInterval: Duration = .seconds(1)
    /// 有会话在跑时，隔多久安静地重列一次（不闪「正在读取」）：有新会话还没对上记录时重列全部，都对上了只重列它们所在的
    /// 项目（标题跟着 Claude Code 后来起的名字走）。
    nonisolated static let refreshInterval: Duration = .seconds(10)

    /// 看终端、重列的间隔（测试换成短的）。
    struct Timing {
        var check: Duration
        var refresh: Duration
        static let standard = Timing(check: CodeTabModel.checkInterval, refresh: CodeTabModel.refreshInterval)
    }
    @ObservationIgnored var timing = Timing.standard

    /// 重启前右边看的是什么：列表还没列出来，先记着，列出来之后还原（`applyRestoredState`）；用户先点了别的就作废。
    private enum RestoredSelection: Equatable {
        case run(UUID)
        case record(AgentHistoryPinKey)
    }
    private var restoredSelection: RestoredSelection?

    /// 宿主建一个终端，开在 `directory`，返回它（已经登记、开始连接）。宿主没了为 nil。
    @ObservationIgnored private var makeTerminal: @MainActor (_ directory: String) -> (any CodeTabTerminal)?
    @ObservationIgnored private var revealGeneration = 0
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false
    /// 这个标签页显示的是另一台 Mac 上的 Code 标签页（Mac 控制 Mac 的窗口，`CodeTabModel+Mirror`）：继续、新开、重新开始、
    /// 结束都请那台 Mac 做，里面的会话是镜像过来的。nil = 本机或 SSH 主机上的普通 Code 标签页。
    let remote: CodeTabRemote?

    init(hostName: String, directory: String?, directoryChooser: CodeTabDirectoryChooser = .typedPath,
         recentDirectories: @escaping @MainActor () -> [String] = { [] }, remote: CodeTabRemote? = nil,
         makeTerminal: @escaping @MainActor (_ directory: String) -> (any CodeTabTerminal)?) {
        self.remote = remote
        self.hostName = hostName
        newSessionDirectory = directory
        self.directoryChooser = directoryChooser
        self.recentDirectories = recentDirectories
        self.makeTerminal = makeTerminal
    }

    var history: AgentHistoryModel? { connection?.history }

    /// 标签页换了窗口（拖到别的窗口）：之后新开的会话由新窗口建。
    func rebind(makeTerminal: @escaping @MainActor (_ directory: String) -> (any CodeTabTerminal)?) {
        self.makeTerminal = makeTerminal
    }

    // MARK: 连接

    /// 建文件通道、列会话。只建一次；失败后再调就是重试（`AgentHistoryConnection.open`）。
    func open(_ make: () -> AgentHistoryConnection) async {
        guard !isClosed else { return }
        if connection == nil { connection = make() }
        syncChatListing()
        await connection?.open()
        syncActiveRunPaths()
        applyRestoredState()
    }

    /// 测试、画廊直接放一份接好假数据的连接。
    func install(_ connection: AgentHistoryConnection) {
        self.connection = connection
        syncActiveRunPaths()
        syncChatListing()
    }

    /// 把已对上记录的跑着的会话路径同步给历史模型，超分页窗口时按真实活跃时间保底留在列表里。
    private func syncActiveRunPaths() {
        let paths = activeRecordPaths
        if history?.activeRunPaths != paths {
            history?.activeRunPaths = paths
        }
    }

    /// 关标签页：里面的终端一起结束，文件通道放掉。
    func close() {
        isClosed = true
        chatHost?.ssh?.stop(for: self)
        remote?.dropPendingFocus()
        watcher?.cancel()
        watcher = nil
        for run in runs { run.terminal.dispose() }
        runs = []
        selectedChatID = nil
        selectedRunID = nil
        restoredSelection = nil
        connection?.close()
    }

    /// 标签页里的终端（关标签页 / 关窗口时问前台程序、退出 App 时一起断开），含已结束、留着画面的。
    var terminals: [any CodeTabTerminal] { runs.map(\.terminal) }

    /// 还在跑的会话个数（标签上、收起的侧栏上的数字）。已结束、留着画面的不算。
    var runningCount: Int { runs.reduce(0) { $0 + ($1.isEnded ? 0 : 1) } }

    // MARK: 右边显示什么

    var detail: Detail {
        if let selectedChatID, chats.contains(where: { $0.id == selectedChatID }) { return .chat(selectedChatID) }
        if let selectedBotID { return .bot(selectedBotID) }
        if let selectedRunID, let run = runs.first(where: { $0.id == selectedRunID }) {
            let showsRecord = run.showsTranscript && run.path != nil && history?.selectedFile?.path == run.path
            return showsRecord ? .transcript : .terminal(run.id)
        }
        guard let path = history?.selectedFile?.path else { return .empty }
        if let run = runs.first(where: { $0.path == path }), !run.showsTranscript { return .terminal(run.id) }
        return .transcript
    }

    /// 右边那个会话对应的跑着的终端（看终端或者切到了记录都算）。
    var displayedRun: Run? {
        if selectedBotID != nil || selectedChatID != nil { return nil }
        if let selectedRunID { return runs.first { $0.id == selectedRunID } }
        guard let path = history?.selectedFile?.path else { return nil }
        return runs.first { $0.path == path }
    }

    /// 右边此刻是哪个会话（跑着的会话、bot；看着它的记录也算）。终端旁边开着的文件格按它显示：
    /// 只放这个会话开的，别的会话开的收起来（`TerminalFilePaneOwners`）。
    var displayedSessionID: UUID? { selectedBotID ?? selectedChatID ?? displayedRun?.id }

    /// 这个会话还在标签页里。
    func hasRun(_ id: UUID) -> Bool { runs.contains { $0.id == id } || chats.contains { $0.id == id } }

    /// ⌘W 在这个标签页上做什么。
    enum CloseShortcut: Equatable {
        /// 结束右边那个会话（「结束会话」，宿主先问前台程序；已结束、留着画面的同「关闭」）。标签页留着。
        case endSession(UUID)
        /// 照旧关整个标签页。
        case closeTab
    }

    /// ⌘W（同 Claude Code Desktop 的「关闭会话」）：右边显示着这个标签页里的会话（它的终端，或者还在跑时切到的它的记录）
    /// 就结束那个会话；经 `agentd` 跑的不随标签页结束，照旧关标签页；起始页、看的是没在这里跑的会话的记录时关标签页。两种宿主都按它分派（`TerminalCloseGuard.endDisplayedSession`）。
    var closeShortcut: CloseShortcut {
        displayedRun.map { .endSession($0.id) } ?? .closeTab
    }

    /// 右边正显示的终端（标题栏、状态栏、注册表的前台会话跟着它）。看记录时为 nil。
    var displayedTerminal: (any CodeTabTerminal)? {
        guard case .terminal(let id) = detail else { return nil }
        return runs.first { $0.id == id }?.terminal
    }

    func run(for path: String) -> Run? { runs.first { $0.path == path } }

    // MARK: 选择

    /// 点了侧栏里一个跑着的会话（它那份记录的那一行，或者顶上列表里没有行的那几个，见 `unlistedRuns`）：回到它的终端。
    /// 主会话（列表行上那一条）选中那份记录（右边是它的终端）；没有记录行或与别的终端共享同一记录的副会话单独选中。
    func selectRun(_ id: UUID) {
        guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
        restoredSelection = nil
        selectedBotID = nil
        selectedChatID = nil
        runs[index].showsTranscript = false
        if let file = history?.file(at: runs[index].path), isPrimaryRun(id, forPath: file.path) {
            selectedRunID = nil
            history?.select(file)
        } else {
            // 先清掉列表的选中：之后点回原来那一行也算一次换选中。
            history?.select(nil)
            selectedRunID = id
        }
    }

    /// 同一条记录偶尔有两个终端在跑（例如另一个终端里 `/resume` 进了同一会话）：`AgentHistoryRunPlacement` 把排在前面的那条
    /// 放在列表行上，后一条放在组顶。只有主会话用列表选中表达，副会话保留 `selectedRunID`，点哪条就进哪条终端。
    private func isPrimaryRun(_ id: UUID, forPath path: String) -> Bool {
        runs.first(where: { $0.path == path })?.id == id
    }

    /// 侧栏顶上「bot」那一组里点了一个：右边换成它的聊天。列表的选中清掉（之后点回原来那一行也算一次换选中），
    /// 跑着的会话不受影响。窄的时候盖着的侧栏收回去。
    func selectBot(_ id: UUID) {
        restoredSelection = nil
        selectedRunID = nil
        history?.select(nil)
        selectedChatID = nil
        selectedBotID = id
        sidebarOverlayShown = false
    }

    /// bot 被删了：正看着它就回到起始页。
    func botRemoved(_ id: UUID) {
        if selectedBotID == id { selectedBotID = nil }
    }

    /// 列表的选中变了（用户点了列表里的一行）：不再看那个没对上记录的新会话。
    func historySelectionChanged() {
        guard let selectedPath = history?.selectedFile?.path else { return }
        // 共享同一记录的副会话切到「查看记录」时也会选中那份记录，保留 `selectedRunID` 以维持 `.transcript`。
        if let selectedRunID,
           let run = runs.first(where: { $0.id == selectedRunID }),
           run.showsTranscript, run.path == selectedPath {
            selectedBotID = nil
            selectedChatID = nil
            restoredSelection = nil
            return
        }
        selectedRunID = nil
        selectedBotID = nil
        selectedChatID = nil
        restoredSelection = nil
    }

    /// 这个跑着的会话现在能不能切到看记录（侧栏右键菜单里出不出「查看记录」）：对上了记录、列表里列到了它。
    /// 没列到的选不中记录，切过去右边什么都换不了。规则同 iOS 的 `ClaudeHistoryTab.canShowRecord`。
    func canShowRecord(_ run: Run) -> Bool {
        history?.file(at: run.path) != nil
    }

    /// 侧栏那一行右键「查看记录」：选中它那份记录（`selectRun`）、右边看记录（不打断它）。看不了记录的（`canShowRecord`）
    /// 同点一下那一行。
    func showRecord(of id: UUID) {
        selectRun(id)
        guard let index = runs.firstIndex(where: { $0.id == id }), canShowRecord(runs[index]) else { return }
        runs[index].showsTranscript = true
        if selectedRunID == id, let file = history?.file(at: runs[index].path) {
            history?.select(file)
        }
    }

    func requestReveal(directory: String?) {
        guard let directory else { return }
        revealGeneration += 1
        reveal = AgentHistoryReveal(directory: directory, generation: revealGeneration)
    }

    // MARK: 继续 / 新开

    /// 「继续这个会话」：已经在这个标签页里跑着就回到它的终端，否则在右边起一个终端跑继续的命令。
    @discardableResult
    func resume(_ file: AgentHistorySessionFile) -> Run? {
        guard let history, !isHeldByChat(AgentHistoryPinKey(file)) else { return nil }
        if offersInstall(for: file.tool, then: { [weak self] in self?.resume(file) }) { return nil }
        restoredSelection = nil
        // 不用起终端的：打开它的记录，在下面的输入框里直接说。
        if canChat(with: file.tool), run(for: file.path) == nil {
            history.select(file)
            return nil
        }
        return resumeInTerminal(file)
    }

    /// 在终端里继续：这台 Mac 上没有执行程序时、Antigravity、SSH 主机，和手机请 Mac 继续（它要接着看那个终端）。
    private func resumeInTerminal(_ file: AgentHistorySessionFile) -> Run? {
        guard let history, !isHeldByChat(AgentHistoryPinKey(file)) else { return nil }
        restoredSelection = nil
        if let index = runs.firstIndex(where: { $0.path == file.path }) {
            runs[index].showsTranscript = false
            selectedRunID = nil
            selectedBotID = nil
            selectedChatID = nil
            history.select(file)
            return runs[index]
        }
        guard let plan = history.resumeCommand(for: file) else { return nil }
        if remote != nil {
            resumeOnRemote(file, command: plan.command, directory: plan.directory)
            return nil
        }
        let title = AgentHistoryText.sessionTitle(file, metadata: history.metadata[file.path])
        guard let run = start(plan.command, tool: file.tool, directory: plan.directory, path: file.path, title: title,
                              key: AgentHistoryPinKey(file), resumesRecord: true) else {
            return nil
        }
        selectedRunID = nil
        history.select(file)
        return run
    }

    /// 接管这台 Mac 的设备点了「继续」（远控 64 号消息，`resume`）：列表里有这份记录就同 `resume(_:)`（已经在这里跑着就
    /// 回到它）。设备上看得到、Mac 的列表还没列到的（刚写出来、还没重列）照样起：按工具与会话 ID 现算继续的命令，开在设备给的
    /// `directory`，记下路径与会话 ID，列表列到它之后就是它那一行（同重启后接回的会话）。没有会话 ID、目录，或这台 Mac 上
    /// 这种工具不在终端里继续时为 nil。
    @discardableResult
    func resume(path: String?, tool: AgentHistoryTool, sessionID: String?, directory: String?) -> Run? {
        guard let history else { return nil }
        let key = sessionID.map { AgentHistoryPinKey(tool: tool, sessionID: $0) }
        if let listed = history.file(at: path) ?? history.file(for: key) { return resumeInTerminal(listed) }
        if let running = runs.first(where: { run in
            (path != nil && run.path == path) || (key != nil && run.key == key)
        }) {
            selectRun(running.id)
            return runs.first { $0.id == running.id }
        }
        guard let key, let directory, !isHeldByChat(key),
              let command = history.source(for: tool)?.resumeCommand(sessionID: key.sessionID, directory: directory),
              let run = start(command, tool: tool, directory: directory, path: path, title: nil, key: key,
                              resumesRecord: true) else {
            return nil
        }
        restoredSelection = nil
        history.select(nil)
        selectedRunID = run.id
        return run
    }

    /// 等宿主给这个标签页接好文件通道、头一趟列表列完（`open` 由宿主的视图出现时调；设备在 Mac 上新开的 Code 标签页要等它）。
    /// 到点了列表还在列也返回（`resume(path:tool:sessionID:directory:)` 认得出还没列到的记录）；到点了还没接上为 nil。
    func waitForHistory(timeout: Duration, poll: Duration = .milliseconds(50)) async -> AgentHistoryModel? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline, !isClosed {
            if let history, history.phase != .loading { return history }
            try? await Task.sleep(for: poll)
        }
        return isClosed ? nil : history
    }

    /// 侧栏顶上的「＋」：不直接起，右边换成起始页（清掉列表的选中；窄的时候盖着的侧栏收回去）。正跑着的会话不受影响。
    func showNewSessionPage() {
        restoredSelection = nil
        selectedRunID = nil
        selectedBotID = nil
        selectedChatID = nil
        history?.select(nil)
        sidebarOverlayShown = false
    }

    /// 起始页上选了一个目录：之后新开的会话都开在这里（写回 `newSessionDirectory`）。
    func chooseNewSessionDirectory(_ directory: String) {
        newSessionDirectory = ClaudeProjectPath.normalized(directory) ?? directory
    }

    /// 起始页目录菜单里的候选（见 `AgentHistoryNewSessionPlaces.candidates`）：现算，不存。
    var newSessionDirectoryChoices: [String] {
        AgentHistoryNewSessionPlaces.candidates(current: newSessionDirectory, files: history?.files ?? [],
                                                metadata: history?.metadata ?? [:], recent: recentDirectories(),
                                                home: connection?.homeDirectory)
    }

    /// 起始页「开始」：在选的目录里起选的工具。这台主机上这种工具在这个目录里新开不了时为 nil。
    @discardableResult
    func startNewSession(tool: AgentHistoryTool, in directory: String) -> Run? {
        if offersInstall(for: tool, then: { [weak self] in self?.startNewSession(tool: tool, in: directory) }) { return nil }
        if canChat(with: tool) {
            startChat(tool: tool, in: directory)
            return nil
        }
        guard let launch = history?.newSessionLaunch(tool: tool, directory: directory) else { return nil }
        chooseNewSessionDirectory(directory)
        return startNewSession(tool: tool, command: launch.command, directory: directory, presetSessionID: launch.sessionID)
    }

    /// 新会话：在右边起一个终端跑新会话的命令。它在列表里还没有行，单独选中，等对上记录（`matchNewSessions`）。
    /// `presetSessionID`：命令里已经定好的会话 ID（见 `Run.presetSessionID`）。
    @discardableResult
    func startNewSession(tool: AgentHistoryTool, command: String, directory: String,
                         presetSessionID: String? = nil) -> Run? {
        if remote != nil {
            startOnRemote(tool: tool, command: command, directory: directory)
            return nil
        }
        guard let run = start(command, tool: tool, directory: directory, path: nil, title: nil, key: nil,
                              resumesRecord: false, presetSessionID: presetSessionID) else { return nil }
        restoredSelection = nil
        history?.select(nil)
        selectedRunID = run.id
        return run
    }

    private func start(_ command: String, tool: AgentHistoryTool, directory: String, path: String?,
                       title: String?, key: AgentHistoryPinKey?, resumesRecord: Bool,
                       presetSessionID: String? = nil) -> Run? {
        guard !isClosed, let terminal = makeTerminal(directory) else { return nil }
        selectedBotID = nil
        selectedChatID = nil
        terminal.runCodeCommand(command)
        let run = Run(terminal: terminal, tool: tool, directory: directory, startedAt: Date(), path: path,
                      knownPaths: Set(history?.files.map(\.path) ?? []), title: title, key: key, command: command,
                      resumesRecord: resumesRecord, presetSessionID: presetSessionID)
        runs.append(run)
        startWatching()
        return run
    }

    // MARK: 重启后接回

    /// App 重启后把记下来的会话放回这个标签页。终端由宿主按会话 id 接回了保持进程（`terminals`，键是
    /// `CodeRunRecord.session`），这里只认领：命令照「还在跑」接上（`CodeTabTerminal.restoreCodeCommand`），
    /// 对上了记录的先只知道工具 + 会话 ID，列表列出来之后找回记录（`resolveRestoredRuns`）；新会话照旧去对记录。
    /// 右边看的是哪一个：看终端的立刻还原；看记录的等列表列出来（`applyRestoredState`）。返回放进来的会话 id。
    @discardableResult
    func restore(_ record: CodeTabRecord, terminals: [UUID: any CodeTabTerminal]) -> [UUID] {
        guard !isClosed else { return [] }
        if let directory = record.directory { newSessionDirectory = directory }
        var adopted: [UUID] = []
        for saved in record.runs {
            guard let tool = saved.agentTool, let terminal = terminals[saved.session],
                  !runs.contains(where: { $0.id == terminal.id }) else { continue }
            terminal.restoreCodeCommand(marker: saved.marker, startedAt: saved.startedAt)
            runs.append(Run(terminal: terminal, tool: tool, directory: saved.directory, startedAt: saved.startedAt,
                            path: nil, knownPaths: [], title: nil, showsTranscript: saved.showsTranscript ?? false,
                            key: saved.key, resumesRecord: saved.key != nil,
                            presetSessionID: saved.key == nil ? saved.presetSessionID : nil))
            adopted.append(terminal.id)
        }
        if let id = record.selectedRun, runs.contains(where: { $0.id == id }) {
            restoredSelection = .run(id)
            // 先看它的终端：不等列表（终端已经接回来了）。看的是它的记录的，等列表。
            if runs.first(where: { $0.id == id })?.showsTranscript != true { selectedRunID = id }
        } else if let stored = record.selectedRecord, let key = AgentHistoryPinKey(stored: stored) {
            restoredSelection = .record(key)
        } else if record.selectedRun != nil || record.selectedRecord != nil {
            // 看着的那个会话没接回来（App 不在时结束了）：退到第一个跑着的会话。
            restoredSelection = runs.first.map { .run($0.id) }
            if let first = runs.first { selectedRunID = first.id }
        }
        if !runs.isEmpty { startWatching() }
        applyRestoredState()
        return adopted
    }

    /// 几处 Code 并成一个（重启后接回了同一台主机的几处 Code、并进已经开着的 Code 窗口）：`other` 里的会话连同记着的样子
    /// 收进来（终端不重开、不结束），`other` 里不再有会话，之后关掉它也不影响它们。右边看的还是这里原来的；这里还什么都
    /// 没看时照 `other` 的。
    func absorb(_ other: CodeTabModel) {
        guard other !== self, !isClosed else { return }
        let incoming = other.runs.filter { run in !runs.contains { $0.id == run.id } }
        let otherSelected = other.selectedRunID
        let otherRestored = other.restoredSelection
        other.runs = []
        other.selectedRunID = nil
        other.restoredSelection = nil
        runs.append(contentsOf: incoming)
        other.selectedChatID = nil
        if newSessionDirectory == nil { newSessionDirectory = other.newSessionDirectory }
        if selectedRunID == nil, restoredSelection == nil {
            restoredSelection = otherRestored
            if let otherSelected, runs.contains(where: { $0.id == otherSelected }) { selectedRunID = otherSelected }
        }
        if !runs.isEmpty { startWatching() }
        applyRestoredState()
    }

    /// 列表列出来之后：接回的会话找回记录，再还原右边看的那一个。认不出（那份记录没列出来）的退到第一个跑着的会话，
    /// 没有就空着。列表还没列出来时什么都不做，下次再来（`open` 之后、每次对新会话时）。
    func applyRestoredState() {
        guard let history, history.phase == .ready || history.phase == .empty else { return }
        resolveRestoredRuns()
        // 列表读出来之前就认出程序退出了、当时还不知道有没有记录的：找回了有对话的记录就照常收尾（要还原的选中随之改成那份记录）。
        // 镜像的归那台 Mac 收尾。
        for run in runs where run.isEnded && !run.isMirrored {
            if let path = run.path, history.metadata[path]?.isListed == true { finish(run) }
        }
        guard let wanted = restoredSelection else { return }
        restoredSelection = nil
        switch wanted {
        case .run(let id):
            guard let run = runs.first(where: { $0.id == id }) else { return selectFirstRunOrNothing() }
            if run.showsTranscript, let file = history.file(at: run.path) {
                selectedRunID = isPrimaryRun(id, forPath: file.path) ? nil : id
                history.select(file)
            } else {
                // 看终端，或者看记录但记录没找到（只能看终端）。
                selectRun(id)
            }
        case .record(let key):
            if let run = runs.first(where: { $0.key == key }), !run.showsTranscript {
                selectRun(run.id)
            } else if let file = history.file(for: key) {
                selectedRunID = nil
                history.select(file)
            } else {
                selectFirstRunOrNothing()
            }
        }
    }

    private func selectFirstRunOrNothing() {
        if let first = runs.first { selectRun(first.id) } else { selectedRunID = nil }
    }

    /// 接回的会话按工具 + 会话 ID 找回列表里的记录。找不到的（记录没列出来）留着，下次重列再找，不当新会话去对别的记录。
    func resolveRestoredRuns() {
        guard let history, runs.contains(where: { $0.path == nil && $0.key != nil }) else { return }
        let byKey = AgentHistoryPinKey.firstFiles(in: history.files)
        for index in runs.indices where runs[index].path == nil && !runs[index].isMirrored {
            guard let key = runs[index].key, let file = byKey[key] else { continue }
            runs[index].path = file.path
        }
    }

    /// 存进布局的样子（`HeldSessionLayout.codeTabs`）：跑着的会话、右边看的是哪一个。`id` 是标签页的 id。
    /// 列表还没列出来、重启前的选中还没还原时，照原样记下那份选中（马上又退出也不丢）。
    ///
    /// 已结束、留着画面的会话照样记（shell 还在保持进程里时，重启后接回、再判一次程序已经退出，又显示成已结束，
    /// 不会变成一个普通标签页）；shell 已经退出的保持进程里没有它，接回时自然丢掉。
    func record(id: UUID, host: UUID? = nil) -> CodeTabRecord {
        let saved = runs.map { run in
            CodeRunRecord(session: run.id, tool: run.tool, sessionID: run.key?.sessionID, directory: run.directory,
                          startedAt: run.startedAt, marker: run.terminal.codeCommandMarker,
                          showsTranscript: run.showsTranscript ? true : nil,
                          presetSessionID: run.key == nil ? run.presetSessionID : nil)
        }
        var record = CodeTabRecord(id: id, host: host, hostName: hostName, directory: newSessionDirectory, runs: saved)
        switch restoredSelection {
        case .run(let id):
            record.selectedRun = id
        case .record(let key):
            record.selectedRecord = key.stored
        case nil:
            if let run = displayedRun {
                record.selectedRun = run.id
            } else if let file = history?.selectedFile {
                record.selectedRecord = AgentHistoryPinKey(file).stored
            }
        }
        return record
    }

    // MARK: 挪走 / 结束

    /// 「移到新标签页」：把这个终端交给宿主开成普通标签页，从这里拿掉（不结束它）。
    func detach(_ id: UUID) -> (any CodeTabTerminal)? {
        guard let index = runs.firstIndex(where: { $0.id == id }) else { return nil }
        let run = runs.remove(at: index)
        if selectedRunID == id { selectedRunID = nil }
        // 挪走之后这里看不到它了，但它还在写那份记录。
        if let key = run.key { chatHost?.host.writers.noteTerminal(run.terminal, writing: .init(key)) }
        return run.terminal
    }

    /// 结束一个终端（手机远控「同时关闭 Mac 上的终端」）。返回 false = 没有它。
    @discardableResult
    func end(_ id: UUID) -> Bool {
        guard let run = runs.first(where: { $0.id == id }) else { return false }
        if run.isMirrored {
            remote?.end(id)
            return true
        }
        finish(run)
        return true
    }

    /// 用户点的「结束会话」（终端顶上「⋯」、侧栏那一行的右键菜单与悬停的 ×；要不要先问由宿主定，见
    /// `TerminalCloseGuard.requestEndSession`）：同程序跑完一样收尾，有记录的回到记录、没有的回到起始页。
    /// 已结束、留着画面的同「关闭」。
    func endSession(_ id: UUID) {
        guard let run = runs.first(where: { $0.id == id }) else { return }
        if run.isMirrored {
            remote?.end(id)
        } else if run.isEnded {
            dismissEnded(id)
        } else {
            finish(run)
        }
    }

    // MARK: 镜像（另一台 Mac 的 Code 标签页，规则见 `CodeTabModel+Mirror`）

    /// 放进一个镜像过来的会话（`isMirrored`）。已经有这个会话、标签页已经关了时什么都不做，返回 false。
    @discardableResult
    func insertMirrored(_ run: Run) -> Bool {
        guard !isClosed, run.isMirrored, !runs.contains(where: { $0.id == run.id }) else { return false }
        runs.append(run)
        return true
    }

    /// 拿掉一个镜像着的会话，交回它（由调用方断开接入）。不是镜像的不动。
    func removeMirrored(_ id: UUID) -> Run? {
        guard let index = runs.firstIndex(where: { $0.id == id && $0.isMirrored }) else { return nil }
        if selectedRunID == id { selectedRunID = nil }
        if case .run(id)? = restoredSelection { restoredSelection = nil }
        return runs.remove(at: index)
    }

    /// 照那台 Mac 改一个镜像着的会话。
    func updateMirrored(_ id: UUID, _ change: (inout Run) -> Void) {
        guard let index = runs.firstIndex(where: { $0.id == id && $0.isMirrored }) else { return }
        change(&runs[index])
    }

    /// 照那台 Mac 右边看着的那份记录选：列表还没列出来就等列出来再选（同重启后接回的选中）。
    func selectRecordWhenListed(_ key: AgentHistoryPinKey) {
        restoredSelection = .record(key)
        applyRestoredState()
    }

    // MARK: 看着各个终端

    private func startWatching() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            var sinceRefresh = Duration.zero
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.timing.check ?? CodeTabModel.checkInterval)
                guard let self, !Task.isCancelled, self.runs.contains(where: { !$0.isEnded && !$0.isMirrored }) else { break }
                self.checkRuns()
                sinceRefresh += self.timing.check
                if sinceRefresh >= self.timing.refresh {
                    sinceRefresh = .zero
                    if self.runs.contains(where: { $0.path == nil && !$0.isEnded }) {
                        // 有没对上记录的新会话时，如果侧栏当前没在轮询活进程（例如侧栏收起了），补刷一次 liveSessions
                        //（同时覆盖无 presetSessionID 的活进程认领与有 presetSessionID 的 `/clear` 自愈）。
                        if self.runs.contains(where: { $0.isUnmatched && !$0.isEnded }),
                           let history = self.history, !history.isPollingLiveSessions {
                            await history.refreshLiveSessions()
                        }
                        await self.refreshList()
                    } else {
                        await self.refreshRunRecords()
                    }
                }
            }
            self?.watcher = nil
        }
    }

    /// 跑完的收尾（`programExited`）；新会话试着对上记录。已结束、留着画面的不再看。
    func checkRuns() {
        for run in runs where !run.isEnded && !run.isMirrored && run.terminal.codeCommandHasEnded { programExited(run) }
        matchNewSessions()
    }

    /// 终端里的程序退出了。有对话记录可看的（列表里有它那一行）结束终端、回到记录；没有的终端留着、标成已结束，
    /// 先重列一次（新会话的记录可能刚写出来），列出来了、有对话就照样回到记录，否则一直留着，等用户「重新开始」或「关闭」。
    private func programExited(_ run: Run) {
        guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return }
        let listed = run.path.map { history?.metadata[$0]?.isListed == true } ?? false
        guard CodeRunExitPolicy.keepsTerminal(hasListedRecord: listed, ranFor: Date().timeIntervalSince(run.startedAt),
                                              quickExit: 0) else {
            finish(run)
            return
        }
        runs[index].endedAt = Date()
        // 重启后接回、列表还没读出来就结束了的：要还原的选中留在它身上（它的终端还在）。
        Task { [weak self] in
            await self?.refreshList()
            await self?.settleEnded(run.id)
        }
    }

    /// 已结束的会话重列之后再看一次：对上了有对话的记录就照常收尾、回到记录；还是没有就留着。
    private func settleEnded(_ id: UUID) async {
        guard let history, let run = runs.first(where: { $0.id == id }), run.isEnded else { return }
        guard let file = history.file(at: run.path ?? history.file(for: run.key)?.path) else { return }
        let path = file.path
        // 记录的信息按文件现在的样子读（侧栏那份可能是会话刚开始、还没对话时读的）。
        var listed = history.metadata[path]?.isListed == true
        if !listed { listed = (try? await history.source.metadata(for: file))?.isListed ?? false }
        guard listed, let current = runs.first(where: { $0.id == id }), current.isEnded else { return }
        let looking = selectedRunID == id || (history.selectedFile?.path == path)
        finish(current)
        if looking, selectedRunID == nil {
            if history.selectedFile?.path == path {
                history.jumpToLatest()
            } else {
                history.select(file)
            }
        }
    }

    /// 「会话已结束」那一条上的「重新开始」：同一种工具、同一个目录，继续的会话再继续同一份记录，新会话再新开一个。
    /// 已结束的那个终端随之结束，右边换成新的。返回新起的；起不了（宿主没了、这种工具在这里开不了）为 nil，原样留着。
    @discardableResult
    func restart(_ id: UUID) -> Run? {
        guard let old = runs.first(where: { $0.id == id }), old.isEnded, let history else { return nil }
        if old.isMirrored {
            restartOnRemote(id)
            return nil
        }
        let file = history.file(at: old.path ?? history.file(for: old.key)?.path)
        let resumes = old.resumesRecord && file != nil
        if resumes, let key = old.key, isHeldByChat(key) { return nil }
        // 起的时候定了会话 ID 的新会话：重新开始要换一个新的 ID（原样再打一次会撞上用过的那个）。
        let fresh = !resumes && (old.command == nil || old.presetSessionID != nil)
            ? history.newSessionLaunch(tool: old.tool, directory: old.directory) : nil
        let command = fresh?.command ?? old.command
            ?? (resumes ? file.flatMap { history.resumeCommand(for: $0)?.command }
                : history.newSessionCommand(tool: old.tool, directory: old.directory))
        guard let command else { return nil }
        let title = file.map { AgentHistoryText.sessionTitle($0, metadata: history.metadata[$0.path]) } ?? old.title
        let wasSelected = displayedRun?.id == id
        guard let run = start(command, tool: old.tool, directory: old.directory, path: resumes ? file?.path : nil,
                              title: resumes ? title : nil, key: resumes ? file.map { AgentHistoryPinKey($0) } : nil,
                              resumesRecord: resumes, presetSessionID: fresh?.sessionID) else { return nil }
        // 新的放在旧的位置上（侧栏顶上那一行不挪）。
        runs.removeAll { $0.id == run.id }
        if let index = runs.firstIndex(where: { $0.id == id }) { runs.insert(run, at: index) } else { runs.append(run) }
        runs.removeAll { $0.id == id }
        old.terminal.dispose()
        if wasSelected {
            restoredSelection = nil
            if resumes, let file {
                selectedRunID = nil
                if history.selectedFile?.path != file.path { history.select(file) }
            } else {
                history.select(nil)
                selectedRunID = run.id
            }
        }
        return run
    }

    /// 「会话已结束」那一条上的「关闭」：结束那个终端，右边回到起始页（侧栏里它那一行随之拿掉）。
    func dismissEnded(_ id: UUID) {
        guard let run = runs.first(where: { $0.id == id }), run.isEnded else { return }
        if run.isMirrored {
            remote?.end(id)
            return
        }
        let wasLooking = displayedRun?.id == id
        finish(run, revealsRecord: false)
        if wasLooking { history?.select(nil) }
    }

    /// 结束一个终端，从这里拿掉。`revealsRecord`：右边正看着它的话回到它的记录（读到最新）；跑完才列到的新会话，
    /// 右边没在看别的就打开那份记录。
    private func finish(_ run: Run, revealsRecord: Bool = true) {
        guard runs.contains(where: { $0.id == run.id }) else { return }
        runs.removeAll { $0.id == run.id }
        run.terminal.dispose()
        // 右边正看着它：回到它的记录，并从末尾重新读到最新。没对上记录的新会话就回到空态，等下面重列之后再对。
        if revealsRecord, let path = run.path, history?.selectedFile?.path == path { history?.jumpToLatest() }
        if selectedRunID == run.id { selectedRunID = nil }
        // 主会话结束且正看着同一记录的副会话时，副会话升格为主会话并同步到列表选中。
        if let activeID = selectedRunID,
           let active = runs.first(where: { $0.id == activeID }),
           let file = history?.file(at: active.path),
           isPrimaryRun(activeID, forPath: file.path) {
            selectedRunID = nil
            history?.select(file)
        }
        // 重启后接回、列表还没读出来就结束了的（App 不在时程序已经退出）：要还原的选中改成它的记录。
        if case .run(run.id)? = restoredSelection { restoredSelection = run.key.map { .record($0) } }
        let pending = revealsRecord && run.path == nil ? run : nil
        Task { [weak self] in
            await self?.refreshList()
            guard let self, let pending, let history = self.history else { return }
            // 跑完了才列到的新会话（或者接回后还没找回记录的）：右边没在看别的就打开那份记录。
            let path: String?
            if let key = pending.key {
                path = history.file(for: key)?.path
            } else {
                path = Self.match([pending], files: history.files, metadata: history.metadata,
                                  claimed: Set(self.runs.compactMap(\.path)))[pending.id]
            }
            if history.selectedFile == nil, self.selectedRunID == nil, let file = history.file(at: path) {
                history.select(file)
            }
        }
    }

    /// 安静地重列（不闪「正在读取」），列完对一次新会话。
    func refreshList() async {
        guard let history, !isClosed else { return }
        await history.reload(showsLoading: false)
        matchNewSessions()
    }

    /// 跑着的会话的记录重读一遍（只重列它们所在的项目）：Claude Code 一直在写，标题、时间跟着它。
    func refreshRunRecords() async {
        guard let history, !isClosed else { return }
        await history.refreshProjects(containing: Set(runs.filter { !$0.isEnded }.compactMap(\.path)))
    }

    /// 把还没对上记录的新会话对上列表里的真实记录（统一走 `CodeRunSessionMatcher`，含活进程认领、`/clear` 自愈、
    /// preset 精确认领与目录时间窗兜底）。对上了：侧栏顶上那一行「新会话」拿掉，列表里那份记录平常的那一行标成在跑；
    /// 右边正看着它的继续看它的终端（改由列表选中那份记录）。
    func matchNewSessions() {
        applyRestoredState()
        followContinuations()
        guard let history, runs.contains(where: \.isUnmatched) else { return }
        let unmatched = runs.filter(\.isUnmatched)
        let pending = unmatched.map(Self.pendingRun)
        let candidates = history.files.map { CodeRunSessionMatcher.Candidate(file: $0, metadata: history.metadata[$0.path]) }
        let claimedPaths = Set(runs.compactMap(\.path))
        let existingRuns = runs.filter { !$0.isUnmatched }.compactMap(Self.existingRun)
        var claimedSessionIDs = Set(existingRuns.map(\.sessionID))
        for path in claimedPaths {
            claimedSessionIDs.insert(((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased())
        }
        let outcome = CodeRunSessionMatcher.reconcile(
            pending: pending,
            candidates: candidates,
            live: history.liveSessions,
            claimedPaths: claimedPaths,
            claimedSessionIDs: claimedSessionIDs,
            existingRuns: existingRuns,
            matchSlack: 60,
            ambiguousPolicy: .skipAmbiguous)
        for (id, adoptedID) in outcome.adoptedSessionIDs {
            guard let index = runs.firstIndex(where: { $0.id == id }) else { continue }
            runs[index].presetSessionID = adoptedID
        }
        for (id, path) in outcome.matchedPaths {
            guard let index = runs.firstIndex(where: { $0.id == id }) else { continue }
            runs[index].path = path
            let file = history.file(at: path)
            runs[index].key = file.map { AgentHistoryPinKey($0) }
            if selectedRunID == id, let file, isPrimaryRun(id, forPath: file.path) {
                selectedRunID = nil
                history.select(file)
            }
        }
    }

    /// 没定会话 ID 的新会话（这个功能之前开的、收不了 `--session-id` 的情形）从主机上在跑的进程认出自己的会话 ID，
    /// 记成 `presetSessionID`，之后照定了 ID 的去对记录（规则见 `CodeRunSessionMatcher.adopt`）。
    func adoptLiveSessions(_ live: [AgentLiveSession]) {
        let pending = runs.filter { $0.isUnmatched && $0.presetSessionID == nil && !$0.isEnded }
        guard !pending.isEmpty, !live.isEmpty else { return }
        let existingRuns = runs.filter { !$0.isUnmatched }.compactMap(Self.existingRun)
        var claimed = Set(runs.compactMap { $0.presetSessionID ?? $0.key?.sessionID.lowercased() })
        for path in runs.compactMap(\.path) {
            claimed.insert(((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased())
        }
        for (id, sessionID) in CodeRunSessionMatcher.adopt(pending: pending.map(Self.pendingRun), live: live,
                                                           claimedSessionIDs: claimed, existingRuns: existingRuns) {
            guard let index = runs.firstIndex(where: { $0.id == id }) else { continue }
            runs[index].presetSessionID = sessionID
        }
    }

    nonisolated static let adoptWindow: ClosedRange<TimeInterval> = CodeRunSessionMatcher.adoptWindow

    static func adopt(_ pending: [Run], live: [AgentLiveSession], claimed: Set<String>) -> [UUID: String] {
        CodeRunSessionMatcher.adopt(pending: pending.map(pendingRun), live: live, claimedSessionIDs: claimed)
    }

    private static func existingRun(_ run: Run) -> CodeRunSessionMatcher.ExistingRun? {
        let sessionID = run.key?.sessionID ?? run.presetSessionID ?? run.path.map {
            (($0 as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return CodeRunSessionMatcher.ExistingRun(
            tool: run.tool,
            directory: run.directory,
            startedAt: run.startedAt,
            sessionID: sessionID,
            isRunning: !run.isEnded)
    }

    /// Claude Code 上下文满了接着往下聊时另起一份新记录（旧的末尾记着接到了哪一份）：跑着的会话跟到最新那一份上，
    /// 侧栏上「运行中」那一行、右边看着的记录、存进布局的都跟过去。镜像的由那台 Mac 去跟。
    func followContinuations() {
        guard let history else { return }
        for index in runs.indices where !runs[index].isMirrored {
            guard let path = runs[index].path, let old = history.file(at: path), let next = history.latestPart(of: old),
                  !runs.contains(where: { $0.path == next.path }) else { continue }
            runs[index].path = next.path
            runs[index].key = AgentHistoryPinKey(next)
            if history.selectedFile?.path == path { history.select(next) }
        }
    }

    /// 新会话对哪份记录（规则见 `CodeRunSessionMatcher`）。
    static func match(_ pending: [Run], files: [AgentHistorySessionFile],
                      metadata: [String: AgentHistorySessionMetadata], claimed: Set<String>) -> [UUID: String] {
        let candidates = files.map { CodeRunSessionMatcher.Candidate(file: $0, metadata: metadata[$0.path]) }
        return CodeRunSessionMatcher.reconcile(
            pending: pending.map(pendingRun),
            candidates: candidates,
            claimedPaths: claimed,
            matchSlack: 60,
            ambiguousPolicy: .skipAmbiguous).matchedPaths
    }

    private static func pendingRun(_ run: Run) -> CodeRunSessionMatcher.PendingRun {
        CodeRunSessionMatcher.PendingRun(
            id: run.id,
            tool: run.tool,
            directory: run.directory,
            startedAt: run.startedAt,
            isRunning: !run.isEnded,
            knownPaths: run.knownPaths,
            presetSessionID: run.presetSessionID)
    }

    /// 列表里没有行的会话：还没对上记录的新会话，或者对上了但那份记录列表里还没列出来（还没重列、被「显示」筛掉了、
    /// 还没翻到）。侧栏把它们放在最顶上，一个都不丢；列表里有行的在那一行上（置顶或它那一组），不在这里、也不重复。
    /// `shown`：列表里显示着的记录。规则见 `AgentHistoryRunPlacement`（侧栏画的时候用的同一个）。
    func unlistedRuns(shown: Set<String>) -> [Run] {
        AgentHistoryRunPlacement(runs: runs, path: \.path, listed: shown).top
    }

    /// 一个跑着的会话叫什么：对上了记录、读到了信息的用记录的标题（Claude Code 起的名字，跟着它变），继续的会话
    /// 在那之前用起的时候的标题，新会话叫「新会话」（刚对上、记录的信息还没读到时也是，不闪一下「（无标题）」）。
    /// 接回后还没找回记录的会话用会话 ID 的前 8 位（同列表里读不到标题的那一行）。
    ///
    /// 记录的信息按路径取，不经 `files`：后台重列偶尔漏掉一份记录（那一趟没列出它）时，读过的信息还在，标题不退回
    /// 「（无标题）」。
    func title(of run: Run) -> String {
        if run.isMirrored, let title = run.title { return title }
        if let path = run.path, let metadata = history?.metadata[path] {
            if let title = metadata.title { return title }
            let sessionID = run.key?.sessionID ?? history?.file(at: path)?.sessionID
                ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return String(localized: "（无标题）\(String(sessionID.prefix(8)))")
        }
        if let title = run.title { return title }
        if !run.resumesRecord { return AgentHistoryText.newSession }
        if let key = run.key { return String(localized: "（无标题）\(String(key.sessionID.prefix(8)))") }
        return AgentHistoryText.newSession
    }
}

/// Code 标签页起始页上「选择文件夹…」怎么选。
enum CodeTabDirectoryChooser {
    /// 这台 Mac：系统的文件夹面板（App 带沙盒，但这里只要路径字符串：shell 由辅助程序在沙盒外起，`cd` 进去不需要
    /// 安全书签）。
    case localFolder
    /// SSH 主机：输入一个路径，经这个标签页的文件通道核对它存在、是目录。
    case typedPath
}
