import XCTest
@testable import uTerm

/// 模型按钮写什么：总是实际的模型和强度，问不到就说问不到。
@MainActor
final class AgentModelShownTests: XCTestCase {
    private let agentd = FakeAgentd()
    private var hosts: [AgentdHost] = []

    private func makeHost(_ capabilities: [String] = [AgentdWire.modelInUseCapability, AgentdWire.turnOptionsCapability]) -> AgentdHost {
        agentd.capabilities += capabilities
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() })
        hosts.append(host)
        return host
    }

    /// 一个工具在一台机器上：设置里是哪个，各个模型不选强度时用哪档。
    private struct Setup {
        var tool: AgentHistoryTool, models: [[String: Any]], standard: [String: Any], chosen: String, chosenAnswer: [String: Any]
        var standardText: String, chosenText: String
    }

    private static func model(_ id: String, _ name: String, resolved: String? = nil, efforts: [String] = ["low", "high"]) -> [String: Any] {
        ["id": id, "name": name, "resolvedModel": resolved ?? "", "reasoningLevels": efforts.map { ["id": $0] }]
    }

    private let setups = [
        Setup(tool: .claude, models: [model("claude-sonnet-5-6", "Sonnet 5.6"), model("haiku", "Haiku", resolved: "claude-haiku-5-5")],
              standard: ["model": "claude-sonnet-5-6", "name": "Sonnet 5.6", "reasoningEffort": "medium"],
              chosen: "haiku", chosenAnswer: ["model": "claude-haiku-5-5", "name": "Haiku 5.5", "reasoningEffort": "low"],
              standardText: "Sonnet 5.6 · 中", chosenText: "Haiku · 低"),
        Setup(tool: .codex, models: [model("gpt-a", "GPT-A"), model("gpt-b", "GPT-B")],
              standard: ["model": "gpt-a", "name": "GPT-A", "reasoningEffort": "xhigh"], chosen: "gpt-b", chosenAnswer: ["model": "gpt-b", "name": "GPT-B", "reasoningEffort": "ultra"],
              standardText: "GPT-A · 超高", chosenText: "GPT-B · Ultra"),
        Setup(tool: .antigravity, models: [model("neon", "Gemini Neon"), model("plain", "Orchestrator", efforts: [])],
              standard: ["model": "neon", "name": "Gemini Neon", "reasoningEffort": "high"], chosen: "plain", chosenAnswer: ["model": "plain", "name": "Orchestrator"],
              standardText: "Gemini Neon · 高", chosenText: "Orchestrator"),
    ]

    func testEachToolShowsWhatItWillUse() async {
        for setup in setups {
            agentd.models = setup.models
            var settings = setup.standard
            agentd.modelDefault = { $0["model"] == nil ? settings : setup.chosenAnswer }
            let host = makeHost(), place = AgentModelPlace(tool: setup.tool, directory: "/srv/shop")
            await host.start()
            await host.loadModels(for: setup.tool)
            var options = AgentdTurnOptions()
            XCTAssertEqual(host.shownModel(options, at: place).text, "正在读取模型…")
            await host.askModel(options, at: place)
            XCTAssertEqual(host.shownModel(options, at: place).text, setup.standardText, "没选过")
            XCTAssertEqual(AgentSessionText.following(host.shownModel(options, at: place)), "跟随 CLI 设置（\(setup.standardText)）")
            // 选了的；取消选择又回到设置里的。
            options.choose(setup.chosen, from: host.models[setup.tool] ?? [])
            XCTAssertTrue(host.shownModel(options, at: place).text.hasPrefix(setup.chosenText.components(separatedBy: " · ")[0]), "答案到之前先写选的名字")
            await host.askModel(options, at: place)
            XCTAssertEqual(host.shownModel(options, at: place).text, setup.chosenText, "不分强度的不写强度")
            options.choose(nil, from: host.models[setup.tool] ?? [])
            // 项目、用户改了设置：没选过的跟着变。
            settings["model"] = setup.models[1]["id"] as? String
            settings["name"] = setup.models[1]["name"]
            await host.askModel(options, at: place)
            XCTAssertTrue(host.shownModel(options, at: place).text.hasPrefix(setup.models[1]["name"] as? String ?? "?"))
            XCTAssertNil(options.model, "只是显示，不当成用户选的")
            // 另一个项目里的是另一个答案。
            XCTAssertEqual(host.shownModel(options, at: .init(tool: setup.tool, directory: "/other")).state, .loading)
            // 问不到了。
            agentd.modelDefault = nil
            await host.askModel(options, at: place)
            XCTAssertEqual(host.shownModel(options, at: place).text, "未取得模型")
            // 跑起来实际用的是别的。
            agentd.modelDefault = { _ in setup.standard }
            await host.askModel(options, at: place)
            var used = place
            used.inUse = AgentdModelInUse(model: setup.chosen, effort: "low", askedModel: setup.standard["model"] as? String, askedEffort: setup.standard["reasoningEffort"] as? String)
            let shown = host.shownModel(options, at: used)
            XCTAssertEqual(shown.text, "\(setup.models[1]["name"] ?? "") · 低", "以它报的为准")
            XCTAssertEqual(shown.asked, setup.standardText)
            XCTAssertTrue(AgentSessionText.help(shown, tool: setup.tool).contains(setup.standardText), "说明本来该用哪个")
            // 用户随后改选：写选的，不再写上一轮的。
            options.effort = "high"
            XCTAssertNil(host.shownModel(options, at: used).asked)
        }
    }

    /// 会话真的跑起来：编码工具报的、中途换了的、断线重连之后都对得上。
    func testSessionFollowsWhatTheToolReports() async {
        agentd.models = [Self.model("claude-sonnet-5-6", "Sonnet 5.6"), Self.model("claude-haiku-5-5", "Haiku 5.5")]
        agentd.modelDefault = { _ in ["model": "claude-sonnet-5-6", "reasoningEffort": "medium"] }
        let host = makeHost()
        await host.loadModels(for: .claude)
        let session = host.makeSession(tool: .claude, directory: "/srv/shop")
        await host.askModel(session.options, at: session.modelPlace)
        var text: String { host.shownModel(session.options, at: session.modelPlace).text }
        XCTAssertEqual(text, "Sonnet 5.6 · 中")
        XCTAssertTrue(session.send("做"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertEqual(agentd.params("turn.send")?["model"] as? String, "", "没选就不替用户指定")
        let asked: [String: Any] = ["askedModel": "claude-sonnet-5-6", "askedReasoningEffort": "medium"]
        agentd.send("turn.model", data: asked.merging(["model": "claude-sonnet-5-6", "reasoningEffort": "medium"]) { $1 })
        agentd.send("turn.model", data: asked.merging(["model": "claude-haiku-5-5", "reasoningEffort": "low"]) { $1 })
        await waitFor("中途换了") { text == "Haiku 5.5 · 低" }
        XCTAssertEqual(host.shownModel(session.options, at: session.modelPlace).asked, "Sonnet 5.6 · 中")
    }

    /// 从记录接着聊：编码工具沿用那个会话自己的模型，不拿设置里的充数；选过再取消才跟着设置走。
    func testRecordKeepsItsOwnModelUntilAChoiceIsTakenBack() async {
        agentd.modelDefault = { $0["nativeSessionId"] as? String == "n" ? ["model": "opus"] : ["model": "sonnet"] }
        let host = makeHost()
        await host.start()
        let session = host.makeSession(tool: .claude, directory: "/srv/shop", resuming: "n")
        func shown() async -> String {
            await host.askModel(session.options, at: session.modelPlace)
            return host.shownModel(session.options, at: session.modelPlace).text
        }
        var text = await shown()
        XCTAssertEqual(text, "opus")
        XCTAssertEqual(session.modelPlace.keptSession, "n")
        session.options.model = "haiku"
        XCTAssertTrue(session.send("做"))
        await waitFor("发话") { self.agentd.methods.contains("turn.send") }
        XCTAssertNil(agentd.params("session.resume")?["followSettings"])
        await waitFor("记下选过") { session.followsSettings }
        session.options.model = nil
        text = await shown()
        XCTAssertEqual(text, "sonnet")

        // bot 的会话一直跟着设置走。
        let bot = host.makeSession(tool: .claude, directory: "/srv/shop", resuming: "b", bot: AgentdBotSession(botID: UUID(), instructions: "", tools: Data("{}".utf8)))
        try? await bot.open()
        XCTAssertEqual(agentd.params("session.resume")?["followSettings"] as? Bool, true)
    }

    /// 旧的 `agentd`、没连着的主机：说没取得，不猜；点开菜单才去连。
    func testUnknownIsSaid() async {
        let old = makeHost([]), place = AgentModelPlace(tool: .claude, directory: "/srv/shop")
        await old.start()
        await old.askModel(.init(), at: place)
        XCTAssertEqual(old.shownModel(.init(), at: place).text, "未取得模型")
        XCTAssertFalse(agentd.methods.contains("model.defaults"))
        // 旧的一份不报模型，用量里有。
        var used = place
        used.inUse = AgentdModelInUse(model: "claude-opus-5-5")
        XCTAssertEqual(old.shownModel(.init(), at: used).text, "claude-opus-5-5")

        let idle = makeHost(), connections = agentd.connections
        await idle.askModel(.init(), at: place)
        XCTAssertEqual(idle.shownModel(.init(), at: place).state, .unavailable)
        XCTAssertEqual(agentd.connections, connections, "看一眼不去连")
        agentd.modelDefault = { _ in ["model": "opus"] }
        await idle.askModel(.init(), at: place, connects: true)
        XCTAssertEqual(idle.shownModel(.init(), at: place).text, "opus")
    }

    /// 选了「完全访问」，编码工具的设置、组织不让：写实际的，说明原因；跑起来以它报的为准。用户的选择不动。
    func testRefusedApprovalModeIsShown() async {
        agentd.modelDefault = { $0["approvalMode"] as? String == "full-access" ? ["model": "opus", "approvalMode": "ask", "askedApprovalMode": "full-access"] : ["model": "opus"] }
        let host = makeHost()
        await host.start()
        var options = AgentdTurnOptions(approvalMode: .fullAccess), place = AgentModelPlace(tool: .claude, directory: "/srv/shop")
        XCTAssertNil(host.effectiveApproval(options, at: place), "问到之前照选的写")
        await host.askModel(options, at: place)
        XCTAssertEqual(host.effectiveApproval(options, at: place), .ask)
        XCTAssertEqual(host.shownModel(options, at: place).text, "opus", "问审批方式不影响模型的显示")
        XCTAssertEqual(options.approvalMode, .fullAccess)
        XCTAssertTrue(AgentSessionText.approvalRefused(.fullAccess, runs: .ask, tool: .claude).contains("「每次询问」"))

        place.inUse = AgentdModelInUse(json: ["model": "opus", "approvalMode": "full-access", "askedApprovalMode": "full-access"])
        XCTAssertNil(host.effectiveApproval(options, at: place), "跑起来报的是照做了")
        options.approvalMode = .auto
        XCTAssertNil(host.effectiveApproval(options, at: place))
        XCTAssertNil(AgentModelPlace(tool: .codex, directory: "/srv/shop").approvalQuery(.init(approvalMode: .fullAccess)), "Codex 不报，不问")
    }

    func testAutoIsANameAndSaysWhatItDoes() {
        XCTAssertEqual(AgentSessionText.name(.ai), "Auto")
        XCTAssertTrue(AgentSessionText.menuTitle(.ai).hasPrefix("Auto"))
        XCTAssertNotEqual(AgentSessionText.menuTitle(.ai), "Auto", "说明一句，免得和完全访问混淆")
        XCTAssertEqual(AgentdApprovalMode.ai.rawValue, "ai", "存的、协议里的不变")
    }
}
