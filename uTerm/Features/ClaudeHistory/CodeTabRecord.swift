import Foundation

/// 旧版的 Code 把会话跑在终端里，这是它记下来的一个（Mac 存在保持进程的窗口布局里，iOS 存在标签归档里）。升级后还在跑的
/// 接回成普通终端标签页，凭它知道那个终端正写着哪份记录，Code 里不会再有第二边去写；会话结束之前随终端的归属接着存。
///
/// 存储格式只加不改。工具存原始值：以后删掉的工具解不出来时整条照样读得出。
nonisolated struct CodeRunRecord: Codable, Equatable, Sendable {
    /// 终端会话的 id。Mac：保持进程里的会话 id（就是终端面板的 id）；iOS：主机上保持进程的会话 id（`hostSessionID`）。
    var session: UUID
    /// `AgentHistoryTool.rawValue`。
    var tool: String
    /// 对上了的那份记录的会话 ID；还没对上的新会话为 nil。
    var sessionID: String?
    /// 在哪个目录里起的。
    var directory: String
    var startedAt: Date
    /// Mac：命令起止标记的编号（`TerminalTrackedRun.id`）。接回后终端里的程序退出时打出的结束标记还认得出来。
    /// iOS 不用（命令后面接 `; exit`，程序退出会话就跟着结束）。
    var marker: String?
    /// 右边看的是它的记录（「终端 / 记录」切到了「记录」）。没有 = 看终端。
    var showsTranscript: Bool?
    /// 还没对上记录的新会话起的时候定好的会话 ID。没定的为 nil。
    var presetSessionID: String?

    init(session: UUID, tool: AgentHistoryTool, sessionID: String?, directory: String, startedAt: Date,
         marker: String? = nil, showsTranscript: Bool? = nil, presetSessionID: String? = nil) {
        self.presetSessionID = presetSessionID
        self.session = session
        self.tool = tool.rawValue
        self.sessionID = sessionID
        self.directory = directory
        self.startedAt = startedAt
        self.marker = marker
        self.showsTranscript = showsTranscript
    }

    /// 认不出的工具为 nil。
    var agentTool: AgentHistoryTool? { AgentHistoryTool(rawValue: tool) }

    /// 它在写哪份记录（工具 + 会话 ID）；不知道 ID 的新会话、认不出的工具为 nil。
    var key: AgentHistoryPinKey? {
        guard let agentTool, let sessionID = sessionID ?? presetSessionID, !sessionID.isEmpty else { return nil }
        return AgentHistoryPinKey(tool: agentTool, sessionID: sessionID)
    }
}

/// 旧版存的一个 Code 标签页，只读：现在只从里面取 `runs`。
nonisolated struct CodeTabRecord: Codable, Equatable, Sendable {
    /// 标签页的 id。Mac 的布局树里记的就是它（和终端标签的会话 id 并列），重启后用同一个 id 开回来。
    var id: UUID
    /// 哪台主机（`ServerProfile.id`）。Mac 本机终端窗口里的为 nil。
    var host: UUID?
    /// 主机名（Mac 的 SSH 终端区用作标签页的名字，同保持进程归属里记的终端标签名）。
    var hostName: String?
    /// 「＋」新会话默认开在哪个目录。
    var directory: String?
    var runs: [CodeRunRecord]
    /// 右边看的是哪个跑着的会话（`CodeRunRecord.session`）。
    var selectedRun: UUID?
    /// 右边看的是哪份只读记录（`AgentHistoryPinKey.stored`，`工具:会话 ID`）。
    var selectedRecord: String?

    init(id: UUID, host: UUID? = nil, hostName: String? = nil, directory: String? = nil, runs: [CodeRunRecord] = [],
         selectedRun: UUID? = nil, selectedRecord: String? = nil) {
        self.id = id
        self.host = host
        self.hostName = hostName
        self.directory = directory
        self.runs = runs
        self.selectedRun = selectedRun
        self.selectedRecord = selectedRecord
    }
}
