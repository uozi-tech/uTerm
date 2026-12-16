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

    /// 2026-11-29 用户报：新消息来了不滚到底。真实的一轮常是几条连着来（回复、计划卡片、提醒，几毫秒之内），
    /// 也常是往上翻着看了一会儿、又滚回底部之后来的。两种都要跟到底。
    func testFollowsABurstOfPostsAndAfterScrollingBackDown() async throws {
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
        func settle() async { try? await Task.sleep(for: .milliseconds(700)); window.contentView?.layoutSubtreeIfNeeded() }
        func card(_ index: Int) -> ConsolePlanCard {
            ConsolePlanCard(planID: "P\(index)", title: "第 \(index) 轮：3 项待处理", items: (0 ..< 3).map { item in
                ConsolePlanItem(key: "issue#\(2200 + item)", summary: "关闭：判为重复（第 \(item) 项）",
                                detail: reply(item), draft: "感谢反馈，这个问题已在 #\(2100 + item) 修复。")
            })
        }
        func burst(_ index: Int) throws {
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(index)), files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: card(index)), files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.notify, text: "nginx-ui：3 项待批准"), files: [])
        }
        func stroke(_ delta: Int) async {
            let events: [(Int, Int64)] = [(0, 1)] + Array(repeating: (delta, 2), count: 6) + [(0, 4)]
            for (value, phase) in events {
                scroll.scrollWheel(with: wheel(value, phase: phase))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }

        try burst(90)
        await settle()
        XCTAssertLessThanOrEqual(gap(), 2, "几条连着来：跟到最后一条")

        for _ in 0 ..< 3 { await stroke(60) }
        await settle()
        XCTAssertGreaterThan(gap(), 300, "往上翻了一段")
        for _ in 0 ..< 8 { await stroke(-120) }
        await settle()
        XCTAssertLessThanOrEqual(gap(), 2, "又滚回了底部")
        try burst(91)
        await settle()
        XCTAssertLessThanOrEqual(gap(), 2, "滚回底部之后来的：照样跟到底")
    }

    /// 窗口不在前面（在别的 App 里干活、窗口被挡住或收起来）时来的新消息：回到窗口时停在最后一条。
    func testFollowsMessagesThatArriveWhileTheWindowIsHidden() async throws {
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
        XCTAssertLessThanOrEqual(gap(), 2)

        window.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(300))
        for index in 0 ..< 3 {
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(80 + index)), files: [])
            try? await Task.sleep(for: .milliseconds(400))
        }
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(800))
        XCTAssertLessThanOrEqual(gap(), 2, "窗口不在前面时来的三条：回来时停在最后一条")
    }

    // MARK: 白屏

    /// 记录区（去掉底下的输入框）里有字的像素占多少；整片空白时接近 0。
    private func ink(_ host: NSView) -> Double {
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return 0 }
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let rows = Int((host.bounds.height - 170) * scale)
        var counts: [Int: Int] = [:]
        var samples: [Int] = []
        for y in stride(from: 0, to: min(rep.pixelsHigh, rows), by: 3) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let lum = Int((color.redComponent + color.greenComponent + color.blueComponent) * 255)
                samples.append(lum)
                counts[lum, default: 0] += 1
            }
        }
        guard let background = counts.max(by: { $0.value < $1.value })?.key, !samples.isEmpty else { return 0 }
        return Double(samples.filter { abs($0 - background) > 60 }.count) / Double(samples.count)
    }

    @Observable final class TerminalToggle { var showsTerminal = false }

    /// 和 `ConsoleDetailView` 一样：开着终端时聊天在左、终端在右，关了只剩聊天（切一次聊天视图就重建一次）。
    struct ChatWithTerminal: View {
        let hub: ConsoleChatHub
        let toggle: TerminalToggle
        var body: some View {
            GeometryReader { _ in
                if toggle.showsTerminal {
                    HSplitView {
                        ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}).frame(minWidth: 300)
                        Color.black.frame(minWidth: 300)
                    }
                } else {
                    ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {})
                }
            }
        }
    }

    /// 2026-12-16 用户报：控制台有时整片空白，滚一下才出来。复现：开终端、来一条，关终端（聊天重建）、再来一条，
    /// 懒栈重估总高度少了几千点，滚动位置被夹到新的底边，那一段一行都没排出来，原来一直空着（量到 30 拍里 30 拍空）。
    /// 允许刚变的那几拍空（兜底要等行的可见性报上来），之后必须有字。
    func testNeverStaysBlankAfterComingBackFromTheTerminal() async throws {
        let hub = try makeHub()
        let toggle = TerminalToggle()
        let rect = NSRect(x: 0, y: 0, width: 900, height: 620)
        let host = NSHostingView(rootView: ChatWithTerminal(hub: hub, toggle: toggle))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        func frames(_ count: Int) async -> [Double] {
            var inks: [Double] = []
            for _ in 0 ..< count {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                inks.append(ink(host))
                try? await Task.sleep(for: .milliseconds(16))
            }
            return inks
        }
        _ = await frames(30)
        var report: [String] = []
        for round in 0 ..< 4 {
            toggle.showsTerminal.toggle()
            let shown = await frames(30)
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(200 + round)), files: [])
            let posted = await frames(30)
            for (label, inks) in [("切换", shown), ("来消息", posted)] {
                let blank = inks.map { $0 < 0.005 }
                report.append("第 \(round) 轮\(label)：空 \(blank.filter { $0 }.count)/\(inks.count)")
                XCTAssertFalse(blank.suffix(20).contains(true), "第 \(round) 轮\(label)之后一直空白：\(inks.map { String(format: "%.2f", $0) })")
            }
        }
        print("[console-blank] \(report)")
    }
}
