import XCTest
@testable import uTerm

/// bot 窗口：右边是选中的 bot；bot 被删了就空着；bot 自己的 Claude 会话能从历史列表里藏掉（iPhone 的 Code 用）。
@MainActor
final class BotCodeTabTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private static let shop = "/srv/shop"

    private func makeCode() async -> (CodeTabModel, AgentHistoryModel) {
        let sessions = [
            Session(id: "a", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop, title: "登录接口",
                    modifiedAt: Date().addingTimeInterval(-600)),
            Session(id: "console-1", projectID: ClaudeProjectPath.encode(Self.shop), resumeDirectory: Self.shop,
                    title: "bot 的会话", modifiedAt: Date().addingTimeInterval(-60)),
        ]
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: sessions),
                                         preferredDirectory: Self.shop, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 where history.hasMore || history.isListing {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let code = CodeTabModel()
        code.install(AgentHistoryConnection(history: history))
        return (code, history)
    }

    func testRemovingTheShownBotLeavesNothingSelected() async {
        let (code, _) = await makeCode()
        let shown = UUID()
        code.selectBot(shown)
        code.botRemoved(UUID())
        XCTAssertEqual(code.detail, .bot(shown), "删的是别的bot ：不动")
        code.botRemoved(shown)
        XCTAssertEqual(code.detail, .empty)
    }

    func testBotSessionsAreHiddenFromTheHistoryList() async throws {
        let (_, history) = await makeCode()
        XCTAssertEqual(Set(history.visibleFiles.map(\.sessionID)), ["a", "console-1"])
        history.hiddenSessionIDs = ["console-1"]
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["a"], "bot 自己的会话在侧栏顶上，不在历史里再出一次")
        XCTAssertNotNil(history.files.first { $0.sessionID == "console-1" }, "只是不列出来，记录还在")
    }

}
