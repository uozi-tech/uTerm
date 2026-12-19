import UPaneGroups
import XCTest
@testable import uTerm

/// 设备请 Mac 在某台 SSH 主机的 Code 里做事（64 号消息带 `server`）：`RemoteCodeTabActor.route` 按主机找那台主机的
/// Code 窗口（每台主机一扇）。继续、新会话（窗口开着的、要新开一扇的）、重新开始、移到终端窗口；那台主机的 Code 窗口
/// 没开时开一扇、开不出来回错误，绝不落到本机上；`server` 没带或是本机的交给本机的 Code 窗口；开关没开时一律拒绝。
/// 会话接假后端，不连真主机。
@MainActor
final class WorkspaceCodeTabActionTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private static let shop = "/srv/shop"

    private var rigs: [SSHCodeTabWindowRig] = []
    private var locals: [LocalCodeWindowRig] = []
    private let windows = CodeWindowFakeLookup()

    override func tearDown() async throws {
        for rig in rigs { rig.dispose() }
        for rig in locals { rig.dispose() }
        rigs = []
        locals = []
        try await super.tearDown()
    }

    /// 一台 SSH 主机的 Code 窗口（开着，落点找得到它）。
    private func sshWindow(_ registry: TerminalSessionRegistry, name: String = "prod-web",
                           host: UUID = UUID()) -> SSHCodeTabWindowRig {
        let rig = SSHCodeTabWindowRig(registry: registry, host: host, hostName: name)
        rigs.append(rig)
        windows.windows[.server(rig.host)] = rig.window
        return rig
    }

    /// 本机的 Code 窗口（开着）。
    private func localWindow(_ registry: TerminalSessionRegistry) -> LocalShellWindowModel {
        let rig = LocalCodeWindowRig(registry: registry, startShell: { pane in
            Task { await pane.session.connect(using: MockBackend()) }
        })
        locals.append(rig)
        windows.windows[.local] = rig.window
        return rig.model
    }

    /// 同 `RemoteCodeTabActor.live` 的分流（开关之后那一步），Code 窗口由测试给（`windows`）。
    private func route(_ action: RemoteCodeTabAction, historyWait: Duration? = nil) async -> RemoteCodeTabActionResult {
        await RemoteCodeTabActor.route(action, windows: windows.lookup, historyWait: historyWait)
    }

    private func session(_ id: String) -> Session {
        Session(id: id, projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "修登录页",
                modifiedAt: Date().addingTimeInterval(-600))
    }

    private func success(_ result: RemoteCodeTabActionResult, _ action: RemoteCodeTabAction,
                         file: StaticString = #filePath, line: UInt = #line) throws -> UUID {
        XCTAssertEqual(result.requestID, action.requestID, file: file, line: line)
        XCTAssertNil(result.error, file: file, line: line)
        return try XCTUnwrap(result.session, "没做成：\(result.error ?? "")", file: file, line: line)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    // MARK: 继续 / 新会话

    /// 两台主机各一扇 Code 窗口、本机也有：只交给 `server` 那台的，前台切回它的 Code。
    func test_start_and_resume_go_to_the_code_tab_of_that_host_only() async throws {
        let registry = TerminalSessionRegistry()
        let local = localWindow(registry)
        let localCode = try XCTUnwrap(local.tabs.pane(local.openCodeTab(directory: Self.shop))?.payload.codeTab)
        let other = sshWindow(registry, name: "db")
        let made1 = await other.openCodeTab(directory: Self.shop)
        let (_, otherCode) = try XCTUnwrap(made1)
        let ssh = sshWindow(registry)
        let made2 = await ssh.openTerminal()
        let terminal = try XCTUnwrap(made2)
        let fakeSessions = [session("a")]
        let made3 = await ssh.openCodeTab(directory: Self.shop, sessions: fakeSessions)
        let (codeID, code) = try XCTUnwrap(made3)
        ssh.workspace.revealTerminal(paneID: terminal)   // 前台是别的标签：做完要切回 Code

        let start = RemoteCodeTabAction(action: .start, tab: codeID, tool: AgentHistoryTool.claude.rawValue,
                                        directory: Self.shop, server: ssh.host)
        let started = try success(await route(start), start)
        XCTAssertEqual(code.runs.map(\.id), [started])
        XCTAssertEqual(ssh.workspace.terminalTabs.activePane?.payload.id, codeID, "Mac 上切到 Code")
        XCTAssertTrue(otherCode.runs.isEmpty, "别的主机的不动")
        XCTAssertTrue(localCode.runs.isEmpty, "本机的不动")
        let published = await waitUntil {
            registry.codeTabs().first { $0.serverID == ssh.host }?.runs.map(\.session) == [started]
        }
        XCTAssertTrue(published, "63 号消息里有新会话")

        let history = try XCTUnwrap(code.history)
        let path = try XCTUnwrap(history.files.first?.path)
        let resume = RemoteCodeTabAction(action: .resume, tab: codeID, path: path, tool: AgentHistoryTool.claude.rawValue,
                                         sessionID: "a", directory: Self.shop, server: ssh.host)
        let resumed = try success(await route(resume), resume)
        XCTAssertEqual(code.runs.map(\.id), [started, resumed])
        XCTAssertEqual(code.runs.last?.path, path)
        XCTAssertTrue(otherCode.runs.isEmpty)
        XCTAssertTrue(localCode.runs.isEmpty)
    }

    /// 那台主机的 Code 窗口没开：开一扇（新会话的目录交给它），等它开好、列表接好再起会话；别的主机的窗口不碰。
    func test_start_opens_the_code_window_of_that_host() async throws {
        let registry = TerminalSessionRegistry()
        let other = sshWindow(registry, name: "db")
        let host = UUID()
        var opened: SSHCodeTabWindowRig?
        windows.make = { [unowned self] made, _ in
            guard made == .server(host) else { return nil }
            let rig = SSHCodeTabWindowRig(registry: registry, host: host, hostName: "prod-web")
            self.rigs.append(rig)
            // 同 `CodeWindowView`：窗口一开就开出 Code 窗格。
            rig.window.openCode(directory: Self.shop, hostName: "prod-web")
            opened = rig
            return rig.window
        }

        let action = RemoteCodeTabAction(action: .start, tab: UUID(), tool: AgentHistoryTool.claude.rawValue,
                                         directory: Self.shop, server: host)
        let task = Task { await self.route(action) }
        let appeared = await waitUntil { opened != nil }
        XCTAssertTrue(appeared)
        let rig = try XCTUnwrap(opened)
        let made6 = await rig.installHistoryWhenOpened(directory: Self.shop)
        let code = try XCTUnwrap(made6)
        let id = try success(await task.value, action)
        XCTAssertEqual(windows.opened.map(\.host), [.server(host)], "开了一扇")
        XCTAssertEqual(windows.opened.first?.directory, Self.shop)
        XCTAssertEqual(code.runs.map(\.id), [id])
        XCTAssertEqual(code.hostName, "prod-web")
        XCTAssertEqual(code.newSessionDirectory, Self.shop)
        XCTAssertNil(other.workspace.codeTabID(of: host), "别的主机的窗口不碰")
        XCTAssertNil(other.workspace.codeTabID(of: other.host))
        let ownerTab = try XCTUnwrap(rig.workspace.codeTabID(of: host))
        XCTAssertEqual(registry.codeTabs().map(\.id), [ownerTab])
        XCTAssertEqual(registry.codeTabs().first?.serverID, host)

        // 再来一次：窗口开着了，不再开。
        let again = RemoteCodeTabAction(action: .start, tool: AgentHistoryTool.claude.rawValue, directory: Self.shop,
                                        server: host)
        _ = try success(await route(again), again)
        XCTAssertEqual(windows.opened.count, 1)
    }

    /// Code 窗口开着、Code 窗格还没开出来（窗口刚出现）：在这扇窗口里开。
    func test_window_bound_to_the_host_can_open_its_code_tab() async throws {
        let registry = TerminalSessionRegistry()
        let ssh = sshWindow(registry)
        ssh.workspace.bindDefaultServer(id: ssh.host, title: "prod-web")
        let action = RemoteCodeTabAction(action: .start, tool: AgentHistoryTool.claude.rawValue,
                                         directory: Self.shop, server: ssh.host)
        let result = await route(action, historyWait: .milliseconds(200))
        XCTAssertEqual(result.error, LocalShellCodeTabText.notReady, "列表没接上就报没准备好")
        XCTAssertNotNil(ssh.workspace.codeTabID(of: ssh.host), "Code 开在这扇窗口")
    }

    /// 那台主机的 Code 窗口开不出来：回错误，不在本机的 Code 里开（本机开着 Code 窗口也不碰）。
    func test_code_window_that_cannot_open_fails_without_touching_the_local_one() async throws {
        let registry = TerminalSessionRegistry()
        let local = localWindow(registry)
        let localCodeID = local.openCodeTab(directory: Self.shop)
        let localCode = try XCTUnwrap(local.tabs.pane(localCodeID)?.payload.codeTab)
        localCode.install(await SSHCodeTabWindowRig.connection(directory: Self.shop, sessions: []))
        let other = sshWindow(registry, name: "db")
        let made7 = await other.openTerminal()
        XCTAssertNotNil(made7)
        let tabsBefore = local.tabs.panes.map(\.id)
        windows.make = { _, _ in nil }

        let host = UUID()
        for action in [RemoteCodeTabAction(action: .start, tab: localCodeID, tool: AgentHistoryTool.claude.rawValue,
                                           directory: Self.shop, server: host),
                       RemoteCodeTabAction(action: .resume, path: "/x.jsonl", tool: AgentHistoryTool.claude.rawValue,
                                           sessionID: "a", directory: Self.shop, server: host)] {
            let result = await route(action)
            XCTAssertEqual(result.requestID, action.requestID)
            XCTAssertNil(result.session)
            XCTAssertEqual(result.error, LocalShellCodeTabText.windowFailed)
        }
        XCTAssertEqual(windows.opened.map(\.host), [.server(host), .server(host)], "试着开的是那台主机的")
        XCTAssertTrue(localCode.runs.isEmpty, "本机的 Code 里没起会话")
        XCTAssertEqual(local.tabs.panes.map(\.id), tabsBefore)
        XCTAssertNil(other.workspace.codeTabID(of: other.host), "别的主机的窗口不开 Code")
        XCTAssertNil(other.workspace.codeTabID(of: host))
    }

    // MARK: 重新开始 / 移到终端窗口

    func test_restart_and_move_find_the_run_in_that_hosts_window() async throws {
        let registry = TerminalSessionRegistry()
        _ = localWindow(registry)   // 本机的 Code 窗口也开着：不碰它
        let ssh = sshWindow(registry)
        let made8 = await ssh.openCodeTab(directory: Self.shop)
        let (codeID, code) = try XCTUnwrap(made8)
        let first = try XCTUnwrap(code.startNewSession(tool: .claude, in: Self.shop))
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, in: "/srv/infra"))
        let up = await ssh.waitForRegistration(first.id)
        XCTAssertTrue(up)

        let running = RemoteCodeTabAction(action: .restart, tab: codeID, session: first.id, server: ssh.host)
        let stillRunning = await route(running)
        XCTAssertEqual(stillRunning.error, LocalShellCodeTabText.stillRunning)

        await ssh.backends[first.id]?.emitExit()
        let pane = try XCTUnwrap(first.terminal as? PaneModel)
        let down = await waitUntil { pane.session.connectionState == .disconnected }
        XCTAssertTrue(down)
        code.checkRuns()
        XCTAssertEqual(code.runs.first?.isEnded, true)

        // 主机不对、没带主机（老设备，当本机的做）：找不到它，也不为它开窗口。
        windows.make = { _, _ in XCTFail("「重新开始」不开窗口"); return nil }
        let wrongHost = RemoteCodeTabAction(action: .restart, tab: codeID, session: first.id, server: UUID())
        let wrong = await route(wrongHost)
        XCTAssertEqual(wrong.error, LocalShellCodeTabText.sessionGone)
        let asLocal = RemoteCodeTabAction(action: .restart, tab: codeID, session: first.id)
        let local1 = await route(asLocal)
        XCTAssertEqual(local1.error, LocalShellCodeTabText.sessionGone)
        XCTAssertEqual(code.runs.map(\.id), [first.id, second.id], "没动")

        let restart = RemoteCodeTabAction(action: .restart, tab: codeID, session: first.id, server: ssh.host)
        let restarted = try success(await route(restart), restart)
        XCTAssertNotEqual(restarted, first.id)
        XCTAssertEqual(code.runs.map(\.id), [restarted, second.id], "新的放在旧的位置上")
        XCTAssertEqual(code.detail, .terminal(restarted), "Mac 上右边是新的")
        XCTAssertEqual(ssh.workspace.terminalTabs.activePane?.payload.id, codeID)

        let move = RemoteCodeTabAction(action: .moveToTab, tab: codeID, session: second.id, server: ssh.host)
        let moved = await route(move)
        XCTAssertEqual(try success(moved, move), second.id, "同一个会话")
        XCTAssertEqual(code.runs.map(\.id), [restarted])
        let tab = try XCTUnwrap(ssh.workspace.terminalTabs.tabID(ofPane: second.id), "成了普通终端标签页")
        XCTAssertEqual(ssh.sentToTerminalWindow, [tab], "交给终端窗口")
        XCTAssertEqual(registry.codeTabs().first?.runs.map(\.session), [restarted])
        let again = await route(move)
        XCTAssertEqual(again.error, LocalShellCodeTabText.sessionGone, "已经挪出去了")
    }

    // MARK: 本机、开关

    /// `server` 是本机的那个 id：同没带一样交给本机的 Code 窗口，SSH 主机的不碰。
    func test_local_server_id_is_the_local_shell() async throws {
        let registry = TerminalSessionRegistry()
        let local = localWindow(registry)
        let localCodeID = local.openCodeTab(directory: Self.shop)
        let localCode = try XCTUnwrap(local.tabs.pane(localCodeID)?.payload.codeTab)
        localCode.install(await SSHCodeTabWindowRig.connection(directory: Self.shop, sessions: []))
        let ssh = sshWindow(registry)
        let made9 = await ssh.openCodeTab(directory: Self.shop)
        let (_, sshCode) = try XCTUnwrap(made9)

        for server in [nil, RemoteConstants.localShellServerID] {
            let action = RemoteCodeTabAction(action: .start, tab: localCodeID, tool: AgentHistoryTool.claude.rawValue,
                                             directory: Self.shop, server: server)
            XCTAssertNil(action.sshServer)
            let id = try success(await route(action), action)
            XCTAssertTrue(localCode.runs.contains { $0.id == id })
        }
        XCTAssertEqual(localCode.runs.count, 2)
        XCTAssertTrue(sshCode.runs.isEmpty, "SSH 主机的不碰")
    }

    /// 「允许打开本机终端」没开：SSH 主机的也拒绝（同一个开关）。
    func test_switch_off_refuses_ssh_host_actions_too() async throws {
        let registry = TerminalSessionRegistry()
        let ssh = sshWindow(registry)
        let made10 = await ssh.openCodeTab(directory: Self.shop)
        let (codeID, code) = try XCTUnwrap(made10)
        let suite = "WorkspaceCodeTabActionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RemoteControlSettings(defaults: defaults)
        // 2026-12 起这个开关默认开：关掉它才是这条用例要看的情形。
        settings.isLocalShellEnabled = false
        let actor = RemoteCodeTabActor.live(settings: settings, windows: windows.lookup)
        let action = RemoteCodeTabAction(action: .start, tab: codeID, tool: AgentHistoryTool.claude.rawValue,
                                         directory: Self.shop, server: ssh.host)
        let result = await actor.perform(action)
        XCTAssertNil(result.session)
        XCTAssertTrue(result.error?.contains("允许打开本机终端") == true, result.error ?? "")
        XCTAssertTrue(code.runs.isEmpty)

        settings.isLocalShellEnabled = true
        let id = try success(await actor.perform(action), action)
        XCTAssertEqual(code.runs.map(\.id), [id], "打开之后照常做")
    }
}
