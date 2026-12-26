import SwiftUI
import XCTest
@testable import uTermMobile

/// 手机上看、接着聊配对的 Mac 上不进终端的会话。Mac 是假的（`FakeRemoteAgentd`），不连网。
@MainActor
final class MobileAgentSessionTests: XCTestCase {
    private let agentd = FakeRemoteAgentd()

    private func makeTab(isSupported: Bool = true) async throws -> ClaudeHistoryTab {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.adoptAgentLinkForTesting(agentd.link(isSupported: isSupported))
        let tree = MobileClaudeFixture.standard()
        let tab = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false) { _ in tree }, remoteMac: client)
        addTeardownBlock { @MainActor in tab.close() }
        await tab.connection.open()
        await MobileFakeClaudeHistory.settle(tab)
        await tab.connectChats()
        return tab
    }

    private func reached(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    /// 「继续」：在记录下面说一句就接上，不请 Mac 开终端。Mac 不让的，记录还在、说原因。
    func testContinuesARecordInPlace() async throws {
        let tab = try await makeTab()
        let file = try XCTUnwrap(tab.connection.history?.files.first { tab.connection.history?.resumeCommand(for: $0) != nil })
        tab.macCodeTabAction = { _ in XCTFail("不该请 Mac 开终端"); throw RemoteProtocolError.closed }
        tab.select(file)
        XCTAssertTrue(tab.continuesInline(file))

        agentd.refusal = "正在终端里运行"
        do {
            try await tab.continueRecord(file, prompt: "接着", options: .init())
            XCTFail("该被拒绝")
        } catch { XCTAssertEqual(AgentSessionText.message(for: error), "正在终端里运行") }
        XCTAssertNil(tab.selectedChatID)
        XCTAssertTrue(tab.chats.isEmpty)

        agentd.refusal = nil
        try await tab.continueRecord(file, prompt: "接着", options: .init(model: "haiku", approvalMode: .auto))
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, file.sessionID)
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "haiku")
        let chat = try XCTUnwrap(tab.selectedChat)
        XCTAssertFalse(chat.earlier.isEmpty, "之前的对话也在")
        XCTAssertEqual(tab.record(of: chat)?.path, file.path)
        XCTAssertEqual(tab.chatRecordPaths, [file.path])

        agentd.send("turn.finished", session: "n1", ["status": "completed", "transcript": ["parts": [FakeRemoteAgentd.text("好了", "a")]]])
        let finished = await reached { chat.phase == .idle }
        XCTAssertTrue(finished)
        tab.endChat(chat.id)
        XCTAssertNil(tab.selectedChatID)
        XCTAssertEqual(tab.connection.history?.selectedFile?.path, file.path, "结束后回到它的记录")
    }

    func testStartsANewSessionAndForgetsABlankOne() async throws {
        let tab = try await makeTab()
        XCTAssertFalse(tab.startChat(tool: .antigravity, in: "/srv"), "照旧请 Mac 开终端")
        XCTAssertTrue(tab.startChat(tool: .codex, in: "/srv"))
        XCTAssertEqual(tab.chats.count, 1)
        tab.backToList()
        XCTAssertTrue(tab.chats.isEmpty, "什么都没说过的不留")
        XCTAssertNil(agentd.params("session.new"))

        XCTAssertTrue(tab.startChat(tool: .codex, in: "/srv"))
        let chat = try XCTUnwrap(tab.selectedChat)
        XCTAssertTrue(chat.send("看看"))
        let sent = await reached { self.agentd.params("turn.send") != nil }
        XCTAssertTrue(sent)
        XCTAssertEqual(agentd.params("session.new")?["provider"] as? String, "codex")
        tab.backToList()
        XCTAssertEqual(tab.chats.count, 1)
    }

    func testShowsTasksUnderTheirSessionAndAnswersApprovals() async throws {
        agentd.states = FakeRemoteAgentd.busy(directory: MobileClaudeFixture.directory)
        let tab = try await makeTab()
        let placement = tab.chatPlacement
        let main = try XCTUnwrap(placement.topLevel.first)
        XCTAssertEqual(placement.topLevel.count, 1)
        XCTAssertEqual(placement.tasks(under: main.id, record: nil).map { $0.task?.id }, ["k1"])
        tab.selectChat(main.id)
        tab.selectConsole(UUID())
        XCTAssertNil(tab.selectedChatID, "右边只看一样")
        tab.selectChat(main.id)
        XCTAssertNil(tab.selectedConsoleID)

        main.answer("ap1", allow: true)
        let answered = await reached { self.agentd.params("approval.respond") != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual((agentd.params("approval.respond")?["response"] as? [String: Any])?["decision"] as? String, "accept")
    }

    /// 旧的 Mac、没带执行程序的 Mac：照旧请它开终端，新会话面板上说原因。
    func testFallsBackToTheTerminal() async throws {
        let old = try await makeTab(isSupported: false)
        XCTAssertFalse(old.canChat(with: .claude))
        XCTAssertFalse(old.startChat(tool: .claude, in: "/srv"))
        XCTAssertNotNil(old.chatFallbackReason)

        agentd.unavailable = "没有执行程序"
        let bare = try await makeTab()
        XCTAssertFalse(bare.canChat(with: .claude))
        XCTAssertEqual(bare.chatFallbackReason, "没有执行程序")
    }
}
