import XCTest
@testable import uTerm

/// 工具调用那一行说人话（2026-12-11 用户报「工具调用的原始输出都出来，对用户不太友好」）：
/// 「运行命令 · Agent 写的说明」「读取 · 文件名」，不给原样的工具名加参数 JSON。
final class AgentToolPresentationTests: XCTestCase {
    private func call(_ name: String, _ summary: String, caption: String? = nil, input: String? = nil,
                      spawn: AgentSpawnRequest? = nil) -> AgentToolCall {
        AgentToolCall(toolUseID: nil, name: name, summary: summary, result: nil, spawn: spawn, caption: caption, input: input)
    }

    func testShellPrefersTheAgentsOwnCaption() {
        let described = AgentToolPresentation(call("Bash", "git status --short", caption: "看改了哪些文件"))
        XCTAssertEqual(described.label, String(localized: "运行命令", comment: "对话记录：工具调用——跑一条 shell 命令"))
        XCTAssertEqual(described.target, "看改了哪些文件")
        XCTAssertFalse(described.targetIsCode)
        XCTAssertEqual(described.detail, "git status --short", "命令在展开里")
        XCTAssertTrue(described.detailIsCode)

        let bare = AgentToolPresentation(call("run_command", "make test", input: "make test &&\nmake lint"))
        XCTAssertEqual(bare.target, "make test")
        XCTAssertTrue(bare.targetIsCode)
        XCTAssertEqual(bare.detail, "make test &&\nmake lint")
    }

    func testFilesShowOnlyTheirName() {
        let read = AgentToolPresentation(call("Read", "/Users/a/uTerm/Item.swift"))
        XCTAssertEqual(read.target, "Item.swift")
        XCTAssertEqual(read.detail, "/Users/a/uTerm/Item.swift", "全路径在展开里")
        XCTAssertEqual(AgentToolPresentation(call("apply_patch", "a/One.swift, b/Two.swift")).target, "One.swift, Two.swift")
        XCTAssertEqual(AgentToolPresentation(call("read_file", "Item.swift")).detail, "", "和折起来那行一样就不重复")
    }

    func testJSONArgumentsStayOutOfTheCollapsedLine() {
        let unknown = AgentToolPresentation(call("update_widgets", #"{"count":3}"#))
        XCTAssertEqual(unknown.label, "Update widgets")
        XCTAssertEqual(unknown.target, "")
        XCTAssertEqual(unknown.detail, #"{"count":3}"#, "原样的参数展开还看得到")

        let plan = AgentToolPresentation(call("update_steps", "1/3 · 部署", input: "✓ 改配置\n▸ 部署\n○ 核验"))
        XCTAssertEqual(plan.target, "1/3 · 部署")
        XCTAssertEqual(plan.detail, "✓ 改配置\n▸ 部署\n○ 核验")
        XCTAssertFalse(plan.detailIsCode)
    }

    func testNamesAreHumanized() {
        XCTAssertEqual(AgentToolPresentation.humanized("mcp__rea__open_binary"), "rea · Open binary")
        XCTAssertEqual(AgentToolPresentation.humanized("NotebookPeek"), "Notebook peek")
        XCTAssertEqual(AgentToolPresentation.humanized("x"), "X")
    }

    func testPlanStepsHeadline() {
        let steps = [AgentPlanSteps.Step(title: "一", status: "completed"), AgentPlanSteps.Step(title: "二", status: "pending")]
        XCTAssertEqual(AgentPlanSteps.headline(steps), "1/2 · 一", "没有正在做的取最后做完的")
        XCTAssertEqual(ClaudeToolSummary.summary(name: "TodoWrite", input: ["todos": [
            ["content": "写测试", "status": "completed", "activeForm": "正在写测试"],
            ["content": "修 bug", "status": "in_progress", "activeForm": "正在修"],
        ]]), "1/2 · 修 bug")
        XCTAssertEqual(CodexToolSummary.summary(name: "update_plan", arguments: ["plan": [["step": "读代码", "status": "in_progress"]]],
                                                raw: ""), "0/1 · 读代码")
    }

    func testGroupSummaryCountsActions() {
        let items = ["Bash", "Read", "Bash", "Edit"].enumerated().map { index, name in
            AgentTranscriptItem(id: "\(index)", kind: .toolCall(call(name, "x")))
        }
        let run = AgentToolPresentation.label(.shell), read = AgentToolPresentation.label(.read)
        let edit = AgentToolPresentation.label(.edit)
        let separator = String(localized: "、", comment: "并列项之间的分隔符")
        XCTAssertEqual(AgentToolPresentation.groupSummary(items), ["\(run) ×2", read, edit].joined(separator: separator))
    }

    /// 计划下面挂一个「OK」、命令只回一句「success」显得潦草（2026-12-11 用户报）：这类回执不给，出错的照给。
    func testTrivialAcknowledgementsAreHidden() {
        func result(_ text: String, error: Bool = false) -> AgentToolResult {
            AgentToolResult(toolUseID: nil, content: AgentClippedText(text, limit: 1_000), isError: error, imageCount: 0)
        }
        let plan = AgentToolPresentation(call("update_steps", "1/3 · 部署", input: "✓ 改配置\n▸ 部署\n○ 核验"))
        XCTAssertFalse(plan.showsResult(result("Plan updated, keep going with the next step.")))
        XCTAssertTrue(plan.showsResult(result("steps must not be empty", error: true)))

        let shell = AgentToolPresentation(call("Bash", "make"))
        XCTAssertFalse(shell.showsResult(result("OK\n")))
        XCTAssertFalse(shell.showsResult(result("  ")))
        XCTAssertFalse(shell.showsResult(result("Success.")))
        XCTAssertTrue(shell.showsResult(result("OK: 3 files changed")))
    }

    func testPlanExpandsIntoAChecklist() {
        let plan = AgentToolPresentation(call("update_steps", "1/3 · 部署", input: "✓ 改配置\n▸ 部署\n○ 核验"))
        XCTAssertEqual(plan.checklist, [
            .init(mark: .done, title: "改配置"), .init(mark: .active, title: "部署"), .init(mark: .pending, title: "核验"),
        ])
        XCTAssertNil(AgentToolPresentation(call("Bash", "ls")).checklist)
        XCTAssertNil(AgentToolPresentation(call("update_plan", #"{"plan":1}"#)).checklist, "认不出的计划照原样给")
    }
}
