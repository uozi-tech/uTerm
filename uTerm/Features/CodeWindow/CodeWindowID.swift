import Foundation

/// Code 窗口是哪台主机的：这台 Mac、一台已保存的 SSH 主机、一台配对的 Mac。每台主机至多一扇 Code 窗口。
nonisolated enum CodeWindowHost: Codable, Hashable, Sendable {
    /// 这台 Mac（会话是本机 shell）。
    case local
    /// 一台已保存的 SSH 主机（`ServerProfile.id`）。
    case server(UUID)
    /// 一台配对的 Mac（`RemoteMacDirectory.Mac.id`），会话在那台 Mac 上跑，这边是镜像。
    case pairedMac(String)

    /// 会话注册表与远控里的主机 id 换成 Code 窗口的主机：本机的哨兵值是 `.local`，其余是 SSH 主机。
    init(serverID: UUID) {
        self = serverID == RemoteConstants.localShellServerID ? .local : .server(serverID)
    }

    /// 会话注册表与远控里的主机 id（本机是 `RemoteConstants.localShellServerID`）；配对的 Mac 没有。
    var serverID: UUID? {
        switch self {
        case .local: RemoteConstants.localShellServerID
        case .server(let id): id
        case .pairedMac: nil
        }
    }
}

/// 一扇 Code 窗口的身份。
///
/// 相等与哈希只看 `host`：同一台主机再开（`openWindow(value:)`）落到已经开着的那一扇，不开第二扇。
/// `id` 是窗口在会话注册表、保持进程归属（`LocalShellSessionAttributes.windowID` / `SSHSessionAttributes.windowID`）里的
/// 身份，重启后按它接回；`directory` 只说明窗口第一次出现时「新会话」默认开在哪、列表定位到哪。
nonisolated struct CodeWindowID: Codable, Hashable, Sendable, Identifiable {
    let host: CodeWindowHost
    let id: UUID
    var directory: String?

    init(host: CodeWindowHost, id: UUID = UUID(), directory: String? = nil) {
        self.host = host
        self.id = id
        self.directory = directory
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.host == rhs.host }
    func hash(into hasher: inout Hasher) { hasher.combine(host) }
}
