import AppKit
import Foundation
import UPaneGroups

/// Code 窗口的模型：一个 `.code` 角色的 `TerminalWindowModel`，只用那台主机那一边（本机 `local`、SSH 主机 `ssh`、配对的 Mac
/// 是 `remotes` 里那一台），里面只有一个 Code 窗格。标签树、文件格（`TerminalFilePaneOwners`）、保持进程里的布局、会话注册表
/// 都和终端窗口同一套，只是没有标签条：
///
/// - 文件预览照旧分在 Code 窗格旁边；
/// - 不分屏、不开别的标签；里面的会话「移到终端窗口」时先在本窗口开成普通标签，马上交给终端窗口
///  （`CodeWindowRouter.sendToTerminalWindow`）；
/// - 写进保持进程的布局标着 `HeldSessionLayout.codeWindowRole`，重启后按它开回 Code 窗口；
/// - ⌘W：右边显示着会话时结束那个会话，焦点在旁边的文件格上时关那一格，否则关窗口（红灯同样问还在跑的会话）。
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

    /// Code 窗格的 id（本机、SSH 是它存进布局的那个 id；配对的 Mac 的是这边自己的）。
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

    /// 在 Code 里替远控做事的那一边（本机 / SSH 主机；配对的 Mac 这边不接 64 号消息）。
    var codeActionHost: (any CodeTabActionHost)? {
        switch codeKind {
        case .local: local
        case .ssh: ssh
        case .remote, nil: nil
        }
    }

    /// 跑着这个会话的 Code（只看 Code 窗口）。
    func codeTabHolding(_ session: UUID) -> (tabID: UUID, code: CodeTabModel)? {
        codeActionHost?.codeTabHolding(session)
    }

    /// Code 窗口里会话的 `TerminalSession`（⌘W、结束会话前问前台程序）。
    func codeSession(of terminal: any CodeTabTerminal) -> TerminalSession? {
        (terminal as? LocalShellPane)?.session ?? (terminal as? PaneModel)?.session
            ?? (terminal as? RemoteTerminalPane)?.session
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

    /// 选中控制台（⌥⌘K、控制台的通知）。`consoleID` 为 nil 时只开出 Code。
    func showConsole(_ consoleID: UUID?) {
        guard let code = openCode(directory: nil), let consoleID else { return }
        code.selectConsole(consoleID)
    }

    // MARK: 接线

    /// 建 Code 窗口时接的线：保持进程的布局标成 Code 窗口；里面的会话「移到终端窗口」时交出去。
    func configureCodeWindow() {
        ssh.setHeldWindowRole(HeldSessionLayout.codeWindowRole)
        local.setHeldWindowRole(HeldSessionLayout.codeWindowRole)
        let moved: @MainActor (UUID) -> Void = { [weak self] tabID in
            guard let self else { return }
            if let send = self.sendTabToTerminalWindow {
                send(tabID)
            } else {
                CodeWindowRouter.shared.sendToTerminalWindow(tabID, from: self)
            }
        }
        ssh.onCodeRunMovedToTab = moved
        local.onCodeRunMovedToTab = moved
    }

    /// 接回之后本窗口里有几处 Code（同一台主机重启前在几个窗口里各有一个，或者并进了另一扇的会话）：并成第一个，
    /// 里面跑着的会话一个不少。
    func consolidateCode() {
        local.mergeCodeTabs()
        ssh.mergeCodeTabs()
    }

    // MARK: ⌘W

    /// Code 窗口的 ⌘W：右边显示着会话时结束那个会话（同「结束会话」，先问前台程序）；焦点在旁边的文件格上时关那一格；
    /// 否则关窗口（`closeWindow` 走 `performClose`，在那里问窗口里还在跑的会话）。
    func handleCodeCloseShortcut(window: NSWindow?, closeWindow: @escaping () -> Void) {
        if TerminalCloseGuard.endDisplayedSession(of: code, window: window, session: { [weak self] in
            self?.codeSession(of: $0)
        }) { return }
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
