import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 控制台聊天往回翻时滚动条不跳（2026-11-28 用户报：Code 标签页里控制台的聊天滚动时滚动条跳变）。
///
/// 原因同 Code 标签页的对话记录（`docs/scroll-perf-findings.md`「对话记录正文」）：Claude 的回复、计划卡片的说明和草稿用
/// `StreamingMarkdownView` 画，它在 `onAppear` 里才解析；`LazyVStack` 给还没出现过的行量高时内容是空的，整份聊天的高度
/// 只量出一小截，往回翻时行一出现才长到真实高度，文档高度在滚动中一次变几百点，滚动条滑块和画面跟着跳。
/// 判据是滚动中文档高度变了几次：改法是第一次量高就对，所以应当一次都不变。
@MainActor
final class ConsoleChatScrollTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-scroll-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 一段长回复：标题、列表、围栏代码块、表格，轮与轮之间长度错开（行高差别大，才看得出估高不对）。
    private func reply(_ index: Int) -> String {
        var text = "## 第 \(index) 项：Renovate #\(2100 + index)\n\n"
        text += "调查结论：CI 全绿，改动只涉及 `go.mod` 与 `go.sum`，没有破坏性变更。\n\n"
        for line in 0 ..< (3 + index % 5) {
            text += "- 证据 \(line)：`internal/cert/issue.go:\(120 + line)` 在 origin/dev 上已经修过，见提交 `29a2fd\(line)`。\n"
        }
        text += "\n```go\nfunc Issue(ctx context.Context) error {\n"
        for line in 0 ..< (2 + index % 4) { text += "    step\(line)(ctx)\n" }
        text += "    return nil\n}\n```\n\n| 项 | 结论 |\n|---|---|\n| 测试 | 通过 |\n| 风险 | 低 |\n"
        return text
    }

    private func makeHub() throws -> ConsoleChatHub {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        for index in 0 ..< 60 {
            try hub.send(text: "看一下第 \(index) 项", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(index)), files: [])
        }
        return hub
    }

    private func wheel(_ delta: Int, phase: Int64) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        return NSEvent(cgEvent: cg)!
    }

    /// 选中控制台（右边换成它的聊天）时一出来就在最底下，不是从顶上动画滚下去（2026-11-28 用户报：切过去才看到它平滑滚到底）。
    /// 每 16ms 取一次位置，前 300ms 里每一次都要贴着底（容差 2pt）。
    func testOpensAtTheBottomWithoutScrollingDown() async throws {
        let hub = try makeHub()
        let rect = NSRect(x: 0, y: 0, width: 760, height: 620)
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        var gaps: [Int] = []
        for _ in 0 ..< 20 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if let scroll = host.firstScrollView(), let document = scroll.documentView {
                let visible = scroll.documentVisibleRect
                let gap = document.isFlipped ? document.bounds.height - visible.maxY : visible.minY
                gaps.append(Int(gap.rounded()))
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
        print("[console-scroll] distance to bottom per frame: \(gaps)")
        XCTAssertFalse(gaps.isEmpty)
        XCTAssertTrue(gaps.allSatisfy { $0 <= 2 }, "打开时不在底部、之后才滚下去：\(gaps)")
    }

    /// 停在底部时来了新回复：跟到底。往上翻了：不动。自己发的消息：总是到底。
    func testFollowsNewMessagesOnlyWhenAtTheBottom() async throws {
        let hub = try makeHub()
        let rect = NSRect(x: 0, y: 0, width: 760, height: 620)
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(600))
        let scroll = try XCTUnwrap(host.firstScrollView())
        func gap() -> CGFloat {
            window.contentView?.layoutSubtreeIfNeeded()
            let document = scroll.documentView!
            let visible = scroll.documentVisibleRect
            return document.isFlipped ? document.bounds.height - visible.maxY : visible.minY
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(500)); window.contentView?.layoutSubtreeIfNeeded() }

        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(99)), files: [])
        await settle()
        XCTAssertLessThanOrEqual(gap(), 2, "停在底部：新回复来了跟到底")

        for _ in 0 ..< 3 {
            let stroke: [(Int, Int64)] = [(0, 1)] + Array(repeating: (60, 2), count: 6) + [(0, 4)]
            for (delta, phase) in stroke {
                scroll.scrollWheel(with: wheel(delta, phase: phase))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        await settle()
        let away = gap()
        XCTAssertGreaterThan(away, 300, "往上翻了一段")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(98)), files: [])
        await settle()
        XCTAssertGreaterThan(gap(), away, "往上翻着：新回复来了不把人拽到底")

        try hub.send(text: "看完了", files: [])
        await settle()
        XCTAssertLessThanOrEqual(gap(), 2, "自己发的消息：到底")
    }

    /// 打开停在最后一条，往回翻 12 拨（每拨 began + 8 个 changed + ended，16ms 一个事件）：文档高度一次都不该变。
    func testScrollingBackKeepsTheDocumentHeight() async throws {
        let hub = try makeHub()
        let rect = NSRect(x: 0, y: 0, width: 760, height: 620)
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(800))
        let scroll = try XCTUnwrap(host.firstScrollView())
        let opened = scroll.documentView?.bounds.height ?? 0

        var previous = opened
        var changes: [String] = []
        var travelled: CGFloat = 0
        let start = scroll.documentVisibleRect.origin.y
        for _ in 0 ..< 12 {
            let stroke: [(Int, Int64)] = [(0, 1), (15, 2), (30, 2)] + Array(repeating: (60, 2), count: 6) + [(0, 4)]
            for (delta, phase) in stroke {
                scroll.scrollWheel(with: wheel(delta, phase: phase))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(16))
                window.contentView?.layoutSubtreeIfNeeded()
                let height = scroll.documentView?.bounds.height ?? 0
                if abs(height - previous) > 0.5 { changes.append(String(format: "%.0f→%.0f", previous, height)) }
                previous = height
            }
        }
        travelled = abs(scroll.documentVisibleRect.origin.y - start)
        print("[console-scroll] opened \(Int(opened))pt, travelled \(Int(travelled))pt, height changes \(changes.count): \(changes.prefix(12))")
        XCTAssertGreaterThan(travelled, 1500, "没怎么翻动，量的不是滚动")
        XCTAssertEqual(changes, [], "往回翻时文档高度变了：没出现过的行第一次量高不对，滚动条会跳")
    }
}
