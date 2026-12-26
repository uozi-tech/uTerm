import Foundation

// 设备经远控链路用 Mac 上的 `agentd`（见 `docs/agent-session.md`「远程」）：97 号是设备的请求，98 号是 Mac 的回复。
//
// 设备开一条「线」（`link`），线上来回的是 `agentd` 自己的协议，所以设备上跑的是和 Mac 同一套 `AgentdHost` / `AgentdSession`。
// 收事件靠设备一直挂着一个 `poll`：Mac 有东西就回，没有就到点回空的。不另开推送：App 与远控进程之间也只有请求和回复，
// 而且设备收得慢时 Mac 自然就攒着，只留每一轮最新的样子。
//
// 远控进程也编这个文件，只用 Foundation。线格式只加不改。

nonisolated struct RemoteAgentRequest: Codable, Equatable, Sendable {
    nonisolated enum Action: String, Codable, Sendable {
        /// 开一条线（`link` 由设备取）。
        case open
        /// 交几行给 `agentd`（`lines`）。
        case send
        /// 等 `agentd` 那边的消息。
        case poll
        case close
        /// 读 Mac 上一台 SSH 主机的文件、跑命令（历史记录用，`file`），一问一答，不用先开线。
        case file
    }

    var requestID: UUID
    /// `Action.rawValue`。
    var action: String
    var link: UUID
    var lines: [Data]?
    /// `open` / `file`：Mac 上的哪台 SSH 主机（`ServerProfile.id`）；nil = 那台 Mac 自己。
    var server: UUID?
    /// `file`：一条 `RemoteFileRequest`（JSON）。
    var file: Data?

    init(requestID: UUID = UUID(), action: Action, link: UUID, lines: [Data]? = nil, server: UUID? = nil, file: Data? = nil) {
        self.requestID = requestID
        self.action = action.rawValue
        self.link = link
        self.lines = lines
        self.server = server
        self.file = file
    }

    var knownAction: Action? { Action(rawValue: action) }
}

nonisolated struct RemoteAgentReply: Codable, Equatable, Sendable {
    var requestID: UUID
    /// 没做成的原因（给人看的）。
    var error: String?
    /// `open`：这台 Mac 上没有执行程序、或者没放行，设备照旧用终端。
    var isUnavailable: Bool?
    /// `poll`：接着上一次的一段字节流（zlib），内容见 `AgentdRelayOutbox`。没有新的为 nil。
    var stream: Data?
    /// `file`：`RemoteFileReply`（JSON），正文在 `stream` 里，不压缩。
    var file: Data?
    /// 线断了（`agentd` 退出、线过期）：设备重新开一条。
    var isClosed: Bool?
    /// `open`：在 Code 里跑过的会话，历史列表照样列出来（`AgentChatLedger`）。
    var listedSessions: [String]?

    static func failure(_ request: RemoteAgentRequest, _ message: String, isUnavailable: Bool = false) -> RemoteAgentReply {
        RemoteAgentReply(requestID: request.requestID, error: message, isUnavailable: isUnavailable ? true : nil)
    }

    static func closed(_ request: RemoteAgentRequest) -> RemoteAgentReply {
        RemoteAgentReply(requestID: request.requestID, isClosed: true)
    }
}

nonisolated enum RemoteAgentLimits {
    /// 一次回复里压缩前最多多少字节。链路一帧 4 MiB。
    static let chunkBytes = 1_000_000
    /// 设备一次请求最多多少字节：一句话、一次审批的答复，用不了多少。
    static let requestBytes = 1_000_000
    /// 一次 `poll` 最多挂多久。比远控进程等 App 的时限短得多。
    static let pollWait: Duration = .seconds(10)
    /// 只有输出在变时隔多久给一次。
    static let updateInterval: Duration = .milliseconds(200)
    /// 设备这么久没来就当它走了。
    static let idleLimit: Duration = .seconds(60)
}

/// 设备的请求在 Mac 上的落点（同 `RemoteConsoleActor`）。
nonisolated struct RemoteAgentActor: Sendable {
    let perform: @MainActor @Sendable (RemoteAgentRequest) async -> RemoteAgentReply

    init(perform: @escaping @MainActor @Sendable (RemoteAgentRequest) async -> RemoteAgentReply) {
        self.perform = perform
    }

    static let unavailable = RemoteAgentActor { request in
        .failure(request, String(localized: "这台 Mac 上的 uTerm 不能远程使用 Code 会话"), isUnavailable: true)
    }
}
