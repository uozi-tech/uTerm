import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 一台主机只有一处 Code：整个 App 每台主机至多一扇 Code 窗口（`CodeWindowRouter`，这台 Mac 算一台），再开就带到前台、
/// 在那扇里做；一扇 Code 窗口里只有一个 Code 窗格，再开就切过去，要了目录的同新开时一样记成「新会话」的目录、列表定位过去，
/// 右边看着的不动。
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
        let bot = UUID()
        code.selectBot(bot)

        // 终端窗口里另一个 shell（在别的目录）再按一次 Code：带着那个 shell 的目录来。
        XCTAssertEqual(model.openCodeTab(directory: Self.blog), codeID, "已经有了：切过去，不再开")
        XCTAssertEqual(codeTabs(model), [codeID])
        XCTAssertEqual(model.active?.id, codeID)
        XCTAssertEqual(code.newSessionDirectory, Self.blog, "要的目录同新开时一样记成「新会话」的目录")
        XCTAssertEqual(code.reveal?.directory, Self.blog, "列表定位到那个目录")
        XCTAssertEqual(code.detail, .bot(bot), "右边看着的不动")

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
        router.openWindow = { opened.append($0) }
        let web = UUID()

        var ranLocal = 0
        router.open(.local, directory: Self.shop) { _ in ranLocal += 1 }
        router.open(.local, directory: Self.blog) { _ in ranLocal += 1 }
        XCTAssertEqual(opened.map(\.host), [.local], "还在开的那一扇等着，不另开")
        XCTAssertEqual(opened.first?.directory, Self.shop)

        let local = TerminalWindowModel(role: .code(.local))
        let steps = router.register(windowID: try XCTUnwrap(opened.first).id, host: .local, window: nil, model: local)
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

    func testWorkspaceOpensOneCodeTabPerHost() throws {
        let workspace = workspace()
        let web = UUID(), db = UUID()
        let webCode = workspace.openCodeTab(serverID: web, hostName: "prod-web-01", directory: nil)
        let code = try XCTUnwrap(workspace.terminalTabs.pane(webCode)?.payload.codeTab)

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
        workspace.dispose()
    }
}
