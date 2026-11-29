import XCTest
@testable import uTerm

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
