import Foundation

/// 旧版的 Code 把会话跑在终端里，这几个是那时的线格式（63–65 号消息），只留着和旧版设备、旧版 Mac 说得上话：
/// - 新的 Mac 报空的 63；旧版设备请它做事（64）一律回绝（65），说明要更新（`RemoteHostConnection`）；
/// - 新的设备不看 63：旧版 Mac 的 Code 里跑着的会话照普通终端显示，也不再发 64。
///
/// Mac 上的一个 Code 标签页（63 号消息里的一项）。
nonisolated struct RemoteCodeTabInfo: Codable, Equatable, Sendable {
    /// Mac 上 Code 标签页的 id（`CodeTabRecord.id`，重启后不变）。
    var id: UUID
    /// 哪台主机：本机终端窗口里的是 `RemoteConstants.localShellServerID`。
    var serverID: UUID
    var serverName: String
    /// 「＋」新会话默认开在哪个目录。
    var directory: String?
    /// 它在 Mac 的标签顺序里排在第几个会话之前（同 `RemoteSessionInfo.order` 的那份顺序）；nil = 不排。Mac 上 Code 是独立窗口
    /// 之后一律不报（nil）。
    var slot: Int?
    var runs: [Run]
    /// Mac 上右边看着的是哪个跑着的会话（会话 id）。设备只在第一次开出这个标签页时照它选。
    var selectedRun: UUID?
    /// Mac 上右边看着的是哪份只读记录（`AgentHistoryPinKey.stored`，`工具:会话 ID`）。
    var selectedRecord: String?

    /// 一个在这个标签页里跑着的会话。
    struct Run: Codable, Equatable, Sendable {
        /// 终端会话的 id（`RemoteSessionInfo.id`，按它接入）。
        var session: UUID
        /// `AgentHistoryTool.rawValue`。
        var tool: String
        /// 在哪个目录里起的。
        var directory: String
        var startedAt: Date
        /// 对上了的那份记录的会话 ID；还没对上的新会话为 nil。
        var sessionID: String?
        /// 对上了的那份记录在 Mac 上的路径（设备经文件通道读的也是这条路径）。
        var path: String?
        /// Mac 侧栏上这个会话的名字（`CodeTabModel.title(of:)`）。
        var title: String?
        /// 程序已经退出、终端留着最后的画面的时刻；还在跑为 nil。
        var endedAt: Date?
    }

}

/// 63 号消息的负载：Mac 上全部的 Code 标签页，每次整份替换。
nonisolated struct RemoteCodeTabsUpdate: Codable, Equatable, Sendable {
    var tabs: [RemoteCodeTabInfo]
}

/// 64 号消息的负载：设备请 Mac 在它的 Code 标签页里做一件事（设备 → Mac，通道 0）。Mac 回 65 号
/// （`RemoteCodeTabActionResult`），做完照常推新的 Code 标签页（63）与会话列表（20），设备按回复里的会话 id 在 63 里认出
/// 新起的那个会话。只发给 `features` 带 `code-tab-actions` 的 Mac（老 Mac 收到未知消息会断开整条连接）。
///
/// 动作存原始值（`Action.rawValue`），线格式只加不改：新加的动作 Mac 不认时回错误，不会解码失败断开；新字段一律可选。
nonisolated struct RemoteCodeTabAction: Codable, Equatable, Sendable {
    nonisolated enum Action: String, Codable, Sendable {
        /// 继续一份记录（`path` / `tool` / `sessionID`；`directory` 是设备算的继续目录，Mac 对不上记录时用它）。
        /// 这份记录已经在 Code 标签页里跑着就回到它。
        case resume
        /// 新开一个会话（`tool` / `directory`）。
        case start
        /// 已结束的会话「重新开始」（`session`）：同一种工具、同一个目录，放回原来的位置，回复里是新会话。
        case restart
        /// 「移到新标签页」（`session`）：从 Code 里拿出来，开成普通终端标签页，回复里是同一个会话。Mac 上 Code 是独立窗口之后，
        /// 挪到它最近用过的终端窗口里（没有就新开一扇），线上的名字不变。
        case moveToTab
    }

    /// 回复里原样带回。
    var requestID: UUID
    /// `Action.rawValue`。
    var action: String
    /// 设备镜像着的那个 Mac Code 标签页（`RemoteCodeTabInfo.id`）；nil = 设备还没有镜像（Mac 上还没有 Code 标签页），
    /// `resume` / `start` 时 Mac 先开一个。
    var tab: UUID?
    /// `restart` / `moveToTab`：哪个会话（`RemoteCodeTabInfo.Run.session`）。
    var session: UUID?
    /// `resume`：那份记录在 Mac 上的路径（`AgentHistorySessionFile.path`）。
    var path: String?
    /// `resume` / `start`：`AgentHistoryTool.rawValue`。
    var tool: String?
    /// `resume`：记录的会话 ID。
    var sessionID: String?
    /// `resume`：继续的目录；`start`：新开在哪个目录。
    var directory: String?
    /// 哪台主机的 Code 标签页（`RemoteCodeTabInfo.serverID`）；nil 或 `localShellServerID` = Mac 本机。SSH 主机的只发给声明了
    /// `code-tab-hosts` 的 Mac（之前的 Mac 不读这个键，会当成本机的做）。
    var server: UUID?

    init(requestID: UUID = UUID(), action: Action, tab: UUID? = nil, session: UUID? = nil, path: String? = nil,
         tool: String? = nil, sessionID: String? = nil, directory: String? = nil, server: UUID? = nil) {
        self.requestID = requestID
        self.action = action.rawValue
        self.tab = tab
        self.session = session
        self.path = path
        self.tool = tool
        self.sessionID = sessionID
        self.directory = directory
        self.server = server
    }

    /// 认不出的动作（更新的设备发来的）为 nil。
    var knownAction: Action? { Action(rawValue: action) }
}

/// 65 号消息的负载（Mac → 设备，通道 0）。
nonisolated struct RemoteCodeTabActionResult: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 做完之后的那个会话（`resume` / `start` / `restart` 是新起的或回到的，`moveToTab` 是挪出去的）；失败时 nil。
    var session: UUID?
    /// 失败原因（给人看的），成功时 nil。
    var error: String?
}
