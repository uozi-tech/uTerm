import AgentKit
import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// Agent 消息流的契约闸门。原来钉的是渲染窗口（`AgentMessageWindow`：只挂最近 200 条）的「只裁渲染，不裁数据」；
/// 2026-12 起 Mac 两个 Agent 界面与 iOS 的 Agent 都整段画成一个 Metal 文档，渲染窗口删掉了（它的窗口算术用例一起删），
/// 这里改钉同等的约束：文档里是全部消息、`model.messages` 一条不裁，以及一组被优化碰过的交互契约。
final class AgentMessageWindowTests: XCTestCase {

    // MARK: - 不裁数据

    /// 对话文档放的是全部消息：`AssistantModel.messages` 仍是全量（持久化、模型上下文靠它），文档的条目从第一条到最后一条都在。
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
                       "视图不许动 model.messages —— 会话数据、持久化与模型上下文都靠它")
        let items = AgentChatFeed(model: model).items
        XCTAssertEqual(items.count, 1000, "文档里要有全部消息")
        XCTAssertEqual(items.first?.kind, .userText("message 0"))
        XCTAssertEqual(items.last?.kind, .assistantText("message 999"))
    }

    // MARK: - 交互契约（源码闸门）

    /// 被优化碰过的几处交互必须都还在。
    ///
    /// Mac 的两个 Agent 界面（工作区侧栏 `AssistantView`、终端窗口 `TerminalAgentView`）2026-12 起整段对话画成一个
    /// Metal 文档（`AgentTranscriptMetalMessages` + `AgentChatFeed`）：上面那组窗口算术、「显示更早」对它们不再适用——
    /// 文档里放的是全部消息，成本跟着视口与末尾那一条走（`AgentMessageListCostTests`），用不着只挂最近 200 条。
    /// 换成等价的约束：待确认的命令卡仍是真按钮（侧栏是原来的卡片，终端是 `UDToolCall`，都在嵌入槽里）；字能选能拷贝、
    /// 代码块的拷贝按钮由文档宿主给（行为在 `AssistantChatDocumentTests` 里测）；视图不改写 `model.messages`。
    func testInteractionContractsSurvivedTheOptimisation() throws {
        let assistant = try source("uTerm/Features/Agent/Views/AssistantView.swift")
        let terminalAgent = try source("uTerm/Features/Terminal/Views/TerminalAgentView.swift")

        for file in [assistant, terminalAgent] {
            XCTAssertTrue(file.contains("AgentTranscriptMetalMessages(transcript: feed"),
                          "对话整段一个 Metal 文档（几条消息的字能一起选）")
            XCTAssertFalse(file.contains("AgentMessageWindow"), "不再只挂最近几条：文档里是全部消息")
            XCTAssertFalse(file.contains("model.messages = "), "视图不许改写 model.messages")
        }
        XCTAssertTrue(assistant.contains("Button(action: onRun)"), "工具卡的「运行」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: onSkip)"), "工具卡的「跳过」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: copyCommand)"),
                      "工具卡的「复制命令」必须仍是按钮")
        XCTAssertTrue(terminalAgent.contains("UDToolCall("), "终端 Agent 的命令卡仍是 UDToolCall（运行 / 跳过是它的按钮）")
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
