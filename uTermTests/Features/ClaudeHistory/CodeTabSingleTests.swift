import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 一台主机只有一处 Code：整个 App 每台主机至多一扇 Code 窗口（`CodeWindowRouter`，这台 Mac 算一台），再开就带到前台、
/// 在那扇里做；一扇 Code 窗口里只有一个 Code 窗格，再开就切过去，要了目录的同新开时一样记成「新会话」的目录、列表定位过去，
/// 右边正跑着的会话不动。之前存下的布局里一台主机有几处 Code 的，接回后并成一个（会话一个不少）。
///
/// 不起真 shell / 真 SSH：本机的 shell 不启动，SSH 的窗格不连。
@MainActor
final class CodeTabSingleTests: XCTestCase {
    private static let shop = "/Users/me/shop"
    private static let blog = "/Users/me/blog"
    private let registry = TerminalSessionRegistry()

    private func localModel(windowID: UUID = UUID()) -> LocalShellWindowModel {
        let model = LocalShellWindowModel(startShell: { _ in })
        model.attach(TerminalSessionRegistrar(registry: registry, windowID: windowID,
                                              windowKind: TerminalWindowKind.terminal))
        return model
    }

    private func workspace(windowID: UUID = UUID(), kind: String = TerminalWindowKind.terminal) -> WorkspaceModel {
        let workspace = WorkspaceModel()
        workspace.attachSessionRegistry(registry, windowID: windowID, windowKind: kind)
        return workspace
    }

    private func codeTabs(_ model: LocalShellWindowModel) -> [UUID] {
        model.tabs.panes.filter { $0.payload.codeTab != nil }.map(\.id)
    }

    private func codeTabs(_ workspace: WorkspaceModel, host: UUID? = nil) -> [UUID] {
        workspace.terminalTabs.panes
            .filter { $0.payload.codeTab != nil && (host == nil || $0.payload.serverProfileID == host) }
            .map(\.id)
    }

    // MARK: 一扇 Code 窗口里

    func testLocalSecondOpenFocusesTheExistingCodeTabAndTakesTheDirectory() throws {
        let model = localModel()
        let codeID = model.openCodeTab(directory: Self.shop)
        let code = try XCTUnwrap(model.tabs.pane(codeID)?.payload.codeTab)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        XCTAssertEqual(code.detail, .terminal(run.id))

        // 终端窗口里另一个 shell（在别的目录）再按一次 Code：带着那个 shell 的目录来。
        XCTAssertEqual(model.openCodeTab(directory: Self.blog), codeID, "已经有了：切过去，不再开")
        XCTAssertEqual(codeTabs(model), [codeID])
        XCTAssertEqual(model.active?.id, codeID)
        XCTAssertEqual(code.newSessionDirectory, Self.blog, "要的目录同新开时一样记成「新会话」的目录")
        XCTAssertEqual(code.reveal?.directory, Self.blog, "列表定位到那个目录")
        XCTAssertEqual(code.detail, .terminal(run.id), "右边正跑着的会话不动")
        XCTAssertEqual(code.runs.map(\.id), [run.id])

        // 不带目录（菜单「Code」、控制台）只是切过去。
        let reveal = code.reveal
        XCTAssertEqual(model.openCodeTab(directory: nil), codeID)
        XCTAssertEqual(code.newSessionDirectory, Self.blog, "不知道目录就不动")
        XCTAssertEqual(code.reveal, reveal)
        XCTAssertEqual(codeTabs(model), [codeID])
        model.disposeAll()
    }

    /// 终端窗口里「打开 Code」带的是前台 shell 的当前目录；前台不是 shell 时不带（不拿 Code 自己记着的目录再定位一次）。
    func testEntryDirectoryIsTheFrontShellsDirectory() throws {
        let model = localModel()
        let shell = model.addTab(directory: Self.shop)
        let pane = try XCTUnwrap(model.pane(shell))
        XCTAssertEqual(LocalShellWindowModel.codeDirectory(pane), Self.shop)
        let codeID = model.openCodeTab(directory: nil)
        XCTAssertNil(model.tabs.pane(codeID).flatMap { LocalShellWindowModel.codeDirectory($0.payload) })
        model.disposeAll()

        let workspace = workspace()
        let terminal = workspace.openServer(profileID: UUID(), title: "prod-web-01")
        XCTAssertNil(workspace.terminalTabs.pane(terminal).flatMap { WorkspaceModel.codeDirectory(of: $0.payload) },
                     "shell 没报过目录：不带")
        workspace.dispose()
    }

    /// Code 窗口不分屏：⌘D 落在 Code 窗口上什么都不开（终端窗口照旧分屏）。
    func testCodeWindowDoesNotSplit() throws {
        let window = TerminalWindowModel(role: .code(.local))
        let codeID = window.local.openCodeTab(directory: Self.shop)
        window.splitActivePane(direction: .horizontal)
        XCTAssertEqual(window.local.tabs.tab(try XCTUnwrap(window.local.tabs.tabID(ofPane: codeID)))?.groups.groupCount, 1)
        XCTAssertEqual(window.local.tabs.panes.count, 1)
        window.dispose(registry: nil, windowID: nil)
    }

    // MARK: 每台主机一扇 Code 窗口

    func testRouterOpensOneWindowPerHostAndReusesIt() throws {
        let router = CodeWindowRouter()
        var opened: [CodeWindowID] = []
        router.openWindow = { id, _ in opened.append(id) }
        let web = UUID()

        var ranLocal = 0
        router.open(.local, directory: Self.shop) { _ in ranLocal += 1 }
        router.open(.local, directory: Self.blog) { _ in ranLocal += 1 }
        XCTAssertEqual(opened.map(\.host), [.local], "还在开的那一扇等着，不另开")
        XCTAssertEqual(opened.first?.directory, Self.shop)

        let local = TerminalWindowModel(role: .code(.local))
        let steps = router.register(windowID: try XCTUnwrap(opened.first).id, host: .local, window: nil, model: local,
                                    adoptPending: { _ in })
        for step in steps { step(local) }
        XCTAssertEqual(ranLocal, 2, "开好了：等着的都做")

        router.open(.local) { model in
            XCTAssertTrue(model === local)
            ranLocal += 1
        }
        XCTAssertEqual(ranLocal, 3, "开着：直接在它里面做")
        XCTAssertEqual(opened.count, 1)

        router.open(.server(web)) { _ in }
        router.open(.pairedMac("studio")) { _ in }
        XCTAssertEqual(opened.map(\.host), [.local, .server(web), .pairedMac("studio")], "别的主机各开一扇")
        XCTAssertTrue(router.model(for: .local) === local)
        XCTAssertNil(router.model(for: .server(web)))

        // 关了：再开就开新的。
        router.unregister(windowID: try XCTUnwrap(opened.first).id)
        router.open(.local) { _ in }
        XCTAssertEqual(opened.filter { $0.host == .local }.count, 2)
        local.dispose(registry: nil, windowID: nil)
    }

    /// `CodeWindowID` 按主机比较：同一台主机再 `openWindow` 时 SwiftUI 带出开着的那一扇，不另开。
    func testWindowIDIsTheHost() {
        let a = CodeWindowID(host: .server(UUID()), directory: "/a")
        let b = CodeWindowID(host: a.host, directory: "/b")
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.hashValue, b.hashValue)
        XCTAssertNotEqual(a, CodeWindowID(host: .local))
        XCTAssertEqual(CodeWindowHost(serverID: LocalShellIdentity.serverID), .local)
        XCTAssertEqual(CodeWindowHost.local.serverID, LocalShellIdentity.serverID)
    }

    /// 已经开着、接回上次会话的另一个窗口 id 送到这台主机：并进开着的这一扇，不再开。
    func testRestoredWindowIDOfAnOpenHostIsAdoptedByIt() throws {
        let router = CodeWindowRouter()
        var opened: [CodeWindowID] = []
        router.openWindow = { id, _ in opened.append(id) }
        let window = TerminalWindowModel(role: .code(.local))
        let windowID = UUID()
        var adopted: [UUID] = []
        router.register(windowID: windowID, host: .local, window: nil, model: window, adoptPending: { adopted.append($0) })
        let restored = UUID()
        router.open(.local, windowID: restored)
        XCTAssertEqual(adopted, [restored])
        XCTAssertTrue(opened.isEmpty)
        window.dispose(registry: nil, windowID: nil)
    }

    func testWorkspaceOpensOneCodeTabPerHost() throws {
        let workspace = workspace()
        let web = UUID(), db = UUID()
        let webCode = workspace.openCodeTab(serverID: web, hostName: "prod-web-01", directory: nil)
        let code = try XCTUnwrap(workspace.terminalTabs.pane(webCode)?.payload.codeTab)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/srv/shop"))

        let dbCode = workspace.openCodeTab(serverID: db, hostName: "prod-db-01", directory: nil)
        XCTAssertNotEqual(dbCode, webCode, "另一台主机：另开一个")
        XCTAssertEqual(workspace.terminalTabs.pane(dbCode)?.payload.serverProfileID, db)

        XCTAssertEqual(workspace.openCodeTab(serverID: web, hostName: "prod-web-01", directory: "/srv/blog"), webCode,
                       "同一台：切过去")
        XCTAssertEqual(codeTabs(workspace, host: web), [webCode])
        XCTAssertEqual(codeTabs(workspace).count, 2)
        XCTAssertEqual(workspace.terminalTabs.activePane?.id, webCode)
        XCTAssertEqual(code.newSessionDirectory, "/srv/blog")
        XCTAssertEqual(code.reveal?.directory, "/srv/blog")
        XCTAssertEqual(code.runs.map(\.id), [run.id], "右边正跑着的会话不动")
        workspace.dispose()
    }

    // MARK: 之前存下的布局

    /// 旧版的终端窗口里一台主机有过两处 Code：接回时两处都开回来，Code 窗口里并成一个（`consolidateCode`），
    /// 会话一个不少、都还跑着，第一处的选中不变。
    func testLegacyLocalLayoutWithTwoCodeTabsMergesIntoOne() throws {
        let shell = UUID(), runA = UUID(), runB = UUID(), codeA = UUID(), codeB = UUID()
        func record(_ id: UUID, run: UUID, directory: String) -> CodeTabRecord {
            CodeTabRecord(id: id, directory: directory,
                          runs: [CodeRunRecord(session: run, tool: .claude, sessionID: nil, directory: directory,
                                               startedAt: Date())],
                          selectedRun: run)
        }
        let layout = HeldSessionLayout(
            revision: 1,
            tree: UPaneGroupsSnapshot(root: .leaf(groupIndex: 0),
                                      groups: [.init(tabs: [shell, codeA, codeB], activeIndex: 0)], activeGroupIndex: 0),
            codeTabs: [record(codeA, run: runA, directory: Self.shop), record(codeB, run: runB, directory: Self.blog)])

        // 终端窗口（旧版的样子，不拆）：两处都接回，不合并、不关。
        let plain = localModel()
        plain.adopt([(shell, 1), (runA, 2), (runB, 3)], layout: layout)
        XCTAssertEqual(codeTabs(plain), [codeA, codeB])
        plain.disposeAll()

        // Code 窗口：并成第一处。
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
        window.local.adopt([(runA, 2), (runB, 3)], layout: layout)
        XCTAssertEqual(codeTabs(window.local), [codeA], "并成一个")
        let code = try XCTUnwrap(window.code)
        XCTAssertEqual(code.runs.map(\.id), [runA, runB], "会话一个不少")
        XCTAssertFalse(try XCTUnwrap(window.local.pane(runB)).isDisposed, "第二处的会话照旧跑着")
        XCTAssertEqual(window.local.openCodeTab(directory: Self.blog), codeA)
        window.dispose(registry: nil, windowID: nil)
    }

    func testLegacySSHLayoutWithTwoCodeTabsForOneHostMergesIntoOne() throws {
        let host = UUID(), runA = UUID(), runB = UUID(), codeA = UUID(), codeB = UUID()
        func record(_ id: UUID, run: UUID) -> CodeTabRecord {
            CodeTabRecord(id: id, host: host, hostName: "prod-web-01", directory: "/srv/shop",
                          runs: [CodeRunRecord(session: run, tool: .codex, sessionID: nil, directory: "/srv/shop",
                                               startedAt: Date())])
        }
        let layout = HeldSessionLayout(
            revision: 1,
            tree: UPaneGroupsSnapshot(root: .leaf(groupIndex: 0),
                                      groups: [.init(tabs: [codeA, codeB], activeIndex: 0)], activeGroupIndex: 0),
            codeTabs: [record(codeA, run: runA), record(codeB, run: runB)])
        let sessions = [runA, runB].enumerated().map { index, id in
            SSHSessionRestorer.Session(id: id, serverID: host, title: "prod-web-01", order: Double(index), layout: layout)
        }
        let window = TerminalWindowModel(role: .code(.server(host)))
        window.ssh.adoptHeldSessions(sessions, knownServerIDs: [host])
        XCTAssertEqual(codeTabs(window.ssh, host: host).count, 1, "并成一个")
        XCTAssertEqual(Set(window.ssh.terminalPanes.map(\.id)), [runA, runB], "一个会话都不丢")
        XCTAssertEqual(Set(try XCTUnwrap(window.code).runs.map(\.id)), [runA, runB])
        window.dispose(registry: nil, windowID: nil)
    }
}
