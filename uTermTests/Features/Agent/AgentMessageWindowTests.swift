import AgentKit
import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 渲染窗口（`AgentMessageWindow`）的契约闸门。
///
/// 这一组钉的是「**只裁渲染，不裁数据**」以及一组被优化碰过的交互契约：
/// 文本可选中 / 可复制、工具卡的按钮还在、贴底跟随仍走 `AgentScrollPolicy`。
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

    /// 被优化碰过的三处交互必须都还在：Markdown 文本可选中、工具卡的
    /// 运行 / 跳过 / 复制命令仍是 `Button`、代码块的复制也仍是 `Button`
    /// （换成 `onTapGesture` 的那一轮读数是反的，见 docs/scroll-perf-findings.md）。
    func testInteractionContractsSurvivedTheOptimisation() throws {
        let assistant = try source("uTerm/Features/Agent/Views/AssistantView.swift")
        let terminalAgent = try source("uTerm/Features/Terminal/Views/TerminalAgentView.swift")
        let codeBlock = try source("uTerm/Features/Preview/Views/Markdown/ChatCodeBlock.swift")

        XCTAssertTrue(assistant.contains("StreamingMarkdownView(text: message.text, "
                                         + "isStreaming: isStreamingTail)\n"
                                         + "                                .textSelection(.enabled)"),
                      "助手消息的 Markdown 必须仍可选中")
        XCTAssertTrue(assistant.contains("Button(action: onRun)"), "工具卡的「运行」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: onSkip)"), "工具卡的「跳过」必须仍是按钮")
        XCTAssertTrue(assistant.contains("Button(action: copyCommand)"),
                      "工具卡的「复制命令」必须仍是按钮")
        XCTAssertTrue(codeBlock.contains("Button(action: copy)"),
                      "代码块的「复制」必须仍是按钮：换成 onTapGesture 的那一轮 "
                      + "hitTest 473 → 664µs、NSView 803 → 817，读数是反的")
        XCTAssertTrue(codeBlock.contains(".textSelection(.enabled)"), "代码正文必须仍可选中")

        // 贴底跟随仍走共享策略；合并走共享的 `TailScrollCoalescer`（默认窗口即
        // `AgentScrollPolicy.coalescingDelay`，没有另传延迟）。
        for file in [assistant, terminalAgent] {
            XCTAssertTrue(file.contains("AgentScrollPolicy.isNearBottom"))
            XCTAssertTrue(file.contains("TailScrollCoalescer()"))
        }
        // 两个 Agent 面板都挂了渲染窗口，且窗口只切视图不切 model。
        for file in [assistant, terminalAgent] {
            XCTAssertTrue(file.contains("AgentMessageWindow.startIndex"))
            XCTAssertTrue(file.contains("earlierMessagesButton"))
            XCTAssertFalse(file.contains("model.messages = "),
                           "视图不许改写 model.messages")
        }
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
