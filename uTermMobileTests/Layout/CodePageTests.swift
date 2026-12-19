import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 底部标签栏里的 Code 页（`CodeScreen`）：挂在和 App 同一个外壳里（`MobileTabShellLayer` + `WorkspaceLayer`），
/// 核入口改道、键盘归属、窄屏进详情时让开标签栏、外壳重建不丢、删主机关掉它的 Code。
/// 记录读假的数据源，终端接假传输，不连任何真主机。
@MainActor
final class CodePageTests: XCTestCase {

    private static let prompt = MobileFakeTerminalScript.transcript("% \u{1B}[?2004h")

    private var container: ModelContainer!
    private var host: ServerProfile!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        container = try MobileFixtures.modelContainer(seed: .smoke)
        host = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let suite = "CodePageTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    }

    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    // MARK: - 夹具

    /// 一台主机的 Code，列表读出来了；`resume` 时继续 Codex 那个会话（右边露着它的终端）。
    private func code(resume: Bool) async throws -> (ClaudeHistoryTab, CodeRunBoard<TermTab>.Run?) {
        let code = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        code.runTerminalFactory = { MobileFakeTerminal.tab(host: $0, Self.prompt).0 }
        addTeardownBlock { @MainActor in code.close() }
        code.start()
        let settled = await MobileFakeClaudeHistory.settle(code)
        XCTAssertTrue(settled)
        guard resume else { return (code, nil) }
        let model = try XCTUnwrap(code.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        code.select(file)
        let plan = try XCTUnwrap(model.resumeCommand(for: file))
        code.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container,
                           relay: HostKeyChallengeRelay())
        let run = try XCTUnwrap(code.runs.focused)
        let connected = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        XCTAssertTrue(connected)
        return (code, run)
    }

    private func terminal() async -> TermTab {
        let (term, _) = MobileFakeTerminal.tab(host: host, Self.prompt)
        term.controller.start(profile: host, container: container, relay: HostKeyChallengeRelay())
        addTeardownBlock { @MainActor in term.controller.close() }
        _ = await MobileFakeTerminal.waitUntilConnected(term.controller)
        return term
    }

    /// 和 App 同一个外壳（不含根视图上的链接处理）。
    private func mountShell(_ store: MobileStore, _ workspace: MobileWorkspace,
                            size: CGSize = CGSize(width: 402, height: 874)) -> UIHostingController<some View> {
        let (_, host) = MobileProbeWindow.make(size: size, rootView: shell(store, workspace))
        return host
    }

    private func shell(_ store: MobileStore, _ workspace: MobileWorkspace) -> some View {
        ZStack {
            MobileTabShellLayer()
            WorkspaceLayer()
        }
        .environment(store)
        .environment(workspace)
        .environment(HostKeyChallengeRelay())
        .environment(TerminalActivityCenter())
        .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                        dataStore: LANSyncDataStore(container: container)))
        .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                        defaults: defaults))
        .environment(CloudKitSyncMonitor())
        .modelContainer(container)
        .defaultAppStorage(defaults)
        .environment(\.mAccent, M.accent)
    }

    /// 外壳里的第一个这种控制器（沿子控制器往下找）。
    private func controller<T: UIViewController>(_ type: T.Type, in root: UIViewController) -> T? {
        var queue = [root]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let found = next as? T { return found }
            queue += next.children
        }
        return nil
    }

    private func tabBarController(in root: UIViewController) -> UITabBarController? {
        controller(UITabBarController.self, in: root)
    }

    /// Code 页导航栏此刻的标题（选主机是「Code」，开了主机是主机名）。
    private func codeTitle(in root: UIViewController) -> String? {
        guard let tabs = tabBarController(in: root) else { return nil }
        return controller(UINavigationController.self, in: tabs.selectedViewController ?? tabs)?
            .navigationBar.topItem?.title
    }

    /// 标签栏露着（没收起、在屏上）。
    private func tabBarShown(_ tabs: UITabBarController) -> Bool {
        !tabs.isTabBarHidden && !tabs.tabBar.isHidden && tabs.tabBar.alpha > 0.01
            && tabs.tabBar.frame.minY < tabs.view.bounds.maxY - 1
    }

    // MARK: - 入口

    func testTabListAndStoreSwitchToTheCodePage() {
        XCTAssertEqual(MTab.allCases.firstIndex(of: .code), 1, "Code 排第二")
        let store = MobileStore()
        store.showWorkspace = true
        store.tab = .hosts
        store.showCodePage()
        XCTAssertEqual(store.tab, .code)
        XCTAssertFalse(store.showWorkspace, "收起工作区（会话不断）")
    }

    /// 还没开过主机：整页就是选主机；选一台就成了当前主机。
    func testEmptyCodePageIsTheHostPickerAndPickingOpensTheHost() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let shell = mountShell(store, workspace)
        let picker = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == "Code" }
        XCTAssertTrue(picker, "选主机那一页：\(String(describing: codeTitle(in: shell)))")
        XCTAssertNil(workspace.activeCode)

        let (code, _) = try await code(resume: false)
        workspace.openHistory(code)
        let hostPage = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == self.host.name }
        XCTAssertTrue(hostPage, "开了主机：页头是主机名（切换主机的菜单）：\(String(describing: codeTitle(in: shell)))")

        workspace.closeCodeByUser(code.id)
        let backToPicker = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.codeTitle(in: shell) == "Code" }
        XCTAssertTrue(backToPicker, "关掉最后一台：回到选主机")
    }

    // MARK: - 键盘

    /// 键盘归属只在工作区屏裁决：Code 页在前时给它露着的终端；工作区盖上来交给工作区的终端，收起时交回；
    /// 切到别的标签、开着选主机抽屉时谁都不给。
    func testKeyboardGoesToTheCodePageTerminalOnlyWhileItIsInFront() async throws {
        let store = MobileStore()
        store.tab = .hosts
        let workspace = MobileWorkspace()
        let shellTerm = await terminal()
        workspace.open(.terminal(shellTerm))
        let (code, run) = try await code(resume: true)
        let runTerm = try XCTUnwrap(run?.terminal)
        workspace.openHistory(code)
        XCTAssertTrue(code.keyboardTerminal === runTerm)
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(runTerm.controller.ownsKeyboard, "Code 页不在前：不给")

        store.tab = .code
        let toCode = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { runTerm.controller.ownsKeyboard }
        XCTAssertTrue(toCode, "切到 Code 页：键盘归它露着的终端")
        XCTAssertFalse(shellTerm.controller.ownsKeyboard)

        store.showWorkspace = true
        let toWorkspace = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) {
            shellTerm.controller.ownsKeyboard && !runTerm.controller.ownsKeyboard
        }
        XCTAssertTrue(toWorkspace, "工作区盖上来：交给工作区前台的终端")

        store.showWorkspace = false
        let back = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) {
            runTerm.controller.ownsKeyboard && !shellTerm.controller.ownsKeyboard
        }
        XCTAssertTrue(back, "收起工作区（Code 页在下面）：交回 Code 页的终端")

        store.codeHostPickerShown = true
        let picking = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { !runTerm.controller.ownsKeyboard }
        XCTAssertTrue(picking, "选主机抽屉开着：谁都不给")
        store.codeHostPickerShown = false
        let afterPicking = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { runTerm.controller.ownsKeyboard }
        XCTAssertTrue(afterPicking)

        code.setShowsTerminal(try XCTUnwrap(run?.id), false)
        let record = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { !runTerm.controller.ownsKeyboard }
        XCTAssertTrue(record, "看记录：终端交出键盘")
        code.setShowsTerminal(try XCTUnwrap(run?.id), true)
        let terminalAgain = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { runTerm.controller.ownsKeyboard }
        XCTAssertTrue(terminalAgain)

        store.tab = .hosts
        let away = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { !runTerm.controller.ownsKeyboard }
        XCTAssertTrue(away, "切到别的标签：收回")
    }

    /// 工作区盖着、底部标签层定住期间，Code 页里跑着的终端照常收输出、连着，露出来后还是同一个终端。
    func testCodePageTerminalSurvivesTheFrozenTabLayer() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        workspace.open(.terminal(await terminal()))
        let (code, run) = try await code(resume: true)
        let runTerm = try XCTUnwrap(run?.terminal)
        workspace.openHistory(code)
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(500))

        store.showWorkspace = true
        try await Task.sleep(for: WorkspaceLayer.slideSettle + .milliseconds(500))
        XCTAssertEqual(runTerm.controller.state, .connected, "被盖住期间不断")
        XCTAssertFalse(runTerm.controller.isForeground, "看不见：不算前台")

        store.showWorkspace = false
        let foreground = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { runTerm.controller.isForeground }
        XCTAssertTrue(foreground, "露出来又是前台")
        XCTAssertTrue(code.runs.focused?.terminal === runTerm, "还是同一个终端")
        XCTAssertEqual(runTerm.controller.state, .connected)
    }

    // MARK: - 离开后继续运行

    /// 页头主机菜单里的「离开后继续运行」：当前主机里有会话时才给（同工作区标签条长按菜单那一项，同一份
    /// `TerminalKeepAliveMenuItem`），开关的是全 App 那一个 `TerminalKeepAlive`。
    func testKeepAliveIsOfferedOnlyWhileTheHostHasRunsAndToggles() async throws {
        let keepAlive = TerminalKeepAlive()
        let (idle, _) = try await code(resume: false)
        XCTAssertFalse(idle.offersKeepAlive)
        XCTAssertFalse(TerminalKeepAliveMenuItem.isOffered(keepAlive, hasTerminals: idle.offersKeepAlive), "没有会话：不给")

        let (busy, run) = try await code(resume: true)
        XCTAssertTrue(busy.offersKeepAlive)
        XCTAssertTrue(TerminalKeepAliveMenuItem.isOffered(keepAlive, hasTerminals: busy.offersKeepAlive), "有会话在跑：给")
        XCTAssertFalse(TerminalKeepAliveMenuItem.isOffered(nil, hasTerminals: true), "没有实时活动中心（测试外的场合）：不给")
        XCTAssertEqual(TerminalKeepAliveMenuItem.isOffered(keepAlive, hasTerminals: true), keepAlive.isSupported)

        // 开、关：菜单里的两个动作（`TerminalKeepAliveMenu.choose` / `stop`）。模拟器、测试宿主里系统常常不让提交后台继续
        // 处理（真机上开关见 `TerminalActivityDeviceTests`）：那时提示一次、不当成开着。
        var refused = 0
        if TerminalKeepAliveMenu.choose(minutes: TerminalKeepAlive.durations[0], on: keepAlive, onRefused: { refused += 1 }) {
            XCTAssertTrue(keepAlive.isActive)
            XCTAssertEqual(refused, 0)
            TerminalKeepAliveMenu.stop(keepAlive)
            XCTAssertFalse(keepAlive.isActive, "关掉")
        } else {
            XCTAssertEqual(refused, 1, "系统没让：提示一次")
            XCTAssertFalse(keepAlive.isActive, "没开成不当成开着")
            TerminalKeepAliveMenu.stop(keepAlive)
            XCTAssertFalse(keepAlive.isActive)
        }

        // 会话结束、收回记录：这一项跟着没了。
        busy.endRun(try XCTUnwrap(run?.id))
        let gone = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { busy.runs.runs.isEmpty }
        XCTAssertTrue(gone)
        XCTAssertFalse(TerminalKeepAliveMenuItem.isOffered(keepAlive, hasTerminals: busy.offersKeepAlive))
    }

    // MARK: - 窄屏的标签栏

    /// 窄屏进到一个终端、一份记录：底部标签栏让开；回列表露出来。整个外壳重建（换了根视图）后还停在原来那一份。
    func testNarrowDetailHidesTheTabBarAndSurvivesAShellRebuild() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let (code, run) = try await code(resume: true)
        workspace.openHistory(code)
        var shell = mountShell(store, workspace)
        let tabs = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        let hidden = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(tabs) }
        XCTAssertTrue(hidden, "露着终端：标签栏让开")

        code.backToList()
        let shown = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { self.tabBarShown(tabs) }
        XCTAssertTrue(shown, "回到列表：标签栏回来")

        let model = try XCTUnwrap(code.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .claude })
        code.select(file)
        let recordHides = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(tabs) }
        XCTAssertTrue(recordHides, "看一份记录：标签栏同样让开")

        // 外壳整个重建（size class 翻转、换外壳）：状态在根视图持有的工作区里，不丢。
        MobileProbeWindow.closeAll()
        shell = mountShell(store, workspace)
        let rebuilt = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        let stillHidden = await MobileFakeTerminal.waitUntil(timeout: .seconds(3)) { !self.tabBarShown(rebuilt) }
        XCTAssertTrue(stillHidden, "重建后还停在那份记录上")
        XCTAssertTrue(workspace.activeCode === code)
        XCTAssertEqual(model.selectedFile?.path, file.path)
        XCTAssertNotNil(code.runs.run(id: try XCTUnwrap(run?.id)), "跑着的会话还在")
    }

    /// 宽屏（列表与详情并排）进详情不收标签栏。
    func testWideLayoutKeepsTheTabBarWhileReading() async throws {
        let store = MobileStore()
        store.tab = .code
        let workspace = MobileWorkspace()
        let (code, _) = try await code(resume: true)
        workspace.openHistory(code)
        let shell = mountShell(store, workspace, size: CGSize(width: 820, height: 1180))
        let tabs = try await XCTUnwrapAsync { self.tabBarController(in: shell) }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(tabs.isTabBarHidden, "并排时不收")
    }

    // MARK: - 深链接、控制台通知、接管

    /// 灵动岛 / 通知的深链接：会话在 Code 里的收起工作区、切到 Code 页、选上那台主机、看那个会话；工作区里的照旧展开工作区。
    func testDeepLinkToACodeRunOpensTheCodePage() async throws {
        let store = MobileStore()
        store.tab = .hosts
        store.showWorkspace = true
        let workspace = MobileWorkspace()
        let shellTerm = await terminal()
        workspace.open(.terminal(shellTerm))
        let (code, run) = try await code(resume: true)
        let runTerm = try XCTUnwrap(run?.terminal)
        workspace.openHistory(code)
        let other = workspace.openHistory(MobileAgentHistoryFixture.tab(host: ServerProfile(), source: MobileAgentHistoryFixture.source()))
        addTeardownBlock { @MainActor in other.close() }
        code.backToList()
        let center = TerminalActivityCenter()
        _ = MobileProbeWindow.make(size: CGSize(width: 10, height: 10), rootView:
            Color.clear.modifier(TerminalActivityLinkHandler())
                .environment(center).environment(store).environment(workspace))
        try await Task.sleep(for: .milliseconds(200))

        center.open(TerminalActivityAttributes.link(tab: runTerm.id))
        let opened = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.tab == .code && !store.showWorkspace }
        XCTAssertTrue(opened, "切到 Code 页、收起工作区")
        XCTAssertTrue(workspace.activeCode === code, "选上那台主机")
        XCTAssertEqual(code.runs.focusedID, run?.id, "看那个会话")

        center.open(TerminalActivityAttributes.link(tab: shellTerm.id))
        let workspaceShown = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.showWorkspace }
        XCTAssertTrue(workspaceShown, "工作区里的终端：展开工作区")
        XCTAssertEqual(workspace.activeTab?.id, shellTerm.id)
    }

    /// 控制台的通知：在 Code 页上打开那台 Mac、选中那个控制台、切到 Code 页（不再展开工作区）。
    func testConsoleNotificationOpensTheMacOnTheCodePage() async throws {
        let store = MobileStore()
        store.tab = .hosts
        let workspace = MobileWorkspace()
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let directory = RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                           defaults: defaults)
        _ = MobileProbeWindow.make(size: CGSize(width: 10, height: 10), rootView:
            Color.clear.modifier(MobileConsoleLinkHandler())
                .environment(store).environment(workspace).environment(directory))
        try await Task.sleep(for: .milliseconds(200))

        let console = UUID()
        MobileConsoleNotifier.shared.pendingOpen = .init(client: client, mac: "test-mac", console: console)
        let opened = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.tab == .code }
        XCTAssertTrue(opened)
        XCTAssertFalse(store.showWorkspace)
        let mac = try XCTUnwrap(workspace.activeCode)
        XCTAssertTrue(mac.remoteMac === client)
        XCTAssertEqual(mac.selectedConsoleID, console)
        XCTAssertTrue(workspace.tabs.isEmpty, "不往工作区里开标签")
        mac.close()
    }

    /// Mac 面板里点 Code 那一行（`revealingCode`）：接管、切到 Code 页看这台 Mac；点普通终端照旧展开工作区。
    func testTakeoverFromTheCodeRowLandsOnTheCodePage() async throws {
        let store = MobileStore()
        store.tab = .hosts
        let workspace = MobileWorkspace()
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let (shell, inCode) = (UUID(), UUID())
        let local = RemoteConstants.localShellServerID
        client.receiveCodeTabs(RemoteCodeTabsUpdate(tabs: [RemoteCodeTabInfo(
            id: UUID(), serverID: local, serverName: "本机", directory: "/Users/me/app", slot: nil,
            runs: [RemoteCodeTabInfo.Run(session: inCode, tool: AgentHistoryTool.claude.rawValue, directory: "/Users/me/app",
                                         startedAt: Date(), sessionID: nil, path: nil, title: "修登录页", endedAt: nil)],
            selectedRun: inCode, selectedRecord: nil)]))
        client.receiveSessions([shell, inCode].enumerated().map { index, id in
            RemoteSessionInfo(id: id, serverID: local, serverName: "本机", title: "zsh", windowKind: "terminal", order: index)
        })
        _ = mountShell(store, workspace)
        try await Task.sleep(for: .milliseconds(400))

        store.takeOver(client, focus: inCode, revealingCode: local)
        XCTAssertFalse(store.showWorkspace, "不先展开工作区")
        let landed = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.tab == .code && workspace.activeCode != nil }
        XCTAssertTrue(landed, "切到 Code 页")
        XCTAssertFalse(store.showWorkspace)
        let code = try XCTUnwrap(workspace.activeCode)
        XCTAssertTrue(code.remoteMac === client)
        XCTAssertEqual(code.runs.focusedID, inCode)
        XCTAssertEqual(workspace.terminalTabs.compactMap { $0.remote?.sessionID }, [shell], "普通终端在工作区里（后台）")

        store.takeOver(client, focus: shell)
        let workspaceShown = await MobileFakeTerminal.waitUntil(timeout: .seconds(2)) { store.showWorkspace }
        XCTAssertTrue(workspaceShown, "点普通终端：展开工作区")
        workspace.stopFollowing(client)
        workspace.terminalTabs.forEach { $0.controller.close() }
        code.close()
    }

    // MARK: - 删主机

    /// 删主机（本机删、或者同步删掉）：它的 Code 跟着关，里面的会话一起结束；配对的 Mac 不受影响。
    func testDeletingAHostClosesItsCode() async throws {
        let workspace = MobileWorkspace()
        let (code, run) = try await code(resume: true)
        workspace.openHistory(code)
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let mac = workspace.openHistory(ClaudeHistoryTab(pairedMac: client))
        addTeardownBlock { @MainActor in mac.close() }
        XCTAssertEqual(workspace.codesOnSavedHosts.map(\.id), [code.id], "配对的 Mac 挂的是不入库的主机：不算")

        let closed = workspace.closeSessions(ofHost: host.persistentModelID)
        XCTAssertEqual(closed, [code.id])
        XCTAssertEqual(workspace.codes.map(\.id), [mac.id])
        XCTAssertTrue(workspace.activeCode === mac, "当前主机换成剩下的那台")
        XCTAssertTrue(code.runs.runs.isEmpty, "里面的会话一起结束")
        XCTAssertEqual(run?.terminal.controller.state, .disconnected)
    }

    // MARK: - 工具

    private func XCTUnwrapAsync<T>(timeout: Duration = .seconds(3), _ find: @escaping () -> T?) async throws -> T {
        var value: T?
        _ = await MobileFakeTerminal.waitUntil(timeout: timeout) {
            value = find()
            return value != nil
        }
        return try XCTUnwrap(value)
    }
}
