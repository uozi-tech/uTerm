import UDesignKit
import SwiftUI
import SwiftData
import Observation
import UIKit

/// 「Code」标签页：左边一台主机（或一台配对过的 Mac）上编码工具（Claude Code、Codex、Antigravity）在命令行里的
/// 会话列表，右边看记录（只读）或继续聊天。连接、列表、分组、翻页都在两端共用的 `AgentHistoryConnection` /
/// `AgentHistoryModel` / `AgentHistoryListing` 里，这里只是标签与画面。
///
/// 会话由那台机器的 `agentd` 跑（`ClaudeHistoryTab+Chats`），不进终端；跑不了的说明原因，给一个「打开终端」。
///
/// 列表与记录只在内存里：不落盘、不进 iCloud。直连主机的 Code 记进归档（`MobileTerminalTabArchive`，只记是哪台主机、
/// 看着哪一份记录），App 被系统结束后照原样开回来；配对的 Mac 的不记。一台主机（一台 Mac）至多一个，再开就带到前台。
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
        let name = host.isDeleted || host.modelContext == nil ? hostName : host.name
        guard let macRoute else { return name }
        return String(localized: "\(name)（经 \(macRoute.macName)）", comment: "手机 Code 的标题：经一台 Mac 连着的 SSH 主机；参数是主机名、Mac 的名字")
    }
    /// 读的是这台配对过的 Mac（远控链路），不是 SSH 主机。
    let remoteMac: RemoteMacClient?
    /// 直连主机的 `ServerProfile.id`：开的时候记下，主机被删之后不再去读它。
    private let serverID: UUID
    /// 这是哪台设备（Code 页据此记住上次看的是哪台）。没配对过的 Mac（调试直连）为 nil。
    var device: AgentHistoryPinHost? {
        guard let remoteMac else { return .server(serverID) }
        return remoteMac.knownDeviceID.map(AgentHistoryPinHost.pairedMac)
    }
    let connection: AgentHistoryConnection
    /// 直连主机上的 `agentd`（`docs/agent-ssh.md`）。包里没带主机用的执行程序、仅 SFTP 的主机为 nil。
    @ObservationIgnored var serverChatHost: CodeTabChatHost?
    /// 手机自己连不上这台主机，改经这台 Mac（`connect(through:)`）；nil = 直连。
    private(set) var macRoute: RemoteMacClient?
    @ObservationIgnored private let route: Route
    /// 正在问要不要在主机上安装执行程序。
    @ObservationIgnored var isOfferingInstall = false
    /// 这个会话可能正在别处用着：问用户要不要继续。
    let usePrompt = AgentSessionUsePrompt()

    /// 建连接时还没有标签页：走哪条路放在这里，每次去连时现看。
    final class Route { weak var mac: RemoteMacClient? }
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

    /// App 重新打开后要还原的「看着哪份记录」：列表读出来之后还原（`applyRestoredState`），用户先点了别的就作废。
    var restoredSelection: AgentHistoryPinKey?
    /// 详情看着配对的 Mac 上的哪个控制台（`ClaudeHistoryTab+Consoles`）；nil = 没在看。看控制台时不看记录、不看会话。
    /// 换了、放下了就收掉露着的那个控制台的终端。
    var selectedConsoleID: UUID? {
        didSet { if consoleTerminal != nil, consoleTerminal?.console != selectedConsoleID { closeConsoleTerminal() } }
    }
    /// 详情看着的那个不进终端的会话（`ClaudeHistoryTab+Chats`）；nil = 没在看。离开一个什么都没说过的新会话就不留它。
    var selectedChatID: UUID? {
        didSet { if let oldValue, oldValue != selectedChatID, let chat = chat(oldValue), chat.isBlank { chatHost?.host.close(chat) } }
    }
    /// 看过的控制台的聊天（同步状态留着，切回来不用重取）。
    @ObservationIgnored var consoleChats: [UUID: ConsoleRemoteChat] = [:]
    /// 看着的控制台露出来的终端（Mac 上那个 shell 的镜像，`ClaudeHistoryTab+Consoles`）：只在打开「终端」时有，
    /// 关掉、换控制台、Mac 那边换了 shell 就收掉（接着就会把 Mac 上的终端钉成手机的尺寸）。
    var consoleTerminal: (console: UUID, session: UUID, term: TermTab)?
    /// 控制台等着在终端里确认时自动打开的那个 shell（`followConsoleStartup`）：Claude 连上聊天后收掉它、回到聊天。
    /// 用户自己开的终端不记，不替用户收掉。
    @ObservationIgnored var consoleTerminalOpenedForStartup: UUID?

    init(host: ServerProfile, connection: AgentHistoryConnection, remoteMac: RemoteMacClient? = nil, route: Route = Route()) {
        self.route = route
        self.host = host
        self.hostName = host.name
        self.serverID = host.id
        self.remoteMac = remoteMac
        self.connection = connection
        reveal(directory: connection.preferredDirectory)
    }

    /// 已保存的主机（经 SFTP，与同主机的终端共用一条 SSH 连接）。`directory` 是终端当前目录：列表按项目分组，定位到它那一组。
    /// 几种工具都读、一直列全部项目（同 Mac 的 Code 模式）。
    convenience init(server host: ServerProfile, directory: String?, container: ModelContainer) {
        let route = Route(), id = host.id
        let direct = AgentHistoryAccess.server(host, container: container)
        self.init(host: host, connection: AgentHistoryConnection(
            preferredDirectory: directory, allowsCommands: { !host.sftpOnly }, tools: AgentHistoryTool.allCases,
            followsCurrentProject: false, pinHost: { [id = host.id] in .server(id) },
            hostName: { [name = host.installPromptName] in name },
            connect: { gate in
                if let mac = route.mac { return try await AgentHistoryAccess.server(id, through: mac)(gate) }
                return try await direct(gate)
            }), route: route)
        if !host.sftpOnly { serverChatHost = AgentdSSHHost.shared(serverID: id, container: container).map(CodeTabChatHost.server) }
    }

    /// 改经 `client` 连这台主机：记录、会话都由那台 Mac 转。它要认得这样用、也有这台主机，不然照旧是连不上的原因。
    func connect(through client: RemoteMacClient) async {
        guard remoteMac == nil, connection.history == nil else { return }
        route.mac = client
        macRoute = client
        await connection.open()
    }

    /// 回到直连。
    func connectDirectly() async {
        route.mac = nil
        macRoute = nil
        await connection.open()
    }

    /// 配对过的 Mac：读它上面的记录。远控协议里没有终端的当前目录，不定位。
    /// `untilReachable`：每次去连之前先等它（这台 Mac 此刻可能还没被找到，见 `RemoteMacDirectory.waitUntilReachable`）。
    convenience init(pairedMac client: RemoteMacClient, untilReachable: (@MainActor () async -> Void)? = nil) {
        let connect = AgentHistoryAccess.pairedMac(client)
        self.init(host: client.filesTabHost,
                  connection: AgentHistoryConnection(preferredDirectory: nil, tools: AgentHistoryTool.allCases,
                                                     followsCurrentProject: false,
                                                     // 握手后才知道那台 Mac 的设备 ID（同 Mac 那头按它记置顶）。
                                                     pinHost: { client.macDeviceID.map(AgentHistoryPinHost.pairedMac) },
                                                     hostName: { client.macName },
                                                     connect: { hostKeys in
                                                         await untilReachable?()
                                                         return try await connect(hostKeys)
                                                     }),
                  remoteMac: client)
    }

    /// 能不能「继续这个会话」「＋新会话」：仅 SFTP 的主机跑不了命令。真的跑不跑得起来由 `chatHost` 说（`chatFallbackReason`）。
    var canResume: Bool { remoteMac != nil || !host.sftpOnly }

    /// 能在那台机器上开一个普通终端（会话跑不了时给的另一条路）。
    var canOpenTerminal: Bool {
        if let remoteMac { return remoteMac.supportsLocalShell }
        return macRoute == nil && !host.sftpOnly
    }

    /// 打开一个普通终端，不替用户打命令。配对的 Mac 开在 `directory`，直连主机从主目录起。
    func openTerminal(directory: String?, store: MobileStore) async throws {
        guard let remoteMac else { return store.requestConnect(host, kind: .terminal, allowDuplicate: true) }
        store.takeOver(remoteMac, focus: try await remoteMac.openLocalShell(directory: directory))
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

    func start() {
        Task {
            await connection.open()
            applyRestoredState()
        }
    }

    func close() {
        usePrompt.answer(false)
        closeConsoleTerminal()
        consoleChats.removeAll()
        serverChatHost?.ssh?.stop(for: self)
        if macRoute != nil { chatHost?.host.disconnect() }
        connection.close()
    }

    // MARK: 看哪个

    /// 列表里点了一份记录。
    func select(_ file: AgentHistorySessionFile) {
        selectedConsoleID = nil
        selectedChatID = nil
        restoredSelection = nil
        connection.history?.select(file)
    }

    /// 窄屏左上角返回列表。
    func backToList() {
        selectedConsoleID = nil
        selectedChatID = nil
        restoredSelection = nil
        connection.history?.select(nil)
    }

    /// 详情此刻露出来、可以打字的终端（只有控制台的）。键盘归它。
    var keyboardTerminal: TermTab? { shownConsoleTerminal }

    // MARK: 归档

    /// 记进归档的样子（`MobileTerminalTabArchive.codeTabs`）。配对的 Mac、主机已经删了的不记（nil）。
    var archiveRecord: CodeTabRecord? {
        guard remoteMac == nil, !host.isDeleted, host.modelContext != nil else { return nil }
        let selected = restoredSelection ?? connection.history?.selectedFile.map(AgentHistoryPinKey.init)
        return CodeTabRecord(id: id, host: host.id, directory: directory, selectedRecord: selected?.stored)
    }

    /// 列表读出来之后：还原看着的那份记录，找不到就停在列表。列表还没读出来时什么都不做（`start` 读完之后再来）。
    func applyRestoredState() {
        guard let history = connection.history, history.phase == .ready || history.phase == .empty,
              let key = restoredSelection else { return }
        restoredSelection = nil
        if let file = history.file(for: key) { history.select(file) }
    }
}
