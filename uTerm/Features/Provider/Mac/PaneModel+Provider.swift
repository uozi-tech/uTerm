import Foundation

/// 终端窗口里 Provider 目标的终端：和 SSH 标签同一种窗格（分屏、⌘T、关标签的确认、会话登记都照旧），
/// `serverProfileID` 是目标的主机编号（`ProviderDirectory.Row.hostID`），连的时候按它查目录。
extension PaneModel {
    var isProviderTerminal: Bool { ProviderHostID.isProviderTarget(serverProfileID) }

    /// 连（或重新连）这个目标的一个新终端。目标不在目录里、不可用、没有终端时停在失败页，说清楚为什么。
    func connect(provider directory: ProviderDirectory?) async {
        let hostID = serverProfileID
        let name = directory?.row(hostID: hostID)?.target.name ?? tabTitle ?? ""
        // 计时日志里不写目标名：日志只说是哪一类连接。
        await connect(name: name, timing: "provider") {
            guard let directory else { throw ProviderEntryError.targetGone }
            var options = ProviderTerminalBackend.Options()
            (options.cols, options.rows) = session.currentProcessSize
            return try directory.terminalBackend(hostID: hostID, options: options)
        }
    }
}
