import Foundation
import UPaneGroups

extension WorkspaceModel {
    /// 这个窗口里 SSH 主机的 Code（只有 SSH 主机的 Code 窗口里有，远控 63 号消息，见 `TerminalSessionRegistry.codeTabs()`）：
    /// `serverID` 是那台主机（`ServerProfile.id`），`serverName` 是它的名字。id 用存进布局的那个（`PaneModel.id`，
    /// 同 `layoutTabID`、`codeTabRecords()`），重启后不变。在观察里读会跟踪到标签树、Code 里的会话、它们的标题与状态。
    func remoteCodeTabs() -> [RemoteCodeTabInfo] {
        terminalTabs.panes.compactMap { tab in
            tab.payload.codeTab?.remoteInfo(id: tab.payload.id, serverID: tab.payload.serverProfileID)
        }
    }
}
