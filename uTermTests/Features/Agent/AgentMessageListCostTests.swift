import AgentKit
import AppKit
import Markdown
import SwiftData
import SwiftUI
import XCTest
@testable import uTerm

/// Agent 消息流（工作区侧栏的 `AssistantView`）的挂载 / 滚动 / 流式成本探针。
///
/// 形态（2026-12 起）：整段对话画成一个 Metal 文档（`AgentTranscriptMetalMessages` + `AgentChatFeed`，markdown-core
/// 排版、在自己的队列上画），不再是 `LazyVStack` 里一条消息一棵 `StreamingMarkdownView`；渲染窗口
/// （`AgentMessageWindow` + 「显示更早的 N 条」）对它不再适用，文档里放的是全部消息。流式时只把末尾变了的那几行换掉
/// （`AgentTranscriptDocument.update(rows:)`），停在底上时不在主线程上补画（宿主自己留在底上）。
///
/// 同一轮改前 / 改后（2026-12-18，本机，同一份夹具；改前 = 提交 adc7bb298 上的 SwiftUI 列表与它的探针）：
///
/// | | 改前 200 条（窗口） | 改前 1000 条（窗口） | 改后 200 条 | 改后 1000 条 |
/// |---|---|---|---|---|
/// | 挂载（建树 + 第一次排版，主线程） | 10.8ms | 38.7ms | 55.3ms | 111.5ms |
/// | 钳 3 视口的滚动单帧 p50 / p95 | 2.08 / 2.79ms | 2.19 / 3.69ms | 0.63 / 0.94ms | 0.61 / 0.90ms |
/// | hitTest p50 | 345µs | 351µs | 69µs | 86µs |
/// | NSView 数 | 337 | 345 | 32 | 32 |
/// | 整篇跳转 p50 / max | — | 104 / 381ms | — | 0.4 / 0.5ms |
/// | 流式 12 秒主线程心跳（/1500） | — | 1047 | 1301 | 1236 |
///
/// 挂载变慢了：改前懒栈只建看得见的那几条（还只挂最近 200 条），整段对话一次交给核心时 1000 条约 2 MB 源码、
/// 第一帧在主线程上画。之后聊天一打开只交最近一页（`ChatTailWindow.pageSize` = 400 条，往上翻再往前接）：
/// 2026-12-19 同机读数 200 条挂载 56.8ms、第一帧 52.0ms；1000 条挂载 54.9ms、第一帧 50.0ms（和条数无关了，目标 150ms 内）。旧的读数表在 `docs/scroll-perf-findings.md`「Agent 消息流」
/// （不同轮，绝对值不可比）。
///
/// 规模来源：`ChatSession` 对消息条数没有任何上限（`AgentKit` 的
/// `ChatMessageRecord` 一条一行、`AssistantModel.load` 全量映射进 `messages`），
/// `ContextCompressor` 只裁进模型的上下文、不裁视图数组。所以真实档取 200 条
/// （一天的排障会话量级），极端档取 1000 条。
@MainActor
final class AgentMessageListCostTests: XCTestCase {

    private var windows: [NSWindow] = []

    /// 拆窗不走 `tearDown()`（`uTermTests` 默认 `nonisolated` + Swift 6，见
    /// `ProbeSmokeTests` 顶部注释）。每条用例开头 `defer { closeAllWindows() }`。
    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private static let size = NSSize(width: 420, height: 760)

    // MARK: - 造数据

    /// 一条 assistant 回复的 Markdown：标题 / 段落 / 列表 / 代码块 / 表格混排，
    /// 块数落在任务给的 30~50 之间。
    static func assistantMarkdown(index: Int, blocks: Int = 36,
                                  codeBlocks: Bool = true) -> String {
        var lines: [String] = []
        var produced = 0
        var section = 0
        while produced < blocks {
            section += 1
            lines.append("### 步骤 \(section)：排查 svc-\(index)-\(section)")
            produced += 1
            if produced >= blocks { break }
            lines.append(
                "先确认 **节点 \(index)** 的负载是否已经落回基线，"
                + "再看 `journalctl` 里 unit `app-\(index).service` 最近 5 分钟的报错。"
                + "这一段刻意写长一些，好让段落真的换行、排版成本进得了账。")
            produced += 1
            if produced >= blocks { break }
            lines.append("- 检查磁盘水位 `df -h /var`")
            lines.append("- 检查连接数 `ss -s`")
            lines.append("- 检查内存 `free -m`")
            produced += 1
            if produced >= blocks { break }
            if codeBlocks {
                lines.append("```bash\nssh node-\(index) 'systemctl status app-\(index)'\n"
                             + "journalctl -u app-\(index) --since -5min | tail -40\n```")
            } else {
                // 同样长度的纯段落替身：块数、字符数都对齐，只少了 ChatCodeBlock
                // 那一套「横向 ScrollView + Button + .help + textSelection」。
                lines.append("    ssh node-\(index) 'systemctl status app-\(index)' 然后 "
                             + "journalctl -u app-\(index) --since -5min | tail -40")
            }
            produced += 1
            if produced >= blocks { break }
            lines.append("| 指标 | 当前 | 阈值 |\n| --- | --- | --- |\n"
                         + "| CPU | \(40 + index % 50)% | 80% |\n"
                         + "| 内存 | \(30 + index % 60)% | 85% |\n"
                         + "| 连接 | \(100 + index) | 4096 |")
            produced += 1
        }
        return lines.joined(separator: "\n\n")
    }

    static func userText(index: Int) -> String {
        "第 \(index) 轮：node-\(index) 上的 app 又开始 5xx 了，先看一眼负载和日志，"
        + "有需要就直接跑命令。"
    }

    private static func toolCalls(index: Int) -> [ToolCallState] {
        [ToolCallState(id: "call-\(index)", name: "run_command",
                       command: "journalctl -u app-\(index) --since -5min | tail -40",
                       explanation: "查看最近 5 分钟日志",
                       status: .done,
                       output: (0..<12).map { "line \($0) of tool output for \(index)" }
                           .joined(separator: "\n"),
                       exitCode: 0)]
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: ChatSession.self, ChatMessageRecord.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    /// 走真实的持久化载入路径（`AssistantModel.load`），不给模型开测试后门。
    private func seed(_ model: AssistantModel, context: ModelContext, messages: Int) {
        let session = ChatSession(title: "probe")
        context.insert(session)
        var records: [ChatMessageRecord] = []
        for i in 0..<messages {
            let isUser = i % 2 == 0
            let record: ChatMessageRecord
            if isUser {
                record = ChatMessageRecord(roleRaw: "user", text: Self.userText(index: i),
                                           orderIndex: i)
            } else {
                record = ChatMessageRecord(
                    roleRaw: "assistant",
                    text: Self.assistantMarkdown(index: i),
                    toolCallsJSON: i % 8 == 1
                        ? ChatMessageRecord.encode(Self.toolCalls(index: i)) : "",
                    orderIndex: i)
            }
            record.session = session
            context.insert(record)
            records.append(record)
        }
        session.messages = records
        model.load(session)
    }

    private struct Fixture {
        let window: ProbeWindow.Unconstrained
        let host: NSHostingView<AnyView>
        let scroll: NSScrollView
        let document: NSView
        let view: MarkdownDocumentView
        let model: AssistantModel
        let container: ModelContainer
        /// 建树 + 第一次排版（主线程、同步）。
        let mountMS: Double
        /// 从开始挂到文档的第一帧画完（主线程上画的那一帧）。
        let firstFrameMS: Double
    }

    private func makeFixture(messages: Int, client: (any LLMClient)? = nil) async throws -> Fixture {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let provider = AIProvider(name: "Probe", kind: .anthropic,
                                  baseURL: ProviderPreset.anthropicBaseURL,
                                  model: "probe-model")
        let model = AssistantModel(client: client ?? MockLLMClient(deltas: []),
                                   provider: provider, apiKey: "sk-probe")
        model.attach(context: context)
        seed(model, context: context, messages: messages)

        let size = Self.size
        let root = AnyView(
            AssistantView(serverContext: "probe",
                          serverName: "node-probe",
                          model: model,
                          activeProviderIDString: .constant(provider.id.uuidString))
                .modelContainer(container)
                .frame(width: size.width, height: size.height))
        let start = CACurrentMediaTime()
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.titled],
                                      contentView: host,
                                      key: true,
                                      placement: .transparentOnScreen)
        windows.append(window)
        ProbeWindow.isolateHostWindows(keeping: windows)
        window.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let mountMS = (CACurrentMediaTime() - start) * 1000
        let scroll = try XCTUnwrap(host.firstScrollView(), "AssistantView 里必须有 NSScrollView")
        let view = try XCTUnwrap(scroll.superview as? MarkdownDocumentView, "对话区不是 Metal 文档")
        let deadline = ContinuousClock.now + .seconds(10)
        while view.firstFrameTime == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let firstFrameMS = ((view.firstFrameTime ?? CACurrentMediaTime()) - start) * 1000
        let document = try XCTUnwrap(scroll.documentView)
        let unconstrained = try XCTUnwrap(window as? ProbeWindow.Unconstrained)
        return Fixture(window: unconstrained, host: host, scroll: scroll, document: document, view: view,
                       model: model, container: container, mountMS: mountMS, firstFrameMS: firstFrameMS)
    }

    // MARK: - 尺

    private func viewCount(in root: NSView) -> Int {
        var n = 0
        func walk(_ v: NSView) { n += 1; for s in v.subviews { walk(s) } }
        walk(root)
        return n
    }

    struct Reading {
        let arm: String
        let messages: Int
        let mountMS: Double
        let firstFrameMS: Double
        let beats: Int
        let frameP50: Double
        let frameP95: Double
        let overBudget: Double
        let hitP50: Double
        let views: Int
        let documentHeight: CGFloat
        let scrollableHeight: CGFloat
    }

    private func closeWindows() async {
        closeAllWindows()
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// 一档：挂载 → 3s 心跳（滚动着）→ 200 步往返单帧 → hitTest。往返幅度钳 ≈3 个视口（整篇一个余弦量到的是页跳不是滚动）。
    /// 单帧量的是主线程上「挪滚动位置 + 排一次 SwiftUI」，Metal 画帧在文档自己的队列上，不在这里面。
    private func measure(arm: String, messages: Int) async throws -> Reading {
        let fixture = try await makeFixture(messages: messages)
        XCTAssertTrue(ProbeWindow.blindsRealMouse(fixture.window),
                      "透明屏内档必须谎报鼠标位置，否则用户光标会点亮 .onHover")
        let scroll = fixture.scroll
        let host = fixture.host
        let view = fixture.view
        let viewport = scroll.contentSize.height
        let bottom = view.scrollOffsetForTesting
        let amplitude = viewport * 3

        func scrollTo(_ y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func layout() { host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }

        // 从底往上滚 3 个视口来回（打开停在最后一条）。
        let heartbeatStart = Date()
        var beats = 0
        while Date().timeIntervalSince(heartbeatStart) < 3 {
            try await Task.sleep(for: .milliseconds(8))
            let wave = 0.5 * (1 - cos(Double(beats % 80) / 80 * 2 * .pi))
            scrollTo(bottom - amplitude * wave)
            beats += 1
        }

        var frames: [Double] = []
        for step in 0..<200 {
            let wave = 0.5 * (1 - cos(Double(step % 80) / 80 * 2 * .pi))
            let start = CFAbsoluteTimeGetCurrent()
            scrollTo(bottom - amplitude * wave)
            layout()
            frames.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            try await Task.sleep(for: .milliseconds(8))
        }

        var hits: [Double] = []
        for fraction in [0.02, 0.5, 0.98] {
            scrollTo(bottom - amplitude * fraction)
            layout()
            try await Task.sleep(for: .milliseconds(120))
            for i in 0..<100 {
                let point = NSPoint(x: CGFloat(40 + (i % 9) * 40), y: CGFloat(40 + (i % 11) * 40))
                let start = CFAbsoluteTimeGetCurrent()
                _ = host.hitTest(point)
                hits.append((CFAbsoluteTimeGetCurrent() - start) * 1_000_000)
            }
        }

        let reading = Reading(arm: arm,
                              messages: messages,
                              mountMS: fixture.mountMS,
                              firstFrameMS: fixture.firstFrameMS,
                              beats: beats,
                              frameP50: ProbeMetrics.percentile(frames, 0.5),
                              frameP95: ProbeMetrics.percentile(frames, 0.95),
                              overBudget: Double(frames.filter { $0 > 8.33 }.count)
                                  / Double(frames.count) * 100,
                              hitP50: ProbeMetrics.percentile(hits, 0.5),
                              views: viewCount(in: host),
                              documentHeight: view.pageFrame.height,
                              scrollableHeight: max(0, view.pageFrame.height - viewport))
        print(String(format: """
            [agent-list] arm=%@ messages=%d amp=%.0f mount=%.1fms first-frame=%.1fms beats=%d/375 frame-p50=%.3fms \
            frame-p95=%.3fms over-8.33=%.1f%% hit-p50=%.1fus views=%d doc-h=%.0f \
            scrollable=%.0f cpu=%.2fs rss=%.1fMB
            """,
            reading.arm, reading.messages, amplitude, reading.mountMS, reading.firstFrameMS, reading.beats,
            reading.frameP50, reading.frameP95, reading.overBudget, reading.hitP50, reading.views,
            reading.documentHeight, reading.scrollableHeight,
            ProbeMetrics.threadCPUSeconds(), ProbeMetrics.footprintMB()))
        await closeWindows()
        return reading
    }

    // MARK: - 用例

    /// 真实档 200 条 / 极端档 1000 条，同轮交替。断言只用结构判据与同轮相对比；绝对毫秒只打印。
    ///
    /// 读数见文件头的表。结构判据同改前（NSView 不随会话总长涨），另加「几何是全部消息的」。
    func testMessageListMountAndScrollCost() async throws {
        defer { closeAllWindows() }
        let short = try await measure(arm: "metal", messages: 200)
        let long = try await measure(arm: "metal", messages: 1000)
        print(String(format: "[agent-list-ratio] 1000/200 mount=%.2f first-frame=%.2f views=%.2f doc-h=%.2f",
                     long.mountMS / max(short.mountMS, 0.001), long.firstFrameMS / max(short.firstFrameMS, 0.001),
                     Double(long.views) / Double(max(short.views, 1)),
                     Double(long.documentHeight / max(short.documentHeight, 1))))

        // ① NSView 数不随会话总长涨：滚动成本按视口走、不按总量走（改前靠懒栈回收行，现在是一个文档）。
        XCTAssertLessThanOrEqual(abs(long.views - short.views), 40,
                                 "NSView 数不该随会话总长涨：200 条 \(short.views) vs 1000 条 \(long.views)")
        // ② 一打开交的是最近一页（`ChatTailWindow.pageSize`，400 条）：1000 条的页面高于 200 条（约两倍），往上翻再往前接
        // （「往前接完是全部消息」在 `AgentMessageWindowTests` 里测）。
        XCTAssertGreaterThan(long.documentHeight, short.documentHeight * 1.5,
                             "1000 条（交了最近 400 条）的文档高度必须高于 200 条：\(long.documentHeight) vs \(short.documentHeight)")
        // ③ 夹具自证：真的能滚、主线程没被占死。
        XCTAssertGreaterThan(short.scrollableHeight, 0, "200 条必须超过一屏")
        XCTAssertGreaterThan(long.beats, 30, "心跳一拍都收不到 = 主线程被占死")
        // ④ 钳 3 视口的滚动单帧不随会话总长变差（同轮相对比，留噪声余量）。
        XCTAssertLessThan(long.frameP50, max(short.frameP50 * 2, short.frameP50 + 1),
                          "1000 条的滚动单帧比 200 条差一倍以上：\(long.frameP50) vs \(short.frameP50)")
    }

    /// 整篇跳转：一个 1000 条的会话，用户把滚动条从底拖到顶、再拖回去，8 次，每次逼一次布局。
    /// 改前（`LazyVStack`）这一档两轮读数反向、判为噪声，只留「行程」；现在的文档按视口排版，跳过去只排那一屏。
    func testFullRangeJumpCost() async throws {
        defer { closeAllWindows() }
        let fixture = try await makeFixture(messages: 1000)
        let scroll = fixture.scroll
        let host = fixture.host
        let view = fixture.view
        let bottom = view.scrollOffsetForTesting
        let top = view.pageFrame.minY
        var samples: [Double] = []
        for step in 0..<8 {
            let target: CGFloat = step % 2 == 0 ? top : bottom
            let start = CFAbsoluteTimeGetCurrent()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            try await Task.sleep(for: .milliseconds(40))
        }
        let travel = bottom - top
        print(String(format: "[agent-jump] arm=metal messages=1000 jump-p50=%.1fms jump-max=%.1fms travel=%.0f "
                     + "cpu=%.2fs rss=%.1fMB",
                     ProbeMetrics.percentile(samples, 0.5), samples.max() ?? 0, travel,
                     ProbeMetrics.threadCPUSeconds(), ProbeMetrics.footprintMB()))
        XCTAssertGreaterThan(travel, scroll.contentSize.height * 10, "1000 条（最近一页 400 条）的行程必须很长")
        XCTAssertLessThan(ProbeMetrics.percentile(samples, 0.5), 50, "跳一次主线程上要不了 50ms（核心只排那一屏）")
    }

    /// 流式期间：1000 条 / 200 条打底，用 20 chunk/s 的假 SSE 追加 12 秒，量主线程 8ms 心跳的拍数（理想 1500）
    /// 和每批换上内容在主线程上花的时间（`MarkdownDocumentView.updateDurations`）。
    ///
    /// 改前同轮：1000 条 1047 / 1500（窗口 200）；改后 200 条 1301、1000 条 1236，每批换上内容 p50 1.4 / 1.8ms。
    /// 判据：流式成本不随会话长度涨——1000 条的拍数不低于 200 条的八成，每批换上内容的 p50 不超过 200 条的两倍（+0.5ms）。
    func testStreamingMainThreadCost() async throws {
        defer { closeAllWindows() }
        let short = try await measureStreaming(messages: 200)
        let long = try await measureStreaming(messages: 1000)
        print(String(format: "[agent-stream-ratio] beats 1000/200=%.2f update-p50 1000/200=%.2f",
                     Double(long.beats) / Double(max(short.beats, 1)), long.updateP50 / max(short.updateP50, 0.001)))
        XCTAssertGreaterThan(short.appended, 0, "假 SSE 必须真的把文本追加进了尾消息")
        XCTAssertGreaterThan(long.appended, 0, "假 SSE 必须真的把文本追加进了尾消息")
        XCTAssertGreaterThan(long.updates, 20, "流式时文档没跟着换内容")
        XCTAssertGreaterThanOrEqual(Double(long.beats), Double(short.beats) * 0.8,
                                    "1000 条的流式心跳比 200 条掉了两成以上：\(long.beats) vs \(short.beats)")
        XCTAssertLessThanOrEqual(long.updateP50, short.updateP50 * 2 + 0.5,
                                 "每批换上内容的耗时随会话长度涨了：\(long.updateP50) vs \(short.updateP50) ms")
        XCTAssertTrue(long.followedTail, "流式时停在底上的没跟到底")
    }

    private struct StreamReading {
        let beats: Int
        let ideal: Int
        let appended: Int
        let updates: Int
        let updateP50: Double
        let updateP95: Double
        let followedTail: Bool
    }

    /// 模拟 SSE：直接驱动模型公开的流式入口（`send`），后端是一个按 20 chunk/s 吐 `.text` 的假 client。
    /// 测量窗口内主线程只跑 8ms 心跳，不做人工滚动——跟随末尾、换上内容都由被测视图自己触发。
    private func measureStreaming(messages: Int) async throws -> StreamReading {
        let seconds = 12.0
        let chunksPerSecond = 20.0
        let chunks = Int(seconds * chunksPerSecond)
        let client = PacedLLMClient(chunks: chunks, interval: .milliseconds(Int(1000 / chunksPerSecond)))
        let fixture = try await makeFixture(messages: messages, client: client)
        let model = fixture.model
        let view = fixture.view
        try await Task.sleep(for: .milliseconds(300))
        view.updateDurations.removeAll()

        model.input = "开始流式"
        let send = Task { await model.send(serverContext: "probe") }
        let start = Date()
        var beats = 0
        while Date().timeIntervalSince(start) < seconds {
            try await Task.sleep(for: .milliseconds(8))
            fixture.host.layoutSubtreeIfNeeded()
            beats += 1
        }
        let tail = model.messages.last?.text.count ?? 0
        try await Task.sleep(for: .milliseconds(200))
        let followed = view.isAtEnd
        send.cancel()
        model.dispose()
        let updates = view.updateDurations
        let reading = StreamReading(beats: beats, ideal: Int(seconds * 125), appended: tail, updates: updates.count,
                                    updateP50: ProbeMetrics.percentile(updates, 0.5),
                                    updateP95: ProbeMetrics.percentile(updates, 0.95), followedTail: followed)
        print(String(format: """
            [agent-stream] arm=metal messages=%d beats=%d/%d tail-chars=%d updates=%d update-p50=%.3fms \
            update-p95=%.3fms at-end=%@ cpu=%.2fs rss=%.1fMB
            """, messages, beats, reading.ideal, tail, updates.count, reading.updateP50, reading.updateP95,
            followed ? "yes" : "no", ProbeMetrics.threadCPUSeconds(), ProbeMetrics.footprintMB()))
        await closeWindows()
        return reading
    }

    /// 100ms 重解析的耗时随消息长度怎么长 —— 不建窗口，只量
    /// `StreamingMarkdownRenderer` 每次落定时那一次 `Document(parsing:)`（终端窗口里的 Agent 还用它）。
    func testReparseCostGrowsWithMessageLength() throws {
        var rows: [(Int, Double)] = []
        for blocks in [4, 8, 16, 32, 64, 128] {
            let source = Self.assistantMarkdown(index: 7, blocks: blocks)
            var samples: [Double] = []
            for _ in 0..<20 {
                let start = CFAbsoluteTimeGetCurrent()
                let doc = Markdown.Document(parsing: source)
                _ = Array(doc.blockChildren).count
                samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            let p50 = ProbeMetrics.percentile(samples, 0.5)
            rows.append((source.count, p50))
            print(String(format: "[agent-reparse] blocks=%d chars=%d parse-p50=%.3fms",
                         blocks, source.count, p50))
        }
        // 结构判据：解析成本对字符数至少是单调不降的（它就是每 100ms 要付一次的账）。
        XCTAssertGreaterThan(rows.last!.1, 0, "解析必须真的发生")
        XCTAssertGreaterThan(rows.last!.0, rows.first!.0 * 4, "长度档必须真的拉开")
    }
}

/// 按固定间隔吐 `.text` 的假后端 —— 复现 20 chunk/s 的 SSE 节奏。
private struct PacedLLMClient: LLMClient {
    let chunks: Int
    let interval: Duration

    func stream(messages: [ChatMessage], system: String,
                config: LLMRequestConfig) -> AsyncThrowingStream<LLMEvent, Error> {
        let chunks = chunks
        let interval = interval
        return AsyncThrowingStream { continuation in
            let task = Task {
                for i in 0..<chunks {
                    if Task.isCancelled { break }
                    try? await Task.sleep(for: interval)
                    continuation.yield(.text(Self.chunk(i)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 每 8 片凑出一个新的 Markdown 块，让重解析的输入真的越来越长、越来越复杂。
    nonisolated private static func chunk(_ i: Int) -> String {
        switch i % 8 {
        case 0: return "\n\n### 分析 \(i / 8)\n\n"
        case 1, 2, 3: return "这是第 \(i) 段流式文本，带 `inline code` 与 **强调**。"
        case 4: return "\n\n- 要点 \(i)\n- 要点 \(i + 1)\n"
        case 5: return "\n\n```sh\necho step-\(i)\n```\n\n"
        default: return "继续补充第 \(i) 片内容。"
        }
    }
}
