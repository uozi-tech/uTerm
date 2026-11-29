import XCTest
@testable import uTerm

/// 控制台并进 Code 标签页之后的规则：选中控制台时右边是它（不打断跑着的会话、⌘W 不去结束会话），点别的会话 / 「＋」/
/// 新开会话就回去；控制台被删了回到起始页；控制台自己的 Claude 会话不在历史列表里重复出现。终端都是假的。
@MainActor
final class ConsoleCodeTabTests: XCTestCase {
    private final class FakeTerminal: CodeTabTerminal {
        let id = UUID()
        private(set) var disposed = false
        var codeCommandHasEnded = false
        func runCodeCommand(_ command: String) {}
        func dispose() { disposed = true }
    }

    private typealias Session = AgentHistoryFakeSource.Session
    private static let shop = "/srv/shop"

    private func makeCode() async -> (CodeTabModel, AgentHistoryModel) {
        let sessions = [
            Session(id: "a", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "登录接口",
                    modifiedAt: Date().addingTimeInterval(-600)),
            Session(id: "console-1", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop,
                    title: "控制台的会话", modifiedAt: Date().addingTimeInterval(-60)),
        ]
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions),
                                         preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 where history.hasMore || history.isListing {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let code = CodeTabModel(hostName: "Mac", directory: Self.shop) { _ in FakeTerminal() }
        code.install(AgentHistoryConnection(history: history))
        return (code, history)
    }

    func testSelectingAConsoleShowsItWithoutTouchingRunningSessions() async throws {
        let (code, history) = await makeCode()
        let a = try XCTUnwrap(history.files.first { $0.sessionID == "a" })
        let run = try XCTUnwrap(code.resume(a))
        let console = UUID()

        code.selectConsole(console)
        XCTAssertEqual(code.detail, .console(console))
        XCTAssertNil(history.selectedFile, "列表的选中清掉：之后点回原来那一行也算一次换选中")
        XCTAssertNil(code.displayedRun)
        XCTAssertNil(code.displayedTerminal)
        XCTAssertEqual(code.closeShortcut, .closeTab, "看着控制台时 ⌘W 不去结束别的会话")
        XCTAssertEqual(code.runs.count, 1)
        XCTAssertFalse((run.terminal as? FakeTerminal)?.disposed ?? true, "跑着的会话不受影响")

        code.selectRun(run.id)
        XCTAssertEqual(code.detail, .terminal(run.id), "点跑着的会话：回到它的终端")

        code.selectConsole(console)
        history.select(a)
        code.historySelectionChanged()
        XCTAssertNotEqual(code.detail, .console(console), "点列表里一行：看那个会话")

        code.selectConsole(console)
        code.showNewSessionPage()
        XCTAssertEqual(code.detail, .empty, "「＋」：起始页")

        code.selectConsole(console)
        let started = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: Self.shop))
        XCTAssertEqual(code.detail, .terminal(started.id), "新开的会话：右边是它")
    }

    func testRemovingTheShownConsoleFallsBackToTheStartPage() async {
        let (code, _) = await makeCode()
        let shown = UUID()
        code.selectConsole(shown)
        code.consoleRemoved(UUID())
        XCTAssertEqual(code.detail, .console(shown), "删的是别的控制台：不动")
        code.consoleRemoved(shown)
        XCTAssertEqual(code.detail, .empty)
    }

    func testConsoleSessionsAreHiddenFromTheHistoryList() async throws {
        let (_, history) = await makeCode()
        XCTAssertEqual(Set(history.visibleFiles.map(\.sessionID)), ["a", "console-1"])
        history.hiddenSessionIDs = ["console-1"]
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["a"], "控制台自己的会话在侧栏顶上，不在历史里再出一次")
        XCTAssertNotNil(history.files.first { $0.sessionID == "console-1" }, "只是不列出来，记录还在")
    }

    /// 顶栏的操作按状态摆：启动中和运行中是同一排图标（重新启动的位置转圈、停止灰掉），不换成一个带字的「正在启动…」按钮。
    /// 2026-11-29 用户报：点了重新启动，顶栏一闪而过一个按钮（运行中 → 启动中 → 运行中，两排按钮来回换）。
    func testRestartingKeepsTheRunningControlsInPlace() {
        typealias P = ConsoleStatePresentation
        XCTAssertEqual(P.headerActions(.running), .running(busy: false))
        XCTAssertEqual(P.headerActions(.starting), .running(busy: true), "启动中不换按钮，只在原位转圈")
        XCTAssertEqual(P.headerActions(.stopped), .start(restart: false))
        XCTAssertEqual(P.headerActions(.ended), .start(restart: true))
        XCTAssertEqual(P.headerActions(.failed("x")), .start(restart: true))
    }
}
