import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 控制台里「聊天 | 终端」的分隔条拖着要跟手（2026-12-20 用户报：拖拽的时候非常卡顿）。
///
/// 聊天整段是一个 Metal 文档，宽一变要按新宽重排；计划卡片、你的消息下面那一行是嵌在文档里的 SwiftUI 视图（槽），
/// 高度跟着宽走。拖动时每个鼠标事件都换一次宽，这些活都在主线程上：一步超过一帧，分隔条就跟不上指针。
/// 用例挂真的 `ConsoleDetailView`（真的 `HSplitView`、真的终端 surface），一步步挪分隔条，量每一步主线程忙多久。
@MainActor
final class ConsoleSplitDragTests: XCTestCase {
    private var fixture: ConsoleCatalogFixture!

    override func tearDown() async throws {
        fixture?.cleanup()
        fixture = nil
    }

    private func reply(_ index: Int) -> String {
        var text = "#\(2100 + index) 的回复已经发出：https://github.com/example/acme-api/issues/\(2100 + index)#issuecomment-1 。"
        text += "发之前确认过最后一条还是对方 12-19 那条，这个 issue 已经随 #\(2000 + index) 关闭，没有重新打开，对方在已关闭的 issue 里照样能看到回复。\n\n"
        for line in 0 ..< (2 + index % 4) {
            text += "- 证据 \(line)：`internal/cert/issue.go:\(120 + line)` 在 origin/dev 上已经修过，见提交 `29a2fd\(line)`，不会再影响到新版本。\n"
        }
        if index % 5 == 0 { text += "\n| 项 | 结论 |\n|---|---|\n| 测试 | 通过 |\n| 风险 | 低 |\n" }
        return text
    }

    private func card(_ index: Int) -> ConsolePlanCard {
        ConsolePlanCard(planID: "P\(index)", title: "acme-api：第 \(index) 轮", items: (0 ..< 3).map { item in
            ConsolePlanItem(key: "issue#\(2200 + index * 3 + item)",
                            summary: "回复：站点失败通知和请求参数被重置，索要日志和版本信息（第 \(item) 项）",
                            detail: reply(item), draft: "Thanks for the report. Could you share the exact steps and your config?")
        })
    }

    /// 和用户的控制台差不多的一段：一百多轮问答，中间夹着计划卡片（大多处理完了、带一段执行结果）。
    private func fill(_ hub: ConsoleChatHub, turns: Int) throws {
        for index in 0 ..< turns {
            try hub.send(text: "看一下第 \(index) 项", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: reply(index)), files: [])
            guard index % 4 == 0 else { continue }
            let plan = card(index)
            let posted = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: [])
            for item in plan.items.prefix(index + 4 >= turns ? 1 : 3) {
                if let posted { hub.planAction(itemID: posted.id, key: item.key, action: .approve) }
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
                    planID: plan.planID, itemKey: item.key, status: ConsoleWire.ItemStatus.executed,
                    note: "已回复 https://github.com/example/acme-api/issues/1#issuecomment-7878313944 ，needs-info 期限 2027-01-03。")),
                    files: [])
            }
        }
    }

    private func firstSplitView(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for sub in view.subviews { if let found = firstSplitView(in: sub) { return found } }
        return nil
    }

    private func firstDocument(in view: NSView) -> AgentTranscriptMetalView? {
        if let document = view as? AgentTranscriptMetalView { return document }
        for sub in view.subviews { if let found = firstDocument(in: sub) { return found } }
        return nil
    }

    func testDraggingTheDividerStaysWithinAFrame() async throws {
        fixture = try ConsoleCatalogFixture()
        let id = try XCTUnwrap(fixture.selected)
        let hub = try XCTUnwrap(fixture.runtime.hub(for: id))
        try fill(hub, turns: 120)
        // 在跑、聊天还没连上：控制台自己把终端打开（用户看到的那个并排的样子）。
        try await fixture.markRunning()
        hub.bridgeEnded()
        let profile = try XCTUnwrap(fixture.store.profiles.first { $0.id == id })

        let rect = NSRect(x: 0, y: 0, width: 1500, height: 1000)
        let host = NSHostingView(rootView: ConsoleDetailView(profile: profile, hub: hub, store: fixture.store,
                                                             runtime: fixture.runtime, onRemoved: {}))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen, keepsDrawing: true)
        defer { window.orderOut(nil) }
        await waitUntil(.seconds(10)) { self.firstSplitView(in: host).flatMap(self.firstDocument(in:)) != nil }
        let split = try XCTUnwrap(firstSplitView(in: host), "终端没打开，没有分隔条")
        let document = try XCTUnwrap(firstDocument(in: split))
        // 打开时每张卡片量高、终端挂上、两栏分好：等它们都停下来。
        await waitUntil(.seconds(10)) { !document.liveSlotIDsForTesting.isEmpty }
        try await Task.sleep(for: .seconds(1.5))
        let start = split.arrangedSubviews[0].frame.width
        XCTAssertEqual(start, split.bounds.width / 2, accuracy: 2, "刚并排时对半分")
        var busy: [Double] = []
        var widths: [CGFloat] = []
        let framesBefore = document.mainThreadFrames
        // 拖过去再拖回来：每步 5pt、一步一帧的间隔。一步的账 = 这一步换宽、排版，加上它派到主队列上的后续（要图、重摆槽）。
        let path = Array(stride(from: CGFloat(5), through: 250, by: 5)) + Array(stride(from: CGFloat(245), through: 0, by: -5))
        for offset in path {
            let before = ProbeMetrics.threadCPUSeconds()
            split.setPosition(start - offset, ofDividerAt: 0)
            // 只走窗口自己的排版（同真的拖动）：直接叫 contentView 排，`HSplitView` 会先按最小宽排一遍再排回来。
            window.displayIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(16))
            busy.append((ProbeMetrics.threadCPUSeconds() - before) * 1000)
            widths.append(document.bounds.width)
        }
        let p50 = ProbeMetrics.percentile(busy, 0.5), p95 = ProbeMetrics.percentile(busy, 0.95)
        print(String(format: "[console-drag] steps %d, main thread per step p50 %.1f ms, p95 %.1f ms, max %.1f ms, frames %d",
                     busy.count, p50, p95, busy.max() ?? 0, document.mainThreadFrames - framesBefore))
        XCTAssertGreaterThan(Set(widths).count, 40, "聊天的宽没跟着分隔条变，量的不是拖动")
        XCTAssertFalse(document.liveSlotIDsForTesting.isEmpty, "拖完底部那张卡片还在")
        // Debug 构建、主线程的 CPU 时间：改之前 372 ms，改之后 11–13 ms（2026-12-20）。留几倍的余量，只拦「又整篇重来」。
        XCTAssertLessThan(p50, 50, "拖一步主线程忙 \(p50) ms：分隔条跟不上指针")
    }
}
