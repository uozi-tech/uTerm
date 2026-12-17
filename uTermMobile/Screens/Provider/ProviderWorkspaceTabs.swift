import Foundation

extension MobileTerminalTransportFactory {
    /// Provider 目标的终端：每次建连（第一次、失败后重试、终端结束后重新连接）都按当时的目录找目标，开一个新终端。
    /// 断线由后端自己接回同一个终端，不经这里。
    static func provider(_ directory: ProviderDirectory, hostID: UUID) -> MobileTerminalTransportFactory {
        MobileTerminalTransportFactory { _ in try directory.terminalBackend(hostID: hostID) }
    }
}

/// Provider 目标在工作区里的标签：终端、文件都挂一台**不入库**的临时主机（同远控标签），只用来显示名字；
/// 编号是目标的 `ProviderHostID`，工作区靠它认出这类标签（不当成被删主机的孤儿收掉、不进归档）。
@MainActor
enum ProviderWorkspaceTabs {
    static func host(for request: MProviderEntryRequest) -> ServerProfile {
        let host = ServerProfile()
        host.id = request.hostID
        host.name = request.name
        return host
    }

    static func terminal(_ request: MProviderEntryRequest, directory: ProviderDirectory) -> TermTab {
        TermTab(provider: host(for: request), directory: directory)
    }

    static func files(_ request: MProviderEntryRequest, directory: ProviderDirectory) -> FileTab {
        let controller = MobileSFTPController(provider: request.hostID, readOnly: request.readOnly) {
            try await directory.openFiles(hostID: request.hostID)
        }
        return FileTab(host: host(for: request), controller: controller)
    }
}

extension MobileWorkspace {
    /// 这个目标已经开着的文件标签（一个目标一个，同配对的 Mac）。终端每次都开新的。
    func existing(providerFiles hostID: UUID) -> MWorkTab? {
        tabs.first { tab in
            if case .files(let files) = tab { return files.host.id == hostID }
            return false
        }
    }
}
