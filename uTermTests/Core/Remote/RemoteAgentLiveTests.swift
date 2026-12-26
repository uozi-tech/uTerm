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
        chat.options.model = "haiku"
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
                                                  options: .init(model: "haiku", approvalMode: .ask))
        await waitFor("回答", within: 90) { !again.isBusy }
        let said = again.turns.last?.transcript.items.compactMap { if case .assistantText(let text) = $0.kind { text } else { nil } }.joined() ?? ""
        print("AGENT-LINK-LIVE 续接后：\(said)")
        XCTAssertTrue(said.contains("42"), said)
        XCTAssertEqual(again.nativeSessionID, native)

        // 图片、文件从设备传过去；正忙时排一条、插一条。附件不在项目目录里，读它不该来问。
        func reply(_ turn: AgentdSession.Turn?) -> String {
            turn?.transcript.items.compactMap { if case .assistantText(let text) = $0.kind { text } else { nil } }.joined() ?? ""
        }
        XCTAssertTrue(again.send("图片是什么颜色？附带的文本文件里写了哪种动物？各用一个中文词回答。",
                                 files: [.init(name: "color.png", content: .data(try redImage())),
                                         .init(name: "note.txt", content: .data(Data("长颈鹿\n".utf8)))]))
        await waitFor("开始", within: 30) { again.turns.last?.files.count == 2 || !again.isBusy }
        XCTAssertTrue(again.send("只回复：排队到了"))
        await waitFor("看图、读文件", within: 90) { !again.approvals.isEmpty || again.turns.count >= 3 && !again.isBusy }
        XCTAssertTrue(again.approvals.isEmpty, "读自己发的附件不用问：\(again.approvals)")
        guard again.turns.count >= 3 else { return XCTFail("排着的没有发") }
        let seen = reply(again.turns[1])
        print("AGENT-LINK-LIVE 附件：\(seen)；排队：\(reply(again.turns[2]))")
        XCTAssertTrue(seen.contains("红") && seen.contains("长颈鹿"), seen)
        XCTAssertTrue(reply(again.turns[2]).contains("排队到了"))

        XCTAssertTrue(again.send("用 Bash 运行 sleep 8，完成后只回复：完成"))
        await waitFor("开始跑", within: 60) { !again.approvals.isEmpty || again.turns.last?.transcript.items.isEmpty == false }
        XCTAssertTrue(again.send("补充：最后的回复里加上「橘子」两个字"))
        await waitFor("排着", within: 10) { !again.queued.isEmpty }
        for approval in again.approvals { again.answer(approval.id, allow: true) }
        try await Task.sleep(for: .seconds(1))
        if let id = again.queued.first?.id { again.steer(queued: id) }
        await waitFor("插进去", within: 20) { again.queued.isEmpty && again.steering.isEmpty }
        while again.isBusy {
            for approval in again.approvals { again.answer(approval.id, allow: true) }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("AGENT-LINK-LIVE 插话：\(again.problem ?? "") 插入 \(again.turns.last?.steered.map(\.prompt) ?? []) → \(reply(again.turns.last))")
        XCTAssertEqual(again.turns.last?.steered.count, 1)
        XCTAssertTrue(reply(again.turns.last).contains("橘子"))
        XCTAssertTrue(macHost.attentions.contains { $0.kind == RemoteChatAttention.Kind.finished.rawValue })
        host.close(again)
        await waitFor("放掉") { macHost.sessions.isEmpty }
    }

    private func redImage() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
