import Foundation

/// 按主机编号（`Row.hostID`）打开一个目标的终端、文件。终端标签、文件窗口 / 标签、终端里 ⌘ 点的路径都走这里：
/// 每次都按当时的目录找，重连之前账户可能重新授权过、目标可能已经不在了。
extension ProviderDirectory {
    /// 一个新终端（还没连，交给 `TerminalSession.connect(using:)`）。
    func terminalBackend(hostID: UUID, options: ProviderTerminalBackend.Options = .init()) throws -> ProviderTerminalBackend {
        try shell(hostID: hostID, for: .terminal).terminalBackend(options: options)
    }

    /// 一个新的文件会话。浏览、传输各开各的（协议第 11 节：同一份凭据至少能同时开 4 条）。
    func openFiles(hostID: UUID) async throws -> SFTPSession {
        try await shell(hostID: hostID, for: .files).sftp()
    }

    private func shell(hostID: UUID, for entry: ProviderEntryPoint) throws -> ProviderShell {
        guard let row = row(hostID: hostID) else { throw ProviderEntryError.targetGone }
        guard row.offers(entry), let shell = shell(for: row) else { throw ProviderEntryError.of(row, entry) }
        return shell
    }
}

/// 打不开一个目标的终端、文件：目标不在目录里了，或者现在不可用 / 没有这个入口。重试也不会自己好，等用户处理。
nonisolated enum ProviderEntryError: LocalizedError, Equatable, SSHFailureClassifying {
    case targetGone
    /// 不可用时是目录里的状态（离线、需要更新的 uTerm、账户要重新授权……），可用但没有这个入口时说没有。
    case notOffered(ProviderEntryPoint)
    case unavailable(status: String)

    @MainActor
    static func of(_ row: ProviderDirectory.Row, _ entry: ProviderEntryPoint) -> ProviderEntryError {
        guard row.canOpen else {
            return row.account.isAuthorized ? .unavailable(status: row.status)
                : .unavailable(status: ProviderCopy.stopped(.needsAuthorization))
        }
        return .notOffered(entry)
    }

    var errorDescription: String? {
        switch self {
        case .targetGone: ProviderCopy.stopped(.targetGone)
        case .notOffered(.terminal): String(localized: "这个目标没有终端。")
        case .notOffered(.files): String(localized: "这个目标没有文件。")
        case .notOffered(.screen): String(localized: "这个目标没有画面。")
        case .unavailable(let status): status
        }
    }

    var isPermanentConnectFailure: Bool { true }
    var transportFailureVerdict: Bool? { false }
}
