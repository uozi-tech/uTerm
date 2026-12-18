import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// Code 是独立窗口之后，重启接回会话（`HeldCodeWindowSplit`、两个恢复器的 `distribute` / `ingest`）：
///
/// - Code 窗口写的布局（`windowRole`）开回那台主机的 Code 窗口，用原来的窗口 id；
/// - 旧版写的、终端窗口里带着 Code 标签页的布局：Code 拆到那台主机的 Code 窗口（有终端时用新 id，只有 Code 时沿用原来的），
///   其余回终端窗口；几个窗口里各有一处的并成一扇；
/// - 一个会话都不丢；Code 里没有会话活着的不开 Code 窗口；
/// - 还不认得 `windowRole` 的版本读到 Code 窗口写的布局不出事（照旧开成一个只有 Code 标签页的终端窗口，会话都在）。
///
/// 不碰 holder：会话的归属直接交给恢复器（`distribute` / `ingest`），shell 不起、SSH 不连。
@MainActor
final class CodeWindowRestoreTests: XCTestCase {
    private static let shop = "/Users/me/shop"

    private func tree(_ tabs: [UUID]) -> UPaneGroupsSnapshot<UUID> {
        UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: tabs, activeIndex: 0)], activeGroupIndex: 0)
    }

    private func record(_ id: UUID, host: UUID? = nil, runs: [UUID], directory: String = shop) -> CodeTabRecord {
        CodeTabRecord(id: id, host: host, hostName: host.map { _ in "prod-web" }, directory: directory,
                      runs: runs.map { CodeRunRecord(session: $0, tool: .claude, sessionID: nil, directory: directory,
                                                     startedAt: Date(timeIntervalSince1970: 1_800_000_000)) },
                      selectedRun: runs.first)
    }

    private func layout(_ tabs: [UUID], code: [CodeTabRecord]?, revision: Double = 1, role: String? = nil,
                        frame: HeldWindowFrame? = nil) -> HeldSessionLayout {
        HeldSessionLayout(revision: revision, tabs: TerminalTabsSnapshot(tabs: [tree(tabs)], activeTab: 0), window: frame,
                          codeTabs: code, windowRole: role)
    }

    // MARK: 拆分（纯规则）

    func testCodeWindowLayoutGoesBackToACodeWindowWithItsID() {
        let window = UUID(), codeID = UUID(), run = UUID()
        let held = layout([codeID], code: [record(codeID, runs: [run])], role: HeldSessionLayout.codeWindowRole)
        let split = HeldCodeWindowSplit.split(windowID: window, live: [run], layout: held, host: { _ in .local })
        XCTAssertNil(split.terminal)
        XCTAssertEqual(split.code.map(\.windowID), [window], "沿用原来的窗口 id")
        XCTAssertEqual(split.code.first?.host, .local)
        XCTAssertEqual(split.code.first?.sessions, [run])
        XCTAssertTrue(split.code.first?.layout.isCodeWindow == true)
    }

    func testOldTerminalWindowWithACodeTabSplitsIntoTerminalAndCode() throws {
        let window = UUID(), shell = UUID(), codeID = UUID(), run = UUID(), gone = UUID(), newID = UUID()
        let frame = HeldWindowFrame(CGRect(x: 10, y: 20, width: 800, height: 600), activatedAt: 1)
        let held = layout([shell, codeID], code: [record(codeID, runs: [run, gone])], frame: frame)
        let split = HeldCodeWindowSplit.split(windowID: window, live: [shell, run], layout: held, host: { _ in .local },
                                              newID: { newID })
        let terminal = try XCTUnwrap(split.terminal)
        XCTAssertEqual(terminal.windowID, window, "终端窗口沿用原来的 id 和位置")
        XCTAssertEqual(terminal.sessions, [shell])
        XCTAssertNil(terminal.layout?.codeTabs, "终端窗口的布局里不再有 Code")
        XCTAssertEqual(terminal.layout?.window?.width, frame.width)
        let code = try XCTUnwrap(split.code.first)
        XCTAssertEqual(split.code.count, 1)
        XCTAssertEqual(code.windowID, newID, "Code 窗口另起一个 id")
        XCTAssertEqual(code.sessions, [run], "只有活着的")
        XCTAssertNil(code.layout.window, "不占终端窗口的位置")
        XCTAssertEqual(code.layout.codeTabs?.map(\.id), [codeID])
        XCTAssertTrue(code.layout.isCodeWindow)
    }

    func testOldWindowWithOnlyACodeTabKeepsItsIDAsTheCodeWindow() {
        let window = UUID(), codeID = UUID(), run = UUID()
        let held = layout([codeID], code: [record(codeID, runs: [run])])
        let split = HeldCodeWindowSplit.split(windowID: window, live: [run], layout: held, host: { _ in .local })
        XCTAssertNil(split.terminal)
        XCTAssertEqual(split.code.map(\.windowID), [window])
    }

    /// Code 里一个会话都没活着：不开 Code 窗口（有意的简化）；工具认不出来的会话留在终端窗口，不丢。
    func testCodeWithoutLiveRunsIsDroppedAndUnadoptableRunsStayInTheTerminal() {
        let window = UUID(), shell = UUID(), codeID = UUID(), dead = UUID()
        let held = layout([shell, codeID], code: [record(codeID, runs: [dead])])
        let split = HeldCodeWindowSplit.split(windowID: window, live: [shell], layout: held, host: { _ in .local })
        XCTAssertTrue(split.code.isEmpty)
        XCTAssertEqual(split.terminal?.sessions, [shell])

        // 没有布局（更早的版本）：全回终端窗口。
        let plain = HeldCodeWindowSplit.split(windowID: window, live: [shell], layout: nil, host: { _ in .local })
        XCTAssertEqual(plain.terminal?.sessions, [shell])
        XCTAssertTrue(plain.code.isEmpty)
    }

    /// 一个窗口里两台 SSH 主机各有 Code：各拆成那台主机的；主机已经删了的（`host` 为 nil）不拆，会话留在终端窗口。
    func testEachHostGetsItsOwnCodeWindowAndDeletedHostsStay() {
        let window = UUID(), web = UUID(), db = UUID(), gone = UUID()
        let (webCode, dbCode, goneCode) = (UUID(), UUID(), UUID())
        let (webRun, dbRun, goneRun) = (UUID(), UUID(), UUID())
        let held = layout([webCode, dbCode, goneCode], code: [record(webCode, host: web, runs: [webRun]),
                                                             record(dbCode, host: db, runs: [dbRun]),
                                                             record(goneCode, host: gone, runs: [goneRun])])
        let split = HeldCodeWindowSplit.split(windowID: window, live: [webRun, dbRun, goneRun], layout: held,
                                              host: { record in record.host == gone ? nil : record.host.map { .server($0) } })
        XCTAssertEqual(split.code.map(\.host), [.server(web), .server(db)])
        XCTAssertEqual(split.code.map(\.sessions), [[webRun], [dbRun]])
        XCTAssertEqual(split.terminal?.sessions, [goneRun], "不丢")
        XCTAssertEqual(split.terminal?.windowID, window, "有终端：终端用原来的 id")
        XCTAssertFalse(split.code.contains { $0.windowID == window })
    }

    /// 几个窗口里同一台主机各有一处：并成一扇，最新那份布局为底，Code 记录、会话都接上。
    func testPartsOfOneHostMergeIntoOneWindow() throws {
        let (a, b) = (UUID(), UUID())
        let (codeA, codeB, runA, runB) = (UUID(), UUID(), UUID(), UUID())
        let older = HeldCodeWindowSplit.CodePart(host: .local, windowID: a, sessions: [runA],
                                                 layout: layout([codeA], code: [record(codeA, runs: [runA])], revision: 1,
                                                                role: HeldSessionLayout.codeWindowRole))
        let newer = HeldCodeWindowSplit.CodePart(host: .local, windowID: b, sessions: [runB],
                                                 layout: layout([codeB], code: [record(codeB, runs: [runB])], revision: 2,
                                                                role: HeldSessionLayout.codeWindowRole))
        let web = HeldCodeWindowSplit.CodePart(host: .server(UUID()), windowID: UUID(), sessions: [],
                                               layout: layout([], code: [], role: HeldSessionLayout.codeWindowRole))
        let merged = HeldCodeWindowSplit.merge([older, web, newer])
        XCTAssertEqual(merged.map(\.host), [.local, web.host])
        let local = try XCTUnwrap(merged.first)
        XCTAssertEqual(local.windowID, b, "最新的为底")
        XCTAssertEqual(local.layout.codeTabs?.map(\.id), [codeB, codeA])
        XCTAssertEqual(local.sessions, [runB, runA])
    }

    // MARK: 本机的恢复器

    private func attributes(_ window: UUID, _ ordinal: Int, _ layout: HeldSessionLayout?) -> LocalShellSessionAttributes {
        LocalShellSessionAttributes(windowID: window, ordinal: ordinal, layout: layout)
    }

    /// 旧版的两个终端窗口各带着一个 Code 标签页：shell 各回各的终端窗口，两处 Code 并进这台 Mac 的一扇 Code 窗口、并成
    /// 一个 Code，会话一个不少。
    func testLocalOldLayoutsSplitAndMergeIntoOneCodeWindow() throws {
        let restorer = LocalShellRestorer(gateTimeout: .milliseconds(10))
        let (w1, w2) = (UUID(), UUID())
        let (shell1, shell2, code1, code2, run1, run2) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        let l1 = layout([shell1, code1], code: [record(code1, runs: [run1])], revision: 1)
        let l2 = layout([shell2, code2], code: [record(code2, runs: [run2], directory: "/Users/me/blog")], revision: 2)
        restorer.distribute([(shell1, attributes(w1, 1, l1)), (run1, attributes(w1, 2, l1)),
                             (shell2, attributes(w2, 1, l2)), (run2, attributes(w2, 2, l2))])

        let code = restorer.pendingCodeWindows
        XCTAssertEqual(code.count, 1, "并成一扇")
        XCTAssertEqual(Set(code.values), [.local])
        let codeWindowID = try XCTUnwrap(code.keys.first)
        XCTAssertFalse([w1, w2].contains(codeWindowID), "两个终端窗口都还在：Code 窗口另起 id")

        let t1 = LocalShellWindowModel(startShell: { _ in })
        let t2 = LocalShellWindowModel(startShell: { _ in })
        XCTAssertTrue(restorer.adoptPending(windowID: w1, into: t1))
        XCTAssertTrue(restorer.adoptPending(windowID: w2, into: t2))
        XCTAssertEqual(t1.tabs.panes.map(\.id), [shell1], "终端窗口里没有 Code")
        XCTAssertEqual(t2.tabs.panes.map(\.id), [shell2])

        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
        XCTAssertTrue(restorer.adoptPendingCode(windowID: codeWindowID, into: window.local))
        XCTAssertEqual(window.local.tabs.panes.filter { $0.payload.codeTab != nil }.count, 1, "并成一个 Code")
        XCTAssertEqual(Set(try XCTUnwrap(window.code).runs.map(\.id)), [run1, run2], "会话一个不少")
        XCTAssertEqual(Set(window.local.panes.map(\.id)), [run1, run2])
        XCTAssertTrue(restorer.pendingCodeWindows.isEmpty)
        for model in [t1, t2] { model.disposeAll() }
        window.dispose(registry: nil, windowID: nil)
    }

    /// 已经开着这台 Mac 的 Code 窗口（另一个 id）：恢复器留给新 id 的会话并进开着的这一扇（路由在登记时把那个 id 交过来，
    /// `CodeWindowView.adoptPending`），合成一个 Code。
    func testRestoredCodeMergesIntoAnAlreadyOpenCodeWindow() throws {
        let restorer = LocalShellRestorer(gateTimeout: .milliseconds(10))
        let (old, codeID, run) = (UUID(), UUID(), UUID())
        let held = layout([codeID], code: [record(codeID, runs: [run])], role: HeldSessionLayout.codeWindowRole)
        restorer.distribute([(run, attributes(old, 1, held))])

        let open = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
        let existingID = open.local.openCodeTab(directory: "/tmp")
        let existing = try XCTUnwrap(open.code)
        let mine = try XCTUnwrap(existing.startNewSession(tool: .claude, command: "claude", directory: "/tmp"))

        let router = CodeWindowRouter()
        var opened: [CodeWindowID] = []
        router.openWindow = { id, _ in opened.append(id) }
        router.register(windowID: UUID(), host: .local, window: nil, model: open, adoptPending: { id in
            restorer.adoptPendingCode(windowID: id, into: open.local)
            open.consolidateCode()
        })
        router.open(.local, windowID: old)

        XCTAssertTrue(opened.isEmpty, "不另开")
        XCTAssertEqual(open.codePaneID, existingID, "并进开着的那个 Code")
        XCTAssertEqual(open.local.tabs.panes.filter { $0.payload.codeTab != nil }.count, 1)
        XCTAssertEqual(Set(existing.runs.map(\.id)), [mine.id, run])
        XCTAssertTrue(restorer.pendingCodeWindows.isEmpty)
        open.dispose(registry: nil, windowID: nil)
    }

    /// 还不认得 `windowRole` 的版本（Code 还是终端窗口里的标签页）读到 Code 窗口写的布局：照旧开成一个只有 Code 标签页的
    /// 终端窗口，会话都在里面（它不拆，也就是 `LocalShellRestorer.adopt` 那样直接交给窗口模型）。不认识的键不影响解码。
    func testOlderVersionReadingACodeWindowLayoutKeepsEverything() throws {
        let (window, codeID, runA, runB) = (UUID(), UUID(), UUID(), UUID())
        let held = layout([codeID], code: [record(codeID, runs: [runA, runB])], role: HeldSessionLayout.codeWindowRole)
        let data = try JSONEncoder().encode(held)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"windowRole\":\"code\""))
        XCTAssertEqual(try JSONDecoder().decode(HeldSessionLayout.self, from: data).windowRole,
                       HeldSessionLayout.codeWindowRole)
        // 旧版写的（没有这个键）：nil。
        var stripped = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        stripped["windowRole"] = nil
        let old = try JSONDecoder().decode(HeldSessionLayout.self,
                                           from: JSONSerialization.data(withJSONObject: stripped))
        XCTAssertNil(old.windowRole)
        XCTAssertFalse(old.isCodeWindow)

        let olderApp = LocalShellWindowModel(startShell: { _ in })
        LocalShellRestorer.adopt([(runA, attributes(window, 1, held)), (runB, attributes(window, 2, held))],
                                 windowID: window, into: olderApp)
        XCTAssertEqual(olderApp.tabs.panes.map(\.id), [codeID], "只有 Code 标签页")
        XCTAssertEqual(olderApp.tabs.pane(codeID)?.payload.codeTab?.runs.map(\.id), [runA, runB], "会话都在")
        olderApp.disposeAll()
    }

    /// Code 窗口写的布局：标着 Code 窗口，树里只有 Code（文件格不进布局），不写整条标签条的先后。
    func testCodeWindowWritesItsRoleIntoTheHeldLayout() async throws {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
        let registry = TerminalSessionRegistry()
        window.attach(registry: registry, windowID: UUID())
        let codeID = window.local.openCodeTab(directory: "/tmp")
        let code = try XCTUnwrap(window.code)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/tmp"))
        let pane = try XCTUnwrap(window.local.pane(run.id))
        let deadline = Date().addingTimeInterval(3)
        while pane.layout?.isCodeWindow != true, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let held = try XCTUnwrap(pane.layout)
        XCTAssertTrue(held.isCodeWindow)
        XCTAssertEqual(held.windowTabs?.paneOrder, [codeID])
        XCTAssertEqual(held.codeTabs?.first?.runs.map(\.session), [run.id])
        window.dispose(registry: registry, windowID: nil)
    }

    // MARK: SSH 主机的恢复器

    private func sshAttributes(_ window: UUID, server: UUID, order: Double,
                               _ layout: HeldSessionLayout?) -> SSHSessionAttributes {
        SSHSessionAttributes(windowID: window, windowKind: TerminalWindowKind.terminal, serverID: server, title: "prod-web",
                             order: order, layout: layout)
    }

    /// SSH：旧版终端窗口里的 Code 标签页拆到那台主机的 Code 窗口，终端标签回终端窗口；Code 窗口写的开回 Code 窗口；
    /// 同一台主机的并成一扇；领的时候各领各的（终端窗口领不到 Code 的会话，反过来也一样）。
    func testSSHSessionsSplitByHost() throws {
        let restorer = SSHSessionRestorer(gateTimeout: .milliseconds(10))
        let (web, w1, w2) = (UUID(), UUID(), UUID())
        let (terminal, code1, run1, code2, run2) = (UUID(), UUID(), UUID(), UUID(), UUID())
        let old = layout([terminal, code1], code: [record(code1, host: web, runs: [run1])], revision: 1)
        let fresh = layout([code2], code: [record(code2, host: web, runs: [run2])], revision: 2,
                           role: HeldSessionLayout.codeWindowRole)
        restorer.ingest([(terminal, sshAttributes(w1, server: web, order: 1, old)),
                         (run1, sshAttributes(w1, server: web, order: 2, old)),
                         (run2, sshAttributes(w2, server: web, order: 1, fresh))], known: [web])

        XCTAssertEqual(restorer.pendingCodeWindows, [w2: .server(web)], "并进 Code 窗口写的那一扇（最新）")
        XCTAssertTrue(restorer.takePendingCode(windowID: w1).isEmpty)
        let terminals = restorer.takePending(windowID: w1)
        XCTAssertEqual(terminals.map(\.id), [terminal])
        XCTAssertNil(terminals.first?.layout?.codeTabs)
        XCTAssertTrue(restorer.takePending(windowID: w2).isEmpty, "终端窗口领不到 Code 的")
        let code = restorer.takePendingCode(windowID: w2)
        XCTAssertEqual(Set(code.map(\.id)), [run1, run2])

        let window = TerminalWindowModel(role: .code(.server(web)))
        window.ssh.adoptHeldSessions(code, knownServerIDs: [web])
        window.consolidateCode()
        XCTAssertEqual(window.ssh.terminalTabs.panes.filter { $0.payload.codeTab != nil }.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(window.code).runs.map(\.id)), [run1, run2], "会话一个不少")
        window.dispose(registry: nil, windowID: nil)
    }

    // MARK: ⌘W 与关窗确认

    /// ⌘W：右边显示着会话时结束那个会话（窗口留着）；起始页时关窗口。关窗前问的会话里有 Code 里跑着的。
    func testCloseShortcutEndsTheDisplayedSessionThenClosesTheWindow() async throws {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
        defer { window.dispose(registry: nil, windowID: nil) }
        window.local.openCodeTab(directory: "/tmp")
        let code = try XCTUnwrap(window.code)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/tmp"))
        let pane = try XCTUnwrap(window.local.pane(run.id))
        XCTAssertTrue(window.sessions.contains { $0 === pane.session }, "红灯关窗前问得到它")

        var closes = 0
        window.handleCloseShortcut(window: nil) { closes += 1 }
        for _ in 0..<200 where !pane.isDisposed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(pane.isDisposed, "结束右边那个会话（没连上：没有前台程序，不问）")
        XCTAssertEqual(closes, 0, "窗口留着")
        XCTAssertNotNil(window.codePaneID)

        window.handleCloseShortcut(window: nil) { closes += 1 }
        XCTAssertEqual(closes, 1, "起始页：关窗口")
    }
}
