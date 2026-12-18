import AgentKit
import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 渲染窗口（`AgentMessageWindow`，终端窗口里的 Agent 用）的契约闸门。
///
/// 这一组钉的是「**只裁渲染，不裁数据**」以及一组被优化碰过的交互契约：
/// 文本可选中 / 可复制、工具卡的按钮还在、贴底跟随仍走 `AgentScrollPolicy`。
/// 工作区侧栏的 Agent 不再用渲染窗口（整段一个 Metal 文档），见 `testInteractionContractsSurvivedTheOptimisation`。
final class AgentMessageWindowTests: XCTestCase {

    // MARK: - 窗口算术

    func testMessageWindowKeepsTheTailAndNeverDropsBelowZero() {
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 1000, limit: 200), 800)
        XCTAssertEqual(AgentMessageWindow.hiddenCount(count: 1000, limit: 200), 800)
        // 上限 ≥ 总数 / 非正 / 空列表都不裁。
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 200, limit: 200), 0)
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 10, limit: 200), 0)
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 1000, limit: Int.max), 0)
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 1000, limit: 0), 0)
        XCTAssertEqual(AgentMessageWindow.startIndex(count: 0, limit: 200), 0)
        XCTAssertEqual(AgentMessageWindow.hiddenCount(count: 200, limit: 200), 0)
    }

    func testMessageWindowExpansionSaturatesInsteadOfOverflowing() {
        XCTAssertEqual(AgentMessageWindow.expanded(200, count: 1000), 400)
        // 剩下不足一步就直接放开全部，别留一个「显示更早的 3 条」的尾巴。
        XCTAssertEqual(AgentMessageWindow.expanded(200, count: 300), 300)
        XCTAssertEqual(AgentMessageWindow.expanded(1000, count: 1000), 1000)
        XCTAssertEqual(AgentMessageWindow.expanded(Int.max, count: 1000), 1000)
        XCTAssertEqual(AgentMessageWindow.expanded(Int.max - 1, count: Int.max), Int.max)
    }

    // MARK: - 只裁渲染，不裁数据

    /// 渲染窗口只作用在视图上：`AssistantModel.messages` 仍是全量，
    /// 于是持久化、模型上下文、「显示更早」都还拿得到旧消息。
    @MainActor
    func testRenderWindowNeverTruncatesTheModel() async throws {
        let provider = AIProvider(name: "Probe", kind: .anthropic,
                                  baseURL: ProviderPreset.anthropicBaseURL, model: "m")
        let model = AssistantModel(client: MockLLMClient(deltas: []),
                                   provider: provider, apiKey: "sk-probe")
        let session = ChatSession(title: "probe")
        var records: [ChatMessageRecord] = []
        for i in 0..<1000 {
            let record = ChatMessageRecord(roleRaw: i % 2 == 0 ? "user" : "assistant",
                                           text: "message \(i)", orderIndex: i)
            record.session = session
            records.append(record)
        }
        session.messages = records
        model.load(session)

        XCTAssertEqual(model.messages.count, 1000,
                       "渲染窗口不许动 model.messages —— 会话数据、持久化与模型上下文都靠它")
        let start = AgentMessageWindow.startIndex(count: model.messages.count,
                                                  limit: AgentMessageWindow.defaultLimit)
        let mounted = model.messages[start...]
        XCTAssertEqual(mounted.count, AgentMessageWindow.defaultLimit)
        XCTAssertEqual(mounted.last?.text, "message 999", "挂载的必须是最新的那一段")
        XCTAssertEqual(mounted.first?.text, "message 800")
    }

    // MARK: - 交互契约（源码闸门）

    /// 被优化碰过的几处交互必须都还在。
    ///
    /// 工作区侧栏的 Agent（`AssistantView`）2026-12 起整段对话画成一个 Metal 文档（`AgentTranscriptMetalMessages`
    /// + `AgentChatFeed`）：上面那组窗口算术、「显示更早」对它不再适用——文档里放的是全部消息，成本跟着视口与末尾那一条走
    /// （`AgentMessageListCostTests`），用不着只挂最近 200 条。窗口仍是终端窗口里那个 Agent（`TerminalAgentView`）的。
    /// 侧栏这边换成等价的约束：工具卡的运行 / 跳过 / 拷贝命令仍是真按钮（它们在嵌入槽里，是原来的卡片）；字能选
    /// 能拷贝、代码块的拷贝按钮由文档宿主给（行为在 `AssistantChatDocumentTests` 里测）；视图不改写 `model.messages`。
    func testInteractionContractsSurvivedTheOptimisation() throws {
        let assistant = try source("uTerm/Features/Agent/Views/AssistantView.swift")
        let terminalAgent = try source("uTerm/Features/Terminal/Views/TerminalAgentView.swift")
        let codeBlock = try source("uTerm/Features/Preview/Views/Markdown/ChatCodeBlock.swift")

        XCTAssertTrue(assistant.contains("AgentTranscriptMetalMessages(transcript: feed"),
                      "侧栏的对话整段一个 Metal 文档（几条消息的字能一起选）")
        XCTAssertTrue(assistant.contains("Button(action: onRun)"), "工具卡的「运行」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: onSkip)"), "工具卡的「跳过」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: copyCommand)"),
                      "工具卡的「复制命令」必须仍是按钮")
        XCTAssertFalse(assistant.contains("AgentMessageWindow"), "侧栏不再只挂最近几条：文档里是全部消息")
        XCTAssertFalse(assistant.contains("model.messages = "), "视图不许改写 model.messages")

        // 终端窗口里的 Agent 还是 SwiftUI 列表：Markdown 可选、代码块的复制是按钮、贴底跟随走共享策略、挂了渲染窗口。
        XCTAssertTrue(codeBlock.contains("Button(action: copy)"),
                      "代码块的「复制」必须仍是按钮：换成 onTapGesture 的那一轮 "
                      + "hitTest 473 → 664µs、NSView 803 → 817，读数是反的")
        XCTAssertTrue(codeBlock.contains(".textSelection(.enabled)"), "代码正文必须仍可选中")
        XCTAssertTrue(terminalAgent.contains("AgentScrollPolicy.isNearBottom"))
        XCTAssertTrue(terminalAgent.contains("TailScrollCoalescer()"))
        XCTAssertTrue(terminalAgent.contains("AgentMessageWindow.startIndex"))
        XCTAssertTrue(terminalAgent.contains("earlierMessagesButton"))
        XCTAssertFalse(terminalAgent.contains("model.messages = "), "视图不许改写 model.messages")
    }

    private func source(_ relative: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Agent
            .deletingLastPathComponent()   // Features
            .deletingLastPathComponent()   // uTermTests
            .deletingLastPathComponent()   // repo
    }
}
