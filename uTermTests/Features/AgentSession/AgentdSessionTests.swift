import XCTest
@testable import uTerm

/// 一个聊天从连上到结束：真的 socket、真的客户端，另一头是假的 `agentd`（`FakeAgentd`）。
@MainActor
final class AgentdSessionTests: XCTestCase {
    private let agentd = FakeAgentd()
    private let writers = AgentSessionWriters()
    private var opened: [String] = []

    private func makeSession(resuming: String? = nil, paging: (any AgentTranscriptPaging)? = nil) -> AgentdSession {
        AgentdSession(tool: .claude, directory: "/tmp", model: "haiku", resuming: resuming, paging: paging, writers: writers,
                      onNativeSession: { [unowned self] in opened.append($0) },
                      connect: { [agentd] in try agentd.connect() })
    }

    private func startTurn(_ session: AgentdSession, _ prompt: String = "写个文件") async {
        await session.start()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.send(prompt))
        await waitFor("发话的请求") { self.agentd.methods.contains("turn.send") }
    }

    private func finish(_ status: String, parts: [[String: Any]] = [], error: String? = nil) {
        var data: [String: Any] = ["status": status, "transcript": ["parts": parts]]
        if let error { data["error"] = ["code": "x", "message": error] }
        agentd.send("turn.finished", data: data)
    }

    private func texts(_ session: AgentdSession) -> [String] {
        AgentdSessionFeed(session: session).items.map { item in
            if case .slot(let id) = item.kind { return "[\(id)]" }
            return item.plainText
        }
    }

    func testNewSessionStreamsAndFinishes() async {
        let session = makeSession()
        await startTurn(session)
        let params = agentd.params("session.new")
        XCTAssertEqual(params?["provider"] as? String, "claude")
        XCTAssertEqual(params?["approvalMode"] as? String, "ask", "默认每件事都问")
        XCTAssertEqual(params?["model"] as? String, "haiku")
        XCTAssertNil(params?["nativeSessionId"])
        XCTAssertEqual(texts(session), ["写个文件", "[chat-thinking]"])
        XCTAssertFalse(session.send("再来"), "一轮没完不能再发")

        agentd.send("session.opened", data: ["nativeSessionId": "ABC", "resumed": false])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("好")]])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("好的")]])
        await waitFor("流式的字") { self.texts(session) == ["写个文件", "好的", "[chat-thinking]"] }
        XCTAssertEqual(opened, ["ABC"])
        XCTAssertEqual(writers.chat(holding: .init(tool: .claude, sessionID: "abc")), session.id, "知道 ID 之后就占住")

        finish("completed", parts: [FakeAgentd.text("好的，写完了")])
        await waitFor("这一轮结束") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", "好的，写完了"])
        XCTAssertTrue(session.send("谢谢"))
    }

    func testApprovalIsAnsweredOnce() async throws {
        let session = makeSession()
        await startTurn(session)
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.tool(["id": "exec-1", "name": "File changes", "status": "running",
                                                                      "command": "/tmp/hello.txt"])]])
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": [
            "kind": "approval", "method": "item/fileChange/requestApproval", "params": ["itemId": "exec-1"]]])
        await waitFor("审批卡") { session.approvals.count == 1 }
        XCTAssertEqual(texts(session).last, "[chat-approval:a1]", "等用户时不显示「思考中」")
        XCTAssertEqual(session.detail(of: session.approvals[0]), "/tmp/hello.txt", "请求里没写路径，从工具调用里找")

        session.answer("a1", allow: true)
        session.answer("a1", allow: false)
        await waitFor("答复") { self.agentd.methods.contains("approval.respond") }
        XCTAssertEqual(session.approvals, [])
        XCTAssertEqual(agentd.params("approval.respond")?["response"] as? [String: String], ["decision": "accept"])
        XCTAssertEqual(agentd.methods.filter { $0 == "approval.respond" }.count, 1, "连点只答一次")
    }

    /// 输出到一半停下：已经出来的字留着，审批收掉，能接着说。
    func testCancelKeepsPartialOutput() async {
        let session = makeSession()
        await startTurn(session)
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("第一段")]])
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": [:]]])
        await waitFor("审批卡") { session.approvals.count == 1 }
        session.cancel()
        XCTAssertEqual(session.phase, .cancelling)
        await waitFor("取消的请求") { self.agentd.methods.contains("turn.cancel") }
        agentd.send("approval.expired", data: ["approvalId": "a1"])
        finish("cancelled")
        await waitFor("停下") { session.phase == .idle }
        XCTAssertEqual(texts(session), ["写个文件", "第一段", AgentSessionText.stopped])
        XCTAssertEqual(session.approvals, [])
        XCTAssertTrue(session.canSend)
    }

    func testFailedAndRejectedTurnsCanContinue() async {
        let session = makeSession()
        await startTurn(session)
        finish("failed", error: "额度用完了")
        await waitFor("出错") { session.phase == .idle }
        XCTAssertEqual(texts(session).last, "额度用完了")

        agentd.answersRequests = false
        XCTAssertTrue(session.send("再试"))
        await waitFor("第二次请求") { self.agentd.methods.filter { $0 == "turn.send" }.count == 2 }
        agentd.send("error", requestID: agentd.requests.last?["id"] as? String, data: ["code": "invalid_request", "message": "不行"])
        await waitFor("被拒绝") { session.phase == .idle }
        XCTAssertEqual(texts(session).last, "不行")
    }

    // MARK: 断开

    /// 执行程序中途没了：说清楚这一轮没完成，放开会话；重连接着同一个会话。
    func testDisconnectReleasesAndReconnectResumes() async {
        let session = makeSession()
        await startTurn(session)
        agentd.send("session.opened", data: ["nativeSessionId": "abc", "resumed": false])
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("一半")]])
        await waitFor("一半的字") { self.texts(session).contains("一半") }
        agentd.disconnect()
        await waitFor("断开") { session.isEnded }
        guard case .ended(let reason?) = session.phase else { return XCTFail("要有原因") }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(texts(session), ["写个文件", "一半", AgentSessionText.interrupted])
        XCTAssertFalse(session.send("还在吗"))
        let key = AgentSessionWriters.Key(tool: .claude, sessionID: "abc")
        XCTAssertNil(writers.chat(holding: key))

        await session.reconnect()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "abc")
        XCTAssertEqual(writers.chat(holding: key), session.id)

        // 断开期间别处占住了它：不能再连。
        agentd.disconnect()
        await waitFor("又断开") { session.isEnded }
        XCTAssertTrue(writers.claim(key, for: UUID()))
        await session.reconnect()
        XCTAssertEqual(session.phase, .ended(AgentSessionText.busyInChat))
        XCTAssertEqual(agentd.connections, 2)
    }

    func testProtocolProblemsEndTheSession() async {
        for problem in ["gap", "version", "garbage"] {
            let agentd = FakeAgentd()
            let session = AgentdSession(tool: .codex, directory: "/tmp", writers: writers, connect: { try agentd.connect() })
            await session.start()
            switch problem {
            case "gap": agentd.send("turn.updated", data: [:], skipping: 1)
            case "version": agentd.send("turn.updated", data: [:], version: 2)
            default: agentd.sendRaw(Data("garbage".utf8))
            }
            await waitFor("断开（\(problem)）") { session.isEnded }
            await waitFor("对面也断了") { agentd.isDisconnected }
        }
    }

    func testConnectFailureAndClose() async {
        let failing = AgentdSession(tool: .claude, directory: "/tmp", writers: writers,
                                    connect: { throw LocalShellError.openFailed("没有") })
        await failing.start()
        XCTAssertTrue(failing.isEnded)

        let session = makeSession()
        await startTurn(session)
        session.close()
        XCTAssertEqual(session.phase, .ended(nil))
        await waitFor("执行程序那头也断了") { self.agentd.isDisconnected }
    }

    // MARK: 续接

    private actor Pages: AgentTranscriptPaging {
        var pages = [["早"], ["旧问", "旧答"]]
        func loadPrevious() async throws -> (items: [AgentTranscriptItem], reachedStart: Bool) {
            let page = pages.popLast() ?? []
            return (page.map { AgentTranscriptItem(id: $0, kind: .assistantText($0)) }, pages.isEmpty)
        }
        func loadNewer() async throws -> AgentTranscriptGrowth { .unchanged }
    }

    func testResumeShowsEarlierRecordFirst() async {
        let session = makeSession(resuming: "abc", paging: Pages())
        await startTurn(session, "接着")
        XCTAssertEqual(agentd.params("session.resume")?["nativeSessionId"] as? String, "abc")
        let feed = AgentdSessionFeed(session: session)
        XCTAssertEqual(texts(session), ["旧问", "旧答", "接着", "[chat-thinking]"])
        XCTAssertFalse(feed.reachedStart)
        await feed.loadEarlier()
        XCTAssertEqual(texts(session), ["早", "旧问", "旧答", "接着", "[chat-thinking]"])
        XCTAssertTrue(feed.reachedStart)
    }
}
