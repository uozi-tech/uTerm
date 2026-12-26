import Foundation
import UPaneGroups

/// 那台 Mac 的 Code 怎么接。要它认得文件请求（`files`，历史会话经文件通道读它的 `~/.claude`）和 Code（`code-tabs`）；不认的
/// 历史会话开独立的历史会话窗口。测试换成假的（不连真 Mac 时读不到握手能力）。
struct RemoteMacCodeTabHooks {
    var isSupported: @MainActor (RemoteMacClient) -> Bool = { $0.supportsCodeTabs && $0.supportsFiles }
    /// 那台 Mac 上的会话。
    var chatHost: @MainActor (RemoteMacClient) -> CodeTabChatHost? = { .pairedMac($0) }
}

/// 那台 Mac 的 Code 在这台 Mac 上是一扇 Code 窗口（`isCodeWindow`，一台 Mac 一扇，`CodeWindowRouter`）：连上、确认那台 Mac
/// 认得 Code 之后开出 Code 窗格，会话由 `CodeTabChatHost.pairedMac` 接。旧版的那台 Mac 上 Code 里跑着的终端照普通终端标签显示。
extension RemoteMacWindowModel {
    /// 这扇窗口的 Code 窗格（至多一个，只有 Code 窗口里有）。
    var codePane: RemoteTerminalPane? {
        tabs.panes.lazy.map(\.payload).first { $0.codeTab != nil }
    }

    /// 那台 Mac 的 Code 能在这里开（标题栏「Code」入口、右键「历史会话…」开 Code 窗口）。不能的开独立的历史会话窗口。
    var offersCodeTab: Bool { codeHooks.isSupported(client) }

    /// 那台 Mac 的 Code 里在跑的会话个数（终端窗口标题栏上「Code」入口的提示；开过它的 Code 才知道）。
    var runningCodeSessions: Int {
        codeHooks.chatHost(client)?.host.sessions.count { $0.isBusy } ?? 0
    }

    /// 这个标签在那台 Mac 的标签顺序里是谁：终端标签是它接着的会话。Code 窗格不在 Mac 的标签顺序里，为 nil。
    func orderID(of pane: RemoteTerminalPane) -> UUID? {
        if pane.isStatus || pane.codeTab != nil { return nil }
        return pane.id
    }

    // MARK: 打开

    /// 开出（已经有就切过去）Code 窗格。只在 Code 窗口里用。返回 Code 窗格的 id。
    @discardableResult
    func openCodeTab() -> UUID {
        if let pane = codePane {
            tabs.activatePane(pane.id)
            return pane.id
        }
        let pane = makeCodePane()
        openTab(UPaneTab(id: pane.id, payload: pane), activate: true)
        recordLayout()
        return pane.id
    }

    /// Code 窗口：连上、认得 Code 就开出 Code 窗格。
    func followCode() {
        guard isCodeWindow, offersCodeTab, codePane == nil else { return }
        openCodeTab()
    }

    private func makeCodePane() -> RemoteTerminalPane {
        let code = CodeTabModel(hostName: client.macName, directory: nil, directoryChooser: .typedPath)
        code.chatHost = codeHooks.chatHost(client)
        if client.supportsLocalShell {
            code.openTerminal = { [weak self] directory in self?.openTerminalOnMac(directory: directory) }
        }
        return RemoteTerminalPane(id: UUID(), client: client, codeTab: code)
    }

    /// 在那台 Mac 上开一个普通终端，显示在终端窗口里。
    private func openTerminalOnMac(directory: String?) {
        guard let macID else { return }
        let client = client, code = codePane?.codeTab
        Task {
            do {
                CodeWindowRouter.shared.revealRemoteSession(macID: macID, session: try await client.openLocalShell(directory: directory))
            } catch { code?.notice = error.localizedDescription }
        }
    }

    /// Code 的文件通道：经远控链路读那台 Mac 上的记录（同独立历史会话窗口，置顶按那台 Mac 的设备 ID 记）。
    func makeCodeConnection(for code: CodeTabModel) -> AgentHistoryConnection {
        let client = client
        return AgentHistoryConnection(preferredDirectory: code.newSessionDirectory, tools: AgentHistoryTool.allCases,
                                      followsCurrentProject: false,
                                      pinHost: { client.macDeviceID.map(AgentHistoryPinHost.pairedMac) },
                                      hostName: { client.macName },
                                      connect: AgentHistoryAccess.pairedMac(client))
    }

    /// 把接着那台 Mac 上这个会话的终端标签放到前台；还没开出来就等它开出来时放（`open`）。
    func bringToFront(_ session: UUID) {
        if tabs.pane(session) != nil {
            frontOnOpen = nil
            tabs.activatePane(session)
        } else {
            frontOnOpen = session
        }
    }
}
