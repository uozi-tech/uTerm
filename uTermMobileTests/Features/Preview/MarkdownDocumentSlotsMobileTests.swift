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

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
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
}
