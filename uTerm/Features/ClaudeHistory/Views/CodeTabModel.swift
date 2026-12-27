import Foundation
import Observation

/// 一个 Code 窗格：左边这台主机上编码工具的历史会话，右边看选中那份记录，或者接着聊。会话经 `agentd` 跑（`CodeTabModel+Chat`），
/// 不进终端；bot 是长期留着的会话（`CodeTabBots`）。
@MainActor
@Observable
final class CodeTabModel {
    /// 右边显示什么。
    enum Detail: Equatable {
        /// 什么都没选：「新会话」起始页（选目录、选工具、开始）。侧栏顶上的「＋」也回到这里。
        case empty
        /// 选中那份记录的只读对话。
        case transcript
        /// 一个 bot（本机 Code 标签页侧栏顶上那一组，`CodeTabBots`）。
        case bot(UUID)
        /// 一个经 `agentd` 跑的会话（`CodeTabModel+Chat`）。
        case chat(UUID)
    }

    /// 主机名（标签页标题用）。
    let hostName: String
    /// 「新会话」开在哪：打开这个标签页时那个终端的当前目录，起始页上选了别的就是选的那个。
    /// 不知道为 nil：起始页里选一个就能开。
    var newSessionDirectory: String?
    /// 起始页「选择文件夹…」怎么选：本机用系统的文件夹面板，SSH 主机输入路径。
    let directoryChooser: CodeTabDirectoryChooser
    /// 本机终端最近待过的目录（起始页的候选，接在记录的项目目录后面）。SSH 主机没有。
    @ObservationIgnored var recentDirectories: @MainActor () -> [String]
    private(set) var connection: AgentHistoryConnection?
    /// 选中的 bot（只有本机的 Code 标签页有 bot）。选了别的会话、点了「＋」就清掉。
    private(set) var selectedBotID: UUID?
    /// 选中的会话（经 `agentd` 跑的，`CodeTabModel+Chat`）。和 `selectedBotID` 一样，选了别的就清掉。
    var selectedChatID: UUID?
    /// 正在核对能不能续接的会话：核对要一会儿，这期间再点不重复开。
    @ObservationIgnored var preparingChats: Set<AgentSessionWriters.Key> = []
    /// 怎么经 `agentd` 跑会话；nil = 这台主机不支持，只能看记录。
    @ObservationIgnored var chatHost: CodeTabChatHost?
    @ObservationIgnored var isOfferingInstall = false
    /// 在这台主机上打开一个普通终端（参数是目录）：会话跑不了时给用户的另一条路，不替用户打命令。nil = 开不了。
    @ObservationIgnored var openTerminal: (@MainActor (_ directory: String?) -> Void)?
    /// 要弹给用户看的一句话（会话正被另一边占着、这台主机跑不了）。
    var notice: String?
    /// 这个会话可能正在别处用着：问用户要不要继续。
    let usePrompt = AgentSessionUsePrompt()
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
    /// 右侧面板：会话总览、bot 的过程、打开的文件。
    @ObservationIgnored private(set) lazy var panel = CodePanelModel(defaults: chatHost?.defaults ?? .standard, place: chatHost?.place ?? "local")
    /// 本机 Code 标签页的 bot；别处为 nil（视图给）。
    @ObservationIgnored var bots: CodeTabBots?
    @ObservationIgnored private var revealGeneration = 0
    @ObservationIgnored private var isClosed = false

    init(hostName: String, directory: String?, directoryChooser: CodeTabDirectoryChooser = .typedPath,
         recentDirectories: @escaping @MainActor () -> [String] = { [] }) {
        self.hostName = hostName
        newSessionDirectory = directory
        self.directoryChooser = directoryChooser
        self.recentDirectories = recentDirectories
    }

    var history: AgentHistoryModel? { connection?.history }

    // MARK: 连接

    /// 建文件通道、列会话。只建一次；失败后再调就是重试（`AgentHistoryConnection.open`）。
    func open(_ make: () -> AgentHistoryConnection) async {
        guard !isClosed else { return }
        if connection == nil { connection = make() }
        syncChatListing()
        await connection?.open()
        syncActiveRunPaths()
    }

    /// 测试、画廊直接放一份接好假数据的连接。
    func install(_ connection: AgentHistoryConnection) {
        self.connection = connection
        syncActiveRunPaths()
        syncChatListing()
    }

    /// 把跑着的会话的记录路径同步给历史模型，超分页窗口时按真实活跃时间保底留在列表里。
    private func syncActiveRunPaths() {
        let paths = activeRecordPaths
        if history?.activeRunPaths != paths {
            history?.activeRunPaths = paths
        }
    }

    /// 关标签页：文件通道放掉。会话不跟着结束。
    func close() {
        isClosed = true
        usePrompt.answer(false)
        chatHost?.ssh?.stop(for: self)
        selectedChatID = nil
        connection?.close()
    }

    // MARK: 右边显示什么

    var detail: Detail {
        if let selectedChatID, chats.contains(where: { $0.id == selectedChatID }) { return .chat(selectedChatID) }
        if let selectedBotID { return .bot(selectedBotID) }
        guard history?.selectedFile != nil else { return .empty }
        return .transcript
    }

    /// 右边此刻是哪个会话。旁边开着的文件格按它显示：
    /// 只放这个会话开的，别的会话开的收起来（`TerminalFilePaneOwners`）。
    var displayedSessionID: UUID? { selectedBotID ?? selectedChatID }

    /// 这个会话还在标签页里。
    func hasSession(_ id: UUID) -> Bool { chats.contains { $0.id == id } }

    // MARK: 选择

    /// 侧栏顶上「bot」那一组里点了一个：右边换成它的聊天。列表的选中清掉（之后点回原来那一行也算一次换选中）。
    /// 窄的时候盖着的侧栏收回去。
    func selectBot(_ id: UUID) {
        history?.select(nil)
        selectedChatID = nil
        selectedBotID = id
        sidebarOverlayShown = false
    }

    /// bot 被删了：正看着它就回到起始页。
    func botRemoved(_ id: UUID) {
        if selectedBotID == id { selectedBotID = nil }
    }

    /// 列表的选中变了（用户点了列表里的一行）：右边换成那份记录。
    func historySelectionChanged() {
        guard history?.selectedFile != nil else { return }
        selectedBotID = nil
        selectedChatID = nil
    }

    func requestReveal(directory: String?) {
        guard let directory else { return }
        revealGeneration += 1
        reveal = AgentHistoryReveal(directory: directory, generation: revealGeneration)
    }

    // MARK: 继续 / 新开

    /// 「继续这个会话」：打开它的记录，在下面的输入框里直接说。主机上还没装执行程序的先问；跑不了的说明原因。
    func resume(_ file: AgentHistorySessionFile) {
        guard let history, !isHeldByChat(AgentHistoryPinKey(file)) else { return }
        if offersInstall(for: file.tool, then: { [weak self] in self?.resume(file) }) { return }
        history.select(file)
        if !canChat(with: file.tool) { notice = chatFallbackReason ?? AgentSessionText.cannotRun }
    }

    /// 侧栏顶上的「＋」：不直接起，右边换成起始页（清掉列表的选中；窄的时候盖着的侧栏收回去）。
    func showNewSessionPage() {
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

    /// 起始页「开始」：在选的目录里起选的工具。主机上还没装执行程序的先问；跑不了时起始页上写着原因。
    func startNewSession(tool: AgentHistoryTool, in directory: String) {
        if offersInstall(for: tool, then: { [weak self] in self?.startNewSession(tool: tool, in: directory) }) { return }
        startChat(tool: tool, in: directory)
    }

    /// 安静地重列（不闪「正在读取」）。
    func refreshList() async {
        guard let history, !isClosed else { return }
        await history.reload(showsLoading: false)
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
