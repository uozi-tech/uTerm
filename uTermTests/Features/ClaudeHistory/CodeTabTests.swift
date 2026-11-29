import UPaneGroups
import XCTest
@testable import uTerm

/// Code 标签页：右边三种状态、继续 / 新开在本标签页里跑、切走再切回、程序退出后回到记录、新会话对上真实记录、关标签页；
/// 两种宿主（SSH 的终端区、本机终端窗口）里开得出来、不算一个会话（重启接回见 `CodeTabRestoreTests`）。
/// 终端都是假的，不连主机、不起 shell。
@MainActor
final class CodeTabTests: XCTestCase {
    /// 假终端：记下打进去的命令、有没有被结束；「命令跑完了」由用例拨。不碰终端引擎（`CodeTabModel` 只认这个协议）。
    private final class FakeTerminal: CodeTabTerminal {
        let id = UUID()
        let directory: String
        private(set) var command: String?
        private(set) var disposed = false
        var codeCommandHasEnded = false
        init(directory: String) { self.directory = directory }
        func runCodeCommand(_ command: String) { self.command = command }
        func dispose() { disposed = true }
    }

    private typealias Session = AgentHistoryFakeSource.Session
    private static let shop = "/srv/shop"
    private static let infra = "/srv/infra"

    private var made: [FakeTerminal] = []

    private func makeCode(sessions: [Session], directory: String? = CodeTabTests.shop) async
        -> (CodeTabModel, AgentHistoryModel, AgentHistoryFakeSource) {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let history = AgentHistoryModel(source: source, preferredDirectory: directory, followsCurrentProject: false)
        await history.start()
        await settle(history)
        let code = CodeTabModel(hostName: "prod-web-01", directory: directory) { [unowned self] directory in
            let terminal = FakeTerminal(directory: directory)
            made.append(terminal)
            return terminal
        }
        code.install(AgentHistoryConnection(history: history))
        return (code, history, source)
    }

    private func settle(_ history: AgentHistoryModel) async {
        for _ in 0..<200 where history.hasMore || history.isListing {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func session(_ id: String, in directory: String, title: String?, ago seconds: TimeInterval) -> Session {
        Session(id: id, projectID: ClaudeProjectPath.encode(directory), resumeDirectory: directory, title: title,
                modifiedAt: Date().addingTimeInterval(-seconds))
    }

    private func file(_ history: AgentHistoryModel, _ id: String) throws -> AgentHistorySessionFile {
        try XCTUnwrap(history.files.first { $0.sessionID == id })
    }

    // MARK: 右边三种状态

    func testDetailFollowsSelectionAndRuns() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "登录接口偶发 500", ago: 600),
            session("b", in: Self.infra, title: "升级 nginx", ago: 3600),
        ])
        XCTAssertEqual(code.detail, .empty, "没选会话")

        let a = try file(history, "a")
        history.select(a)
        XCTAssertEqual(code.detail, .transcript, "没在跑的会话：只读对话")

        let run = try XCTUnwrap(code.resume(a))
        XCTAssertEqual(code.detail, .terminal(run.id), "继续之后右边就是它的终端，留在这个标签页里")
        XCTAssertEqual(run.path, a.path)
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].directory, Self.shop, "终端开在会话的目录里")
        XCTAssertEqual(made[0].command, "cd -- '\(Self.shop)' && claude resume a")
        XCTAssertTrue(code.displayedTerminal === made[0])
    }

    func testSwitchingAwayKeepsTheRunAndSwitchingBackShowsItsTerminal() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "登录接口偶发 500", ago: 600),
            session("b", in: Self.infra, title: "升级 nginx", ago: 3600),
        ])
        let a = try file(history, "a"), b = try file(history, "b")
        let run = try XCTUnwrap(code.resume(a))

        history.select(b)
        code.historySelectionChanged()
        XCTAssertEqual(code.detail, .transcript, "点别的会话：看它的记录")
        XCTAssertEqual(code.runs.count, 1, "不打断正在跑的")
        XCTAssertFalse(made[0].disposed)
        XCTAssertNil(code.displayedTerminal)

        code.selectRun(run.id)
        XCTAssertEqual(history.selectedFile?.path, a.path)
        XCTAssertEqual(code.detail, .terminal(run.id), "点回去就回到它的终端")

        XCTAssertTrue(code.resume(a)?.id == run.id, "再点「继续」不再起一个")
        XCTAssertEqual(made.count, 1)
    }

    /// 「查看记录」（侧栏那一行的右键菜单），与记录标题行上换成的「返回终端」（它走「继续这个会话」同一个动作）。
    func testViewRecordAndBackToTerminal() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 60)])
        let a = try file(history, "a")
        let run = try XCTUnwrap(code.resume(a))
        XCTAssertTrue(code.canShowRecord(run))
        code.showRecord(of: run.id)
        XCTAssertEqual(code.detail, .transcript, "「查看记录」")
        XCTAssertEqual(code.run(for: a.path)?.id, run.id, "还在跑：记录标题行上是「返回终端」")
        XCTAssertNil(code.displayedTerminal)

        XCTAssertEqual(code.resume(a)?.id, run.id, "「返回终端」不再起一个")
        XCTAssertEqual(code.detail, .terminal(run.id))
        XCTAssertEqual(made.count, 1)

        code.showRecord(of: run.id)
        code.selectRun(run.id)
        XCTAssertEqual(code.detail, .terminal(run.id), "右键菜单里的「返回终端」")
    }

    func testNewSessionHasNoRecordToView() async throws {
        let (code, _, _) = await makeCode(sessions: [])
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        XCTAssertFalse(code.canShowRecord(run))
        code.showRecord(of: run.id)
        XCTAssertEqual(code.detail, .terminal(run.id), "没对上记录的新会话没有记录可看")
    }

    /// 对上了记录、列表还没列到它（设备上「继续」的、刚写出来还没重列）：「查看记录」不出，切也切不过去，右边留在终端。
    /// 回归：原来终端顶上「⋯」里有「查看记录」，点了没反应。
    func testRunWhoseRecordIsNotListedCannotShowIt() async throws {
        let (code, history, _) = await makeCode(sessions: [])
        let path = "/home/u/.claude/projects/-srv-shop/fresh.jsonl"
        let run = try XCTUnwrap(code.resume(path: path, tool: .claude, sessionID: "fresh", directory: Self.shop))
        XCTAssertEqual(run.path, path)
        XCTAssertNil(history.file(at: path), "列表里还没有它")
        XCTAssertFalse(code.canShowRecord(run))
        code.showRecord(of: run.id)
        XCTAssertEqual(code.detail, .terminal(run.id), "切不过去：留在它的终端")
        XCTAssertNil(history.selectedFile)
    }

    func testRunEndsWhenTheProgramExitsAndTheRecordComesBack() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 60)])
        let a = try file(history, "a")
        let run = try XCTUnwrap(code.resume(a))
        let before = history.transcript

        code.checkRuns()
        XCTAssertEqual(code.runs.count, 1, "命令还没跑完")

        made[0].codeCommandHasEnded = true
        code.checkRuns()
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertTrue(made[0].disposed, "程序退出了：这个终端结束")
        XCTAssertEqual(code.detail, .transcript, "回到只读对话")
        XCTAssertEqual(history.selectedFile?.path, a.path)
        XCTAssertFalse(history.transcript === before, "记录从末尾重新读到最新")
        XCTAssertFalse(code.runs.contains { $0.id == run.id })
    }

    /// 没有对话记录的会话退出：终端留着、标成已结束，不再被看着的那一圈处理，不算在跑，侧栏那一行是「已结束」。
    func testEndedNewSessionStaysWithItsTerminal() async throws {
        let (code, history, source) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 600)])
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                      directory: Self.shop))
        // 记录写出来了，但没有对话（只敲了 exit）：列表不列它。
        var empty = session("empty", in: Self.shop, title: nil, ago: -1)
        empty.isListed = false
        await source.add(empty)
        made[0].codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<100 { try await Task.sleep(for: .milliseconds(5)) }
        let ended = try XCTUnwrap(code.runs.first)
        XCTAssertEqual(ended.id, run.id)
        XCTAssertTrue(ended.isEnded)
        XCTAssertFalse(made[0].disposed, "终端留着最后的画面")
        XCTAssertEqual(code.detail, .terminal(run.id), "不跳回「新会话」页")
        XCTAssertEqual(code.runningCount, 0)
        XCTAssertEqual(code.runs.first?.path, history.files.first { $0.sessionID == "empty" }?.path,
                       "对上了那份空的记录，也照样留着（没有对话可看）")

        made[0].codeCommandHasEnded = false
        code.checkRuns()
        XCTAssertTrue(code.runs.first?.isEnded == true, "已结束的不再算")

        // 侧栏顶上那一行
        XCTAssertEqual(code.unlistedRuns(shown: Set(history.visibleFiles.map(\.path))).map(\.id), [run.id])

        // 手机远控「同时关闭 Mac 上的终端」照旧直接结束。
        XCTAssertTrue(code.end(run.id))
        XCTAssertTrue(made[0].disposed)
        XCTAssertTrue(code.runs.isEmpty)
    }

    func testRestartAndDismissEndedSession() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 600)])
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                      directory: Self.shop))
        made[0].codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(code.restart(UUID()), "没有这个会话")

        let again = try XCTUnwrap(code.restart(run.id))
        XCTAssertTrue(made[0].disposed, "已结束的那个结束")
        XCTAssertEqual(made.count, 2)
        XCTAssertEqual(made[1].command, "cd -- '/srv/shop' && claude", "同一条命令再起一次")
        XCTAssertEqual(code.runs.map(\.id), [again.id])
        XCTAssertEqual(code.detail, .terminal(again.id))
        XCTAssertFalse(again.isEnded)
        XCTAssertNil(again.path)

        made[1].codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(5)) }
        code.dismissEnded(again.id)
        XCTAssertTrue(made[1].disposed)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(code.detail, .empty, "「关闭」回到起始页")
        XCTAssertNil(history.selectedFile)
    }

    /// 「结束会话」（终端顶上「⋯」、侧栏那一行的右键菜单与悬停的 ×）：同程序跑完一样收尾——没有记录的新会话回到起始页，
    /// 有记录的回到它的记录（读到最新）；别的会话不动。
    func testEndSessionFinishesLikeTheProgramExiting() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 60)])
        let a = try file(history, "a")
        let resumed = try XCTUnwrap(code.resume(a))
        let fresh = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        XCTAssertEqual(code.detail, .terminal(fresh.id))

        code.endSession(fresh.id)
        XCTAssertTrue(made[1].disposed, "这个终端结束")
        XCTAssertEqual(code.runs.map(\.id), [resumed.id], "另一个照跑")
        XCTAssertFalse(made[0].disposed)
        XCTAssertEqual(code.detail, .empty, "没有记录：回到起始页")

        code.selectRun(resumed.id)
        XCTAssertEqual(code.detail, .terminal(resumed.id))
        let before = history.transcript
        code.endSession(resumed.id)
        XCTAssertTrue(made[0].disposed)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(code.detail, .transcript, "有记录：回到它的记录")
        XCTAssertEqual(history.selectedFile?.path, a.path)
        XCTAssertFalse(history.transcript === before, "记录从末尾重新读到最新")

        code.endSession(UUID())   // 没有这个会话：什么都不做
        XCTAssertEqual(code.detail, .transcript)
    }

    /// 结束一个右边没在看的会话：右边看着的不动。
    func testEndingAnotherSessionKeepsTheDetail() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "a", ago: 60),
            session("b", in: Self.infra, title: "b", ago: 120),
        ])
        let a = try file(history, "a"), b = try file(history, "b")
        let runA = try XCTUnwrap(code.resume(a))
        history.select(b)
        code.historySelectionChanged()
        XCTAssertEqual(code.detail, .transcript)

        code.endSession(runA.id)
        XCTAssertTrue(made[0].disposed)
        XCTAssertEqual(history.selectedFile?.path, b.path, "右边还是 b 的记录")
        XCTAssertEqual(code.detail, .transcript)
    }

    /// 已结束、留着画面的会话上「结束会话」同「关闭」：结束终端，回到起始页。
    func testEndSessionOnAnEndedSessionIsClose() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 600)])
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                      directory: Self.shop))
        made[0].codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(code.runs.first?.isEnded, true)

        code.endSession(run.id)
        XCTAssertTrue(made[0].disposed)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(code.detail, .empty)
        XCTAssertNil(history.selectedFile)
    }

    /// 侧栏那一行右键「查看记录」：右边换成它的记录，会话照跑；「返回终端」（点那一行）回到它的终端。
    func testShowRecordFromTheSidebar() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "a", ago: 60),
            session("b", in: Self.infra, title: "b", ago: 120),
        ])
        let a = try file(history, "a"), b = try file(history, "b")
        let run = try XCTUnwrap(code.resume(a))
        history.select(b)
        code.historySelectionChanged()

        code.showRecord(of: run.id)
        XCTAssertEqual(history.selectedFile?.path, a.path)
        XCTAssertEqual(code.detail, .transcript, "看它的记录")
        XCTAssertEqual(code.displayedRun?.id, run.id)
        XCTAssertFalse(made[0].disposed)

        code.selectRun(run.id)
        XCTAssertEqual(code.detail, .terminal(run.id), "「返回终端」")
    }

    // MARK: ⌘W

    /// ⌘W 在 Code 标签页上（同 Claude Code Desktop 的「关闭会话」）：右边显示着这个标签页里的会话（它的终端，或者还在跑时
    /// 它的记录）就结束那个会话；起始页、看的是没在这里跑的会话的记录时关整个标签页。
    func testCloseShortcutEndsTheDisplayedSessionOtherwiseClosesTheTab() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "a", ago: 60),
            session("b", in: Self.infra, title: "b", ago: 120),
        ])
        XCTAssertEqual(code.closeShortcut, .closeTab, "起始页")

        let a = try file(history, "a"), b = try file(history, "b")
        history.select(b)
        code.historySelectionChanged()
        XCTAssertEqual(code.closeShortcut, .closeTab, "看一份没在跑的记录")

        let run = try XCTUnwrap(code.resume(a))
        XCTAssertEqual(code.detail, .terminal(run.id))
        XCTAssertEqual(code.closeShortcut, .endSession(run.id), "右边是它的终端")

        code.showRecord(of: run.id)
        XCTAssertEqual(code.detail, .transcript)
        XCTAssertEqual(code.closeShortcut, .endSession(run.id), "还在跑时看它的记录也算")

        history.select(b)
        code.historySelectionChanged()
        XCTAssertEqual(code.closeShortcut, .closeTab, "切去看别的会话的记录：右边不是它了")
        XCTAssertEqual(code.runs.map(\.id), [run.id])

        let fresh = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        XCTAssertEqual(code.closeShortcut, .endSession(fresh.id), "没对上记录的新会话")

        made[1].codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(code.runs.first { $0.id == fresh.id }?.isEnded, true)
        XCTAssertEqual(code.closeShortcut, .endSession(fresh.id), "已结束、留着画面的：⌘W 同「关闭」")

        code.endSession(fresh.id)
        XCTAssertEqual(code.closeShortcut, .closeTab, "回到起始页")
    }

    /// 本机终端窗口里按 ⌘W：Code 标签页右边是跑着的会话时只结束它，标签页留着（哪怕它是窗口里唯一的标签页）；
    /// 回到起始页之后再按才照旧（唯一的标签页时关窗口，否则关标签页）。
    func testLocalShellCloseShortcutEndsTheDisplayedSessionFirst() async throws {
        let model = LocalShellWindowModel(startShell: { _ in })
        let codeID = model.openCodeTabFromActivePane()
        let code = try XCTUnwrap(model.tabs.pane(codeID)?.payload.codeTab)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        let pane = try XCTUnwrap(run.terminal as? LocalShellPane)
        defer { model.disposeAll() }

        var windowCloses = 0
        model.handleCloseShortcut { windowCloses += 1 }
        for _ in 0..<200 where !pane.isDisposed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(pane.isDisposed, "结束右边那个会话（没连上：没有前台程序，不问）")
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(code.detail, .empty)
        XCTAssertEqual(model.tabs.panes.map(\.id), [codeID], "Code 标签页还在")
        XCTAssertEqual(windowCloses, 0)

        model.handleCloseShortcut { windowCloses += 1 }
        XCTAssertEqual(windowCloses, 1, "起始页：照旧，唯一的标签页时关窗口")

        let shell = model.addTab(directory: Self.shop)
        model.tabs.activateTab(at: 0)
        XCTAssertEqual(model.active?.id, codeID)
        model.handleCloseShortcut { windowCloses += 1 }
        for _ in 0..<200 where model.tabs.pane(codeID) != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.tabs.panes.map(\.id), [shell], "起始页：关 Code 标签页")
        XCTAssertEqual(windowCloses, 1)
    }

    /// SSH 的两种窗口（工作区窗口的终端区、终端窗口）里按 ⌘W：同上。
    func testWorkspaceCloseShortcutEndsTheDisplayedSessionFirst() async throws {
        let workspace = WorkspaceModel()
        let host = UUID()
        defer { workspace.dispose() }
        let codeID = workspace.openCodeTab(serverID: host, hostName: "h", directory: Self.shop)
        let code = try XCTUnwrap(workspace.terminalTabs.pane(codeID)?.payload.codeTab)

        // 终端窗口：Code 标签页是唯一的标签页。
        var windowCloses = 0
        _ = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        workspace.handleTerminalWindowCloseShortcut { windowCloses += 1 }
        for _ in 0..<200 where !code.runs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(code.runs.isEmpty, "结束右边那个会话")
        XCTAssertTrue(workspace.terminalPanes.isEmpty, "它的终端结束了")
        XCTAssertEqual(workspace.terminalTabs.panes.map(\.id), [codeID], "Code 标签页还在")
        XCTAssertEqual(windowCloses, 0)
        workspace.handleTerminalWindowCloseShortcut { windowCloses += 1 }
        XCTAssertEqual(windowCloses, 1, "起始页：照旧，唯一的标签页时关窗口")

        // 工作区窗口的终端区：先结束会话，再按一次关 Code 标签页（终端区空着也不关窗口）。
        let terminalID = workspace.openServer(profileID: host, title: "h")
        workspace.terminalTabs.activateTab(at: 0)
        XCTAssertEqual(workspace.terminalTabs.activePane?.id, codeID)
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        workspace.handleTerminalCloseShortcut()
        for _ in 0..<200 where !code.runs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(code.runs.contains { $0.id == second.id })
        XCTAssertEqual(workspace.terminalTabs.panes.map(\.id), [codeID, terminalID])

        workspace.handleTerminalCloseShortcut()
        for _ in 0..<200 where workspace.terminalTabs.pane(codeID) != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(workspace.terminalTabs.panes.map(\.id), [terminalID], "起始页：关 Code 标签页")
    }

    /// 结束会话前的确认：标题同关终端标签页（说在跑的是哪个程序），正文说结束会话。
    func testEndSessionPromptKeepsTheCloseTitle() throws {
        let close = try XCTUnwrap(TerminalActivity.running("claude").closePrompt())
        XCTAssertEqual(close.endingSession.title, close.title)
        XCTAssertNotEqual(close.endingSession.message, close.message)
    }

    /// 继续一份记录、很快退出（命令出错）时 Mac 照旧回到记录（Mac 不留报错画面，iOS 留：`CodeRunExitPolicy`）。
    func testExitPolicy() {
        XCTAssertTrue(CodeRunExitPolicy.keepsTerminal(hasListedRecord: false, ranFor: 600, quickExit: 0), "没有记录：留着")
        XCTAssertFalse(CodeRunExitPolicy.keepsTerminal(hasListedRecord: true, ranFor: 1, quickExit: 0), "Mac：有记录就回去")
        XCTAssertTrue(CodeRunExitPolicy.keepsTerminal(hasListedRecord: true, ranFor: 1, quickExit: 8), "iOS：很快退出的留着")
        XCTAssertFalse(CodeRunExitPolicy.keepsTerminal(hasListedRecord: true, ranFor: 60, quickExit: 8))
    }

    /// Mac 的终端怎么算「跑完了」：命令的结束标记到了，或者 shell 退出；连接失败不算（面板上给重试）。
    func testMacTerminalEndsOnFinishedCommandNotOnFailure() {
        let pane = PaneModel(serverProfileID: UUID())
        pane.runCodeCommand("claude")
        XCTAssertEqual(pane.session.trackedRun?.command, "claude")
        XCTAssertEqual(pane.session.trackedRun?.inSubshell, false, "不包子 shell")
        XCTAssertFalse(pane.codeCommandHasEnded)
        pane.session.markFailed("x")
        XCTAssertFalse(pane.codeCommandHasEnded, "连接失败不算结束")
        pane.session.trackedRun?.phase = .finished(0)
        XCTAssertTrue(pane.codeCommandHasEnded)
    }

    // MARK: 新会话与真实记录

    func testNewSessionGetsMergedIntoTheRealRecordOnce() async throws {
        let (code, history, source) = await makeCode(sessions: [session("old", in: Self.shop, title: "旧的", ago: 600)])
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                      directory: Self.shop))
        XCTAssertNil(run.path)
        XCTAssertEqual(code.detail, .terminal(run.id), "新会话直接在右边跑")
        XCTAssertNil(history.selectedFile)
        let listed = Set(history.visibleFiles.map(\.path))
        XCTAssertEqual(code.unlistedRuns(shown: listed).map(\.id), [run.id], "列表最顶上先是一行「新会话」")
        XCTAssertEqual(code.title(of: run), AgentHistoryText.newSession)

        await code.refreshList()
        XCTAssertNil(code.runs.first?.path, "记录还没写出来：对不上，留着")
        XCTAssertEqual(code.runs.count, 1)

        await source.add(session("fresh", in: Self.shop, title: "给订单接口加分页", ago: -1))
        await code.refreshList()
        await settle(history)
        code.matchNewSessions()
        let merged = try XCTUnwrap(code.runs.first)
        XCTAssertEqual(merged.path, try file(history, "fresh").path, "对上了起之后才出现的那一份")
        XCTAssertEqual(history.selectedFile?.sessionID, "fresh", "右边看着它的继续看着它：改由列表选中那份记录")
        XCTAssertEqual(code.detail, .terminal(run.id))
        XCTAssertEqual(code.title(of: merged), "给订单接口加分页", "换成记录的标题")
        XCTAssertTrue(code.unlistedRuns(shown: Set(history.visibleFiles.map(\.path))).isEmpty,
                      "对上之后顶上那一行消失，回到那份记录平常的那一行（不重复）")
        XCTAssertFalse(history.pins?.isPinned(try file(history, "fresh")) ?? false, "不自动置顶")
        XCTAssertEqual(code.runs.count, 1)
    }

    /// 同一个目录先后开两个 Claude 新会话（用户实测：两行「新会话」一直不变）：起的时候就用 `--session-id` 定好会话 ID，
    /// 记录写出来后各自按 ID 对上，不靠「同一个目录只有一个在等」去猜。
    func testTwoClaudeSessionsInOneDirectoryEachMatchTheirOwnRecord() async throws {
        let (code, history, source) = await makeCode(sessions: [session("old", in: Self.shop, title: "旧的", ago: 600)])
        let first = try XCTUnwrap(code.startNewSession(tool: .claude, in: Self.shop))
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, in: Self.shop))
        let firstID = try XCTUnwrap(first.presetSessionID)
        let secondID = try XCTUnwrap(second.presetSessionID)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertTrue(ClaudeResumeCommand.isSessionID(firstID))
        XCTAssertEqual(made.map(\.command), ["cd -- '/srv/shop' && claude --session-id \(firstID)",
                                             "cd -- '/srv/shop' && claude --session-id \(secondID)"])

        // 后开的那个先说话、先写出记录：不能被先开的那个抢走。
        await source.add(session(secondID, in: Self.shop, title: "第二个", ago: -1))
        await code.refreshList()
        await settle(history)
        code.matchNewSessions()
        XCTAssertNil(code.runs.first { $0.id == first.id }?.path, "先开的那个还没写记录：不认别人的")
        XCTAssertEqual(code.runs.first { $0.id == second.id }?.path, try file(history, secondID).path)
        XCTAssertEqual(code.title(of: try XCTUnwrap(code.runs.first { $0.id == second.id })), "第二个")

        await source.add(session(firstID, in: Self.shop, title: "第一个", ago: -2))
        await code.refreshList()
        await settle(history)
        code.matchNewSessions()
        XCTAssertEqual(code.runs.first { $0.id == first.id }?.path, try file(history, firstID).path)
        XCTAssertEqual(code.title(of: try XCTUnwrap(code.runs.first { $0.id == first.id })), "第一个")

        // 已结束的新会话「重新开始」：换一个新的会话 ID，不撞上用过的那个。
        let endedID = try await endedUnmatchedRun(code)
        let restarted = try XCTUnwrap(code.restart(endedID))
        XCTAssertNotNil(restarted.presetSessionID)
        XCTAssertFalse([firstID, secondID].contains(restarted.presetSessionID ?? ""))
    }

    /// 起一个新会话、让它结束且对不上记录（重新开始要的样子）。
    private func endedUnmatchedRun(_ code: CodeTabModel) async throws -> UUID {
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, in: Self.shop))
        let terminal = try XCTUnwrap(made.first { $0.id == run.id })
        terminal.codeCommandHasEnded = true
        code.checkRuns()
        for _ in 0..<200 where code.runs.first(where: { $0.id == run.id })?.isEnded != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(code.runs.first { $0.id == run.id }?.isEnded, true)
        return run.id
    }

    /// 这个功能之前开的新会话（没定会话 ID）：用户实测同一个目录里四行「新会话」，下面又各有一行它们自己的记录。
    /// 从主机上在跑的 Claude 进程（`~/.claude/sessions`）认出自己的会话 ID，之后照定了 ID 的对记录；重启后接回也还记着。
    func testLegacyNewSessionsAdoptTheirLiveProcess() async throws {
        let (code, history, source) = await makeCode(sessions: [session("old", in: Self.shop, title: "旧的", ago: 600)])
        let first = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                        directory: Self.shop))
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '/srv/shop' && claude",
                                                         directory: Self.shop))
        XCTAssertNil(first.presetSessionID)
        func live(_ id: String, after seconds: TimeInterval, of run: CodeTabModel.Run, in directory: String = Self.shop)
            -> AgentLiveSession {
            AgentLiveSession(tool: .claude, sessionID: id, pid: Int.random(in: 1000...9999), directory: directory,
                             state: .idle, startedAt: run.startedAt.addingTimeInterval(seconds))
        }
        await source.setLiveSessions([
            live("aaaa1111-0000-4000-8000-000000000001", after: 1.2, of: first),
            live("bbbb2222-0000-4000-8000-000000000002", after: 0.8, of: second),
            live("cccc3333-0000-4000-8000-000000000003", after: -3600, of: first),
            live("dddd4444-0000-4000-8000-000000000004", after: 0.1, of: first, in: Self.infra),
        ])
        await history.refreshLiveSessions()
        code.matchNewSessions()
        XCTAssertEqual(code.runs.first { $0.id == first.id }?.presetSessionID, "aaaa1111-0000-4000-8000-000000000001")
        XCTAssertEqual(code.runs.first { $0.id == second.id }?.presetSessionID, "bbbb2222-0000-4000-8000-000000000002")
        XCTAssertEqual(code.record(id: UUID()).runs.map(\.presetSessionID),
                       ["aaaa1111-0000-4000-8000-000000000001", "bbbb2222-0000-4000-8000-000000000002"],
                       "存进布局：重启后接回照旧按它认")

        await source.add(session("aaaa1111-0000-4000-8000-000000000001", in: Self.shop, title: "第一个", ago: -1))
        await source.add(session("bbbb2222-0000-4000-8000-000000000002", in: Self.shop, title: "第二个", ago: -2))
        await code.refreshList()
        await settle(history)
        code.matchNewSessions()
        XCTAssertEqual(code.title(of: try XCTUnwrap(code.runs.first { $0.id == first.id })), "第一个")
        XCTAssertEqual(code.title(of: try XCTUnwrap(code.runs.first { $0.id == second.id })), "第二个")
        XCTAssertTrue(code.unlistedRuns(shown: Set(history.visibleFiles.map(\.path))).isEmpty,
                      "顶上的「新会话」没了，回到各自记录那一行（不重复）")
    }

    func testAdoptRules() {
        let now = Date()
        func run(_ directory: String = Self.shop, after seconds: TimeInterval = 0) -> CodeTabModel.Run {
            CodeTabModel.Run(terminal: FakeTerminal(directory: directory), tool: .claude, directory: directory,
                             startedAt: now.addingTimeInterval(seconds), path: nil, knownPaths: [], title: nil)
        }
        func live(_ id: String, at seconds: TimeInterval, _ directory: String = Self.shop,
                  tool: AgentHistoryTool = .claude) -> AgentLiveSession {
            AgentLiveSession(tool: tool, sessionID: id, pid: 1, directory: directory, state: .idle,
                             startedAt: now.addingTimeInterval(seconds))
        }
        let a = run(), b = run(after: 30)
        let sessions = [live("A", at: 31), live("B", at: 1), live("late", at: 400), live("x", at: 2, Self.infra),
                        live("codex", at: 0.5, tool: .codex)]
        XCTAssertEqual(CodeTabModel.adopt([a, b], live: sessions, claimed: []), [a.id: "b", b.id: "a"],
                       "按时间差从小到大配对；别的目录、别的工具、起得太晚的不要（ID 记成小写）")
        XCTAssertEqual(CodeTabModel.adopt([a], live: sessions, claimed: ["b"]), [a.id: "a"],
                       "被别的会话占着的不要：退到下一个合窗口的")
        XCTAssertEqual(CodeTabModel.adopt([a], live: [live("skewed", at: -3600)], claimed: []), [:],
                       "主机的钟差得太远：认不上，照旧去猜")
    }

    /// 只给 Claude 定会话 ID：别的工具没有这个参数，照旧事后去对。
    func testOnlyClaudeGetsAPresetSessionID() async throws {
        let source = AgentHistoryFakeSource(tool: .codex, sessions: [])
        let history = AgentHistoryModel(source: source, preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        await settle(history)
        let code = CodeTabModel(hostName: "h", directory: Self.shop) { [unowned self] directory in
            let terminal = FakeTerminal(directory: directory)
            made.append(terminal)
            return terminal
        }
        code.install(AgentHistoryConnection(history: history))
        let run = try XCTUnwrap(code.startNewSession(tool: .codex, in: Self.shop))
        XCTAssertNil(run.presetSessionID)
        XCTAssertEqual(made.last?.command, "cd -- '/srv/shop' && codex")
    }

    /// 对上了记录、但列表里还没有那一行（还没重列、被「显示」筛掉）：照样留在顶上，不丢。
    func testRunWhoseRecordIsNotListedStaysOnTop() async throws {
        let (code, history, _) = await makeCode(sessions: [session("a", in: Self.shop, title: "t", ago: 60)])
        let a = try file(history, "a")
        let run = try XCTUnwrap(code.resume(a))
        XCTAssertTrue(code.unlistedRuns(shown: [a.path]).isEmpty, "列表里有它的行：顶上不再出")
        XCTAssertEqual(code.unlistedRuns(shown: []).map(\.id), [run.id], "列表里没有它的行：顶上出")
        XCTAssertEqual(code.title(of: run), "t")
    }

    func testMatchRules() {
        let now = Date()
        func file(_ id: String, tool: AgentHistoryTool = .claude, directory: String, modified: TimeInterval)
            -> AgentHistorySessionFile {
            let project = AgentHistoryProject(id: tool == .claude ? ClaudeProjectPath.encode(directory) : "2026-11-20",
                                              path: "/fake/\(id)", modifiedAt: nil,
                                              directory: tool == .claude ? nil : directory, tool: tool)
            return AgentHistorySessionFile(sessionID: id, project: project, path: "/fake/\(id).jsonl", size: 1,
                                           modifiedAt: now.addingTimeInterval(modified))
        }
        func run(tool: AgentHistoryTool = .claude, directory: String, known: Set<String> = []) -> CodeTabModel.Run {
            CodeTabModel.Run(terminal: FakeTerminal(directory: directory), tool: tool, directory: directory,
                             startedAt: now, path: nil, knownPaths: known, title: nil)
        }
        let shop = run(directory: Self.shop, known: ["/fake/old.jsonl"])
        let files = [
            file("old", directory: Self.shop, modified: 5),
            file("other-dir", directory: Self.infra, modified: 5),
            file("codex", tool: .codex, directory: Self.shop, modified: 5),
            file("stale", directory: Self.shop, modified: -3600),
            file("new", directory: Self.shop, modified: 3),
            file("newer", directory: Self.shop, modified: 8),
        ]
        XCTAssertEqual(CodeTabModel.match([shop], files: files, metadata: [:], claimed: []),
                       [shop.id: "/fake/newer.jsonl"],
                       "同工具、同目录、起之后才出现的；有几份取最近改过的")
        XCTAssertEqual(CodeTabModel.match([shop], files: files, metadata: [:], claimed: ["/fake/newer.jsonl"]),
                       [shop.id: "/fake/new.jsonl"], "被别的会话占着的不要")
        let codex = run(tool: .codex, directory: Self.shop)
        XCTAssertEqual(CodeTabModel.match([codex], files: files, metadata: [:], claimed: []), [codex.id: "/fake/codex.jsonl"],
                       "Codex 的项目带着目录")
        let twin = run(directory: Self.shop)
        XCTAssertTrue(CodeTabModel.match([shop, twin], files: files, metadata: [:], claimed: []).isEmpty,
                      "同一个目录同时等着两个新会话：分不清，都不对")

        // 起的时候定好了会话 ID 的（Claude 的 `--session-id`）：按 ID 认，同目录等着几个都分得清；
        // 没定 ID 的那个不去抢定了 ID 的那份。
        func preset(_ id: String) -> CodeTabModel.Run {
            CodeTabModel.Run(terminal: FakeTerminal(directory: Self.shop), tool: .claude, directory: Self.shop,
                             startedAt: now, path: nil, knownPaths: [], title: nil, presetSessionID: id)
        }
        let a = preset("new"), b = preset("newer")
        XCTAssertEqual(CodeTabModel.match([a, b], files: files, metadata: [:], claimed: []),
                       [a.id: "/fake/new.jsonl", b.id: "/fake/newer.jsonl"])
        XCTAssertEqual(CodeTabModel.match([preset("missing")], files: files, metadata: [:], claimed: []), [:],
                       "定了 ID 的记录还没写出来：不退回去猜别的")
        XCTAssertEqual(CodeTabModel.match([shop, b], files: files, metadata: [:], claimed: []),
                       [shop.id: "/fake/new.jsonl", b.id: "/fake/newer.jsonl"],
                       "同目录另一个是定了 ID 的：不算分不清，最近那份留给它")
    }

    // MARK: 关标签页

    func testCloseEndsEveryRun() async throws {
        let (code, history, _) = await makeCode(sessions: [
            session("a", in: Self.shop, title: "a", ago: 60),
            session("b", in: Self.infra, title: "b", ago: 120),
        ])
        _ = code.resume(try file(history, "a"))
        _ = code.resume(try file(history, "b"))
        _ = code.startNewSession(tool: .claude, command: "claude", directory: Self.shop)
        XCTAssertEqual(code.terminals.count, 3)
        code.close()
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertTrue(made.allSatisfy(\.disposed), "确认后这些会话一起结束")
        XCTAssertNil(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop), "关了就不再起")
    }

    func testClosePromptCountsBusySessions() {
        XCTAssertNil(TerminalClosePrompt.forTab([.idle, .idle], tabName: "Code"), "都停在提示符上：不问")
        XCTAssertEqual(TerminalClosePrompt.forTab([.running("claude"), .idle], tabName: "Code"),
                       TerminalActivity.running("claude").closePrompt(tabName: "Code"), "只有一个在跑：和普通标签页说的一样")
        let many = TerminalClosePrompt.forTab([.running("claude"), .unknown, .idle], tabName: "Code")
        XCTAssertNotNil(many)
        XCTAssertTrue(many?.title.contains("2") == true, "好几个：说个数")
    }

    // MARK: SSH 的终端区

    func testWorkspaceOpensCodeTabForTheFrontHostAndItIsNotASession() throws {
        let workspace = WorkspaceModel()
        let host = UUID(), other = UUID()
        workspace.openServer(profileID: host, title: "prod-web-01")
        let codeID = workspace.openCodeTabFromActivePane(fallbackServerID: other) { $0 == host ? "prod-web-01" : "fallback" }
        let tab = try XCTUnwrap(workspace.terminalTabs.pane(codeID))
        let code = try XCTUnwrap(tab.payload.codeTab)
        XCTAssertEqual(tab.payload.serverProfileID, host, "开的是前台标签页那台")
        XCTAssertEqual(code.hostName, "prod-web-01")
        XCTAssertEqual(workspace.terminalTabs.activePane?.id, codeID)
        XCTAssertEqual(workspace.focusedTerminalServerID, host, "标题栏跟着 Code 标签页的主机")
        XCTAssertNil(workspace.focusedTerminalSession(), "右边没有终端")

        XCTAssertNil(WorkspaceModel.heldSessionID(tab), "Code 标签页不是会话（手机远控的标签顺序不含它）")
        XCTAssertEqual(WorkspaceModel.layoutTabID(tab), tab.payload.id, "保持进程的布局里记着它自己的 id，重启后在原位开回来")
        XCTAssertEqual(workspace.snapshot().terminalTabs?.paneOrder.count, 1, "不进工作区快照")

        let empty = WorkspaceModel()
        let fallbackID = empty.openCodeTabFromActivePane(fallbackServerID: other) { _ in "fallback" }
        XCTAssertEqual(empty.terminalTabs.pane(fallbackID)?.payload.serverProfileID, other, "一个标签页都没有：开本窗口那台")
        workspace.dispose()
        empty.dispose()
    }

    func testWorkspaceRunsAreRealTerminalsOutsideTheTree() throws {
        let workspace = WorkspaceModel()
        let host = UUID()
        var connected: [UUID] = []
        workspace.connectCodeRun = { connected.append($0.id) }
        workspace.openServer(profileID: host, title: "prod-web-01")
        let codeID = workspace.openCodeTabFromActivePane(fallbackServerID: host) { _ in "prod-web-01" }
        let code = try XCTUnwrap(workspace.terminalTabs.pane(codeID)?.payload.codeTab)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        let pane = try XCTUnwrap(run.terminal as? PaneModel)

        XCTAssertEqual(connected, [pane.id], "建好就去连，不等面板显示出来")
        XCTAssertEqual(pane.serverProfileID, host)
        XCTAssertEqual(pane.tabTitle, "prod-web-01", "旧版重启后把它接回成普通标签页时的名字")
        XCTAssertEqual(workspace.terminalTabs.panes.count, 2, "不在标签树里")
        XCTAssertTrue(workspace.terminalPanes.contains { $0 === pane }, "关窗口的确认、注册表都看得到它")
        XCTAssertTrue(workspace.terminalSessions.contains { $0 === pane.session })
        XCTAssertEqual(workspace.focusedTerminalSessionID, pane.id, "右边是它的终端时它就是前台会话")
        XCTAssertTrue(workspace.focusedTerminalSession() === pane.session)

        // 点系统通知回到它：切到 Code 标签页，右边换成它。
        workspace.terminalTabs.activateTab(at: 0)
        XCTAssertTrue(workspace.revealTerminal(paneID: pane.id))
        XCTAssertEqual(workspace.terminalTabs.activePane?.id, codeID)
        XCTAssertEqual(code.detail, .terminal(pane.id))

        // 挪成普通标签页：同一条会话，不重开。
        workspace.moveCodeRunToTab(pane.id, fromCodeTab: codeID)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertTrue(workspace.terminalTabs.pane(pane.id)?.payload === pane)
        XCTAssertEqual(WorkspaceModel.heldSessionID(try XCTUnwrap(workspace.terminalTabs.pane(pane.id))), pane.id)
        workspace.dispose()
    }

    func testWorkspaceCloseTerminalEndsARunAndClosingTheTabEndsTheRest() throws {
        let workspace = WorkspaceModel()
        let host = UUID()
        let codeID = workspace.openCodeTab(serverID: host, hostName: "h", directory: Self.shop)
        let code = try XCTUnwrap(workspace.terminalTabs.pane(codeID)?.payload.codeTab)
        let first = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        let second = try XCTUnwrap(code.startNewSession(tool: .codex, command: "codex", directory: Self.shop))

        XCTAssertTrue(workspace.closeTerminal(paneID: first.id), "手机远控「同时关闭 Mac 上的终端」")
        XCTAssertEqual(code.runs.map(\.id), [second.id])

        workspace.terminalTabs.closePane(codeID)
        XCTAssertTrue(code.runs.isEmpty, "关 Code 标签页：里面的会话一起结束")
        XCTAssertTrue(workspace.terminalPanes.isEmpty)
        workspace.dispose()
    }

    func testRightClickHistoryReusesTheCodeTabInTheSameGroup() throws {
        let workspace = WorkspaceModel()
        let host = UUID()
        let terminalID = workspace.openServer(profileID: host, title: "prod-web-01")
        let terminal = try XCTUnwrap(workspace.terminalTabs.pane(terminalID)?.payload)

        workspace.showCodeTab(for: terminal, hostName: "prod-web-01")
        XCTAssertEqual(workspace.terminalTabs.panes.count, 2, "没有就新开")
        let codeTab = try XCTUnwrap(workspace.terminalTabs.activePane)
        XCTAssertNotNil(codeTab.payload.codeTab)

        workspace.terminalTabs.activateTab(at: 0)
        workspace.showCodeTab(for: terminal, hostName: "prod-web-01")
        XCTAssertEqual(workspace.terminalTabs.panes.count, 2, "组里已经有同一台主机的：切过去")
        XCTAssertEqual(workspace.terminalTabs.activePane?.id, codeTab.id)

        let otherHost = workspace.openServer(profileID: UUID(), title: "other")
        workspace.showCodeTab(for: try XCTUnwrap(workspace.terminalTabs.pane(otherHost)?.payload), hostName: "other")
        XCTAssertEqual(workspace.terminalTabs.panes.filter { $0.payload.codeTab != nil }.count, 2, "别的主机另开一个")
        workspace.dispose()
    }

    func testRevealRequestRepeats() {
        let code = CodeTabModel(hostName: "h", directory: nil) { _ in nil }
        code.requestReveal(directory: "/srv/app")
        let first = code.reveal
        XCTAssertEqual(first?.directory, "/srv/app")
        code.requestReveal(directory: "/srv/app")
        XCTAssertNotEqual(code.reveal, first, "同一个目录再要一次也要再滚过去")
        code.requestReveal(directory: nil)
        XCTAssertEqual(code.reveal?.directory, "/srv/app", "不知道目录就只切过去，不动列表")
    }

    // MARK: 本机终端窗口

    func testLocalShellWindowOpensCodeTabAndRunsShellsInIt() throws {
        var started: [UUID] = []
        let model = LocalShellWindowModel(startShell: { started.append($0.id) })
        let shell = model.addTab(directory: "/Users/me/shop")
        let codeID = model.openCodeTabFromActivePane()
        let tab = try XCTUnwrap(model.tabs.pane(codeID))
        let code = try XCTUnwrap(tab.payload.codeTab)
        XCTAssertEqual(started, [shell], "Code 标签页本身不起 shell")
        XCTAssertEqual(code.newSessionDirectory, "/Users/me/shop", "「＋」新会话的目录取前台标签页的")
        XCTAssertEqual(code.hostName, LocalShellIdentity.serverName)
        XCTAssertNil(LocalShellWindowModel.heldSessionID(tab), "不是会话（手机远控的标签顺序不含它）")
        XCTAssertEqual(LocalShellWindowModel.layoutTabID(tab), codeID, "保持进程的布局里记着它自己的 id")
        XCTAssertEqual(model.panes.map(\.id), [shell], "也不算一个 shell")
        XCTAssertNil(model.focusedSessionID)

        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/Users/me/shop"))
        let pane = try XCTUnwrap(run.terminal as? LocalShellPane)
        XCTAssertEqual(started, [shell, pane.id], "继续 / 新开在 Code 标签页里起一个真的本机 shell")
        XCTAssertEqual(pane.workingDirectory, "/Users/me/shop")
        XCTAssertEqual(pane.session.trackedRun?.command, "claude", "命令交给这个 shell 的会话")
        XCTAssertEqual(model.tabs.panes.count, 2, "不另开标签页")
        XCTAssertEqual(Set(model.panes.map(\.id)), [shell, pane.id], "关窗口的确认、退出流程看得到它")
        XCTAssertEqual(model.focusedSessionID, pane.id)
        XCTAssertEqual(model.pane(pane.id)?.defaultTitle, pane.defaultTitle)

        model.tabs.activateTab(at: 0)
        XCTAssertTrue(model.reveal(pane.id), "点系统通知回到它")
        XCTAssertEqual(model.active?.id, codeID)

        XCTAssertTrue(model.close(pane.id), "手机远控关它：只结束这个 shell")
        XCTAssertTrue(pane.isDisposed)
        XCTAssertEqual(model.tabs.panes.count, 2)
        model.disposeAll()
    }

    func testLocalShellRightClickHistoryReusesAndMovesRunToTab() throws {
        let model = LocalShellWindowModel(startShell: { _ in })
        let shellID = model.addTab(directory: "/Users/me/blog")
        let shell = try XCTUnwrap(model.tabs.pane(shellID)?.payload)
        model.showCodeTab(for: shell)
        let codeTab = try XCTUnwrap(model.active)
        let code = try XCTUnwrap(codeTab.codeTab)
        XCTAssertEqual(code.reveal?.directory, "/Users/me/blog", "定位到那个 shell 所在目录的那一组")

        model.tabs.activateTab(at: 0)
        model.showCodeTab(for: shell)
        XCTAssertEqual(model.tabs.panes.count, 2, "组里已经有了：切过去")
        XCTAssertEqual(model.active?.id, codeTab.id)

        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/Users/me/blog"))
        model.moveCodeRunToTab(run.id, fromCodeTab: codeTab.id)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(model.tabs.panes.count, 3, "挪成普通标签页")
        XCTAssertNotNil(LocalShellWindowModel.heldSessionID(try XCTUnwrap(model.tabs.pane(run.id))))

        // ⌘W 按标签页数：三个标签页时只关前台那个（Code 标签页里跑着的不算标签页）。
        var closedWindow = false
        model.handleCloseShortcut { closedWindow = true }
        XCTAssertFalse(closedWindow)
        model.disposeAll()
    }

    // MARK: 标签条

    /// 标签条上 Code 标签页那一格不画图标：「● Code ×」（带主机名时「● Code · 主机名 ×」）。
    func testCodeTabChipHasNoIcon() throws {
        let workspace = WorkspaceModel()
        let codeID = workspace.openCodeTab(serverID: UUID(), hostName: "prod-web-01", directory: Self.shop)
        let tab = try XCTUnwrap(workspace.terminalTabs.pane(codeID))
        let descriptor = TerminalArea.descriptor(for: tab, profiles: [:], showsHost: true)
        XCTAssertEqual(descriptor.icon, .none)
        XCTAssertEqual(descriptor.title, "Code · prod-web-01")
        workspace.dispose()

        let model = LocalShellWindowModel(startShell: { _ in })
        let localID = model.openCodeTabFromActivePane()
        let pane = try XCTUnwrap(model.tabs.pane(localID)?.payload)
        XCTAssertEqual(LocalShellTerminalArea.descriptor(for: pane).icon, .none)
        XCTAssertEqual(LocalShellTerminalArea.descriptor(for: pane).title, "Code")
        model.disposeAll()
    }

    // MARK: 模式开关

    func testTerminalWindowModeToggleHasTwoSegments() {
        XCTAssertEqual(TerminalWindowContentMode.allCases, [.terminal, .agent], "Code 是标签页，不是一档模式")
    }
}

// MARK: 接着往下聊

extension CodeTabTests {
    /// 跑着的会话上下文满了接着来（另起一份新记录）：「运行中」那一行和正看着的记录跟到新的那份上（用户报的：两行同名）。
    func testRunFollowsTheContinuedRecord() async throws {
        let (code, history, source) = await makeCode(sessions: [session("old", in: Self.shop, title: "Code 视图侧边栏", ago: 90)])
        let oldFile = try file(history, "old")
        let run = try XCTUnwrap(code.resume(oldFile))
        code.showRecord(of: run.id)
        XCTAssertEqual(history.selectedFile?.path, oldFile.path)

        await source.update("old") {
            $0.continuedIn = "new"
            $0.size += 200
            $0.modifiedAt = Date().addingTimeInterval(-60)
        }
        await source.add(session("new", in: Self.shop, title: "Code 视图侧边栏", ago: 0))
        await history.reload(showsLoading: false)
        await settle(history)
        for _ in 0..<200 where history.metadata[oldFile.path]?.continuedIn == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        code.checkRuns()

        let newFile = try file(history, "new")
        XCTAssertEqual(code.runs.first?.path, newFile.path, "跑着的会话跟到新的那份上")
        XCTAssertEqual(code.runs.first?.key, AgentHistoryPinKey(newFile), "存进布局的也是新的那份")
        XCTAssertEqual(history.selectedFile?.path, newFile.path, "正看着的记录换成新的那份")
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["new"], "侧栏只有一行")
        XCTAssertEqual(made.count, 1, "不另起终端")
    }

    /// 两个终端跑着同一份 Claude 会话（例如先开终端 1 对上了记录，后来又开终端 2 并在里面 `/resume` 到同一会话）：
    /// 终端 2 从自己的独立活进程认领到同一会话 ID 并收敛到记录，标题换成真实标题、不再永久显示「新会话」；
    /// 两边都能各自点进自己的终端、互不抢焦点，查看记录与关闭主会话升格也正常。
    func testSecondTerminalSharingSessionConvergesAndSelectsIndependently() async throws {
        let sid = "6d42f3d6-f810-4a5d-83be-83fbaa51b9c5"
        let (code, history, source) = await makeCode(sessions: [
            session(sid, in: Self.shop, title: "审查邮件与页面访问问题", ago: 300),
        ])
        let record = try file(history, sid)
        let first = try XCTUnwrap(code.resume(record))
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, command: "cd -- '\(Self.shop)' && claude",
                                                        directory: Self.shop))
        XCTAssertEqual(code.detail, .terminal(second.id))
        XCTAssertEqual(code.title(of: second), AgentHistoryText.newSession)

        await source.setLiveSessions([
            AgentLiveSession(tool: .claude, sessionID: sid, pid: 48897, directory: Self.shop,
                             state: .idle, startedAt: first.startedAt.addingTimeInterval(1)),
            AgentLiveSession(tool: .claude, sessionID: sid, pid: 67582, directory: Self.shop,
                             state: .working, startedAt: second.startedAt.addingTimeInterval(1)),
        ])
        await history.refreshLiveSessions()
        code.matchNewSessions()

        let converged = try XCTUnwrap(code.runs.first { $0.id == second.id })
        XCTAssertEqual(converged.path, record.path, "第二个终端收敛到同一份记录，不再卡在 path == nil 触发全量重列")
        XCTAssertEqual(converged.key, AgentHistoryPinKey(record))
        XCTAssertEqual(code.title(of: converged), "审查邮件与页面访问问题", "标题换成真实会话标题，不再叫「新会话」")
        XCTAssertEqual(code.detail, .terminal(second.id), "收敛时不把正在看的终端切走成主会话")

        // 两个终端可以分别切回各自的终端，互不劫持。
        code.selectRun(first.id)
        XCTAssertEqual(code.detail, .terminal(first.id))
        code.selectRun(second.id)
        XCTAssertEqual(code.detail, .terminal(second.id))

        // 副会话切到「查看记录」时正常展示记录，不退回主会话终端。
        code.showRecord(of: second.id)
        code.historySelectionChanged()
        XCTAssertEqual(code.detail, .transcript)

        // 主会话结束后，正在看着的副会话无缝升格为主会话。
        code.selectRun(second.id)
        XCTAssertEqual(code.detail, .terminal(second.id))
        code.endSession(first.id)
        XCTAssertEqual(code.detail, .terminal(second.id))
        XCTAssertEqual(history.selectedFile?.path, record.path)
    }

    /// 排在第一页（24 行）之后的旧会话仍在跑时（例如重启接回或早上开着后来被新会话挤出第一页）：
    /// `CodeTabModel` 自动把它的路径同步进 `history.activeRunPaths`，让侧栏优先读出元数据并按真实活跃时间保底纳入 `visibleFiles`，
    /// 不落进 `unlistedRuns` / `leading` 抢第一行；结束会话后自动移出 `activeRunPaths`。
    func testCodeTabModelSyncsActiveRunPathsForOldResumedRun() async throws {
        let oldID = "2561f60d-15a5-4099-ba25-bc6a58d9009d"
        var sessions = (0..<35).map { index in
            session("s\(index)", in: Self.shop, title: "会话 \(index)", ago: TimeInterval(index * 60))
        }
        sessions.append(session(oldID, in: Self.shop, title: "terminal-window-chrome-tabs", ago: 8 * 3600))
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let history = AgentHistoryModel(source: source, preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 where history.visibleFiles.count < 24 { try? await Task.sleep(for: .milliseconds(5)) }

        let oldFile = try file(history, oldID)
        XCTAssertFalse(history.visibleFiles.contains { $0.path == oldFile.path }, "旧会话原本在第一页之外")

        let terminal = FakeTerminal(directory: Self.shop)
        let code = CodeTabModel(hostName: "prod-web-01", directory: Self.shop) { [unowned self] directory in
            let next = FakeTerminal(directory: directory)
            made.append(next)
            return next
        }
        code.restore(CodeTabRecord(id: UUID(), runs: [
            CodeRunRecord(session: terminal.id, tool: .claude, sessionID: oldID, directory: Self.shop,
                          startedAt: Date().addingTimeInterval(-8 * 3600)),
        ]), terminals: [terminal.id: terminal])
        code.install(AgentHistoryConnection(history: history))
        code.applyRestoredState()

        let run = try XCTUnwrap(code.runs.first)
        XCTAssertEqual(run.path, oldFile.path)
        XCTAssertEqual(history.activeRunPaths, [oldFile.path], "CodeTabModel 同步跑着的会话路径到 history")
        for _ in 0..<200 where !history.visibleFiles.contains(where: { $0.path == oldFile.path }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(history.visibleFiles.first?.sessionID, "s0", "最新会话仍在第一")
        XCTAssertEqual(history.visibleFiles.last?.path, oldFile.path, "旧运行会话按真实时间排在后面")
        XCTAssertTrue(code.unlistedRuns(shown: Set(history.visibleFiles.map(\.path))).isEmpty,
                      "已在可见列表里，不落入 unlistedRuns / leading")

        code.endSession(run.id)
        XCTAssertTrue(history.activeRunPaths.isEmpty, "结束会话后清理 activeRunPaths")
    }
}
