import AgentKit
import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// Agent 消息流的契约闸门。原来钉的是渲染窗口（`AgentMessageWindow`：只挂最近 200 条）的「只裁渲染，不裁数据」；
/// 2026-12 起 Mac 两个 Agent 界面与 iOS 的 Agent 都整段画成一个 Metal 文档，聊天共用的 `ChatTailWindow` 一打开只交
/// 最近一页（400 条），往上翻再往前接。这里钉：`model.messages` 一条不裁、文档能一页页接到第一条，以及一组交互契约。
final class AgentMessageWindowTests: XCTestCase {

    // MARK: - 不裁数据

    /// `AssistantModel.messages` 仍是全量（持久化、模型上下文靠它）；文档先只有最近一页，往前接到头就是第一条到最后一条。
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
        let feed = AgentChatFeed(model: model)
        feed.showsSpeaker = false
        var items = feed.items
        XCTAssertEqual(items.count, ChatTailWindow.pageSize, "一打开只交最近一页")
        XCTAssertEqual(items.first?.kind, .userText("message \(1000 - ChatTailWindow.pageSize)"))
        XCTAssertEqual(items.last?.kind, .assistantText("message 999"))
        XCTAssertFalse(feed.reachedStart)
        while !feed.reachedStart { await feed.loadEarlier() }
        items = feed.items
        XCTAssertEqual(items.count, 1000, "往前接到头：全部消息")
        XCTAssertEqual(items.first?.kind, .userText("message 0"))
        XCTAssertEqual(items.last?.kind, .assistantText("message 999"))
        XCTAssertEqual(model.messages.count, 1000)
    }
}
