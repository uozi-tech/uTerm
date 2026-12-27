import AppKit
import Foundation
import UPaneGroups

/// Code 窗口的模型：一个 `.code` 角色的 `TerminalWindowModel`，只用那台主机那一边（本机 `local`、SSH 主机 `ssh`、配对的 Mac
/// 是 `remotes` 里那一台），里面只有一个 Code 窗格。标签树、文件格（`TerminalFilePaneOwners`）都和终端窗口同一套，
/// 只是没有标签条、没有终端：
///
/// - 会话打开的文件在 Code 右侧面板里（`CodePanelModel`）；
/// - 不分屏、不开别的标签；
/// - ⌘W：焦点在右侧面板里时关那个标签，在旁边的文件格上时关那一格，否则关窗口。会话不跟着结束。
extension TerminalWindowModel {
    /// 是哪台主机的 Code 窗口；终端窗口为 nil。
    var codeHost: CodeWindowHost? {
        if case .code(let host) = role { return host }
        return nil
    }

    /// Code 窗格在哪一边。
    var codeKind: Kind? {
        switch codeHost {
        case .local: .local
        case .server: .ssh
        case .pairedMac(let macID): .remote(macID)
        case nil: nil
        }
    }

    /// Code 窗格的 id。
    var codePaneID: UUID? {
        switch codeKind {
        case .local: local.tabs.panes.first { $0.payload.codeTab != nil }?.id
        case .ssh: ssh.terminalTabs.panes.first { $0.payload.codeTab != nil }?.id
        case .remote(let macID): remote(macID)?.codePane?.id
        case nil: nil
        }
    }

    /// Code 窗格所在的那个标签（标签条上那一枚；Code 窗口不画标签条，但文件格分屏在这个标签里）。
    var codeTabID: UUID? {
        guard let pane = codePaneID else { return nil }
        switch codeKind {
        case .local: return local.tabs.tabID(ofPane: pane)
        case .ssh: return ssh.terminalTabs.tabID(ofPane: pane)
        case .remote(let macID): return remote(macID)?.tabs.tabID(ofPane: pane)
        case nil: return nil
        }
    }

    /// Code 窗格里的模型。
    var code: CodeTabModel? {
        guard let pane = codePaneID else { return nil }
        switch codeKind {
        case .local: return local.tabs.pane(pane)?.payload.codeTab
        case .ssh: return ssh.terminalTabs.pane(pane)?.payload.codeTab
        case .remote(let macID): return remote(macID)?.tabs.pane(pane)?.payload.codeTab
        case nil: return nil
        }
    }

    // MARK: 打开

    /// 开出（已经有就切到）这扇窗口的 Code 窗格。`directory` 记成「新会话」的目录、列表定位过去（已经有的不改右边正看的
    /// 会话）。`hostName`：SSH 主机新开时的名字。配对的 Mac 要连上、确认它支持之后才开得出来，这之前为 nil。
    @discardableResult
    func openCode(directory: String?, hostName: String? = nil) -> CodeTabModel? {
        switch codeHost {
        case .local:
            local.openCodeTab(directory: directory)
        case .server(let id):
            ssh.openCodeTab(serverID: id, hostName: hostName ?? code?.hostName ?? "", directory: directory)
        case .pairedMac(let macID):
            guard let remote = remote(macID), remote.offersCodeTab else { return nil }
            remote.openCodeTab()
        case nil:
            return nil
        }
        if let tab = codeTabID { strip.activeID = tab }
        return code
    }

    /// 选中控制台（⌥⌘K、控制台的通知）。`botID` 为 nil 时只开出 Code。
    func showBot(_ botID: UUID?) {
        guard let code = openCode(directory: nil), let botID else { return }
        code.selectBot(botID)
    }

    // MARK: ⌘W

    /// Code 窗口的 ⌘W：焦点在右侧面板里时只关标签（「会话」关不掉，什么也不做）；在旁边的文件格上时关那一格；否则关窗口
    ///（`closeWindow` 走 `performClose`）。
    func handleCodeCloseShortcut(window: NSWindow?, closeWindow: @escaping () -> Void) {
        if let code, let scope = code.panelScope, let item = code.shownPanelItem, code.panel.isFocused() {
            if item.isClosable { (codeKind == .local ? codePaneID.map { local.panelFileHost(for: code, codePane: $0) } : nil).close(item, in: code, scope: scope) }
            return
        }
        switch codeKind {
        case .local:
            if let active = local.active, active.fileBuffer != nil { return local.requestClose(active.id, window: window) }
        case .ssh:
            if let active = ssh.terminalTabs.activePane, active.payload.fileBuffer != nil {
                return ssh.requestCloseTerminalTab(active.id)
            }
        case .remote, nil:
            break
        }
        closeWindow()
    }
}
