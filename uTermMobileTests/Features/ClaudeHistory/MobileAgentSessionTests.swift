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

    /// 输入框里的模型、审批方式：最窄的手机上也放得下，不挤掉发送键；迁移后变了的有个点。
    func testTurnMenusFitNarrowPhones() async throws {
        let tab = try await makeTab()
        for (width, original) in [(375, nil), (320, AgentdApprovalMode.ai)] as [(CGFloat, AgentdApprovalMode?)] {
            let room = width - 20 - 5 - 44 - 44 - 8 // 外边距、内边距、附件、发送。
            let menus = MobileAgentTurnMenus(tab: tab, place: AgentModelPlace(tool: .claude, directory: "/tmp"), options: .constant(.init(model: "claude-opus-5-5-very-long", effort: "high", approvalMode: .auto)),
                                             originalApproval: original)
            let host = UIHostingController(rootView: menus)
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: CGSize(width: room, height: 60)).width, room + 0.5, "\(width)")
        }
    }

    /// 模型按钮在手机上：没选的写实际会用的，窄的时候强度还看得到，问不到就说问不到；失败的后台任务。`UTERM_STYLE_SHOTS_DIR` 存图。
    func testModelLabelsOnThePhone() async throws {
        let tab = try await makeTab()
        let place = AgentModelPlace(tool: .claude, directory: "/tmp", inUse: AgentdModelInUse(model: "claude-opus-5-6", name: "Opus 5.6", effort: "high"))
        let runs = [AgentRun(id: "a", name: "跑测试", status: .running, step: "go test", startedAt: Date(timeIntervalSinceNow: -83)),
                    AgentRun(id: "b", name: "部署", status: .failed, step: "退出码 1", startedAt: Date(timeIntervalSinceNow: -83), completedAt: Date())]
        for (scheme, size) in [(ColorScheme.light, DynamicTypeSize.large), (.dark, .large), (.light, .xxxLarge)] {
            let view = VStack(alignment: .leading, spacing: 12) {
                ForEach([340, 250, 190] as [CGFloat], id: \.self) { width in
                    MobileAgentTurnMenus(tab: tab, place: place, options: .constant(.init(approvalMode: .ai))).frame(width: width, alignment: .leading).border(M.border)
                }
                MobileAgentTurnMenus(tab: tab, place: AgentModelPlace(tool: .claude, directory: "/tmp"), options: .constant(.init(approvalMode: .ask)))
                AgentBackgroundBar(runs: runs, state: AgentProcessState(), updateWaits: true)
            }
            .padding(16).frame(width: 390, height: 560, alignment: .top).background(M.surface)
            let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 560), placement: .visibleOnScreen,
                                                     rootView: view.environment(\.colorScheme, scheme).dynamicTypeSize(size))
            defer { window.isHidden = true }
            window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(600))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            if let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
                try image.pngData()?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("model-\(scheme)-\(size).png"))
            }
        }
    }

    /// 收起来的过程、子代理、常驻条在手机上：两种外观、大字号都摆得下，行够高好点。截图附在结果里。
    func testProcessRowsOnThePhone() throws {
        let start = Date(timeIntervalSinceNow: -83)
        func step(_ id: String, _ name: String, _ summary: String, error: String? = nil) -> AgentTranscriptItem {
            var call = AgentToolCall(toolUseID: id, name: name, summary: summary)
            call.result = AgentToolResult(toolUseID: id, content: AgentClippedText("vet: undefined: Token", limit: 100), isError: error != nil, imageCount: 0)
            call.errorLabel = error
            return AgentTranscriptItem(id: id, kind: .toolCall(call), timestamp: start, endedAt: start.addingTimeInterval(12))
        }
        let runs = [
            AgentRun(id: "g0", name: "查登录接口的 500", prompt: "找出原因，给出改法，不要改表结构。", status: .running, step: "运行测试 internal/auth", startedAt: start,
                     steps: [step("s1", "Read", "internal/auth/login.go"), step("s2", "Bash", "go test ./internal/auth", error: "退出码 1")], failedSteps: 1),
            AgentRun(id: "g1", name: "给证书签发加测试", status: .waiting, step: "运行命令 git push", startedAt: start, approvalSlot: "x"),
            AgentRun(id: "g2", name: "核对数据库迁移", status: .completed, startedAt: start, completedAt: start.addingTimeInterval(59)),
            AgentRun(id: "g3", name: "更新部署脚本", status: .failed, step: "没有权限写 deploy/", startedAt: start, completedAt: start.addingTimeInterval(40)),
            AgentRun(id: "g4", name: "整理发布说明", status: .interrupted, startedAt: start, completedAt: start.addingTimeInterval(50)),
        ]
        let items = [step("a", "Read", "internal/auth/login.go"), step("b", "Bash", "go vet ./...", error: "退出码 1"), step("c", "SendMessage", "reviewer: 先看登录接口")] + runs.map { run in
            var call = AgentToolCall(toolUseID: run.id, name: "Agent", summary: run.name)
            call.run = run
            return AgentTranscriptItem(id: "c" + run.id, kind: .toolCall(call))
        }
        let state = AgentProcessState()
        for id in ["b", "run:g0"] { state.toggle(id) }
        for (scheme, size) in [(ColorScheme.light, DynamicTypeSize.large), (.dark, .large), (.light, .xxxLarge)] {
            let view = VStack(alignment: .leading, spacing: 16) {
                AgentProcessSteps(items: items, state: state)
                AgentBackgroundBar(runs: Array(runs.prefix(2)), state: AgentProcessState())
            }
            .padding(16).frame(width: 390).background(M.surface).environment(\.colorScheme, scheme).dynamicTypeSize(size)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height, CGFloat(items.count) * AgentTranscriptStyle.platform.stepHeight)
            let attachment = XCTAttachment(image: image)
            attachment.name = "过程-\(scheme)-\(size)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// 会话总览的抽屉：和 Mac 同一份列表；行够高好点，点了切过去；任务回到主会话。`UTERM_STYLE_SHOTS_DIR` 存图。
    func testOverviewSheet() async throws {
        agentd.states = FakeRemoteAgentd.busy(directory: MobileClaudeFixture.directory)
        let tab = try await makeTab()
        XCTAssertNil(tab.overviewScope, "停在列表：没有")
        let main = try XCTUnwrap(tab.chats.first { $0.task == nil }), task = try XCTUnwrap(tab.chats.first { $0.task != nil })
        tab.selectChat(main.id)
        let scope = try XCTUnwrap(tab.overviewScope)
        XCTAssertEqual(scope.id, "project:" + MobileClaudeFixture.directory)
        XCTAssertEqual(tab.overviewSelection, .chat(main.id))
        let entries = tab.overviewEntries(in: scope)
        XCTAssertEqual(entries.first { $0.target == .chat(main.id) }?.kind, .waiting)
        XCTAssertEqual(entries.first { $0.target == .chat(task.id) }?.kind, .running)
        XCTAssertNotNil(entries.first { $0.target == .chat(task.id) }?.parent)
        XCTAssertGreaterThanOrEqual(AgentOverviewStyle.platform.rowHeight, M.minTarget)
        XCTAssertGreaterThanOrEqual(AgentOverviewStyle.platform.headerHeight, M.minTarget)

        for (scheme, size) in [(ColorScheme.light, DynamicTypeSize.large), (.dark, .large), (.light, .xxxLarge)] {
            let sheet = MobileAgentOverviewSheet(tab: tab, scope: scope, model: AgentOverviewModel()) {}
            let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 700), placement: .visibleOnScreen,
                                                     rootView: sheet.environment(\.colorScheme, scheme).dynamicTypeSize(size))
            defer { window.isHidden = true }
            window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(800))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            if let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
                try image.pngData()?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("overview-\(scheme)-\(size).png"))
            }
        }
    }

    /// 审批卡：能放行一个会话的写着范围，计划能写意见；长命令、大字号都不挤出屏幕。
    func testApprovalCardsFit() async throws {
        let command = "docker compose -f deploy/compose.staging.yml run --rm api go test ./internal/... -run TestLogin -count=1 -v 2>&1 | tail -n 200"
        var approval = AgentdApproval(id: "a", kind: .tool, toolName: "Bash", detail: command)
        approval.session = ["Bash(\(command))"]
        let scope = try XCTUnwrap(AgentSessionText.sessionScope(of: approval, tool: .claude, directory: "/tmp"))
        for (scheme, size) in [(ColorScheme.light, DynamicTypeSize.large), (.dark, .large), (.light, .xxxLarge)] {
            let view = VStack(spacing: 16) {
                MobilePermissionCard(title: "Claude Code 请求权限", toolName: AgentSessionText.toolName(of: approval), reason: "", detail: command, sessionScope: scope) { _ in }
                MobilePermissionCard(title: "Claude Code 请求权限", toolName: "执行计划", reason: "", detail: "1. 看现状\n2. 改登录接口", takesFeedback: true) { _ in }
            }
            .padding(16).frame(width: 390)
            let fitted = UIHostingController(rootView: view.dynamicTypeSize(size)).sizeThatFits(in: CGSize(width: 390, height: 5000))
            XCTAssertLessThanOrEqual(fitted.width, 390)
            let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 844), placement: .visibleOnScreen,
                                                     rootView: view.frame(maxHeight: .infinity, alignment: .top).background(M.surface).environment(\.colorScheme, scheme).dynamicTypeSize(size))
            defer { window.isHidden = true }
            window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            try await Task.sleep(for: .milliseconds(800))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            if let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
                try image.pngData()?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("approval-\(scheme)-\(size).png"))
            }
        }
    }

    /// 「继续」：在记录下面说一句就接上。Mac 不让的，记录还在、说原因。
    func testContinuesARecordInPlace() async throws {
        let tab = try await makeTab()
        let file = try XCTUnwrap(tab.connection.history?.files.first { tab.connection.history?.resumeDirectory(for: $0) != nil })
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
        XCTAssertFalse(tab.startChat(tool: .antigravity, in: "/srv"), "那台 Mac 的 `agentd` 不认得它")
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

    /// 旧的 Mac、没带执行程序的 Mac：跑不了，新会话面板上说原因。
    func testSaysWhyAMacCannotRunSessions() async throws {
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
