import Foundation
import Observation

/// bot 窗格：左边 bot 和它们派出的任务，右边是选中那个的聊天。会话经 `agentd` 跑（`CodeTabModel+Chat`）；
/// 编码工具的历史记录只用来在右侧面板里看任务、子代理的记录（`connection`）。
@MainActor
@Observable
final class CodeTabModel {
    /// 右边显示什么。
    enum Detail: Equatable {
        /// 什么都没选：还没有 bot。
        case empty
        /// 一个 bot（`CodeTabBots`）。
        case bot(UUID)
        /// 一个经 `agentd` 跑的会话：bot 派出的任务在中间打开时。
        case chat(UUID)
    }

    private(set) var connection: AgentHistoryConnection?
    /// 选中的 bot。选了别的会话就清掉。
    var selectedBotID: UUID?
    /// 选中的会话（经 `agentd` 跑的，`CodeTabModel+Chat`）。和 `selectedBotID` 一样，选了别的就清掉。
    var selectedChatID: UUID?
    /// 正在核对能不能续接的会话：核对要一会儿，这期间再点不重复开。
    @ObservationIgnored var preparingChats: Set<AgentSessionWriters.Key> = []
    /// 怎么经 `agentd` 跑会话（测试、画廊里可能没有）。
    @ObservationIgnored var chatHost: CodeTabChatHost?
    /// 要弹给用户看的一句话（会话正被另一边占着）。
    var notice: String?
    /// 这个会话可能正在别处用着：问用户要不要继续。
    let usePrompt = AgentSessionUsePrompt()
    /// 正在新建 / 编辑的 bot（编辑面板开着）。新建时它还不在列表里。
    var botEditor: BotProfile?
    /// bot 用过的会话 ID：它们派出的任务在 bot 下面，不在项目里出（视图从 `CodeTabBots` 同步过来）。
    var botSessionIDs: Set<String> = []

    /// 「新建 bot…」：开编辑面板。
    func newBot() { botEditor = BotProfile(name: "", directory: "") }

    /// 拖过的列表宽度。
    var sidebarWidth = CodeTabModel.defaultSidebarWidth
    /// 用户收起了侧栏。
    var sidebarHidden = false

    nonisolated static let defaultSidebarWidth = 280.0
    /// 右侧面板：会话总览、bot 的过程、打开的文件。
    @ObservationIgnored private(set) lazy var panel = CodePanelModel(defaults: chatHost?.defaults ?? .standard, place: chatHost?.place ?? "local")
    @ObservationIgnored var bots: CodeTabBots?
    @ObservationIgnored private var isClosed = false

    var history: AgentHistoryModel? { connection?.history }

    // MARK: 连接

    /// 建文件通道、列会话。只建一次；失败后再调就是重试（`AgentHistoryConnection.open`）。
    func open(_ make: () -> AgentHistoryConnection) async {
        guard !isClosed else { return }
        if connection == nil { connection = make() }
        syncChatListing()
        await connection?.open()
    }

    /// 测试、画廊直接放一份接好假数据的连接。
    func install(_ connection: AgentHistoryConnection) {
        self.connection = connection
        syncChatListing()
    }

    /// 关窗口：文件通道放掉。会话不跟着结束。
    func close() {
        isClosed = true
        usePrompt.answer(false)
        selectedChatID = nil
        connection?.close()
    }

    // MARK: 右边显示什么

    var detail: Detail {
        if let selectedChatID, chats.contains(where: { $0.id == selectedChatID }) { return .chat(selectedChatID) }
        if let selectedBotID { return .bot(selectedBotID) }
        return .empty
    }

    /// 右边此刻是哪个会话。旁边开着的文件格按它显示：
    /// 只放这个会话开的，别的会话开的收起来（`TerminalFilePaneOwners`）。
    var displayedSessionID: UUID? { selectedBotID ?? selectedChatID }

    /// 这个会话还在标签页里。
    func hasSession(_ id: UUID) -> Bool { chats.contains { $0.id == id } }

    // MARK: 选择

    /// 侧栏里点了一个 bot：右边换成它的聊天。
    func selectBot(_ id: UUID) {
        selectedChatID = nil
        selectedBotID = id
    }

    /// bot 被删了：正看着它就空着（有别的会接着选上，`BotBrowser`）。
    func botRemoved(_ id: UUID) {
        if selectedBotID == id { selectedBotID = nil }
    }

    /// 安静地重列（不闪「正在读取」）。
    func refreshList() async {
        guard let history, !isClosed else { return }
        await history.reload(showsLoading: false)
    }
}
