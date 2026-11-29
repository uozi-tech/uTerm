import XCTest
@testable import uTerm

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
