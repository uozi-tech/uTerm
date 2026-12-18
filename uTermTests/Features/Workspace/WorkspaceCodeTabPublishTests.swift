import UPaneGroups
import XCTest
@testable import uTerm

/// SSH 主机的 Code 窗口把它的 Code 报给远控（63 号消息的来源，`WorkspaceModel.remoteCodeTabs` →
/// `TerminalSessionRegistry.codeTabs`）：哪台主机、哪些会话归它、结束了没有（跨窗口，同本机的一起算，不报位置）、
/// 挪出去 / 在 Mac 上结束（8 号消息走的那条）之后、窗口关了之后。本机的见 `CodeTabRemotePublishTests`，老设备只认
/// 本机的那个（`mirrored()`）。会话接假后端，不连真主机。
@MainActor
final class WorkspaceCodeTabPublishTests: XCTestCase {
    private var rigs: [SSHCodeTabWindowRig] = []
    private var locals: [LocalCodeWindowRig] = []

    override func tearDown() async throws {
        for rig in rigs { rig.dispose() }
        for rig in locals { rig.dispose() }
        rigs = []
        locals = []
        try await super.tearDown()
    }

    private func sshWindow(_ registry: TerminalSessionRegistry, host: UUID = UUID(), name: String = "prod-web")
        -> SSHCodeTabWindowRig {
        let rig = SSHCodeTabWindowRig(registry: registry, host: host, hostName: name)
        rigs.append(rig)
        return rig
    }

    /// 本机的 Code 窗口（同 `CodeWindowView` 的登记）。
    private func localWindow(_ registry: TerminalSessionRegistry) -> LocalShellWindowModel {
        let rig = LocalCodeWindowRig(registry: registry, startShell: { pane in
            Task { await pane.session.connect(using: MockBackend()) }
        })
        locals.append(rig)
        return rig.model
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func test_ssh_code_tab_is_published_with_its_host_after_the_local_window() async throws {
        let registry = TerminalSessionRegistry()
        let local = localWindow(registry)
        let shell = local.addTab()
        let localCodeID = local.openCodeTab(directory: "/tmp")
        let ssh = sshWindow(registry)
        let made1 = await ssh.openTerminal()
        let terminal = try XCTUnwrap(made1)
        let made2 = await ssh.openCodeTab(directory: "/srv/shop")
        let (codeID, code) = try XCTUnwrap(made2)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, in: "/srv/shop"))
        let registered = await ssh.waitForRegistration(run.id)
        let shellUp = await waitUntil { registry.entries.contains { $0.id == shell } }
        XCTAssertTrue(registered && shellUp)

        let tabs = registry.codeTabs()
        XCTAssertEqual(tabs.map(\.id), [localCodeID, codeID], "窗口按登记的先后")
        let info = try XCTUnwrap(tabs.last)
        XCTAssertEqual(info.serverID, ssh.host, "主机是那台的 ServerProfile")
        XCTAssertEqual(info.serverName, "prod-web")
        XCTAssertEqual(info.directory, "/srv/shop")
        XCTAssertEqual(info.runs.map(\.session), [run.id])
        XCTAssertEqual(info.runs.first?.tool, AgentHistoryTool.claude.rawValue)
        XCTAssertEqual(info.runs.first?.directory, "/srv/shop")
        XCTAssertNil(info.runs.first?.endedAt)
        XCTAssertEqual(info.selectedRun, run.id)
        XCTAssertNil(info.slot, "Code 是独立窗口，不报位置")
        XCTAssertNil(tabs.first?.slot)
        XCTAssertEqual(registry.orderedEntries().map(\.id).prefix(2), [shell, terminal])

        // 老设备只镜像本机的；按主机的各一个。
        XCTAssertEqual(tabs.mirrored()?.id, localCodeID)
        XCTAssertEqual(tabs.mirrored(serverID: ssh.host)?.id, codeID)
        XCTAssertEqual(tabs.mirroredPerHost.map(\.id), [localCodeID, codeID])

        // 标签换了先后：照样不报位置。
        let terminalTab = try XCTUnwrap(ssh.workspace.terminalTabs.panes.first { $0.payload.id == terminal }?.id)
        let codeTab = try XCTUnwrap(ssh.workspace.terminalTabs.panes.first { $0.payload.id == codeID }?.id)
        ssh.workspace.terminalTabs.arrangeTabs(by: [codeTab, terminalTab]) { $0.id }
        XCTAssertNil(registry.codeTabs().last?.slot)
    }

    /// 两扇窗口、两台主机：各报各的，都不报位置。
    func test_each_host_window_publishes_its_own_code_tab() async throws {
        let registry = TerminalSessionRegistry()
        let first = sshWindow(registry, name: "web")
        let second = sshWindow(registry, name: "db")
        let made3 = await first.openTerminal()
        let a = try XCTUnwrap(made3)
        let made4 = await second.openTerminal()
        let b = try XCTUnwrap(made4)
        let made5 = await first.openCodeTab(directory: "/srv/web")
        let (firstCode, _) = try XCTUnwrap(made5)
        let made6 = await second.openCodeTab(directory: "/srv/db")
        let (secondCode, _) = try XCTUnwrap(made6)

        let tabs = registry.codeTabs()
        XCTAssertEqual(tabs.map(\.id), [firstCode, secondCode])
        XCTAssertEqual(tabs.map(\.serverID), [first.host, second.host])
        XCTAssertEqual(tabs.map(\.serverName), ["web", "db"])
        XCTAssertEqual(tabs.map(\.slot), [nil, nil])
        XCTAssertEqual(registry.orderedEntries().map(\.id), [a, b])
        XCTAssertNil(tabs.mirrored(), "没有本机的：老设备什么都不镜像")
    }

    /// 程序退出：会话留着、标成已结束；「移到终端窗口」：不再归 Code；Mac 上结束会话（手机「结束会话」的 8 号消息走
    /// `requestClose` → `closeTerminal` → `CodeTabModel.end`）：从 Code 里拿掉、断开。窗口关了一并撤掉。
    func test_ended_detached_and_closed_runs() async throws {
        let registry = TerminalSessionRegistry()
        let ssh = sshWindow(registry)
        let made7 = await ssh.openCodeTab(directory: "/srv/shop")
        let (codeID, code) = try XCTUnwrap(made7)
        let exits = try XCTUnwrap(code.startNewSession(tool: .claude, in: "/srv/shop"))
        let moved = try XCTUnwrap(code.startNewSession(tool: .claude, in: "/srv/shop"))
        let closed = try XCTUnwrap(code.startNewSession(tool: .claude, in: "/srv/shop"))
        for run in [exits, moved, closed] {
            let up = await ssh.waitForRegistration(run.id)
            XCTAssertTrue(up)
        }
        XCTAssertEqual(registry.codeTabs().first?.runs.map(\.session), [exits.id, moved.id, closed.id])

        await ssh.backends[exits.id]?.emitExit()
        let exitPane = try XCTUnwrap(code.runs.first { $0.id == exits.id }?.terminal as? PaneModel)
        let down = await waitUntil { exitPane.session.connectionState == .disconnected }
        XCTAssertTrue(down)
        code.checkRuns()
        XCTAssertNotNil(registry.codeTabs().first?.runs.first { $0.session == exits.id }?.endedAt, "报了结束的时刻")

        let codeTab = try XCTUnwrap(ssh.workspace.terminalTabs.panes.first { $0.payload.id == codeID }?.id)
        ssh.workspace.moveCodeRunToTab(moved.id, fromCodeTab: codeTab)
        XCTAssertEqual(registry.codeTabs().first?.runs.map(\.session), [exits.id, closed.id])
        XCTAssertNil(registry.codeTabs().first?.slot)
        XCTAssertEqual(ssh.sentToTerminalWindow.count, 1, "挪出去的标签交给终端窗口")

        let backend = try XCTUnwrap(ssh.backends[closed.id])
        XCTAssertTrue(registry.requestClose(sessionID: closed.id), "8 号消息走的那条找得到它的窗口")
        XCTAssertEqual(registry.codeTabs().first?.runs.map(\.session), [exits.id])
        XCTAssertFalse(registry.entries.contains { $0.id == closed.id }, "注销了")
        var backendClosed = false
        for _ in 0..<300 where !backendClosed {
            backendClosed = await backend.didClose
            if !backendClosed { try? await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(backendClosed, "连接断开")
        XCTAssertEqual(registry.codeTabs().first?.id, codeID, "Code 还在")

        registry.forgetWindow(ssh.windowID)
        XCTAssertEqual(registry.codeTabs(), [])
    }

    /// 窗口关掉（`dispose` 抹掉它在注册表里的入口）：不再报。
    func test_disposed_window_publishes_nothing() async throws {
        let registry = TerminalSessionRegistry()
        let ssh = sshWindow(registry)
        let made8 = await ssh.openCodeTab(directory: "/srv/shop")
        XCTAssertNotNil(made8)
        XCTAssertEqual(registry.codeTabs().count, 1)
        ssh.dispose()
        XCTAssertEqual(registry.codeTabs(), [])
    }
}
