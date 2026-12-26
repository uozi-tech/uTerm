import XCTest
@testable import uTerm

/// bot 并进 Code 标签页之后的规则：选中bot 时右边是它（不打断跑着的会话、⌘W 不去结束会话），点别的会话 / 「＋」/
/// 新开会话就回去；bot 被删了回到起始页；bot 自己的 Claude 会话不在历史列表里重复出现。终端都是假的。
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
        let code = CodeTabModel(hostName: "Mac", directory: Self.shop)
        code.install(AgentHistoryConnection(history: history))
        return (code, history)
    }

    func testSelectingABotAndLeavingIt() async throws {
        let (code, history) = await makeCode()
        let a = try XCTUnwrap(history.files.first { $0.sessionID == "a" })
        code.resume(a)
        let bot = UUID()

        code.selectBot(bot)
        XCTAssertEqual(code.detail, .bot(bot))
        XCTAssertNil(history.selectedFile, "列表的选中清掉：之后点回原来那一行也算一次换选中")
        XCTAssertEqual(code.displayedSessionID, bot)

        history.select(a)
        code.historySelectionChanged()
        XCTAssertEqual(code.detail, .transcript, "点列表里一行：看那个会话")

        code.selectBot(bot)
        code.showNewSessionPage()
        XCTAssertEqual(code.detail, .empty, "「＋」：起始页")
    }

    func testRemovingTheShownBotFallsBackToTheStartPage() async {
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
