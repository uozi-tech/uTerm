import XCTest
@testable import uTerm

/// 真的走一遍：Code 标签页 → 辅助程序 → 包里的 `agentd` → 真的 Claude Code / Codex。会花少量额度，默认跳过，
/// `TEST_RUNNER_UTERM_AGENTD_LIVE=claude`（或 `codex`）打开；要先 `scripts/build-agentd.sh` 再构建。
///
/// 一共说六句：写一个小文件（批准）、输出到一半停下、停在审批上时停下、结束后从历史续接、拒绝一次写文件、派一个任务（结果会再开一轮）。
/// `agentd` 是自己起的一份（`IsolatedAgentd`），不碰用户正开着的 App 的那一份。
@MainActor
final class AgentdLiveTests: XCTestCase {
    private static let environment = ProcessInfo.processInfo.environment

    func testNewApproveCancelAndResume() async throws {
        guard let tool = Self.environment["UTERM_AGENTD_LIVE"].flatMap(AgentHistoryTool.init(rawValue:)) else {
            throw XCTSkip("要花额度，默认不跑")
        }
        try XCTSkipUnless(AgentdHelper.isBundled, "包里没有 agentd")
        let model = Self.environment["UTERM_AGENTD_MODEL"]
        let suite = "AgentdLiveTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let agentd = try await IsolatedAgentd.start()
        addTeardownBlock { await agentd.stop() }

        // 目录在沙盒外新建（App 的临时目录在容器里）。
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("cd \"$(mktemp -d /tmp/uterm-agentd-live.XXXXXX)\" && pwd -P")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(directory.hasPrefix("/private/tmp/uterm-agentd-live."), directory)

        let connection = AgentHistoryConnection(preferredDirectory: directory, tools: [tool], followsCurrentProject: false,
                                                cacheKey: suite, connect: { _ in shell })
        let code = CodeTabModel(hostName: "mac", directory: directory)
        var chatHost = CodeTabChatHost.live
        chatHost.isAvailable = { true }
        chatHost.host = AgentdHost(writers: AgentSessionWriters(), connect: { try agentd.connect() })
        chatHost.host.onNativeSession = { AgentChatLedger.record($0, in: defaults) }
        chatHost.defaults = defaults
        code.chatHost = chatHost
        await code.open { connection }
        defer { code.close() }

        // 新建，批准一次写文件。
        let chat = try XCTUnwrap(code.startChat(tool: tool, in: directory))
        chat.options.model = model
        XCTAssertTrue(chat.send("用写文件的工具在当前目录新建 hello.txt，内容是 hi。做完只回复：好"))
        await waitFor("审批卡", within: 90) { !chat.approvals.isEmpty || !chat.isBusy }
        let first = try XCTUnwrap(chat.approvals.first, "没有来问就结束了：\(summary(chat))")
        XCTAssertTrue(chat.detail(of: first).contains("hello.txt"), "卡片上看得到文件：\(first)")
        let early = try await shell.exec("ls \"\(directory)\"")
        XCTAssertFalse(early.contains("hello.txt"), "没批准之前不能写")
        while chat.isBusy {
            for approval in chat.approvals { chat.answer(approval.id, allow: true) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let written = try await shell.exec("cat \"\(directory)/hello.txt\"")
        XCTAssertEqual(written.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
        XCTAssertNil(chat.turns[0].note, summary(chat))
        XCTAssertEqual(chat.digest.changedFiles, 1, "总览里写着改了几个文件")
        XCTAssertEqual(chat.digest.status.kind, .idle)
        XCTAssertNotNil(chat.digest.status.resultAt)
        XCTAssertFalse(chat.digest.progress.isEmpty)
        let native = try XCTUnwrap(chat.nativeSessionID)
        log("新建 + 批准", chat)

        // 输出到一半停下。
        XCTAssertTrue(chat.send("不用工具，直接写 300 条编号的中文短句，每条一行。"))
        await waitFor("出字", within: 90) { self.answer(chat).count > 40 || !chat.isBusy }
        XCTAssertTrue(chat.isBusy, "还没写完")
        chat.cancel()
        await waitFor("停下", within: 30) { !chat.isBusy }
        XCTAssertEqual(chat.turns[1].note?.text, AgentSessionText.stopped)
        XCTAssertGreaterThan(answer(chat).count, 40, "停下之前的字留着")
        log("输出到一半停下", chat)

        // 停在审批上时停下。
        XCTAssertTrue(chat.send("用写文件的工具新建 cancelled.txt，内容是 no。"))
        await waitFor("审批卡", within: 90) { !chat.approvals.isEmpty || !chat.isBusy }
        XCTAssertFalse(chat.approvals.isEmpty, summary(chat))
        chat.cancel()
        await waitFor("停下", within: 30) { !chat.isBusy }
        XCTAssertTrue(chat.approvals.isEmpty)
        log("停在审批上时停下", chat)

        // 结束，从历史里续接：列表列得出来、之前的话看得到、它记得。
        code.endChat(chat.id)
        await code.chatRecordsChanged()
        let history = try XCTUnwrap(code.history)
        var file: AgentHistorySessionFile?
        for _ in 0..<50 where file == nil {
            file = history.visibleFiles.first { $0.sessionID == native }
            if file == nil { try await Task.sleep(for: .milliseconds(200)); await code.refreshList() }
        }
        let record = try XCTUnwrap(file, "历史里没有它")
        history.select(record)
        let sent = await code.continueRecord(record, prompt: "我最开始让你新建的文件叫什么？只回复文件名，不用工具。", options: .init(model: model, approvalMode: .ask))
        XCTAssertTrue(sent, code.notice ?? "")
        let again = try XCTUnwrap(code.chats.first { $0.task == nil })
        XCTAssertTrue(again.earlier.contains { $0.plainText.contains("hello.txt") }, "之前的记录在上面")
        await waitFor("回答", within: 90) { !again.isBusy }
        XCTAssertTrue(answer(again).contains("hello.txt"), summary(again))
        XCTAssertEqual(again.nativeSessionID, native, "还是同一个会话")
        log("从历史续接", again)

        // 拒绝。
        XCTAssertTrue(again.send("用写文件的工具新建 denied.txt，内容是 no。被拒绝就停下，不要换别的办法。"))
        while again.isBusy {
            for approval in again.approvals { again.answer(approval.id, allow: false) }
            try await Task.sleep(for: .milliseconds(100))
        }
        log("拒绝", again)
        let listing = try await shell.exec("ls \"\(directory)\"")
        XCTAssertEqual(listing.split(separator: "\n").map(String.init), ["hello.txt"], "停下、拒绝的都没有写")

        // 派一个只读任务，结果自己送回来。
        XCTAssertTrue(again.send("用派任务的工具派一个任务：provider claude，model haiku，access read，提示词是「读 hello.txt，只回复它的内容」。派完就结束这一轮，等结果。"))
        await waitFor("派出去", within: 90) { !again.tasks.isEmpty || !again.isBusy }
        let task = try XCTUnwrap(again.tasks.first, summary(again))
        await waitFor("任务做完", within: 90) { task.task?.status.isFinished == true }
        XCTAssertEqual(task.task?.status, .completed, summary(task))
        await waitFor("结果送回，主会话接着答完", within: 90) { again.turns.last?.isReport == true && !again.isBusy }
        log("派任务", again)
        code.endChat(task.id)
        code.endChat(again.id)
        try await Task.sleep(for: .seconds(1))
    }

    /// 本会话都允许：下一轮（换了进程）同一条命令不再问，别的照问；用户规则写明要问的、别的会话都照问。退回计划的意见真的到了模型那里。
    /// 按钮上写的就是真的在用的：没选（照项目设置）、选了强度、换成不分强度的、取消选择。四句 haiku。
    func testShownModelIsTheOneInUse() async throws {
        guard Self.environment["UTERM_AGENTD_LIVE"] == "claude" else { throw XCTSkip("要花额度，默认不跑") }
        let agentd = try await IsolatedAgentd.start()
        addTeardownBlock { await agentd.stop() }
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("""
            cd "$(mktemp -d /tmp/uterm-agentd-live.XXXXXX)" && mkdir .claude && echo '{"model":"haiku","effortLevel":"low"}' > .claude/settings.json && pwd -P
            """).trimmingCharacters(in: .whitespacesAndNewlines)
        let host = AgentdHost(writers: AgentSessionWriters(), connect: { try agentd.connect() })
        await host.start()
        await host.loadModels(for: .claude)
        let chat = host.makeSession(tool: .claude, directory: directory)
        for (model, effort) in [(nil, nil), (nil, "high"), ("claude-haiku-4-5-20251001", nil), (nil, nil)] as [(String?, String?)] {
            (chat.options.model, chat.options.effort) = (model, effort)
            await host.askModel(chat.options, at: chat.modelPlace)
            let before = host.shownModel(chat.options, at: chat.modelPlace)
            let turns = chat.turns.count
            XCTAssertTrue(chat.send("只回复一个字：好"))
            await waitFor("答完", within: 90) { chat.turns.count == turns + 1 && !chat.isBusy }
            XCTAssertNil(chat.turns.last?.note, chat.turns.last?.note?.text ?? "")
            let used = try XCTUnwrap(chat.modelInUse), after = host.shownModel(chat.options, at: chat.modelPlace)
            print("选了 \(model ?? "-") \(effort ?? "-")：发之前写 \(before.text)，报的是 \(used.model) \(used.effort ?? "-")，之后写 \(after.text)")
            XCTAssertEqual(before, after)
            XCTAssertEqual(after.id, used.model)
            XCTAssertEqual(after.effort, used.effort)
            XCTAssertNil(after.asked)
        }
    }

    func testAllowForSessionAndPlanFeedback() async throws {
        try XCTSkipUnless(Self.environment["UTERM_AGENTD_LIVE"] == "claude", "要花额度，默认不跑")
        let agentd = try await IsolatedAgentd.start()
        addTeardownBlock { await agentd.stop() }
        let shell = RemoteMacFileProvider.localShellAgent()
        let directory = try await shell.exec("""
            cd "$(mktemp -d /tmp/uterm-agentd-live.XXXXXX)" && mkdir .claude && echo '{"permissions":{"ask":["Bash(touch ask.txt)"]}}' > .claude/settings.json && pwd -P
            """).trimmingCharacters(in: .whitespacesAndNewlines)
        let settings = try await shell.exec("cat ~/.claude/settings.json | shasum; cat \"\(directory)/.claude/\"* | shasum")
        let host = AgentdHost(writers: AgentSessionWriters(), connect: { try agentd.connect() })
        /// 跑一轮，返回来问过的命令。
        func turn(_ chat: AgentdSession, _ prompt: String, _ reply: AgentdApproval.Answer) async throws -> [String] {
            var asked: [String] = []
            XCTAssertTrue(chat.send(prompt))
            let deadline = Date().addingTimeInterval(90)
            while chat.isBusy, Date() < deadline {
                for approval in chat.approvals {
                    asked.append(approval.detail)
                    chat.answer(approval.id, AgentSessionText.sessionScope(of: approval, owner: chat) == nil && reply == .allowForSession ? .allow : reply)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertFalse(chat.isBusy)
            return asked
        }
        func run(_ command: String) -> String { "用 Bash 工具运行一次：\(command)。不要做别的，只回复：好" }
        let chat = host.makeSession(tool: .claude, directory: directory)
        chat.options.model = "haiku"
        var asked = try await turn(chat, run("touch a.txt"), .allowForSession)
        XCTAssertEqual(asked.count, 1, "\(asked)")
        asked = try await turn(chat, run("touch a.txt"), .deny())
        XCTAssertEqual(asked, [], "放行过的不再问")
        asked = try await turn(chat, run("touch b.txt"), .deny())
        XCTAssertEqual(asked.count, 1, "别的照问")
        for _ in 0 ..< 2 {
            asked = try await turn(chat, run("touch ask.txt"), .allowForSession)
            XCTAssertEqual(asked.count, 1, "用户规则写明要问的，每次都问")
        }
        print("AGENTD-LIVE 上下文 \(chat.contextUsage.map { "\($0.usage.contextTokens)/\($0.usage.contextWindow ?? 0) \($0.isCurrent)" } ?? "没有")")
        XCTAssertNotNil(chat.contextUsage)

        let other = host.makeSession(tool: .claude, directory: directory)
        other.options.model = "haiku"
        asked = try await turn(other, run("touch a.txt"), .deny())
        XCTAssertEqual(asked.count, 1, "别的会话不沿用")
        let after = try await shell.exec("cat ~/.claude/settings.json | shasum; cat \"\(directory)/.claude/\"* | shasum")
        XCTAssertEqual(after, settings, "没有写进设置文件")

        let planner = host.makeSession(tool: .claude, directory: directory)
        planner.options.model = "haiku"
        planner.options.isPlanning = true
        XCTAssertTrue(planner.send("计划：新建 x.txt，内容是 1。不用调查，直接用 ExitPlanMode 交一句话的计划。"))
        await waitFor("计划", within: 120) { planner.approvals.first?.kind == .plan || !planner.isBusy }
        let first = try XCTUnwrap(planner.approvals.first, summary(planner))
        planner.answer(first.id, .deny(feedback: "文件名改成 zebra-42.txt，再交一次计划"))
        await waitFor("改过的计划", within: 120) { planner.approvals.contains { $0.id != first.id && $0.kind == .plan } || !planner.isBusy }
        let told = (planner.approvals.map(\.detail) + [summary(planner)]).joined()
        XCTAssertTrue(told.contains("zebra-42"), told)
        planner.cancel()
        await waitFor("停下", within: 30) { !planner.isBusy }
    }

    private func answer(_ chat: AgentdSession) -> String {
        (chat.turns.last?.transcript.items ?? []).compactMap {
            if case .assistantText(let text) = $0.kind { text } else { nil }
        }.joined()
    }

    private func summary(_ chat: AgentdSession) -> String {
        "\(chat.phase) " + (chat.turns.last.map { "\($0.note?.text ?? "") \($0.transcript.items.map(\.plainText))" } ?? "")
    }

    private func log(_ step: String, _ chat: AgentdSession) {
        print("AGENTD-LIVE \(step): \(summary(chat).prefix(400))")
    }
}