import Foundation

/// 远控终端标签的来源：经哪台 Mac、接入它上面的哪个终端。直连 SSH 的标签没有这个。
struct MRemoteSource: Equatable {
    let client: RemoteMacClient
    let sessionID: UUID

    var macName: String { client.macName }

    /// 那台 Mac 报的这个终端（标签名等）。断线时为 nil。
    var sessionInfo: RemoteSessionInfo? {
        client.sessions.first { $0.id == sessionID }
    }

    static func == (lhs: MRemoteSource, rhs: MRemoteSource) -> Bool {
        lhs.client === rhs.client && lhs.sessionID == rhs.sessionID
    }
}

/// 一次「接管这台 Mac」的请求：把它上面的全部终端开成标签，等工作区消费。
struct MRemoteTakeover: Equatable {
    let client: RemoteMacClient
    /// 要接入的全部终端，按 Mac 上的顺序。
    let sessionIDs: [UUID]
    /// 放到前台的那个。
    let focus: UUID
    /// Mac 上的标签顺序；老版本 Mac 不发，为 nil。
    var order: [UUID]? = nil
    /// `focus` 接上、行编辑器起来之后打进去的命令（「继续这个会话」）。
    var focusCommand: String? = nil
    /// 接管完切到 Code 页，看 Mac 上这台主机的 Code（`RemoteCodeTabInfo.serverID`，Mac 本机是
    /// `RemoteConstants.localShellServerID`）。nil = 照常展开工作区。
    var revealsCode: UUID? = nil
    /// 让同样内容的连续请求也能被 `onChange` 看到。
    let token = UUID()

    static func == (lhs: MRemoteTakeover, rhs: MRemoteTakeover) -> Bool { lhs.token == rhs.token }
}
