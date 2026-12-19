import Foundation
import UPaneGroups

// 设备请 Mac 在某台 SSH 主机的 Code 里做的事（远控 64 号消息，`RemoteCodeTabAction.server`）落到那台主机的
// Code 窗口上（`WorkspaceModel`）。分流在 `RemoteCodeTabActor.route`。

extension RemoteCodeTabAction {
    /// 要在哪台 SSH 主机的 Code 里做；没带主机或是 Mac 本机的为 nil（交给本机的 Code 窗口）。
    var sshServer: UUID? {
        guard let server, server != RemoteConstants.localShellServerID else { return nil }
        return server
    }
}

extension WorkspaceModel: CodeTabActionHost {
    func codeTabHolding(_ session: UUID) -> (tabID: UUID, code: CodeTabModel)? {
        codeTab(running: session).map { ($0.tab.id, $0.code) }
    }

    func activateCodeTab(_ tabID: UUID) {
        terminalTabs.activatePane(tabID)
    }

    /// `action.server` 的 Code：本窗口有就切过去，没有就在本窗口新开（`RemoteCodeTabActor.route` 只把那台主机的 Code 窗口
    /// 交过来）。不是 SSH 主机的、这个窗口不连这台主机的为 nil。
    func codeTabForRemote(_ action: RemoteCodeTabAction) -> CodeTabModel? {
        guard let host = action.sshServer else { return nil }
        let id: UUID
        if let existing = focusCodeTab(host: host, directory: nil) {
            id = existing
        } else {
            guard let name = codeTabHostName(host) else { return nil }
            id = openCodeTab(serverID: host, hostName: name, directory: action.directory)
        }
        return terminalTabs.pane(id)?.payload.codeTab
    }

    /// 本窗口里 `host` 的 Code 报给设备的 id（`remoteCodeTabs`，即 `PaneModel.id`）；没有为 nil。
    func codeTabID(of host: UUID) -> UUID? {
        terminalTabs.panes.first { $0.payload.codeTab != nil && $0.payload.serverProfileID == host }?.payload.id
    }

    /// 这个窗口连着 `host` 时，给它新开的 Code 用的主机名：它的终端标签页连上时的名字（没有就标签名），或窗口绑定的
    /// 就是这台主机（Code 窗口、工作区窗口）。不连这台主机为 nil。
    func codeTabHostName(_ host: UUID) -> String? {
        if let pane = terminalPanes.first(where: { $0.serverProfileID == host }),
           let name = pane.connectedServerName ?? pane.tabTitle {
            return name
        }
        return defaultServerProfileID == host ? defaultServerTitle : nil
    }
}
