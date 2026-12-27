import XCTest
@testable import uTerm

/// 右侧「会话」里的子代理、工作流、后台命令：分在哪组、怎么缩进、和任务条数的是不是同一份、重开之后还在不在。
@MainActor
final class AgentRunListTests: XCTestCase {
    private final class Source: AgentOverviewSource {
        var chats: [AgentdSession] = []
        var remote: [AgentRun] = []
        var chatPlacement: AgentChatPlacement { AgentChatPlacement(chats: chats, botSessionIDs: []) { _ in nil } }
        var overviewHistory: AgentHistoryModel? { nil }
        func record(of chat: AgentdSession) -> AgentHistorySessionFile? { nil }
        func title(of chat: AgentdSession) -> String { chat.title ?? "" }
        func overviewRuns(ofBot id: UUID) -> [AgentRun] { remote }
    }

    private let agentd = FakeAgentd()
    private let bot = UUID()
    /// 会话只弱引用它。
    private var hosts: [AgentdHost] = []

    private func date(_ seconds: Double) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_800_000_000 + seconds)) }

    private func run(_ id: String, _ kind: String = "command", _ status: String = "running", start: Double = 0, end: Double? = nil, _ more: [String: Any] = [:]) -> [String: Any] {
        var json: [String: Any] = ["id": id, "kind": kind, "status": status, "description": "活 \(id)", "startedAt": date(start)]
        if let end { json["completedAt"] = date(end) }
        return json.merging(more) { $1 }
    }

    private func connect(_ states: [[String: Any]], ledger: AgentRunLedger? = nil) async -> (AgentdHost, Source) {
        agentd.states = states
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        host.runLedger = ledger
        hosts.append(host)
        await host.start()
        let source = Source()
        source.chats = host.sessions
        return (host, source)
    }

    private func shape(_ entries: [AgentOverviewEntry]) -> [String] {
        AgentOverviewListing.groups(entries).map { group in
            group.kind.rawValue + ":" + group.ids.map { target in
                let name = switch target { case .run(_, let id): id; case .chat: "会话"; case .record(let path): path }
                return String(repeating: ">", count: group.depths[target] ?? 0) + name
            }.joined(separator: ",")
        }
    }

    func testABotListsEverythingItRunsOnce() async throws {
        let (_, source) = await connect([FakeAgentd.state("s1", ["tag": "uterm-bot:\(bot.uuidString)", "nativeSessionId": "n1", "background": [
            run("哨兵", start: 1), run("流程", "other", start: 5), run("查甲", "subagent", start: 6, ["parentId": "流程"]), run("查乙", "subagent", start: 7, ["parentId": "流程"]),
            run("编译", "command", "completed", start: 1, end: 20, ["summary": "退出码 0"]), run("审查", "subagent", "failed", start: 1, end: 30, ["summary": "超时"]),
            run("停掉的", "command", "interrupted", start: 1, end: 10, ["stopped": true]),
        ]])])
        let session = try XCTUnwrap(source.chats.first)
        let scope = AgentOverviewScope.bot(id: try XCTUnwrap(session.botID), name: "b", sessionIDs: ["n1"])
        let entries = source.overviewEntries(in: scope)
        XCTAssertEqual(shape(entries), ["running:流程,>查甲,>查乙,哨兵", "recent:审查,编译,停掉的"], "工作流里的跟在它下面；结束的都在「最近结束」，失败的也不占「等你处理」")
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "不重复")
        let running = AgentOverviewListing.groups(entries).first { $0.kind == .running }?.ids.count
        XCTAssertEqual(running, session.chatRuns.count(where: \.status.isActive), "和任务条、标题数的是同一份")
        XCTAssertEqual(running, 4)
        let details = Dictionary(uniqueKeysWithValues: entries.map { ($0.title, $0.run?.detail ?? "") })
        XCTAssertEqual(details["活 编译"], "退出码 0")
        XCTAssertTrue(details["活 审查"]?.contains("超时") == true)
        XCTAssertEqual(details["活 停掉的"], AgentdReport.stoppedText)
        XCTAssertTrue(entries.allSatisfy { !$0.canResolve }, "结束的自己让位，不用标")
    }

    /// 一轮正在跑时，任务条、标题、列表还是同一个数。
    func testCountsAgreeWhileATurnIsRunning() async throws {
        let (_, source) = await connect([FakeAgentd.state("s1", ["tag": "uterm-bot:\(bot.uuidString)", "nativeSessionId": "n1",
                                                                 "turn": ["turnId": "t1", "prompt": "一", "status": "running"]])])
        let session = try XCTUnwrap(source.chats.first)
        agentd.send("background.updated", data: ["tasks": [run("a"), run("b", "subagent")]])
        await waitFor("收到") { session.background.count == 2 }
        XCTAssertEqual(session.chatRuns.count, 2)
        XCTAssertEqual(shape(source.overviewEntries(in: .bot(id: try XCTUnwrap(session.botID), name: "b", sessionIDs: []))), ["running:a,b"], "同一刻开始的照原来的先后")
    }

    func testAProjectListsItsSessionsAndWhatTheyRun() async throws {
        let (_, source) = await connect([FakeAgentd.state("s1", ["nativeSessionId": "n1", "background": [run("查", "subagent", start: 5), run("旧的", "command", "completed", start: 1, end: 2)]])])
        let entries = source.overviewEntries(in: .project(.directory("/srv/shop")))
        XCTAssertEqual(shape(entries), ["running:会话,>查", "recent:旧的"], "在跑的跟在自己的会话下面")
        XCTAssertEqual(AgentOverviewListing.waiting(entries), 0)
    }

    func testFinishedTasksAreRecentUntilResolved() {
        func entry(_ kind: AgentSessionDigest.Kind, resolved: Bool = false) -> AgentOverviewEntry {
            var entry = AgentOverviewEntry(target: .record("t"), key: "t", title: "t", tool: .codex, kind: kind, isResolved: resolved)
            entry.isEndedTask = true
            return entry
        }
        XCTAssertEqual(AgentOverviewListing.kind(of: entry(.idle)), .recent)
        XCTAssertEqual(AgentOverviewListing.kind(of: entry(.failed)), .recent)
        XCTAssertEqual(AgentOverviewListing.kind(of: entry(.idle, resolved: true)), .resolved, "用户收起来的归「已解决」")
        XCTAssertEqual(AgentOverviewListing.kind(of: entry(.waiting)), .waiting)
    }

    func testAnApprovalInASubagentIsCountedOnce() {
        let session = UUID()
        var run = AgentOverviewEntry(target: .run(session: session, id: "a"), title: "a", tool: .claude, kind: .waiting)
        run.run = .init(kind: .subagent, status: .waiting, detail: "")
        let chat = AgentOverviewEntry(target: .chat(session), key: "c", title: "c", tool: .claude, kind: .waiting)
        XCTAssertEqual(AgentOverviewListing.waiting([chat, run]), 1)
        XCTAssertEqual(AgentOverviewListing.waiting([run]), 1, "bot 自己不在列表里，算在子代理上")
    }

    // MARK: 重开之后

    func testEndedRunsSurviveARestart() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "runs-\(UUID().uuidString)/agent-runs.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let state = FakeAgentd.state("s1", ["nativeSessionId": "n1", "background": [run("在跑", start: 3), run("做完", "subagent", "completed", start: 1, end: 9, ["summary": "没问题", "parentId": "x"])]])
        _ = await connect([state], ledger: AgentRunLedger(file: file))
        await waitFor("写下来") { FileManager.default.fileExists(atPath: file.path) }

        // 重开 App，`agentd` 也重启过：它什么都不记得了。
        let (_, source) = await connect([FakeAgentd.state("s1", ["nativeSessionId": "n1"])], ledger: AgentRunLedger(file: file))
        let session = try XCTUnwrap(source.chats.first), kept = session.listedRuns
        XCTAssertEqual(kept.map(\.id), ["做完"], "只留报过结果的；在跑的那个不知道后来怎样，不编")
        XCTAssertEqual(kept.first?.summary, "没问题")
        XCTAssertEqual(kept.first?.kind, .subagent)
        XCTAssertEqual(kept.first?.parentID, "x")
        XCTAssertNotNil(session.anyRun("做完"), "点得开")
        XCTAssertTrue(session.chatRuns.isEmpty, "不进任务条")
    }

    func testLedgerIsBounded() {
        let ledger = AgentRunLedger(file: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<100 { ledger.note([AgentRun(id: "\(index)", kind: .command, name: "x", status: .completed, completedAt: now.addingTimeInterval(Double(index)))], of: "n") }
        XCTAssertEqual(ledger.runs(of: "n").count, AgentRunLedger.runsPerSession)
        XCTAssertEqual(ledger.runs(of: "n").last?.id, "99")
        ledger.note([AgentRun(id: "99", kind: .subagent, name: "x", status: .running)], of: "n")
        XCTAssertNil(ledger.runs(of: "n").first { $0.id == "99" }, "又被唤起了")
        for index in 0..<100 { ledger.note([AgentRun(id: "a", kind: .command, name: "x", status: .failed, completedAt: now.addingTimeInterval(Double(1000 + index)))], of: "m\(index)") }
        XCTAssertTrue(ledger.runs(of: "n").isEmpty, "最久没动的会话先丢")
        XCTAssertEqual(ledger.runs(of: "m99").count, 1)
    }
}
