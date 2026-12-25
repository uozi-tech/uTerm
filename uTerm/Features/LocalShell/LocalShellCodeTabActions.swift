import Foundation
import UPaneGroups

// 设备请 Mac 在它的 Code 里做的事（远控 64 号消息，`RemoteCodeTabAction`）落到那台主机的 Code 窗口上（本机，或
// `action.server` 那台 SSH 主机；每台主机一扇，`CodeWindowRouter`）。App 进程里的落点；远控进程经 XPC 转到这里
//（`RemoteHostAgentBridge`）。

extension RemoteCodeTabActor {
    /// App 里接上 Mac 的窗口：要打开「允许打开本机终端」（SSH 主机的也是这个开关）。那台主机的 Code 窗口没开就开一扇，
    /// 等它准备好再做，见 `route`。
    /// `windows`：找 Code 窗口的落点，测试换成假的；nil = App 里的 `CodeWindowRouter`。
    @MainActor
    static func live(settings: RemoteControlSettings, windows: CodeWindowLookup? = nil) -> RemoteCodeTabActor {
        RemoteCodeTabActor { [weak settings] action in
            guard let settings else { return .failure(action, String(localized: "uTerm 正在退出")) }
            guard settings.isLocalShellEnabled else {
                return .failure(action, String(localized: "Mac 未开启「允许打开本机终端」。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
            }
            return await route(action, windows: windows ?? .live)
        }
    }

    /// 按 `action.server` 找那台主机的 Code 窗口：没带或是本机的找本机的，SSH 主机的找那台主机的（绝不落到本机上）。
    ///
    /// - 「重新开始」「移到终端窗口」：那扇 Code 窗口里跑着那个会话才做，否则回「会话已经不在了」。
    /// - 「继续」「新会话」：那台主机的 Code 窗口没开就开一扇（同 Mac 上点「打开 Code」），等它准备好再做。
    @MainActor
    static func route(_ action: RemoteCodeTabAction, windows: CodeWindowLookup,
                      historyWait: Duration? = nil) async -> RemoteCodeTabActionResult {
        guard let kind = action.knownAction else { return .failure(action, LocalShellCodeTabText.unknownAction) }
        let host = action.sshServer.map(CodeWindowHost.server) ?? .local
        switch kind {
        case .restart, .moveToTab:
            guard let session = action.session, let actor = windows.existing(host)?.codeActionHost,
                  actor.codeTabHolding(session) != nil else {
                return .failure(action, LocalShellCodeTabText.sessionGone)
            }
            return await actor.performCodeTabAction(action, historyWait: historyWait)
        case .resume, .start:
            var window = windows.existing(host)
            if window == nil { window = await windows.open(host, action.directory) }
            guard let actor = window?.codeActionHost else {
                return .failure(action, LocalShellCodeTabText.windowFailed)
            }
            return await actor.performCodeTabAction(action, historyWait: historyWait)
        }
    }
}

/// 64 号消息找 Code 窗口：开着的（按主机），没开就开一扇、等它准备好。测试换成假的。
@MainActor
struct CodeWindowLookup {
    var existing: @MainActor (CodeWindowHost) -> TerminalWindowModel?
    var open: @MainActor (CodeWindowHost, _ directory: String?) async -> TerminalWindowModel?

    static var live: CodeWindowLookup {
        CodeWindowLookup(existing: { CodeWindowRouter.shared.model(for: $0) },
                         open: { host, directory in
                             await CodeWindowRouter.shared.openAndWait(host, directory: directory, forRemote: true)
                         })
    }
}

/// 能在它的 Code 里替设备做事的一边：本机的 Code 窗口（`LocalShellWindowModel`），SSH 主机的 Code 窗口
///（`WorkspaceModel`）。做法两边一样（`performCodeTabAction`），只是标签树不同。
@MainActor
protocol CodeTabActionHost: AnyObject {
    /// 跑着 `session` 这个会话的 Code：窗格 id 与它的模型。
    func codeTabHolding(_ session: UUID) -> (tabID: UUID, code: CodeTabModel)?
    /// 把 Code 切到前台。
    func activateCodeTab(_ tabID: UUID)
    /// 「移到终端窗口」。返回挪出来没有。
    @discardableResult
    func moveCodeRunToTab(_ runID: UUID, fromCodeTab tabID: UUID) -> Bool
    /// 做「继续」「新会话」的那个 Code，切到前台（已经有的不改它「新会话」的目录）；没有就新开一个（开在
    /// `action.directory`）。开不了为 nil。
    func codeTabForRemote(_ action: RemoteCodeTabAction) -> CodeTabModel?
}

extension CodeTabActionHost {
    /// 新开的 Code 等文件通道接好、列表列出来的上限（`CodeTabModel.waitForHistory`）。
    static var codeTabHistoryWait: Duration { .seconds(10) }

    /// 在这个窗口的 Code 里做设备请的一件事，回做完之后的那个会话或失败原因。Mac 上照本机点的那样显示：
    /// 右边是那个会话（「移到终端窗口」切到终端窗口里挪过去的那个标签）。窗口里还没有 Code 窗格时，「继续」
    /// 「新会话」先开一个，等它接好列表再做。做完照常推 63 / 20 号消息（注册表的观察）。`historyWait` 为 nil 时等
    /// `codeTabHistoryWait`。
    func performCodeTabAction(_ action: RemoteCodeTabAction, historyWait: Duration? = nil) async
        -> RemoteCodeTabActionResult {
        guard let kind = action.knownAction else { return .failure(action, LocalShellCodeTabText.unknownAction) }
        switch kind {
        case .restart:
            guard let id = action.session, let (tabID, code) = codeTabHolding(id),
                  let old = code.runs.first(where: { $0.id == id }) else {
                return .failure(action, LocalShellCodeTabText.sessionGone)
            }
            guard old.isEnded else { return .failure(action, LocalShellCodeTabText.stillRunning) }
            guard let run = code.restart(id) else { return .failure(action, LocalShellCodeTabText.restartFailed) }
            activateCodeTab(tabID)
            code.selectRun(run.id)
            return .success(action, session: run.id)
        case .moveToTab:
            guard let id = action.session, let (tabID, _) = codeTabHolding(id) else {
                return .failure(action, LocalShellCodeTabText.sessionGone)
            }
            guard moveCodeRunToTab(id, fromCodeTab: tabID), codeTabHolding(id) == nil else {
                return .failure(action, LocalShellCodeTabText.moveFailed)
            }
            return .success(action, session: id)
        case .resume, .start:
            guard let tool = action.tool.flatMap(AgentHistoryTool.init(rawValue:)) else {
                return .failure(action, LocalShellCodeTabText.unsupportedTool)
            }
            guard let code = codeTabForRemote(action),
                  await code.waitForHistory(timeout: historyWait ?? Self.codeTabHistoryWait) != nil else {
                return .failure(action, LocalShellCodeTabText.notReady)
            }
            if kind == .resume {
                // 旧版设备只会接着看终端：在 `agentd` 里跑着的给不了，说清楚。
                if let id = action.sessionID, code.isRunningAsChat(AgentHistoryPinKey(tool: tool, sessionID: id)) {
                    return .failure(action, LocalShellCodeTabText.runningAsChat)
                }
                guard let run = code.resume(path: action.path, tool: tool, sessionID: action.sessionID,
                                            directory: action.directory) else {
                    return .failure(action, LocalShellCodeTabText.resumeFailed)
                }
                return .success(action, session: run.id)
            }
            guard let directory = action.directory ?? code.newSessionDirectory else {
                return .failure(action, LocalShellCodeTabText.noDirectory)
            }
            guard let run = code.startNewSession(tool: tool, in: directory) else {
                return .failure(action, LocalShellCodeTabText.startFailed)
            }
            return .success(action, session: run.id)
        }
    }
}

extension LocalShellWindowModel: CodeTabActionHost {
    /// 这个窗口里有 Code。
    var hasCodeTab: Bool { tabs.panes.contains { $0.payload.codeTab != nil } }

    func codeTabHolding(_ session: UUID) -> (tabID: UUID, code: CodeTabModel)? {
        codeTab(running: session).map { ($0.tab.id, $0.code) }
    }

    func codeTabForRemote(_ action: RemoteCodeTabAction) -> CodeTabModel? {
        let id = hasCodeTab ? focusCodeTab(directory: nil) : Optional(openCodeTab(directory: action.directory))
        return id.flatMap { tabs.pane($0)?.payload.codeTab }
    }

    func activateCodeTab(_ id: UUID) {
        tabs.activatePane(id)
    }
}

/// 回给设备的失败原因。
@MainActor
enum LocalShellCodeTabText {
    static var unknownAction: String {
        String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试")
    }
    static var sessionGone: String { String(localized: "这个会话已经不在 Mac 的 Code 里了") }
    static var runningAsChat: String {
        String(localized: "这个会话正在 Mac 的 Code 里运行。把这台设备上的 uTerm 更新到最新版后，可以在这里接着聊。",
               comment: "旧版手机请 Mac 继续一个会话")
    }
    static var stillRunning: String { String(localized: "这个会话还在运行，结束之后才能重新开始") }
    static var restartFailed: String { String(localized: "Mac 上没能重新开始这个会话") }
    static var moveFailed: String { String(localized: "Mac 上没能把这个会话移到终端窗口") }
    static var unsupportedTool: String { String(localized: "Mac 上的 uTerm 不支持这种编码工具") }
    static var notReady: String { String(localized: "Mac 上的 Code 还没准备好，稍后再试") }
    static var windowFailed: String { String(localized: "Mac 上没能打开 Code，稍后再试") }
    static var resumeFailed: String { String(localized: "Mac 上没能继续这个会话") }
    static var noDirectory: String { String(localized: "要先选一个目录才能新开会话") }
    static var startFailed: String { String(localized: "Mac 上没能在这个目录里新开会话") }
}
