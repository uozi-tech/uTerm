import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 控制台计划卡片里的一段字（说明、详情、备注）画成按内容定高的 Metal 文档（`MarkdownDocument(fitsContent:)`），
/// 嵌在聊天文档的槽里：高度正好是整段字（不截、不留空）、画面上有字、滚外面的聊天时字一直在（不闪成空的）、
/// 指针在卡片的字上滚轮滚的是外面的聊天。
@MainActor
final class ConsolePlanCardTextTests: XCTestCase {
    private var directory: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-plan-text-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private static let intro = """
        先看 **三件事**，都只读、不改东西：

        1. 列出最近一周的告警
        2. 对一下 `nginx -t` 的输出
        3. 把结果写成一段说明

        > 有拿不准的会先停下来问你。
        """

    func testPlanTextIsADocumentSizedToItsContentAndScrollsTheChat() async throws {
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }

        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        for index in 0 ..< 12 {
            try hub.send(text: "问题 \(index)", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第 \(index) 条回答。\n\n多一段字。"), files: [])
        }
        let plan = ConsolePlanCard(planID: "P1", title: "排查", items: [
            ConsolePlanItem(key: "step#1", summary: "看告警", detail: "细节", draft: nil),
        ])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, text: Self.intro, plan: plan), files: [])
        for index in 12 ..< 16 {
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第 \(index) 条回答。"), files: [])
        }
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {},
                                                           directory: "/srv/app"))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 620)
        windows.append(ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen))

        var chat: MarkdownDocumentView?
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            chat = host.firstScrollView()?.superview as? MarkdownDocumentView
            return chat?.hasDocument == true
        }
        let view = try XCTUnwrap(chat)
        let planID = try XCTUnwrap(hub.items.first { $0.kind == .plan }?.id)
        let slotID = ConsoleChatFeed.Slot.plan(planID).id
        await waitUntil { view.liveSlotIDsForTesting.contains(slotID) }
        let slot = try XCTUnwrap(view.liveSlotViewForTesting(slotID), "计划卡片没嵌进文档")
        var nested: MarkdownDocumentView?
        await waitUntil {
            slot.layoutSubtreeIfNeeded()
            nested = Self.documents(in: slot).first { $0.sourceText.contains("三件事") }
            return nested.map { $0.bounds.height > 0 && $0.frameIsCurrent } ?? false
        }
        let text = try XCTUnwrap(nested, "卡片的说明不是一个 Metal 文档")
        XCTAssertTrue(text.fitsContent)
        XCTAssertFalse(text.sourceText.contains("uterm-slot"))

        // 高度正好是整段字：最后一行在视图里，视图不比页面高出一截。
        try await Task.sleep(for: .milliseconds(200))
        let last = try XCTUnwrap(text.pageRectForTesting(ofText: "有拿不准的"))
        print(String(format: "[plan-text] 视图高 %.1f，页面高 %.1f，最后一行底 %.1f",
                     text.bounds.height, text.pageFrame.height, last.maxY))
        XCTAssertGreaterThan(text.bounds.height, 100, "说明被截成一两行了")
        XCTAssertLessThanOrEqual(last.maxY, text.bounds.height + 1, "最后一行露在视图外面（高度量小了）")
        XCTAssertEqual(text.bounds.height, text.pageFrame.height, accuracy: 2, "视图高和整段字的高对不上")

        // 外面的聊天滚动时（卡片在视口里），卡片里的字每一步都画着。
        let scroll = try XCTUnwrap(view.firstScrollView())
        var blanks = 0, sampled = 0
        for step in 0 ..< 12 {
            let y = scroll.contentView.bounds.origin.y + (step < 6 ? -40 : 40)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(50))
            guard text.window != nil, let image = UICatalogRenderer.metalImage(text) else { continue }
            sampled += 1
            if Self.inkFraction(image) < 0.003 { blanks += 1 }
        }
        print("[plan-text] 滚动时读到 \(sampled) / 12 帧，空的 \(blanks)")
        XCTAssertGreaterThanOrEqual(sampled, 8, "没读到几帧，等于没测")
        XCTAssertEqual(blanks, 0, "滚外面的聊天时卡片里的字有 \(blanks) 帧是空的")

        // 指针在卡片的字上往上滚：滚的是外面的聊天（停在底上，往上才动得了），卡片里的字不动。
        let before = scroll.contentView.bounds.origin.y
        let inner = try XCTUnwrap(text.firstScrollView())
        for (delta, phase) in [(0, Int64(1)), (30, 2), (30, 2), (0, 4)] {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0,
                             wheel3: 0)!
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            inner.scrollWheel(with: NSEvent(cgEvent: cg)!)
            try await Task.sleep(for: .milliseconds(16))
        }
        await waitUntil { abs(scroll.contentView.bounds.origin.y - before) > 10 }
        XCTAssertGreaterThan(abs(scroll.contentView.bounds.origin.y - before), 10, "卡片的字上滚轮没滚动外面的聊天")
        XCTAssertEqual(inner.contentView.bounds.origin.y, 0, accuracy: 0.5, "卡片里的字自己滚了")
    }

    /// 字变长了（Claude 改了这一项的备注）：高度跟着变。
    func testHeightFollowsTheText() async throws {
        let short = NSHostingView(rootView: MarkdownDocument(source: "一行。", style: .consoleCard(), fitsContent: true)
            .frame(width: 400).fixedSize(horizontal: false, vertical: true))
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), contentView: short,
                                      placement: .transparentOnScreen)
        windows.append(window)
        short.layoutSubtreeIfNeeded()
        let oneLine = short.fittingSize.height
        short.rootView = MarkdownDocument(source: "一行。\n\n第二段。\n\n第三段，再长一点，看看会不会跟着变高。",
                                          style: .consoleCard(), fitsContent: true)
            .frame(width: 400).fixedSize(horizontal: false, vertical: true)
        try await Task.sleep(for: .milliseconds(300))
        short.layoutSubtreeIfNeeded()
        let three = short.fittingSize.height
        print(String(format: "[plan-text] 一行 %.1f，三段 %.1f", oneLine, three))
        XCTAssertGreaterThan(oneLine, 10)
        XCTAssertLessThan(oneLine, 40, "一行字的高度不对")
        XCTAssertGreaterThan(three, oneLine * 2.5, "字变长了高度没跟着变")
    }

    /// SwiftUI 一次排版拿几个宽来回问：记着的和现量的一样，字变了重量；量完别的宽，画面仍按自己的宽排。
    func testHeightsAtSeveralWidthsStayRight() throws {
        func text(_ source: String) -> MarkdownDocumentView {
            let view = MarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), style: .consoleCard())
            view.fitsContent = true
            windows.append(ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .offScreen))
            view.setMarkdown(source, isNewDocument: true, scrollsToEnd: false)
            return view
        }
        let long = String(repeating: "写长一些让它在窄的时候折成更多行。", count: 8), widths: [CGFloat] = [400, 180, 400, 260, 180]
        let view = text(long)
        let asked = widths.map { view.fittingHeight(width: $0) }
        let fresh = widths.map { text(long).fittingHeight(width: $0) }
        XCTAssertEqual(asked, fresh, "来回问的和单独量的不一样")
        XCTAssertGreaterThan(asked[1], asked[0] * 1.5, "前提：窄了高很多")
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.pageFrame.height, max(asked[0], view.bounds.height), accuracy: 1, "画面按量的那个窄宽排着")
        view.setMarkdown(long + "\n\n又一段。", isNewDocument: false, scrollsToEnd: false)
        XCTAssertGreaterThan(view.fittingHeight(width: 180), asked[1] + 10, "字变了还答旧的高")
    }

    private static func documents(in view: NSView) -> [MarkdownDocumentView] {
        var found: [MarkdownDocumentView] = []
        var stack = [view]
        while let next = stack.popLast() {
            if let document = next as? MarkdownDocumentView { found.append(document) }
            stack.append(contentsOf: next.subviews)
        }
        return found
    }

    /// 画面里有字的像素占多少（不透明的、隔 2 个取一个）。
    private static func inkFraction(_ image: CGImage) -> Double {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        var ink = 0, total = 0
        for y in stride(from: 0, to: image.height, by: 2) {
            for x in stride(from: 0, to: image.width, by: 2) {
                total += 1
                if data[y * image.bytesPerRow + x * 4 + 3] > 40 { ink += 1 }
            }
        }
        return total == 0 ? 0 : Double(ink) / Double(total)
    }
}
