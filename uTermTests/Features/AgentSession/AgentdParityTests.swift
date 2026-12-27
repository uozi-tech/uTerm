import UniformTypeIdentifiers
import UserNotifications
import XCTest
@testable import uTerm

/// 普通会话和 bot 对齐的三样：正忙时排队、插话，附件，系统通知。另一头是假的 `agentd`。
@MainActor
final class AgentdParityTests: XCTestCase {
    private let agentd = FakeAgentd()
    private var hosts: [AgentdHost] = []
    private var notifiers: [AgentChatNotifier] = []

    override func setUp() async throws {
        agentd.capabilities += [AgentdWire.queueCapability, AgentdWire.attachmentsCapability]
    }

    private func makeHost(retryDelays: [Duration] = []) -> AgentdHost {
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: retryDelays, connect: { [agentd] in try agentd.connect() })
        hosts.append(host)
        return host
    }

    private func start(_ session: AgentdSession, _ prompt: String = "写个文件") async {
        XCTAssertTrue(session.send(prompt))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") && session.remoteID != nil }
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("第一段")]])
        await waitFor("出字") { !session.turns[0].transcript.items.isEmpty }
    }

    private func finish(_ status: String = "completed", turn: String = "t1", text: String = "做完了") {
        agentd.send("turn.finished", turn: turn, data: ["status": status, "transcript": ["parts": [FakeAgentd.text(text)]]])
    }

    private func message(_ id: String, _ prompt: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["messageId": id, "prompt": prompt].merging(more) { $1 }
    }

    private func items(_ session: AgentdSession) -> [String] {
        AgentdSessionFeed(session: session).items.filter(\.isDisplayed).map { if case .slot(let id) = $0.kind { "[\(id)]" } else { $0.plainText } }
    }

    // MARK: 排队、插话

    func testMessagesWaitForTheRunningTurn() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        XCTAssertTrue(session.canSend, "正忙也能说")
        session.draft = "再加个测试"
        session.sendDraft()
        XCTAssertEqual(session.draft, "")
        XCTAssertEqual(session.queueing.map(\.prompt), ["再加个测试"])
        await waitFor("交过去排着") { session.queueing.isEmpty }
        XCTAssertEqual(agentd.params("turn.send")?["queue"] as? Bool, true)
        XCTAssertEqual(session.turns.count, 1, "没有另开一轮")
        agentd.send("queue.updated", data: ["queue": [message("m1", "再加个测试"), message("m2", "别的设备说的")]])
        await waitFor("排着的") { session.queued.count == 2 }
        XCTAssertEqual(items(session), ["写个文件", "第一段", "再加个测试", "[chat-queued:m1]", "别的设备说的", "[chat-queued:m2]", "[chat-live]"])

        finish()
        agentd.send("queue.updated", data: ["queue": [message("m2", "别的设备说的")]])
        agentd.send("turn.started", turn: "t2", data: ["prompt": "再加个测试"])
        await waitFor("接着开始下一条") { session.turns.count == 2 && session.isBusy }
        XCTAssertEqual(session.queued.map(\.id), ["m2"], "别的还排着")
    }

    func testQueuedMessageCanBeSteeredOrWithdrawn() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        let file = ["attachmentId": "f9", "name": "a.png", "path": "/data/f9/a.png"]
        agentd.send("queue.updated", data: ["queue": [message("m1", "先看索引"), message("m2", "撤回我", ["attachments": [file]])]])
        await waitFor("排着的") { session.queued.count == 2 }

        session.steer(queued: "m1")
        session.steer(queued: "m1")
        await waitFor("插话") { self.agentd.params("turn.steer")?["messageId"] as? String == "m1" }
        XCTAssertEqual(agentd.methods.filter { $0 == "turn.steer" }.count, 1, "连点只发一次")
        agentd.send("queue.updated", data: ["queue": [message("m2", "撤回我", ["attachments": [file]])]])
        agentd.send("turn.steered", data: message("m1", "先看索引", ["afterPart": "p1"]))
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("第一段"), FakeAgentd.text("第二段", id: "p2")]])
        await waitFor("放在插进来的那一刻") {
            self.items(session).prefix(4) == ["写个文件", "第一段", "先看索引", "第二段"]
        }

        session.withdraw(queued: "m2")
        await waitFor("放回输入框") { session.draft == "撤回我" }
        XCTAssertEqual(agentd.params("queue.remove")?["messageId"] as? String, "m2")
        XCTAssertEqual(session.draftFiles.map(\.name), ["a.png"])
        agentd.send("queue.updated", data: ["queue": []])
        await waitFor("空了") { session.queued.isEmpty }
        // 附件还在那边，不用再传。
        session.sendDraft()
        await waitFor("再发") { self.agentd.params("turn.send")?["attachments"] as? [String] == ["f9"] }
        XCTAssertFalse(agentd.methods.contains("attachment.add"))
    }

    func testSteeringWaitsForApprovals() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        XCTAssertTrue(session.canSteer)
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash"]]])
        await waitFor("审批") { !session.approvals.isEmpty }
        XCTAssertFalse(session.canSteer)
    }

    func testOlderProcessKeepsOneMessageAtATime() async {
        agentd.capabilities = [AgentdWire.hostToolsCapability]
        let host = makeHost()
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        XCTAssertFalse(session.canSend)
        XCTAssertFalse(host.takesAttachments)
    }

    /// 被拒绝、断开时说的话不丢。
    func testRefusedMessageReturnsToTheDraft() async {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        agentd.answersRequests = false
        session.draft = "别丢了我"
        session.sendDraft()
        await waitFor("请求") { self.agentd.methods.filter { $0 == "turn.send" }.count == 2 }
        agentd.send("error", requestID: agentd.requests.last?["id"] as? String, data: ["code": "x", "message": "不收"])
        await waitFor("放回输入框") { session.draft == "别丢了我" }
        XCTAssertEqual(session.problem, "不收")
        XCTAssertTrue(session.isBusy, "正在做的那一轮不受影响")
    }

    func testQueueComesBackAfterReconnecting() async {
        let host = makeHost()
        agentd.states = [FakeAgentd.state("s1", ["queue": [message("m1", "排着")], "turn": [
            "turnId": "t1", "status": "running", "prompt": "做事", "steered": [message("m0", "插过的", ["afterPart": "p1"])],
            "transcript": ["parts": [FakeAgentd.text("一"), FakeAgentd.text("二", id: "p2")]]]])]
        await host.start()
        let session = host.sessions[0]
        XCTAssertEqual(items(session), ["做事", "一", "插过的", "二", "排着", "[chat-queued:m1]", "[chat-live]"])

        // 那边重启过：队没了，字放回输入框，不自己发。
        agentd.states = []
        agentd.disconnect()
        await waitFor("断开") { session.isEnded }
        await host.reconnect()
        XCTAssertEqual(session.draft, "排着")
        XCTAssertTrue(session.queued.isEmpty)
    }

    func testEndingASessionClearsItsQueue() async {
        let host = makeHost()
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        host.close(session)
        await waitFor("停下") { self.agentd.methods.contains("session.close") }
        XCTAssertEqual(agentd.params("turn.cancel")?["clearQueue"] as? Bool, true, "不然停下之后会接着发排着的")
    }

    // MARK: 附件

    private func temporary(_ name: String, _ data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: name)
        try data.write(to: url)
        return url
    }

    private func image(_ type: UTType) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testAttachmentsAreCopiedInPieces() async throws {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        let big = Data((0..<1_200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var files: [AgentdDraftFile] = []
        XCTAssertNil(files.add([try temporary("大.bin", big), try temporary("shot.tiff", try image(.tiff))], takesAttachments: true))
        files.append(.init(name: "空.txt", content: .data(Data())))
        session.draftFiles = files
        session.sendDraft()
        XCTAssertEqual(session.draftFiles, [])
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.files["f1"], big)
        XCTAssertEqual(agentd.names, ["f1": "大.bin", "f2": "shot.jpg", "f3": "空.txt"], "编码工具看不了的图片换成 JPEG")
        XCTAssertEqual(agentd.files["f2"]?.prefix(3), Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(agentd.params("turn.send")?["attachments"] as? [String], ["f1", "f2", "f3"])
        XCTAssertEqual(agentd.params("turn.send")?["prompt"] as? String, "")
        for request in agentd.requests where request["method"] as? String == "attachment.add" {
            XCTAssertLessThan(try JSONSerialization.data(withJSONObject: request).count, RemoteAgentLimits.requestBytes, "经远控链路也放得下")
        }
        await waitFor("附件显示在那句话下面") { session.turns.first?.files.count == 3 }
        XCTAssertEqual(items(session).prefix(2), ["[大.bin, shot.tiff, 空.txt]", "[chat-files:turn-1]"])
    }

    func testAttachmentsThatCannotBeSent() async throws {
        var files: [AgentdDraftFile] = []
        let note = try temporary("a.txt", Data("hi".utf8))
        XCTAssertNotNil(files.add([note.deletingLastPathComponent()], takesAttachments: true), "文件夹")
        XCTAssertNotNil(files.add([URL(fileURLWithPath: "/nonexistent-\(UUID())")], takesAttachments: true))
        XCTAssertNotNil(files.add([note], takesAttachments: false), "驻留着的 agentd 太旧")
        XCTAssertTrue(files.isEmpty)
        XCTAssertNil(files.add([note, note], takesAttachments: true))
        XCTAssertEqual(files.count, 1, "同一个不加两次")
        let many = try (0..<AgentdDraftFile.maxFiles).map { try temporary("\($0).txt", Data()) }
        XCTAssertNotNil(files.add(many, takesAttachments: true))
        XCTAssertEqual(files.count, AgentdDraftFile.maxFiles)

        XCTAssertNil(AgentSessionText.mediaNote(files, tool: .codex))
        let media = AgentSessionText.mediaNote([.init(name: "录屏.mov", content: .data(Data())), .init(name: "b.pdf", content: .data(Data()))], tool: .codex)
        XCTAssertTrue(media?.contains("录屏.mov") == true && media?.contains("b.pdf") == false, media ?? "")
    }

    func testUnreadableAttachmentSendsNothing() async throws {
        let session = makeHost().makeSession(tool: .claude, directory: "/tmp")
        let gone = try temporary("gone.txt", Data("x".utf8))
        session.draft = "看这个"
        session.draftFiles = [.init(gone)]
        try FileManager.default.removeItem(at: gone)
        session.sendDraft()
        await waitFor("说清楚原因") { session.problem?.contains("gone.txt") == true }
        XCTAssertEqual(session.draft, "看这个")
        XCTAssertEqual(session.draftFiles.count, 1)
        XCTAssertFalse(agentd.methods.contains("turn.send"))
        XCTAssertEqual(session.phase, .idle)
    }

    // MARK: 通知

    private func notifier(_ host: AgentdHost, _ hostID: String = AgentChatNotifier.localHost) -> (AgentChatNotifier, () -> [UNNotificationContent]) {
        let notifier = AgentChatNotifier()
        notifiers.append(notifier)
        final class Box { var posted: [UNNotificationContent] = [] }
        let box = Box()
        notifier.deliver = { box.posted.append($0.content) }
        notifier.isAppActive = { true }
        notifier.watch(host, on: hostID)
        return (notifier, { box.posted })
    }

    func testNotifiesAboutApprovalsQuestionsAndTheEnd() async {
        let host = makeHost(), server = UUID()
        let (notifier, posted) = notifier(host, server.uuidString)
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        agentd.send("approval.requested", data: ["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "make test\nrm x"]]])
        await waitFor("审批") { posted().count == 1 }
        XCTAssertEqual(posted()[0].title, "写个文件")
        XCTAssertTrue(posted()[0].body.hasSuffix("make test"), posted()[0].body)
        XCTAssertEqual(AgentChatNotifier.target(of: posted()[0].userInfo)?.session, "s1")
        XCTAssertEqual(AgentChatNotifier.target(of: posted()[0].userInfo)?.server, server)

        agentd.send("approval.requested", data: ["approvalId": "q1", "request": ["kind": "question", "params": ["questions": [["question": "用哪个库？"]]]]])
        await waitFor("提问") { posted().count == 2 }
        XCTAssertEqual(posted()[1].body, "用哪个库？")
        session.answer("a1", allow: true)
        session.answer("q1", answers: [:])
        finish(text: "都好了\n细节")
        await waitFor("做完") { posted().count == 3 }
        XCTAssertEqual(posted()[2].body, "都好了")

        // 正看着它：不打扰；换到别处照发。
        notifier.setVisible(session.id, true)
        await turn(session, "t2")
        XCTAssertEqual(posted().count, 3)
        notifier.setVisible(session.id, false)
        await turn(session, "t3")
        XCTAssertEqual(posted().count, 4)
        notifier.setVisible(session.id, true)
        notifier.isAppActive = { false }
        await turn(session, "t4")
        XCTAssertEqual(posted().count, 5, "App 不在前台")
        await turn(session, "t5", status: "cancelled")
        XCTAssertEqual(posted().count, 5, "自己停下的不说")
    }

    private func turn(_ session: AgentdSession, _ id: String, status: String = "completed") async {
        agentd.send("turn.started", turn: id, data: ["prompt": "再来"])
        finish(status, turn: id)
        await waitFor(id) { session.turns.last?.remoteID == id && !session.isBusy }
    }

    func testWaitsForTheQueueBeforeSayingItIsDone() async {
        let host = makeHost()
        let (_, posted) = notifier(host)
        let session = host.makeSession(tool: .claude, directory: "/tmp")
        await start(session)
        agentd.send("queue.updated", data: ["queue": [message("m1", "还有")]])
        finish()
        agentd.send("queue.updated", data: ["queue": []])
        agentd.send("turn.started", turn: "t2", data: ["prompt": "还有"])
        await waitFor("下一轮") { session.turns.count == 2 }
        XCTAssertTrue(posted().isEmpty, "\(posted().map(\.body))")
    }

    /// 第一次连上时已经在的不说；断开期间错过的，连上时补，同一件不说第二次。
    func testCatchesUpAfterReconnecting() async {
        func state(_ turn: String, _ status: String, _ more: [String: Any] = [:]) -> [String: Any] {
            FakeAgentd.state("s1", ["turn": ["turnId": turn, "status": status, "prompt": "做事", "transcript": ["parts": [FakeAgentd.text("好")]]].merging(more) { $1 }])
        }
        let host = makeHost()
        let (_, posted) = notifier(host)
        agentd.states = [state("t1", "completed")]
        await host.start()
        XCTAssertTrue(posted().isEmpty)
        let approval: [String: Any] = ["approvalId": "a1", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "ls"]]]
        for expected in [1, 1] {
            agentd.states = [state("t2", "running", ["approvals": [approval]])]
            agentd.disconnect()
            await waitFor("断开") { host.sessions[0].isEnded }
            await host.reconnect()
            XCTAssertEqual(posted().count, expected)
        }
    }

    /// 任务要批准的算在主会话上；任务做完由主会话接着说。bot 的在它自己的聊天里报。
    func testTasksAndBots() async {
        let host = makeHost()
        let (_, posted) = notifier(host)
        let main = host.makeSession(tool: .claude, directory: "/tmp")
        await start(main, "分头查")
        agentd.send("session.added", session: "s2", data: FakeAgentd.state("s2", provider: "codex", ["task": FakeAgentd.task("k", session: "s2", status: "running")]))
        agentd.send("turn.started", session: "s2", turn: "t2", data: ["prompt": "查"])
        agentd.send("approval.requested", session: "s2", turn: "t2", data: ["approvalId": "b1", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "ls"]]])
        await waitFor("任务的审批") { posted().count == 1 }
        XCTAssertEqual(AgentChatNotifier.target(of: posted()[0].userInfo)?.session, "s1", "点开是主会话")
        agentd.send("approval.resolved", session: "s2", turn: "t2", data: ["approvalId": "b1"])
        agentd.send("turn.finished", session: "s2", turn: "t2", data: ["status": "completed", "transcript": ["parts": []]])
        agentd.send("session.added", session: "s3", data: FakeAgentd.state("s3", ["tag": "uterm-bot:\(UUID().uuidString)"]))
        agentd.send("turn.started", session: "s3", turn: "t3", data: ["prompt": "巡检"])
        agentd.send("turn.finished", session: "s3", turn: "t3", data: ["status": "completed", "transcript": ["parts": []]])
        await waitFor("都到了") { host.sessions.count == 3 && !host.sessions[2].isBusy && host.sessions[2].turns.count == 1 }
        XCTAssertEqual(posted().count, 1)
    }
}
