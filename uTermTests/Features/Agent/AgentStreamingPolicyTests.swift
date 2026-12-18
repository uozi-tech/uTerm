import AgentKit
import XCTest
@testable import uTerm

@MainActor
final class AgentStreamingPolicyTests: XCTestCase {
    func testStreamingBufferPublishesTailWithoutAnotherEvent() async {
        let tailPublished = expectation(description: "buffered tail published by timer")
        var publications: [String] = []
        let buffer = StreamingTextBuffer(publishInterval: .milliseconds(20)) { text in
            publications.append(text)
            if publications.count == 2 { tailPublished.fulfill() }
        }

        buffer.append("A")
        buffer.append("B")
        buffer.append("C")

        XCTAssertEqual(publications, ["A"])
        await fulfillment(of: [tailPublished], timeout: 1)
        XCTAssertEqual(publications, ["A", "BC"])
    }

    func testStreamingBufferManualFlushCancelsScheduledPublication() async throws {
        var publications: [String] = []
        let buffer = StreamingTextBuffer(publishInterval: .milliseconds(40)) {
            publications.append($0)
        }

        buffer.append("first")
        buffer.append(" tail")
        buffer.flush()
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(publications, ["first", " tail"])
    }

    func testCancelledStreamingBufferDiscardsScheduledTail() async throws {
        var publications: [String] = []
        let buffer = StreamingTextBuffer(publishInterval: .milliseconds(20)) {
            publications.append($0)
        }
        buffer.append("first")
        buffer.append("obsolete tail")
        buffer.cancel()
        try await Task.sleep(for: .milliseconds(60))
        buffer.flush()
        XCTAssertEqual(publications, ["first"])
    }

    func testMarkdownRendererUsesLatestSourceAtThrottleDeadline() async throws {
        let renderer = StreamingMarkdownRenderer(reparseDelay: .milliseconds(20))
        renderer.renderImmediately("A")

        renderer.update("AB", isStreaming: true)
        renderer.update("ABC", isStreaming: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(renderer.renderedSource, "ABC")
    }

    /// iOS 打开的两个选项：按长度放大的节流间隔（8KB 一档、最多 5 倍），落定后走缓存。
    func testMarkdownRendererScaledDelayAndSettledCache() async throws {
        let base = Duration.milliseconds(100)
        XCTAssertEqual(StreamingMarkdownRenderer.scaledDelay(base: base, bytes: 0), .milliseconds(100))
        XCTAssertEqual(StreamingMarkdownRenderer.scaledDelay(base: base, bytes: 8_192), .milliseconds(200))
        XCTAssertEqual(StreamingMarkdownRenderer.scaledDelay(base: base, bytes: 1_000_000), .milliseconds(500))

        let cache = MarkdownDocumentCache(capacity: 2)
        let renderer = StreamingMarkdownRenderer(reparseDelay: .milliseconds(20),
                                                 scalesDelayWithLength: true, settledCache: cache)
        renderer.renderImmediately("A", isStreaming: true)
        renderer.update("AB", isStreaming: true)
        renderer.update("ABC", isStreaming: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(renderer.renderedSource, "ABC", "节流窗口到点解析的是最新文本")

        renderer.update("**done**", isStreaming: false)
        XCTAssertEqual(renderer.renderedSource, "**done**")
        XCTAssertEqual(renderer.document.format(), cache.document(for: "**done**").format())
    }

    // MARK: - 贴底滚动合并器

    func testTailScrollCoalescerFiresOncePerWindow() async throws {
        let coalescer = TailScrollCoalescer(delay: 0.02)
        var fired = 0
        coalescer.schedule { fired += 1 }
        coalescer.schedule { fired += 100 }   // 窗口里已有一次：合并掉
        XCTAssertTrue(coalescer.isPending)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(fired, 1)
        XCTAssertFalse(coalescer.isPending)
        coalescer.schedule { fired += 1 }     // 窗口过了，下一次照常排
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(fired, 2)
    }

    func testTailScrollCoalescerRestartDebouncesAndCancelDrops() async throws {
        let coalescer = TailScrollCoalescer(delay: 0.03)
        var log: [String] = []
        coalescer.restart { log.append("first") }
        coalescer.restart { log.append("second") }   // 重新计时，只留最后一次
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(log, ["second"])
        coalescer.schedule { log.append("dropped") }
        coalescer.cancel()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(log, ["second"])
    }

    /// 到点了、但主线程正忙还没轮到它时被 `restart` / `cancel`：那一次也不能再执行（DispatchWorkItem.cancel 的语义，
    /// 换成 Task 之后靠睡醒后再查一次 `isCancelled`）。
    func testTailScrollCoalescerCancelAfterDeadlineButBeforeRunDrops() async throws {
        let coalescer = TailScrollCoalescer(delay: 0.01)
        var log: [String] = []
        coalescer.restart { log.append("first") }
        for _ in 0..<3 { await Task.yield() }        // 让它先开始计时
        usleep(60_000)                               // 再占着主线程过了截止时间
        coalescer.restart { log.append("second") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(log, ["second"])

        coalescer.schedule { log.append("dropped") }
        for _ in 0..<3 { await Task.yield() }
        usleep(60_000)
        coalescer.cancel()
        XCTAssertFalse(coalescer.isPending)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(log, ["second"])
    }

    func testNearBottomPolicyAllowsShortContentAndToleranceBand() {
        XCTAssertTrue(AgentScrollPolicy.isNearBottom(
            visibleMaxY: 400, contentHeight: 300))
        XCTAssertTrue(AgentScrollPolicy.isNearBottom(
            visibleMaxY: 910, contentHeight: 1_000))
        XCTAssertFalse(AgentScrollPolicy.isNearBottom(
            visibleMaxY: 800, contentHeight: 1_000))
    }

    func testNearBottomPolicyRejectsInvalidGeometry() {
        XCTAssertFalse(AgentScrollPolicy.isNearBottom(
            visibleMaxY: .nan, contentHeight: 1_000))
        XCTAssertFalse(AgentScrollPolicy.isNearBottom(
            visibleMaxY: 1_000, contentHeight: .infinity))
    }

    private typealias Tail = AgentScrollPolicy.TailGeometry

    func testTailGeometryMeasuresContentBeyondViewport() {
        let pinned = Tail(contentHeight: 1_000, containerHeight: 600, visibleMaxY: 1_000)
        XCTAssertEqual(pinned.scrollableHeight, 400)
        XCTAssertTrue(pinned.isNearBottom)
        let short = Tail(contentHeight: 300, containerHeight: 600, visibleMaxY: 600)
        XCTAssertEqual(short.scrollableHeight, 0)
        XCTAssertEqual(Tail(contentHeight: .nan, containerHeight: 600, visibleMaxY: 600).scrollableHeight, 0)
    }

    func testRepinWhenPinnedContentGrows() {
        // Markdown 重排把内容撑高 120pt：视口还停在旧底边。
        let before = Tail(contentHeight: 1_000, containerHeight: 600, visibleMaxY: 1_000)
        let after = Tail(contentHeight: 1_120, containerHeight: 600, visibleMaxY: 1_000)
        XCTAssertTrue(AgentScrollPolicy.needsRepin(from: before, to: after))
    }

    func testRepinWhenQueueStripShrinksViewport() {
        // 排队条带出现把视口挤矮 40pt：内容一点没变，底边照样被挤出去。
        let before = Tail(contentHeight: 1_000, containerHeight: 600, visibleMaxY: 1_000)
        let after = Tail(contentHeight: 1_000, containerHeight: 560, visibleMaxY: 960)
        XCTAssertTrue(AgentScrollPolicy.needsRepin(from: before, to: after))
    }

    func testNoRepinWhenViewportWasAwayFromBottom() {
        // 拖滚动条停在中段（没有手势相位，followsTail 仍是 true）：懒栈重估行高
        // 把内容撑高也不能拽回底部。
        let before = Tail(contentHeight: 3_000, containerHeight: 600, visibleMaxY: 1_400)
        let after = Tail(contentHeight: 3_400, containerHeight: 600, visibleMaxY: 1_400)
        XCTAssertFalse(AgentScrollPolicy.needsRepin(from: before, to: after))
    }

    func testNoRepinWhenScrollableHeightHoldsOrShrinks() {
        let pinned = Tail(contentHeight: 1_000, containerHeight: 600, visibleMaxY: 1_000)
        XCTAssertFalse(AgentScrollPolicy.needsRepin(
            from: pinned, to: Tail(contentHeight: 1_000.3, containerHeight: 600, visibleMaxY: 1_000)))
        XCTAssertFalse(AgentScrollPolicy.needsRepin(
            from: pinned, to: Tail(contentHeight: 900, containerHeight: 600, visibleMaxY: 900)))
    }

    /// 侧栏的对话（`AgentChatFeed`，整段一个 Metal 文档）：流式里还没有字的回答是「思考中」的槽；结算了的空消息
    /// （只带工具卡的）什么都不画，不画成「…」；有字的上面是说话人那一行加正文，没有闪烁的光标。
    /// 短对话靠上排（文档从页顶排起）在 `AssistantChatDocumentTests.testShortConversationStartsAtTheTop` 里测。
    @MainActor
    func testWorkspaceAssistantDoesNotRenderSettledEmptyMessageAsEllipsis() async throws {
        let provider = AIProvider(name: "Probe", kind: .anthropic, baseURL: ProviderPreset.anthropicBaseURL, model: "m")
        let client = MockLLMClient(deltas: [])
        let model = AssistantModel(client: client, provider: provider, apiKey: "sk-probe")
        let session = ChatSession(title: "probe")
        let calls = ChatMessageRecord.encode([ToolCallState(id: "c1", name: "run_command", command: "ls", status: .done,
                                                            output: "a", exitCode: 0)])
        session.messages = [
            ChatMessageRecord(roleRaw: "user", text: "问", orderIndex: 0),
            ChatMessageRecord(roleRaw: "assistant", text: "", toolCallsJSON: calls, orderIndex: 1),
            ChatMessageRecord(roleRaw: "assistant", text: "答", orderIndex: 2),
        ]
        model.load(session)
        let items = AgentChatFeed.items(of: model)
        XCTAssertEqual(items.map(\.kind).count, 3, "\(items.map(\.kind))")
        XCTAssertFalse(items.contains { if case .slot = $0.kind { return true } else { return false } },
                       "结算了的空消息不该有「思考中」")
        XCTAssertTrue(items.contains { $0.kind == .assistantText("答") })
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items) { _ in false }.rows,
                                               labels: AgentChatFeed(model: model).documentLabels())
        XCTAssertFalse(document.markdown.contains("…"), document.markdown)
        XCTAssertTrue(document.markdown.contains("](uterm-art:"), "回答上面有说话人那一行")
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
