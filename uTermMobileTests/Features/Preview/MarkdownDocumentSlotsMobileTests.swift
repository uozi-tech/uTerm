import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 宿主（`MarkdownDocumentView+iOS`）里的嵌入槽：摆在占位那里、跟着滚动走；内容变高了核心重排、下面的跟着挪；
/// 滚远了拆掉、回来重建；视口上面的槽改了高度读者看着的字不跳；全选拷贝不带槽里的东西；点按、长按选字让开槽里的
/// 触摸、槽里的按钮收得到；读屏元素里有槽，排在它在文档里的位置。
@MainActor
final class MarkdownDocumentSlotsMobileTests: XCTestCase {
    @Observable
    final class SlotState {
        var heights: [String: CGFloat] = [:]
        var presses = 0
        var builds = 0
    }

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
                Button("按我") { state.presses += 1 }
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

    private func makeView(size: CGSize = CGSize(width: 390, height: 700)) -> (MarkdownDocumentView, UIWindow) {
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        let view = MarkdownDocumentView(frame: CGRect(origin: .zero, size: size), style: .preview)
        host.view.addSubview(view)
        return (view, window)
    }

    private func scroll(_ view: MarkdownDocumentView, to y: CGFloat) async throws {
        view.scrollViewForTesting.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        try await Task.sleep(for: .milliseconds(150))
    }

    func testSlotIsPlacedFollowsScrollAndRebuilds() async throws {
        let state = SlotState()
        state.heights = ["a": 120]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        view.setMarkdown(paragraphs("上", 6) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("下", 40),
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        let frame = try XCTUnwrap(view.slotFramesForTesting["a"], "槽没摆上")
        XCTAssertEqual(frame.height, 120, accuracy: 1)
        let live = try XCTUnwrap(view.liveSlotViewForTesting("a"))
        XCTAssertTrue(live.superview === view.scrollViewForTesting, "槽的视图要在滚动视图里，跟着滚")
        XCTAssertEqual(live.frame, frame)

        try await scroll(view, to: frame.maxY + 2_000)
        await waitUntil { !view.liveSlotIDsForTesting.contains("a") }
        XCTAssertFalse(view.liveSlotIDsForTesting.contains("a"), "滚远了还留着视图")
        try await scroll(view, to: max(0, frame.minY - 100))
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        XCTAssertEqual(view.liveSlotViewForTesting("a")?.frame, frame, "重建后位置变了")
        XCTAssertGreaterThanOrEqual(state.builds, 2)
    }

    func testHeightChangeMovesContentBelow() async throws {
        let state = SlotState()
        state.heights = ["a": 100, "b": 80]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        view.setMarkdown(paragraphs("上", 1) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("中", 1)
                         + "\n\n" + MarkdownDocumentSlot.markdown(id: "b") + "\n\n" + paragraphs("下", 20),
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting == ["a", "b"] }
        let gap = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - XCTUnwrap(view.slotFramesForTesting["a"]).minY
        state.heights["a"] = 240
        await waitUntil {
            guard let a = view.slotFramesForTesting["a"], let b = view.slotFramesForTesting["b"] else { return false }
            return a.height > 200 && b.minY - a.minY > gap + 100
        }
        let a = try XCTUnwrap(view.slotFramesForTesting["a"])
        let b = try XCTUnwrap(view.slotFramesForTesting["b"])
        XCTAssertEqual(a.height, 240, accuracy: 1, "内容变高了，槽没跟着变高")
        XCTAssertEqual(b.minY - a.minY - gap, 140, accuracy: 2, "下面的槽没往下挪同样的高度")
    }

    /// 视口上面（拆掉了）的槽变高：读者看着的那一块不跳。
    func testReaderPlaceHoldsWhenASlotAboveChanges() async throws {
        let state = SlotState()
        state.heights = ["a": 100, "b": 60]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        view.setMarkdown(paragraphs("上", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n" + paragraphs("中", 30)
                         + "\n\n" + MarkdownDocumentSlot.markdown(id: "b") + "\n\n" + paragraphs("下", 20),
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.slotFramesForTesting["b"] != nil }
        let far = try XCTUnwrap(view.slotFramesForTesting["b"])
        try await scroll(view, to: far.minY - 200)
        await waitUntil { view.liveSlotIDsForTesting.contains("b") && !view.liveSlotIDsForTesting.contains("a") }
        let onScreen = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - view.scrollViewForTesting.contentOffset.y
        state.heights["a"] = 400
        view.refreshSlots(["a"])
        await waitUntil { (view.slotSizeForTesting("a")?.height ?? 0) > 350 }
        try await Task.sleep(for: .milliseconds(200))
        let after = try XCTUnwrap(view.slotFramesForTesting["b"]).minY - view.scrollViewForTesting.contentOffset.y
        XCTAssertEqual(after, onScreen, accuracy: 2, "上面的槽变高，读者看着的那一块跳了")
    }

    func testCopySkipsSlotAndGesturesLeaveSlotTouches() async throws {
        let state = SlotState()
        state.heights = ["a": 90]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        view.setMarkdown("槽上面的字 Alpha。\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n槽下面的字 Omega。\n",
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        try await Task.sleep(for: .milliseconds(200))

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        view.pasteboard = pasteboard
        view.selectAll(nil)
        view.copy(nil)
        let copied = pasteboard.string ?? ""
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("Omega"), copied)
        XCTAssertFalse(copied.contains("uterm-slot") || copied.contains("按我"), copied)

        let live = try XCTUnwrap(view.liveSlotViewForTesting("a"))
        // 槽里的按钮收得到点击：点在按钮上，命中的是槽里的视图；文档自己的点按、长按不收这一下。
        // 从文档视图往下找（探针窗口是透明的，窗口自己的 hitTest 一律不收）：画布在上面但不接触摸。
        let point = live.convert(CGPoint(x: live.bounds.midX, y: 12), to: view)
        let hit = view.hitTest(point, with: nil)
        XCTAssertTrue(hit?.isDescendant(of: live) == true, "点击落不到槽里：\(String(describing: hit))")
        XCTAssertFalse(view.documentGesturesReceive(touchOn: hit), "文档的点按、长按抢了槽里的触摸")
        XCTAssertTrue(view.documentGesturesReceive(touchOn: view.scrollViewForTesting))

        let children = view.accessibilityChildrenForTesting
        let index = try XCTUnwrap(children.firstIndex { ($0 as? UIView) === live }, "读屏看不到槽")
        XCTAssertGreaterThan(index, 0)
    }

    /// 选区盖过槽时，槽那一块不铺选中的底色。iOS 的画布在槽上面，铺了的话整张卡片都蒙上一层（2026-12-20 用户在 Mac 上报）。
    func testSelectionDoesNotPaintOverTheSlot() async throws {
        let state = SlotState()
        state.heights = ["a": 90]
        let source = Source(state: state)
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        view.slotSource = source
        view.setMarkdown("槽上面的字 Alpha。\n\n" + MarkdownDocumentSlot.markdown(id: "a") + "\n\n槽下面的字 Omega。\n",
                         isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("a") }
        let slot = try XCTUnwrap(view.slotFramesForTesting["a"])
        func painted(_ rect: CGRect) -> Double? {
            guard view.frameIsCurrent, let shot = MetalShot(view.canvasLayer) else { return nil }
            let scale = CGFloat(shot.width) / view.bounds.width, top = view.scrollViewForTesting.contentOffset.y
            let rows = max(0, Int((rect.minY - top) * scale))..<min(shot.height, Int((rect.maxY - top) * scale))
            let columns = max(0, Int(rect.minX * scale))..<min(shot.width, Int(rect.maxX * scale))
            let count = rows.reduce(0) { sum, y in sum + columns.count(where: { shot.alpha($0, y) > 0 }) }
            return Double(count) / Double(max(rows.count * columns.count, 1))
        }
        view.selectAll(nil)
        let text = CGRect(x: slot.minX, y: slot.minY - 60, width: 100, height: 60)
        await waitUntil { (painted(text) ?? 0) > 0.3 }
        XCTAssertGreaterThan(try XCTUnwrap(painted(text)), 0.3, "字的选中底色没画，用例不作数")
        XCTAssertEqual(try XCTUnwrap(painted(slot.insetBy(dx: 0, dy: -3))), 0, "槽上蒙了选中的底色")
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
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        let markdown = (0..<40).map { paragraphs("第 \($0) 组", 2) + "\n\n" + MarkdownDocumentSlot.markdown(id: "r\($0)") }
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        await waitUntil { !view.liveSlotIDsForTesting.isEmpty }
        var hosts: Set<ObjectIdentifier> = []
        var ids: Set<String> = []
        for y in Array(stride(from: CGFloat(0), through: 4_000, by: 90)) + stride(from: CGFloat(4_000), through: 0, by: -90) {
            let scrollView = view.scrollViewForTesting
            scrollView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            view.layoutIfNeeded()
            let viewport = scrollView.bounds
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
        let children = view.accessibilityChildrenForTesting.compactMap { $0 as? UIView }
        for spare in spares {
            XCTAssertTrue(spare.isHidden)
            XCTAssertFalse(children.contains { $0 === spare }, "藏着的还在读屏里")
            let point = spare.convert(CGPoint(x: spare.bounds.midX, y: spare.bounds.midY), to: window)
            XCTAssertFalse(window.hitTest(point, with: nil)?.isDescendant(of: spare) == true, "藏着的还接点击")
            XCTAssertTrue(view.documentGesturesReceive(touchOn: spare), "藏着的还让文档的手势让开")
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

    /// 带状态的槽不重用：展开一张、滚远了再滚回来照旧是重建（收着），展开也不会带到别的槽上。
    func testStatefulSlotsAreRebuiltNotReused() async throws {
        let source = ReusingSource()
        let (view, window) = makeView()
        defer { window.isHidden = true }
        view.slotSource = source
        let markdown = (0..<12).map { paragraphs("第 \($0) 组", 5) + "\n\n" + MarkdownDocumentSlot.markdown(id: "s\($0)") }
        view.setMarkdown(markdown.joined(separator: "\n\n"), isNewDocument: true, scrollsToEnd: false)
        await waitUntil { view.liveSlotIDsForTesting.contains("s0") }
        let first = try XCTUnwrap(view.liveSlotViewForTesting("s0"))
        source.model.expand = "s0"
        await waitUntil { view.slotSizeForTesting("s0")?.height == 90 }
        XCTAssertEqual(view.slotSizeForTesting("s0")?.height, 90, "没展开，用例不作数")
        source.model.expand = nil
        try await scroll(view, to: 3_000)
        await waitUntil { !view.liveSlotIDsForTesting.contains("s0") }
        XCTAssertTrue(view.spareSlotViewsForTesting.isEmpty, "带状态的槽也留着重用了")
        for id in view.liveSlotIDsForTesting { XCTAssertEqual(view.slotSizeForTesting(id)?.height, 40, "\(id) 带上了别的槽的展开") }
        try await scroll(view, to: 0)
        await waitUntil { view.slotSizeForTesting("s0")?.height == 40 }
        XCTAssertEqual(view.slotSizeForTesting("s0")?.height, 40, "重建后该是收着的")
        XCTAssertFalse(view.liveSlotViewForTesting("s0") === first)
    }
}
