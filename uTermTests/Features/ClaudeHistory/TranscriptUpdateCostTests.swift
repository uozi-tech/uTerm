import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 会话记录 / 聊天换内容的主线程成本（`AgentTranscriptMetalMessages` 的协调器）：末尾那一条在长（流式）、末尾接上新消息、
/// 往前接一页。每一样都在短、长两份记录上各量一遍：流式和接新消息花的时间应该跟着末尾走，不跟着整篇走。
///
/// 绝对毫秒只打印（Debug 是 `-Onone`，读数要用 `-O` 编的测试包看），断言只用同一轮的相对比。
@MainActor
final class TranscriptUpdateCostTests: XCTestCase {
    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    // MARK: - 造数据

    /// 一轮四条：你说的话、工具调用、回答（带代码块）、用量。
    static func turn(_ index: Int) -> [AgentTranscriptItem] {
        let call = AgentToolCall(toolUseID: "t\(index)", name: "Bash", summary: "make test-\(index)",
                                 result: AgentToolResult(toolUseID: "t\(index)",
                                                         content: AgentClippedText("ok \(index)\ndone", limit: 100),
                                                         isError: false, imageCount: 0))
        return [
            AgentTranscriptItem(id: "u\(index)", kind: .userText("第 \(index) 个问题：这里为什么慢？")),
            AgentTranscriptItem(id: "t\(index)", kind: .toolCall(call)),
            AgentTranscriptItem(id: "a\(index)", kind: .assistantText("""
                ## 第 \(index) 段

                先看 **热点** 在哪，再看 `config-\(index)` 的覆盖顺序。这一段写长一点，好让它真的折行、排版进得了账。

                - 第一项 \(index)
                - 第二项

                ```swift
                let value\(index) = compute(\(index)) // 说明
                ```
                """)),
        ]
    }

    static func items(turns: Range<Int>) -> [AgentTranscriptItem] { turns.flatMap(turn) }

    @MainActor @Observable
    fileprivate final class Feed: AgentTranscriptFeed {
        var items: [AgentTranscriptItem]
        var reachedStart = false
        var followsTail = true
        @ObservationIgnored var earlier: [AgentTranscriptItem] = []

        init(items: [AgentTranscriptItem]) { self.items = items }

        var reachedEnd: Bool { true }
        var isLoading: Bool { false }
        var isLoadingLater: Bool { false }
        var errorMessage: String? { nil }
        var laterErrorMessage: String? { nil }
        var hasNewBelow: Bool { false }
        func setFollowsTail(_ follows: Bool) { followsTail = follows }
        func loadEarlier() async {}
        func loadLater() async {}
        var highlightedItemID: String? { nil }
        var focusGeneration: Int { 0 }
        var subagentCount: Int { 0 }
        func subagentLink(for call: AgentToolCall) -> AgentSubagentLink? { nil }
    }

    private struct Fixture {
        let feed: Feed
        let host: NSHostingView<AnyView>
        let view: AgentTranscriptMetalView
        let openMS: Double
    }

    private func mount(_ items: [AgentTranscriptItem]) throws -> Fixture {
        let feed = Feed(items: items)
        let control = AgentTranscriptMetalControl()
        let size = NSSize(width: 820, height: 700)
        let start = CACurrentMediaTime()
        let host = NSHostingView(rootView: AnyView(AgentTranscriptMetalMessages(transcript: feed, control: control)
            .frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        windows.append(ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen))
        ProbeWindow.isolateHostWindows(keeping: windows)
        host.layoutSubtreeIfNeeded()
        let openMS = (CACurrentMediaTime() - start) * 1000
        return Fixture(feed: feed, host: host, view: try XCTUnwrap(control.view), openMS: openMS)
    }

    // MARK: - 流式、接新消息

    private struct Reading {
        let stream: Double
        let append: Double
    }

    private func measureTail(turns: Int) async throws -> Reading {
        defer { closeAllWindows() }
        let fixture = try mount(Self.items(turns: 0..<turns))
        try await Task.sleep(for: .milliseconds(300))
        var text = "开始"
        fixture.feed.items.append(AgentTranscriptItem(id: "tail", kind: .assistantText(text)))
        fixture.host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        fixture.view.updateDurations.removeAll()
        for step in 0..<80 {
            text += "多几个字 `x\(step)`。" + (step % 10 == 9 ? "\n\n" : "")
            fixture.feed.items[fixture.feed.items.count - 1].kind = .assistantText(text)
            try await Task.sleep(for: .milliseconds(12))
            fixture.host.layoutSubtreeIfNeeded()
        }
        let stream = fixture.view.updateDurations
        XCTAssertGreaterThan(stream.count, 60, "每批都该换一次内容")
        XCTAssertTrue(fixture.view.sourceText.contains("x79"), "最后一批要在文档里")

        fixture.view.updateDurations.removeAll()
        for index in 0..<30 {
            fixture.feed.items += Self.turn(100_000 + index)
            try await Task.sleep(for: .milliseconds(12))
            fixture.host.layoutSubtreeIfNeeded()
        }
        let append = fixture.view.updateDurations
        XCTAssertGreaterThan(append.count, 20)
        print(String(format: "[transcript-cost] turns=%d bytes=%d open=%.1fms stream p50=%.3f p95=%.3fms append p50=%.3f p95=%.3fms",
                     turns, fixture.view.sourceLength, fixture.openMS, ProbeMetrics.percentile(stream, 0.5),
                     ProbeMetrics.percentile(stream, 0.95), ProbeMetrics.percentile(append, 0.5),
                     ProbeMetrics.percentile(append, 0.95)))
        return Reading(stream: ProbeMetrics.percentile(stream, 0.5), append: ProbeMetrics.percentile(append, 0.5))
    }

    func testTailUpdatesDoNotScaleWithTheTranscript() async throws {
        let short = try await measureTail(turns: 130)
        let long = try await measureTail(turns: 2_600)
        XCTAssertLessThan(long.stream, short.stream * 4 + 1, "20 倍长的记录，流式每批不该慢出好几倍")
        XCTAssertLessThan(long.append, short.append * 4 + 1, "20 倍长的记录，接一轮新消息不该慢出好几倍")
    }

    // MARK: - 往前接一页

    func testPrependCost() async throws {
        defer { closeAllWindows() }
        for turns in [130, 1_300] {
            let fixture = try mount(Self.items(turns: 1_000..<1_000 + turns))
            try await Task.sleep(for: .milliseconds(200))
            fixture.view.updateDurations.removeAll()
            var start = 1_000
            for _ in 0..<5 {
                fixture.feed.items = Self.items(turns: start - 100..<start) + fixture.feed.items
                start -= 100
                try await Task.sleep(for: .milliseconds(120))
                fixture.host.layoutSubtreeIfNeeded()
            }
            let durations = fixture.view.updateDurations
            XCTAssertEqual(durations.count, 5)
            print(String(format: "[transcript-cost] prepend turns=%d bytes=%d p50=%.2fms max=%.2fms", turns,
                         fixture.view.sourceLength, ProbeMetrics.percentile(durations, 0.5), durations.max() ?? 0))
            closeAllWindows()
        }
    }

    /// 取样用（默认跳过，`TEST_RUNNER_UTERM_PROFILE_TRANSCRIPT=prepend|open`）：同一段路连着走十几秒，好让 `sample` 接得上。
    func testLoopForProfiling() async throws {
        let mode = ProcessInfo.processInfo.environment["UTERM_PROFILE_TRANSCRIPT"] ?? ""
        try XCTSkipUnless(["prepend", "open"].contains(mode), "取样用，默认不跑")
        defer { closeAllWindows() }
        let until = CACurrentMediaTime() + 12
        while CACurrentMediaTime() < until {
            let fixture = try mount(Self.items(turns: 5_000..<(mode == "open" ? 7_600 : 6_300)))
            for page in mode == "open" ? 0..<0 : 0..<15 {
                let start = 5_000 - page * 100
                fixture.feed.items = Self.items(turns: start - 100..<start) + fixture.feed.items
                try await Task.sleep(for: .milliseconds(2))
                fixture.host.layoutSubtreeIfNeeded()
            }
            closeAllWindows()
            await Task.yield()
        }
    }

    // MARK: - 拆开看（不挂视图）

    func testPureValueBreakdown() {
        for turns in [130, 2_600] {
            let items = Self.items(turns: 0..<turns)
            func time(_ rounds: Int = 5, _ body: () -> Void) -> Double {
                var samples: [Double] = []
                for _ in 0..<rounds {
                    let start = CACurrentMediaTime()
                    body()
                    samples.append((CACurrentMediaTime() - start) * 1000)
                }
                return ProbeMetrics.percentile(samples, 0.5)
            }
            var layout = AgentTranscriptLayout(items: items)
            let layoutMS = time { layout = AgentTranscriptLayout(items: items) }
            var document = AgentTranscriptDocument(rows: layout.rows)
            let documentMS = time { document = AgentTranscriptDocument(rows: layout.rows) }
            var markdown = ""
            let joinMS = time { markdown = document.markdown }

            // 流式的一批，同协调器的几步。
            var grown = items
            grown.append(AgentTranscriptItem(id: "tail", kind: .assistantText("开始")))
            layout = AgentTranscriptLayout(items: grown)
            var kept = AgentTranscriptDocument(rows: layout.rows)
            var step = 0
            var diffMS: [Double] = [], relayoutMS: [Double] = [], updateMS: [Double] = []
            for _ in 0..<20 {
                step += 1
                var next = grown
                next[next.count - 1].kind = .assistantText(String(repeating: "多几个字。", count: step))
                var start = CACurrentMediaTime()
                let from = AgentTranscriptMetalMessagesProbe.firstDifference(grown, next)
                diffMS.append((CACurrentMediaTime() - start) * 1000)
                start = CACurrentMediaTime()
                let firstRow = layout.update(items: next, changedFrom: from ?? 0)
                relayoutMS.append((CACurrentMediaTime() - start) * 1000)
                start = CACurrentMediaTime()
                _ = kept.update(rows: layout.rows, unchangedBefore: firstRow)
                updateMS.append((CACurrentMediaTime() - start) * 1000)
                grown = next
            }
            let older = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: Array(items.dropFirst(items.count / 3))).rows)
            let anchorMS = time { XCTAssertNotNil(older.anchor(whenBecoming: document)) }
            print(String(format: """
                [transcript-cost] pure turns=%d bytes=%d layout=%.2f document=%.2f join=%.2f diff=%.3f relayout=%.3f \
                update=%.3f anchor=%.2fms
                """, turns, markdown.utf8.count, layoutMS, documentMS, joinMS, ProbeMetrics.percentile(diffMS, 0.5),
                ProbeMetrics.percentile(relayoutMS, 0.5), ProbeMetrics.percentile(updateMS, 0.5), anchorMS))
        }
    }
}

/// 协调器的 `firstDifference` 是私有类型里的；探针照抄同一个循环量它。
private enum AgentTranscriptMetalMessagesProbe {
    static func firstDifference(_ old: [AgentTranscriptItem], _ new: [AgentTranscriptItem]) -> Int? {
        let common = min(old.count, new.count)
        var index = 0
        while index < common, old[index] == new[index] { index += 1 }
        return index == old.count && index == new.count ? nil : index
    }
}
