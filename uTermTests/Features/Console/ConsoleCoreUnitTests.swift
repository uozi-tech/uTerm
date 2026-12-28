import AppKit
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 控制台的对话里拖文件进来当附件：落点是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`
/// （松手后要多等约 300ms 才结束拖动）。套路见 `DropLayerTesting`。
@MainActor
final class ConsoleDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    func testDroppingFilesOntoTheChatIsTakenByAnAppKitLayer() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appendingPathComponent("notes.md")
        try Data("# notes\n".utf8).write(to: notes)

        let hub = ConsoleChatHub(consoleID: UUID(),
                                 storage: ConsoleChatStorage(directory: directory.appendingPathComponent("chat")))
        let (window, host) = T.host(ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}),
                                    size: NSSize(width: 760, height: 520))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let layer = try XCTUnwrap(T.descendants(of: host).first { $0 is FileDropView }, "整个对话一个收文件的落点")
        XCTAssertEqual(layer.convert(layer.bounds, to: nil).size, host.bounds.size, "落点铺满整个对话")
        let pasteboard = T.pasteboard(self, objects: [notes as NSURL])
        let middle = T.point(in: layer, y: 0.4)
        XCTAssertTrue(AppKitDropProbe.destination(in: window, at: middle, pasteboard: pasteboard)?.isDescendant(of: layer) == true)
        XCTAssertEqual(T.drop(in: window, at: middle, pasteboard: pasteboard),
                       .init(operation: .copy, accepted: true))
    }
}

/// 聊天顶部「待你处理 ↑」的判定：哪些卡片算等你处理、哪些在视口上面、先跳哪张。
final class ConsolePendingCardsTests: XCTestCase {
    private func message(_ id: String) -> ConsoleChatItem {
        ConsoleChatItem(id: id, date: .now, role: .claude, kind: .message, text: id, attachments: [])
    }

    private func plan(_ id: String, handled: Bool) -> ConsoleChatItem {
        var item = message(id)
        item.kind = .plan
        item.plan = ConsolePlanCard(planID: id, title: id, items: [ConsolePlanItem(key: "a", summary: "a")])
        if handled {
            item.itemStates = ["a": ConsoleItemState(status: ConsoleWire.ItemStatus.approved)]
        }
        return item
    }

    private func permission(_ id: String, verdict: String?) -> ConsoleChatItem {
        var item = message(id)
        item.kind = .permission
        item.permission = ConsolePermissionRequest(requestID: id, toolName: "Bash", description: "x", inputPreview: nil)
        item.verdict = verdict
        return item
    }

    func testOnlyUnhandledPlansAndUnansweredPermissionsNeedAction() {
        XCTAssertTrue(ConsolePendingCards.needsAction(plan("p", handled: false)))
        XCTAssertFalse(ConsolePendingCards.needsAction(plan("p", handled: true)))
        XCTAssertTrue(ConsolePendingCards.needsAction(permission("q", verdict: nil)))
        XCTAssertFalse(ConsolePendingCards.needsAction(permission("q", verdict: "allow")))
        XCTAssertFalse(ConsolePendingCards.needsAction(message("m")))
    }

    func testCardsAboveTheViewportNearestFirst() {
        let items = [plan("p1", handled: false), message("m1"), permission("q1", verdict: nil),
                     plan("p2", handled: true), message("m2"), plan("p3", handled: false), message("m3")]
        XCTAssertEqual(ConsolePendingCards.above(in: items, visible: ["m2", "p3"]), ["q1", "p1"],
                       "视口里的那张（p3）不算，处理过的（p2）不算，近的在前")
        XCTAssertEqual(ConsolePendingCards.above(in: items, visible: ["p1", "m1"]), [], "最上面就在视口里：没有")
        XCTAssertEqual(ConsolePendingCards.above(in: items, visible: []), [], "还没排版：不显示")
    }
}

/// 往上翻着时来了几条新的（聊天底部的「新消息 ↓」，2026-11-29 用户报：手机上新消息来了不滚到底，可能是翻上去了一点）。
final class ConsoleUnseenMessagesTests: XCTestCase {
    private func item(_ id: String, _ kind: ConsoleChatItem.Kind = .message, role: ConsoleChatItem.Role = .claude)
        -> ConsoleChatItem {
        ConsoleChatItem(id: id, role: role, kind: kind, text: id)
    }

    func testCountsWhatCameAfterTheLastSeenMessage() {
        let items = [item("a"), item("b"), item("c"), item("d", .plan), item("e", .notify)]
        XCTAssertEqual(ConsoleUnseenMessages.count(in: items, after: "e"), 0, "看到的就是最后一条")
        XCTAssertEqual(ConsoleUnseenMessages.count(in: items, after: "b"), 3, "回复、卡片、提醒都算")
        XCTAssertEqual(ConsoleUnseenMessages.count(in: items, after: nil), 0, "没记下看到哪条：不显示")
    }

    func testStatusLinesDoNotCount() {
        let items = [item("a"), item("s", .status, role: .system), item("b")]
        XCTAssertEqual(ConsoleUnseenMessages.count(in: items, after: "a"), 1, "「Claude 已连上聊天」不算新消息")
        XCTAssertEqual(ConsoleUnseenMessages.count(in: [item("a"), item("s", .status, role: .system)], after: "a"), 0)
    }

    func testTrimmedLastSeenCountsEverything() {
        let items = [item("x"), item("y")]
        XCTAssertEqual(ConsoleUnseenMessages.count(in: items, after: "gone"), 2, "看到的那条被裁掉了：全算新的")
    }
}
