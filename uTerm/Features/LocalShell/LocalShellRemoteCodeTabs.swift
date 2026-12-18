import Foundation
import UPaneGroups

extension LocalShellWindowModel {
    /// 这个窗口里的 Code（只有本机的 Code 窗口里有，远控 63 号消息，见 `TerminalSessionRegistry.codeTabs()`）。
    /// 在观察里读会跟踪到标签树、Code 里的会话、它们的标题与状态。
    func remoteCodeTabs() -> [RemoteCodeTabInfo] {
        tabs.panes.compactMap { tab in tab.payload.codeTab?.remoteInfo(id: tab.payload.id) }
    }
}

extension CodeTabModel {
    /// 给接管这台 Mac 的设备的样子（`RemoteCodeTabInfo`）：哪些会话在里面跑着、各叫什么、结束了没有、右边看着哪个。
    /// `slot` 不报（Code 是独立窗口，不在标签顺序里）。选中的认法同存进布局的那份（`record(id:)`）。
    func remoteInfo(id: UUID, serverID: UUID = RemoteConstants.localShellServerID) -> RemoteCodeTabInfo {
        let record = record(id: id)
        return RemoteCodeTabInfo(
            id: id, serverID: serverID, serverName: hostName, directory: newSessionDirectory, slot: nil,
            runs: runs.map { run in
                RemoteCodeTabInfo.Run(session: run.id, tool: run.tool.rawValue, directory: run.directory,
                                      startedAt: run.startedAt, sessionID: run.key?.sessionID, path: run.path,
                                      title: title(of: run), endedAt: run.endedAt)
            },
            selectedRun: record.selectedRun, selectedRecord: record.selectedRecord)
    }
}
