import XCTest
@preconcurrency import Network
@testable import uTerm

/// 真的走一遍：设备 → 加密链路 → Mac → 单独的一份 `agentd` → 真的 Claude Code。会花少量额度，默认跳过，
/// `TEST_RUNNER_UTERM_AGENT_LINK_LIVE=1` 打开。
@MainActor
final class RemoteAgentLiveTests: XCTestCase {
    func testADeviceWorksWithASessionOnTheMac() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_AGENT_LINK_LIVE"] == "1", "要花额度，默认不跑")
        try XCTSkipUnless(AgentdHelper.isBundled, "包里没有 agentd")
        let agentd = try await IsolatedAgentd.start()
        addTeardownBlock { await agentd.stop() }
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-link-live.XXXXXX)\" && pwd -P").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(directory.hasPrefix("/private/tmp/uterm-link-live."), directory)

        let macHost = AgentdHost(writers: AgentSessionWriters(), connect: { try agentd.connect() })
        let relay = AgentdRelay(environment: .init(isAllowed: { true }, isAvailable: { true }, host: macHost, connect: { try agentd.connect() },
                                                   isOpenElsewhere: { _, _ in false }, listedSessions: { [] }))
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        server.agentActions = RemoteAgentActor { await relay.perform($0) }
        server.start()
        defer { server.stop() }
        await waitFor("监听") { server.port != nil }
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        defer { client.disconnect() }
        let connecting = Task { await client.connect() }
        await waitFor("配对") { !server.pairingRequests.isEmpty }
        server.approvePairing(try XCTUnwrap(server.pairingRequests.first?.id))
        await connecting.value

        let host = client.agentLink.host!
        await client.agentLink.start()
        let chat = host.makeSession(tool: .claude, directory: directory)
        chat.model = "haiku"
        XCTAssertTrue(chat.send("用写文件的工具在当前目录新建 hello.txt，内容是 hi。做完只回复：蓝鲸42"))
        await waitFor("审批", within: 90) { !chat.approvals.isEmpty || !chat.isBusy }
        XCTAssertTrue(chat.detail(of: try XCTUnwrap(chat.approvals.first)).contains("hello.txt"))
        while chat.isBusy {
            for approval in chat.approvals { chat.answer(approval.id, allow: true) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let written = try await shell.exec("cat \"\(directory)/hello.txt\"")
        XCTAssertEqual(written.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
        let native = try XCTUnwrap(chat.nativeSessionID)
        XCTAssertEqual(macHost.sessions.map(\.nativeSessionID), [native], "Mac 自己那份也看得到")

        // 结束，再从历史里续接。
        host.close(chat)
        await waitFor("放掉") { macHost.sessions.isEmpty }
        let file = AgentHistorySessionFile(sessionID: native, project: AgentHistoryProject(id: "p", path: "/p", modifiedAt: nil),
                                           path: "/p/\(native).jsonl", size: 1, modifiedAt: Date())
        let again = try await host.resumeRemotely(file, in: directory, title: "旧的", paging: nil, prompt: "刚才让你最后回复的暗号是什么？只回复暗号。",
                                                  model: "haiku", approvalMode: .ask)
        await waitFor("回答", within: 90) { !again.isBusy }
        let said = again.turns.last?.transcript.items.compactMap { if case .assistantText(let text) = $0.kind { text } else { nil } }.joined() ?? ""
        print("AGENT-LINK-LIVE 续接后：\(said)")
        XCTAssertTrue(said.contains("42"), said)
        XCTAssertEqual(again.nativeSessionID, native)
        host.close(again)
        await waitFor("放掉") { macHost.sessions.isEmpty }
    }
}
