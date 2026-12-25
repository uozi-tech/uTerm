import Foundation
import UPaneGroups

/// 那台 Mac 的 Code 怎么镜像：要它报 Code（`code-tabs`）、也认得文件请求（`files`，历史会话经文件通道读它的
/// `~/.claude`）。不认的照旧：Code 里的会话各开一个终端标签，历史会话开独立的历史会话窗口。测试换成假的（不连真 Mac 时
/// 读不到握手能力）。
struct RemoteMacCodeTabHooks {
    var isSupported: @MainActor (RemoteMacClient) -> Bool = { $0.supportsCodeTabs && $0.supportsFiles }
    var supportsActions: @MainActor (RemoteMacClient) -> Bool = { $0.supportsCodeTabActions }
    var perform: @MainActor (RemoteMacClient, RemoteCodeTabAction) async throws -> UUID = {
        try await $0.performCodeTabAction($1)
    }
    /// 那台 Mac 上不进终端的会话。
    var chatHost: @MainActor (RemoteMacClient) -> CodeTabChatHost? = { .pairedMac($0) }
    var end: @MainActor (RemoteMacClient, UUID) -> Void = { $0.closeSessionOnMac($1) }
}

/// 镜像那台 Mac 的 Code 时第一步做完、等第二步加进来的会话（见 `RemoteMacWindowModel.followCode`）。
struct RemoteMacPendingCodeRuns {
    let code: CodeTabModel
    let info: RemoteCodeTabInfo
    let added: [RemoteCodeTabInfo.Run]
    /// 刚开出来：照那台 Mac 那边看着的选一次。
    let adoptsSelection: Bool
}

/// 那台 Mac 的 Code 在这台 Mac 上是一扇 Code 窗口（`isCodeWindow`，一台 Mac 一扇，`CodeWindowRouter`）：
///
/// - 连上、确认那台 Mac 认得 Code 之后开出 Code 窗格（`openCodeTab`），之后跟着那台 Mac 的 Code（取 `mirrored()` 那一个，
///   它本机的）增减会话；那台 Mac 上的 Code 没了只停镜像，窗格留着（那台 Mac 上再开 Code 时又接上）。
/// - 终端窗口里那台 Mac 的标签不开 Code（不自动弹出 Code 窗口抢焦点）：Code 里的会话不开成终端标签，标题栏上有个入口
///  （`RemoteMacCodeButton`），点了才开 Code 窗口。
/// - 只在第一次开出来时照 Mac 那边右边看着的选。
extension RemoteMacWindowModel {
    /// 这扇窗口的 Code 窗格（至多一个，只有 Code 窗口里有）。
    var codePane: RemoteTerminalPane? {
        tabs.panes.lazy.map(\.payload).first { $0.codeTab != nil }
    }

    /// 那台 Mac 的 Code 能在这里镜像（标题栏「Code」入口、右键「历史会话…」开 Code 窗口）。不能的开独立的历史会话窗口。
    var offersCodeTab: Bool { codeHooks.isSupported(client) }

    /// 那台 Mac 能在它的 Code 里做事（继续、新开、重新开始、移到终端窗口）。
    var supportsCodeTabActions: Bool { codeHooks.supportsActions(client) }

    /// 归 Code、不开成终端标签的会话。不镜像的 Mac 没有。
    var codeRunSessionIDs: Set<UUID> { offersCodeTab ? client.codeRunSessionIDs : [] }

    /// 那台 Mac 的 Code 里在跑的会话个数（终端窗口标题栏上「Code」入口的提示）。
    var runningCodeSessions: Int {
        guard offersCodeTab else { return 0 }
        return client.codeTabs?.mirrored()?.runs.filter { $0.endedAt == nil }.count ?? 0
    }

    /// 这个标签在那台 Mac 的标签顺序里是谁：终端标签是它接着的会话。Code 窗格不在 Mac 的标签顺序里，为 nil。
    func orderID(of pane: RemoteTerminalPane) -> UUID? {
        if pane.isStatus || pane.codeTab != nil { return nil }
        return pane.id
    }

    // MARK: 打开

    /// 开出（已经有就切过去）Code 窗格，接上那台 Mac 的 Code。只在 Code 窗口里用。返回 Code 窗格的 id。
    @discardableResult
    func openCodeTab() -> UUID {
        if let pane = codePane {
            tabs.activatePane(pane.id)
            return pane.id
        }
        closedCodeTabs = []
        let pane = makeCodePane(opensForMirror: false)
        openTab(UPaneTab(id: pane.id, payload: pane), activate: true)
        if let sessions = client.listedSessionIDs {
            finishCodeTabMirror(beginCodeTabMirror(listed: Set(sessions)))
        }
        recordLayout()
        return pane.id
    }

    /// Code 窗口跟着那台 Mac 走：连上、认得 Code 就开出 Code 窗格，之后照它的 Code 增减会话。
    func followCode(_ sessionIDs: [UUID]?) {
        guard isCodeWindow, offersCodeTab else { return }
        guard codePane != nil else {
            openCodeTab()
            return
        }
        guard let sessionIDs else { return }
        finishCodeTabMirror(beginCodeTabMirror(listed: Set(sessionIDs)))
    }

    private func makeCodePane(opensForMirror: Bool) -> RemoteTerminalPane {
        let client = client
        let hooks = codeHooks
        let remote = CodeTabRemote(
            supportsActions: { hooks.supportsActions(client) },
            perform: { try await hooks.perform(client, $0) },
            end: { hooks.end(client, $0) },
            runInNewTerminal: { [weak self] command, directory in
                guard let self else { throw RemoteProtocolError.closed }
                if self.isCodeWindow, let macID = self.macID {
                    try await CodeWindowRouter.shared.runInRemoteTerminal(macID: macID, directory: directory,
                                                                         command: command)
                } else {
                    try await self.resumeAgentSession(directory: directory, command: command)
                }
            })
        remote.opensForMirror = opensForMirror
        // 这边从不自己起终端：会话都在那台 Mac 上起（老 Mac 开成终端标签，见 `CodeTabRemote.runInNewTerminal`）。
        let code = CodeTabModel(hostName: client.macName, directory: nil, directoryChooser: .typedPath, remote: remote,
                                makeTerminal: { _ in nil })
        code.chatHost = codeHooks.chatHost(client)
        return RemoteTerminalPane(id: UUID(), client: client, codeTab: code)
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

    // MARK: 跟着那台 Mac

    /// 第一步：要镜像就确保有这扇窗口的 Code 窗格、拿掉不再归它的会话、其余照 Mac 改。Mac 上没有了：镜像开出来的关掉，
    /// Code 窗口自己开的留着、只停镜像。用户关过的不再接。还没收到 Mac 的 Code（刚连上、断开了）、不镜像的 Mac、终端窗口里
    /// 那台 Mac 的标签什么都不动。
    func beginCodeTabMirror(listed: Set<UUID>) -> RemoteMacPendingCodeRuns? {
        guard isCodeWindow, offersCodeTab, let tabs = client.codeTabs else { return nil }
        let existing = codePane
        guard let info = tabs.mirrored(), !closedCodeTabs.contains(info.id) else {
            if let existing, let code = existing.codeTab, let remote = code.remote, remote.macTabID != nil {
                if remote.opensForMirror, tabs.mirrored() == nil, self.tabs.pane(existing.id) != nil {
                    self.tabs.closePane(existing.id)
                } else {
                    code.stopMirroring()
                }
            }
            return nil
        }
        let code: CodeTabModel
        let isNew: Bool
        if let existing, let found = existing.codeTab {
            code = found
            isNew = false
        } else {
            let pane = makeCodePane(opensForMirror: true)
            openTab(UPaneTab(id: pane.id, payload: pane), activate: false)
            code = pane.codeTab!
            isNew = true
        }
        guard let remote = code.remote else { return nil }
        remote.macTabID = info.id
        if code.newSessionDirectory == nil, let directory = info.directory { code.chooseNewSessionDirectory(directory) }
        let plan = code.mirrorPlan(info, listed: listed)
        code.removeMirroredRuns(plan.removed)
        code.applyMirrorUpdates(plan.updated)
        return RemoteMacPendingCodeRuns(code: code, info: info, added: plan.added, adoptsSelection: isNew)
    }

    /// 第二步：加进 Mac 上新出现的会话（各自开始接入）；刚开出来的照 Mac 那边看着的选一次。
    func finishCodeTabMirror(_ pending: RemoteMacPendingCodeRuns?) {
        guard let pending else { return }
        let client = client
        let startTerminal = startTerminal
        pending.code.addMirroredRuns(pending.added) { session in
            let pane = RemoteTerminalPane(id: session, client: client)
            startTerminal(pane)
            return pane
        }
        if pending.adoptsSelection { pending.code.adoptMacSelection(of: pending.info) }
    }

    // MARK: 移到终端窗口

    /// Code 里一个会话的「移到终端窗口」：请那台 Mac 挪成它那边的普通终端标签，它推来新的 Code 之后这边拿掉镜像；
    /// 终端窗口里这台 Mac 的标签跟进时开成终端标签，开出来时放到前台（没有就打开终端窗口里的这台 Mac）。
    func moveCodeRunToTab(_ runID: UUID) {
        codePane?.codeTab?.moveToTabOnRemote(runID) { [weak self] session in
            guard let self else { return }
            if self.isCodeWindow, let macID = self.macID {
                CodeWindowRouter.shared.revealRemoteSession(macID: macID, session: session)
            } else {
                self.bringToFront(session)
            }
        }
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
