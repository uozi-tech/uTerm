import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// Metal 文档里的嵌入槽（`MarkdownDocumentSlots`，Mac 宿主）：占位 `![](uterm-slot:<编号>)` 的地方摆一个 SwiftUI 视图，
/// 位置跟着排版、滚动走；内容变高了核心重排、下面的跟着挪；滚远了拆掉、回来重建（状态在模型里，照旧）；槽上面的高度
/// 改正不让读者看着的字跳；拖选经过槽时跳过它（拷出来的没有槽里的东西）；槽里的按钮点得到。
@MainActor
final class MarkdownDocumentSlotsTests: XCTestCase {
    @Observable
    final class SlotState {
        var heights: [String: CGFloat] = [:]
        var presses = 0
        var builds = 0
        var label = "初始"
    }

    /// 槽里放什么：一块定高的色块，`button` 那一个里放一个按钮。
    final class Source: MarkdownDocumentSlotSource {
        let state: SlotState
        init(state: SlotState) { self.state = state }

        func slotContent(_ id: String) -> AnyView? {
            guard state.heights[id] != nil else { return nil }
            return AnyView(SlotBody(id: id, state: state))
        }

        func slotVersion(_ id: String) -> Int { 0 }
    }

    struct SlotBody: View {
        let id: String
        let state: SlotState

        var body: some View {
            VStack(spacing: 0) {
                if id == "button" {
                    Button("按我") { state.presses += 1 }
                        .accessibilityIdentifier("slot-button")
                    Text(state.label)
                }
                Color.red.opacity(0.3)
            }
            .frame(height: state.heights[id] ?? 0)
            .onAppear { state.builds += 1 }
        }
    }

    private func paragraphs(_ prefix: String, _ count: Int) -> String {
        (0..<count).map { "\(prefix) 第 \($0) 段：" + String(repeating: "这是一段用来撑高页面的正文。", count: 4) }
            .joined(separator: "\n\n")
    }

    private func makeView(size: NSSize = NSSize(width: 620, height: 480),
                          placement: ProbeWindow.Placement = .offScreen) -> (MarkdownDocumentView, NSWindow) {
        let view = MarkdownDocumentView(frame: NSRect(origin: .zero, size: size), style: .preview)
        let window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: placement)
        return (view, window)
    }

    private func scroll(_ view: MarkdownDocumentView, to y: CGFloat) async throws {
        let scrollView = try XCTUnwrap(view.firstScrollView())
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await Task.sleep(for: .milliseconds(150))
    }

    /// 摆在占位那里（宽一栏、高按内容），跟着滚动；滚远了拆掉、滚回来重建，位置与高度照旧；上面插进字，它跟着往下挪。
    func testSlotIsPlacedFollowsScrollAndRelayout() async throws {
        let state = SlotState()
        state.heights = ["a": 120]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = paragraphs("上", 6) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("下", 40)
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)

        await waitUntil { view.slotFramesForTesting["a"] != nil && view.liveSlotIDsForTesting.contains("a") }
        let frame = try XCTUnwrap(view.slotFramesForTesting["a"], "槽没摆上")
        XCTAssertEqual(frame.height, 120, accuracy: 1, "高按内容量")
        XCTAssertEqual(frame.width, 620 - 28 * 2, accuracy: 1, "宽一栏")
        let live = try XCTUnwrap(view.liveSlotViewForTesting("a"))
        XCTAssertEqual(live.frame, frame, "视图就摆在核心排的那一块上")
        XCTAssertGreaterThan(frame.minY, 200, "在上面那几段下面")
        // 视图随第一帧当场建好，等它真的出现过再滚走。
        await waitUntil { state.builds == 1 }

        // 滚远了：拆掉。
        try await scroll(view, to: frame.maxY + 1_500)
        await waitUntil { !view.liveSlotIDsForTesting.contains("a") }
        XCTAssertFalse(view.liveSlotIDsForTesting.contains("a"), "离视口一屏以外还留着视图")
        // 滚回来：重建，位置照旧。
        try await scroll(view, to: max(0, frame.minY - 100))
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        XCTAssertEqual(view.liveSlotViewForTesting("a")?.frame, frame, "重建后位置变了")
        XCTAssertGreaterThanOrEqual(state.builds, 2, "滚回来没有重建")

        // 上面插进三段：离页顶远了（核心把读者看着的字留在原处，页顶往上长），视图跟着它的新位置。
        let fromTop = frame.minY - view.pageFrame.minY
        let insert = paragraphs("插", 3) + "\n\n"
        view.replace(start: 0, end: 0, with: insert)
        await waitUntil {
            guard let moved = view.slotFramesForTesting["a"] else { return false }
            return moved.minY - view.pageFrame.minY > fromTop + 40
        }
        let moved = try XCTUnwrap(view.slotFramesForTesting["a"])
        XCTAssertGreaterThan(moved.minY - view.pageFrame.minY, fromTop + 40, "上面多了字，槽没往下挪")
        XCTAssertEqual(moved.height, 120, accuracy: 1)
        if let live = view.liveSlotViewForTesting("a") { XCTAssertEqual(live.frame, moved) }
    }

    /// 内容变高：核心重排，下面那个槽跟着往下挪同样的高度；页面变高。
    func testHeightChangeRelaysOutAndMovesContentBelow() async throws {
        let state = SlotState()
        state.heights = ["a": 100, "b": 80]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = paragraphs("上", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("中", 2)
            + "\n\n" + MarkdownDocumentSlot.markdown(id: "b") + "\n\n" + paragraphs("下", 12)
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting == ["a", "b"] }
        let gap = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - XCTUnwrap(view.slotFramesForTesting["a"]).minY
        let page = view.pageFrame.height

        state.heights["a"] = 240
        await waitUntil {
            guard let a = view.slotFramesForTesting["a"], let b = view.slotFramesForTesting["b"] else { return false }
            return a.height > 200 && b.minY - a.minY > gap + 100
        }
        let a = try XCTUnwrap(view.slotFramesForTesting["a"])
        let b = try XCTUnwrap(view.slotFramesForTesting["b"])
        XCTAssertEqual(a.height, 240, accuracy: 1, "内容变高了，槽没跟着变高")
        XCTAssertEqual(b.minY - a.minY - gap, 140, accuracy: 2, "下面的槽没往下挪同样的高度")
        XCTAssertEqual(view.pageFrame.height - page, 140, accuracy: 2)
        XCTAssertEqual(view.liveSlotViewForTesting("a")?.frame, a)
        XCTAssertEqual(view.liveSlotViewForTesting("b")?.frame, b)
    }

    /// 视口上面的槽高度改正（量的和内容报的不一样、展开了）：读者看着的那一块不跳。
    func testReaderPlaceHoldsWhenASlotAboveChanges() async throws {
        let state = SlotState()
        state.heights = ["a": 100, "b": 60]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = paragraphs("上", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("中", 20)
            + "\n\n" + MarkdownDocumentSlot.markdown(id: "b") + "\n\n" + paragraphs("下", 20)
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.slotFramesForTesting["b"] != nil }
        let b = try XCTUnwrap(view.slotFramesForTesting["b"])
        // 让 b 在视口中间：a 远在视口上面（拆掉了）。
        try await scroll(view, to: b.minY - 200)
        await waitUntil { view.liveSlotIDsForTesting.contains("b") && !view.liveSlotIDsForTesting.contains("a") }
        let onScreen = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - view.scrollOffsetForTesting

        // a 的内容变了（版本变了，宿主重量）。
        state.heights["a"] = 300
        view.refreshSlots(["a"])
        await waitUntil { (view.slotSizeForTesting("a")?.height ?? 0) > 250 }
        try await Task.sleep(for: .milliseconds(200))
        let after = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - view.scrollOffsetForTesting
        XCTAssertEqual(after, onScreen, accuracy: 2, "上面的槽变高，读者看着的那一块跳了")
    }

    /// 拖选从槽上面的字拖到下面的字：拷出来的有上下的字，没有槽里的东西（也没有占位的源码）。
    func testDragSelectionSkipsTheSlot() async throws {
        let state = SlotState()
        state.heights = ["a": 90]
        let source = Source(state: state)
        let (view, window) = makeView(size: NSSize(width: 620, height: 600))
        defer { window.orderOut(nil) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-slots-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        view.slotSource = source
        let markdown = "槽上面的字 Alpha。\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n槽下面的字 Omega。\n"
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        let slot = try XCTUnwrap(view.slotFramesForTesting["a"])
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        func event(_ type: NSEvent.EventType, _ y: CGFloat, x: CGFloat) -> NSEvent {
            let point = page.convert(NSPoint(x: x, y: y), to: nil)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                      pressure: 1)!
        }
        let left = slot.minX + 2
        page.mouseDown(with: event(.leftMouseDown, slot.minY - 20, x: left))
        page.mouseDragged(with: event(.leftMouseDragged, slot.midY, x: slot.midX))
        page.mouseDragged(with: event(.leftMouseDragged, slot.maxY + 20, x: slot.maxX - 4))
        page.mouseUp(with: event(.leftMouseUp, slot.maxY + 20, x: slot.maxX - 4))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha"), copied)
        XCTAssertTrue(copied.contains("Omega"), copied)
        XCTAssertFalse(copied.contains("uterm-slot"), "拷出了占位的源码：\(copied)")
        XCTAssertFalse(copied.contains("按我"), copied)
    }

    /// 选区盖过槽时，槽那一块不铺选中的底色：槽里是卡片，底色会从圆角和上下的缝里露出一圈（2026-12-20 用户报）。
    func testSelectionDoesNotPaintBehindTheSlot() async throws {
        let state = SlotState()
        state.heights = ["a": 90]
        let source = Source(state: state)
        let (view, window) = makeView(size: NSSize(width: 620, height: 600))
        defer { window.orderOut(nil) }
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        view.slotSource = source
        view.setMarkdown("槽上面的字 Alpha。\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n槽下面的字 Omega。\n",
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        let slot = try XCTUnwrap(view.slotFramesForTesting["a"])
        view.selectAll(nil)
        // 字的底色画出来了（字的行里不透明的比光有字时多得多），这一帧才算数。
        let text = NSRect(x: slot.minX, y: slot.minY - 60, width: 100, height: 60)
        await waitUntil { (Self.paintedFraction(view, in: text) ?? 0) > 0.3 }
        XCTAssertGreaterThan(try XCTUnwrap(Self.paintedFraction(view, in: text)), 0.3, "字的选中底色没画，用例不作数")
        XCTAssertEqual(try XCTUnwrap(Self.paintedFraction(view, in: slot.insetBy(dx: 0, dy: -3))), 0, "槽的四周露出了选中的底色")
    }

    /// 连点、按着拖过卡片里没有控件的地方：松手后不留选区（没有字可拷，留着的话下一次单击只用来取消它、右键也没有菜单）。
    /// 从卡片拖到外面的字上照样选字。
    func testClicksAndDragsInsideASlotSelectNothing() async throws {
        let state = SlotState()
        state.heights = ["a": 90]
        let source = Source(state: state)
        let (view, window) = makeView(size: NSSize(width: 620, height: 600), placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-slots-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("原来的", forType: .string)
        view.pasteboard = pasteboard
        view.slotSource = source
        view.setMarkdown("槽上面的字 Alpha。\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n槽下面的字 Omega。\n",
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        try await Task.sleep(for: .milliseconds(200))
        let slot = try XCTUnwrap(view.slotFramesForTesting["a"])
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        // 经窗口派发：先落到槽的 SwiftUI 视图，它不收的再交给页面，同真的鼠标。
        func send(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1) {
            window.sendEvent(NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!)
        }
        let middle = NSPoint(x: slot.midX, y: slot.midY)
        for clicks in 1...3 {
            send(.leftMouseDown, middle, clicks: clicks)
            send(.leftMouseUp, middle, clicks: clicks)
            XCTAssertFalse(view.hasSelection, "点第 \(clicks) 下选中了卡片")
        }
        send(.leftMouseDown, NSPoint(x: slot.minX + 10, y: slot.midY))
        send(.leftMouseDragged, NSPoint(x: slot.maxX - 10, y: slot.midY))
        send(.leftMouseUp, NSPoint(x: slot.maxX - 10, y: slot.midY))
        XCTAssertFalse(view.hasSelection, "在卡片里拖一下选中了卡片")
        view.copy(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "原来的", "没有选中的字，拷贝却动了剪贴板")

        let below = NSPoint(x: slot.maxX - 4, y: slot.maxY + 20)
        send(.leftMouseDown, middle)
        send(.leftMouseDragged, NSPoint(x: slot.midX, y: slot.maxY + 10))
        send(.leftMouseDragged, below)
        send(.leftMouseUp, below)
        view.copy(nil)
        XCTAssertTrue(pasteboard.string(forType: .string)?.contains("Omega") == true, "从卡片拖到下面的字上选不到字")
    }

    /// 画面上这一块（文档坐标，从页顶没滚过）有多少像素画了东西；还没有这一刻的画面为 nil。
    private static func paintedFraction(_ view: MarkdownDocumentView, in rect: NSRect) -> Double? {
        guard view.frameIsCurrent, let shot = MetalShot(view.canvasLayer) else { return nil }
        let scale = CGFloat(shot.width) / view.bounds.width, top = view.scrollOffsetForTesting
        let rows = max(0, Int((rect.minY - top) * scale))..<min(shot.height, Int((rect.maxY - top) * scale))
        let columns = max(0, Int(rect.minX * scale))..<min(shot.width, Int(rect.maxX * scale))
        let painted = rows.reduce(0) { sum, y in sum + columns.count(where: { shot.alpha($0, y) > 0 }) }
        return Double(painted) / Double(max(rows.count * columns.count, 1))
    }

    /// 槽里的按钮点得到（经窗口派发，同真的点击）；读屏的子元素里有槽的视图，排在它在文档里的位置。
    func testSlotControlsReceiveClicksAndAccessibility() async throws {
        let state = SlotState()
        state.heights = ["button": 80]
        let source = Source(state: state)
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = "第一段。\n\n" + MarkdownDocumentSlot.markdown(id: "button") + "\n\n最后一段。\n"
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("button") }
        try await Task.sleep(for: .milliseconds(200))
        let live = try XCTUnwrap(view.liveSlotViewForTesting("button"))
        // 按钮在槽的最上面那一行、横向居中。
        let point = live.convert(NSPoint(x: live.bounds.midX, y: live.isFlipped ? 10 : live.bounds.maxY - 10), to: nil)
        XCTAssertTrue(window.contentView?.hitTest(point)?.isDescendant(of: live) == true, "点击落不到槽里")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        await waitUntil { state.presses > 0 }
        XCTAssertEqual(state.presses, 1, "槽里的按钮没点到")

        let children = view.accessibilityChildrenForTesting
        let slotIndex = try XCTUnwrap(children.firstIndex { ($0 as? NSView) === live }, "读屏看不到槽")
        XCTAssertGreaterThan(slotIndex, 0, "槽排在第一段后面")
    }

    // MARK: 重用

    /// 会重用的一种（`r…`，自己不带状态）和不重用的一种（`s…`，带 `@State` 的展开）。
    final class ReusingSource: MarkdownDocumentSlotSource {
        @Observable final class Model {
            var heights: [String: CGFloat] = [:]
            var expand: String?
        }
        let model = Model()

        func slotContent(_ id: String) -> AnyView? {
            id.hasPrefix("r") ? AnyView(Plain(id: id, model: model)) : AnyView(Stateful(id: id, model: model))
        }
        func slotVersion(_ id: String) -> Int { 0 }
        func slotReuseKey(_ id: String) -> String? { id.hasPrefix("r") ? "plain" : nil }

        struct Plain: View {
            let id: String
            let model: Model
            var body: some View { Text(verbatim: id).frame(height: model.heights[id] ?? 30) }
        }

        struct Stateful: View {
            let id: String
            let model: Model
            @State private var expanded = false
            var body: some View {
                Color.blue.opacity(0.2).frame(height: expanded ? 90 : 40)
                    .onChange(of: model.expand, initial: true) { if model.expand == id { expanded = true } }
            }
        }
    }

    /// 滚出去的视图藏起来给下一个同键的用：来回滚总共只建几个；藏着的不在读屏里、不接点击；内容变高报到现在这个槽上；
    /// 换了文档一个不留。
    func testReusedSlotsShowTheirOwnContentAndHiddenOnesStayOut() async throws {
        let source = ReusingSource()
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = (0..<40).map { paragraphs("第 \($0) 组", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "r\($0)") }
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        await waitUntil { !view.liveSlotIDsForTesting.isEmpty }
        var hosts: Set<ObjectIdentifier> = []
        var ids: Set<String> = []
        for y in Array(stride(from: CGFloat(0), through: 4_000, by: 90)) + stride(from: CGFloat(4_000), through: 0, by: -90) {
            let scrollView = try XCTUnwrap(view.firstScrollView())
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY + y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            view.layoutSubtreeIfNeeded()
            let viewport = scrollView.contentView.bounds
            for (id, frame) in view.slotFramesForTesting where frame.intersects(viewport) {
                let live = try XCTUnwrap(view.liveSlotViewForTesting(id), "视口里的 \(id) 空着")
                XCTAssertFalse(live.isHidden, "视口里的 \(id) 藏着")
                XCTAssertEqual(live.frame, frame, id)
                hosts.insert(ObjectIdentifier(live))
                ids.insert(id)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(ids.count, 15, "没滚过几个槽，用例不作数")
        XCTAssertLessThan(hosts.count, ids.count, "滚过 \(ids.count) 个槽建了 \(hosts.count) 个视图，没有重用")

        let spares = view.spareSlotViewsForTesting
        XCTAssertFalse(spares.isEmpty)
        XCTAssertLessThanOrEqual(spares.count, 4)
        let children = view.accessibilityChildrenForTesting.compactMap { $0 as? NSView }
        for spare in spares {
            XCTAssertTrue(spare.isHidden)
            XCTAssertFalse(children.contains { $0 === spare }, "藏着的还在读屏里")
            let point = spare.convert(NSPoint(x: spare.bounds.midX, y: spare.bounds.midY), to: nil)
            XCTAssertFalse(window.contentView?.hitTest(point)?.isDescendant(of: spare) == true, "藏着的还接点击")
        }

        // 内容变高：报到此刻摆着的那一个，别的不动。
        let shown = try XCTUnwrap(view.liveSlotIDsForTesting.sorted().first)
        source.model.heights[shown] = 75
        await waitUntil { view.slotSizeForTesting(shown)?.height == 75 }
        XCTAssertEqual(view.slotSizeForTesting(shown)?.height, 75)
        for id in ids where id != shown { XCTAssertEqual(view.slotSizeForTesting(id)?.height, 30, id) }

        view.setMarkdown("换了一篇。\n\n" + MarkdownDocumentSlot.markdown(id: "r99"), isNewDocument: true, scrollsToEnd: false)
        XCTAssertTrue(view.spareSlotViewsForTesting.isEmpty, "换了文档还留着旧的视图")
        XCTAssertTrue(spares.allSatisfy { $0.superview == nil })
        await waitUntil { view.liveSlotIDsForTesting == ["r99"] }
        XCTAssertEqual(view.liveSlotIDsForTesting, ["r99"])
    }

    /// 键盘焦点停在一个槽的按钮上，滚走、视图换给了别的槽：焦点不跟过去，按空格哪个都不触发。
    func testKeyboardFocusDoesNotMoveToTheNextSlot() async throws {
        final class FocusSource: MarkdownDocumentSlotSource {
            var pressed: [String] = []
            func slotContent(_ id: String) -> AnyView? { AnyView(FocusableRow(id: id) { [weak self] in self?.pressed.append(id) }) }
            func slotVersion(_ id: String) -> Int { 0 }
            func slotReuseKey(_ id: String) -> String? { "row" }
        }
        let source = FocusSource()
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = (0..<40).map { paragraphs("第 \($0) 组", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "r\($0)") }
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotViewForTesting("r0") != nil }
        let first = try XCTUnwrap(view.liveSlotViewForTesting("r0"))
        func responder(in view: NSView) -> NSView? {
            view.acceptsFirstResponder && !(view === first) ? view : view.subviews.lazy.compactMap { responder(in: $0) }.first
        }
        func pressSpace() throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                    isARepeat: false, keyCode: 49)))
            }
        }
        await waitUntil { responder(in: first) != nil }
        let button = try XCTUnwrap(responder(in: first), "槽里没有能拿焦点的视图")
        XCTAssertTrue(window.makeFirstResponder(button))
        try pressSpace()
        await waitUntil { source.pressed == ["r0"] }
        XCTAssertEqual(source.pressed, ["r0"], "焦点在按钮上按空格没反应，下面的不作数")
        source.pressed = []

        let scrollView = try XCTUnwrap(view.firstScrollView())
        var reused: String?
        for y in stride(from: CGFloat(0), through: 3_000, by: 60) {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY + y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            view.layoutSubtreeIfNeeded()
            reused = view.liveSlotIDsForTesting.first { $0 != "r0" && view.liveSlotViewForTesting($0) === first }
            if reused != nil { break }
        }
        XCTAssertNotNil(reused, "那个视图没换给别的槽，用例不作数")
        XCTAssertFalse((window.firstResponder as? NSView)?.isDescendant(of: first) == true, "焦点还留在换给 \(reused ?? "") 的视图里")
        try pressSpace()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(source.pressed, [], "按空格触发了别的槽")
    }

    /// 能拿键盘焦点的一行（AppKit 的按钮：SwiftUI 的按钮要系统开着「键盘导航」才拿焦点，用例不能靠那个设置）。
    private struct FocusableRow: NSViewRepresentable {
        let id: String
        let press: () -> Void

        final class KeyButton: NSButton {
            var press: () -> Void = {}
            override var acceptsFirstResponder: Bool { true }
            override func keyDown(with event: NSEvent) { if event.keyCode == 49 { press() } else { super.keyDown(with: event) } }
        }

        func makeNSView(context: Context) -> KeyButton { KeyButton(title: "", target: nil, action: nil) }
        func updateNSView(_ button: KeyButton, context: Context) {
            button.title = id
            button.press = press
        }
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: KeyButton, context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: 30)
        }
    }

    /// 带状态的槽不重用：展开一张、滚远了再滚回来照旧是重建（收着），展开也不会带到别的槽上。
    func testStatefulSlotsAreRebuiltNotReused() async throws {
        let source = ReusingSource()
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        view.slotSource = source
        let markdown = (0..<12).map { paragraphs("第 \($0) 组", 5) + "\n\n" + MarkdownDocumentSlot.markdown(id: "s\($0)") }
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("s0") }
        let first = try XCTUnwrap(view.liveSlotViewForTesting("s0"))
        source.model.expand = "s0"
        await waitUntil { view.slotSizeForTesting("s0")?.height == 90 }
        XCTAssertEqual(view.slotSizeForTesting("s0")?.height, 90, "没展开，用例不作数")
        source.model.expand = nil
        try await scroll(view, to: view.pageFrame.minY + 3_000)
        await waitUntil { !view.liveSlotIDsForTesting.contains("s0") }
        XCTAssertTrue(view.spareSlotViewsForTesting.isEmpty, "带状态的槽也留着重用了")
        for id in view.liveSlotIDsForTesting { XCTAssertEqual(view.slotSizeForTesting(id)?.height, 40, "\(id) 带上了别的槽的展开") }
        try await scroll(view, to: view.pageFrame.minY)
        await waitUntil { view.slotSizeForTesting("s0")?.height == 40 }
        XCTAssertEqual(view.slotSizeForTesting("s0")?.height, 40, "重建后该是收着的")
        XCTAssertFalse(view.liveSlotViewForTesting("s0") === first)
    }

    // MARK: 栏宽变了（拖分隔条、改窗口宽）

    /// 高度跟着宽走的槽（一段会折行的字），数着内容要过几次、每个视图的状态是不是原来那份。
    final class WrappingSource: MarkdownDocumentSlotSource {
        private(set) var contentRequests = 0

        func slotContent(_ id: String) -> AnyView? {
            contentRequests += 1
            return AnyView(Text(verbatim: id + String(repeating: " wraps at the width of the column", count: 6 + id.count % 3 * 4))
                .font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).padding(10))
        }
        func slotVersion(_ id: String) -> Int { 0 }
    }

    private func wrappingDocument(slots: Int) -> String {
        (0..<slots).map { paragraphs("第 \($0) 组", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "s\($0)") }.joined(separator: "\n\n")
    }

    /// 每一段都叫核心排过（没排过的段落高是估的，按之前排到过哪些各不相同）之后的页面高、每个槽离页顶多远。
    private func fullLayout(_ view: MarkdownDocumentView, slots: Int) -> (height: CGFloat, tops: [CGFloat]) {
        for index in 0..<slots {
            for part in 0..<2 { _ = view.pageRectForTesting(ofText: "第 \(index) 组 第 \(part) 段") }
        }
        view.updatePageArea()
        view.placeSlots()
        let frames = view.slotFramesForTesting
        return (view.pageFrame.height, (0..<slots).map { (frames["s\($0)"]?.minY ?? -1) - view.pageFrame.minY })
    }

    /// 直接按这个宽打开的一份：拖完停稳了该和它一样。
    private func sizesOpened(at width: CGFloat, markdown: String, slots: Int) async
        -> (sizes: [String: CGSize], layout: (height: CGFloat, tops: [CGFloat])) {
        let (view, window) = makeView(size: NSSize(width: width, height: 480))
        defer { window.orderOut(nil) }
        let source = WrappingSource()
        view.slotSource = source
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.slotFramesForTesting.count == slots }
        try? await Task.sleep(for: .milliseconds(200))
        let ids = (0..<slots).map { "s\($0)" }
        return (Dictionary(uniqueKeysWithValues: ids.compactMap { id in view.slotSizeForTesting(id).map { (id, $0) } }),
                fullLayout(view, slots: slots))
    }

    /// 2026-12-20 用户报：控制台里拖聊天和终端之间的分隔条很卡。以前栏宽每变一次就叫核心忘掉全部的图，整篇每个槽都另建一份
    /// 重量一遍高；量完之前占位是空的，露着的卡片被拆掉重建（闪一下，展开的详情收回去）。
    /// 拖的时候：露着的槽还是那几个视图、每一步都按新宽摆好，不为别的槽建东西；停稳了和直接按这个宽打开的一样。
    func testChangingTheWidthKeepsTheSlotsAndSettlesToTheSameLayout() async throws {
        let count = 60
        let markdown = wrappingDocument(slots: count)
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        let source = WrappingSource()
        view.slotSource = source
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.slotFramesForTesting.count == count }
        try await scroll(view, to: view.pageFrame.minY + view.pageFrame.height / 2)
        func shown() -> [String] {
            let top = view.scrollOffsetForTesting
            return view.slotFramesForTesting.filter { $0.value.maxY > top && $0.value.minY < top + 480 }.map(\.key).sorted()
        }
        let first = shown()
        XCTAssertFalse(first.isEmpty, "视口里得有槽")
        let views = Dictionary(uniqueKeysWithValues: view.liveSlotIDsForTesting.map { ($0, view.liveSlotViewForTesting($0)) })
        let asked = source.contentRequests

        var kept = 0
        for width in stride(from: CGFloat(615), through: 420, by: -5) {
            view.setFrameSize(NSSize(width: width, height: 480))
            for id in shown() {
                let slot = try XCTUnwrap(view.liveSlotViewForTesting(id), "宽 \(width)：露着的槽 \(id) 没有视图")
                let frame = try XCTUnwrap(view.slotFramesForTesting[id])
                XCTAssertEqual(slot.frame, frame, "宽 \(width)：\(id) 没摆在占位上")
                XCTAssertEqual(frame.width, view.columnWidth, accuracy: 1, "宽 \(width)：\(id) 没按新宽排")
                if let old = views[id] { XCTAssertTrue(old === slot, "宽 \(width)：\(id) 重建过"); kept += 1 }
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        XCTAssertGreaterThan(kept, 40, "露着的还是原来那几个")
        XCTAssertLessThan(source.contentRequests - asked, 20, "拖的时候不为没露出来的槽建视图、量高度")

        let opened = await sizesOpened(at: 420, markdown: markdown, slots: count)
        await waitUntil { (0..<count).allSatisfy { view.slotSizeForTesting("s\($0)") == opened.sizes["s\($0)"] } }
        for index in 0..<count {
            XCTAssertEqual(view.slotSizeForTesting("s\(index)"), opened.sizes["s\(index)"], "停稳后 s\(index) 的高该按新宽量过")
        }
        await waitUntil { view.slotFramesForTesting.count == count }
        XCTAssertEqual(view.slotFramesForTesting.count, count, "停稳后全部重新摆好")
        let settled = fullLayout(view, slots: count)
        XCTAssertEqual(settled.height, opened.layout.height, accuracy: 1, "页面高和直接按这个宽打开的一样")
        for index in 0..<count {
            XCTAssertEqual(settled.tops[index], opened.layout.tops[index], accuracy: 1, "s\(index) 的位置和直接按这个宽打开的一样")
        }
    }

    /// 停在底上的（聊天）：拖的每一步都还在底上。
    func testChangingTheWidthStaysAtTheEnd() async throws {
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        let source = WrappingSource()
        view.slotSource = source
        view.keepsEndOnResize = true
        view.setMarkdown(wrappingDocument(slots: 40), isNewDocument: true, scrollsToEnd: true)
        await waitUntil { view.slotFramesForTesting.count == 40 }
        for width in Array(stride(from: CGFloat(610), through: 420, by: -10)) + Array(stride(from: CGFloat(430), through: 620, by: 10)) {
            view.setFrameSize(NSSize(width: width, height: 480))
            XCTAssertTrue(view.isAtEnd, "宽 \(width)：离开了底部")
            try await Task.sleep(for: .milliseconds(8))
            XCTAssertTrue(view.isAtEnd, "宽 \(width)：后来离开了底部")
        }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(view.isAtEnd, "停稳之后还在底部")
        XCTAssertNotNil(view.liveSlotViewForTesting("s39"), "最后那张露着")
    }

    /// 量 200 个槽都排到过之后重摆一遍要多久（平时跳过）。
    func testPlacingTwoHundredSlotsCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_MEASURE_MARKDOWN"] == "1", "只在要读数时跑")
        let state = SlotState()
        var markdown: [String] = []
        for index in 0..<200 {
            state.heights["s\(index)"] = CGFloat(60 + (index % 5) * 30)
            markdown.append(paragraphs("第 \(index) 组", 2))
            markdown.append(MarkdownDocumentSlot.markdown(id: "s\(index)"))
        }
        let source = Source(state: state)
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        view.slotSource = source
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        let scroll = try XCTUnwrap(view.firstScrollView())
        while scroll.contentView.bounds.maxY < view.pageFrame.maxY - 5 {
            let next = min(scroll.contentView.bounds.origin.y + 400, view.pageFrame.maxY - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: next))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(20))
        }
        var times: [Double] = []
        for _ in 0..<100 {
            let start = CACurrentMediaTime()
            view.placeSlots()
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        print(String(format: "[slots-200] 重摆一遍 p50 %.3f ms p95 %.3f ms，摆了 %d 个", ProbeMetrics.percentile(times, 0.5),
                     ProbeMetrics.percentile(times, 0.95), view.slotFramesForTesting.count))
        XCTAssertEqual(view.slotFramesForTesting.count, 200, "没全排到，读数不算")
    }

    /// 50 个槽的成本：挂上（建文档、量 50 个槽、画第一帧）、来回滚（只建视口上下各一屏里的），主线程上每步多久。
    /// 判据只用结构：建着的槽始终只是视口附近那几个；滚动单帧 p95 在一帧预算（8.33ms）以内。
    func testFiftySlotsMountAndScrollCost() async throws {
        let state = SlotState()
        var markdown: [String] = []
        for index in 0..<50 {
            state.heights["s\(index)"] = CGFloat(60 + (index % 5) * 30)
            markdown.append(paragraphs("第 \(index) 组", 2))
            markdown.append(MarkdownDocumentSlot.markdown(id: "s\(index)"))
        }
        let source = Source(state: state)
        let (view, window) = makeView(placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        view.slotSource = source
        let start = CACurrentMediaTime()
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        let mountMS = (CACurrentMediaTime() - start) * 1000
        await waitUntil { !view.liveSlotIDsForTesting.isEmpty }
        let scrollView = try XCTUnwrap(view.firstScrollView())
        var frames: [Double] = []
        var mostLive = 0
        let travel = max(view.pageFrame.height - 480, 0)
        for step in 0..<240 {
            let wave = 0.5 * (1 - cos(Double(step % 120) / 120 * 2 * .pi))
            let t0 = CACurrentMediaTime()
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY + travel * wave))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            frames.append((CACurrentMediaTime() - t0) * 1000)
            mostLive = max(mostLive, view.liveSlotIDsForTesting.count)
            try await Task.sleep(for: .milliseconds(8))
        }
        print(String(format: "[slots-50] mount=%.1fms scroll-p50=%.3fms scroll-p95=%.3fms most-live=%d placed=%d page-h=%.0f",
                     mountMS, ProbeMetrics.percentile(frames, 0.5), ProbeMetrics.percentile(frames, 0.95), mostLive,
                     view.slotFramesForTesting.count, view.pageFrame.height))
        XCTAssertLessThanOrEqual(mostLive, 20, "建着的槽不该是全部 50 个（只建视口上下各一屏里的）")
        XCTAssertLessThan(ProbeMetrics.percentile(frames, 0.95), 8.33, "滚动单帧超了一帧的预算")
    }
}
