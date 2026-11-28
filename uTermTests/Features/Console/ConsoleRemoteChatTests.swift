import XCTest
@testable import uTerm

/// 设备上看配对的 Mac 上的控制台（`ConsoleRemoteChat`，两端共用）：按版本号增量合并、整份重来、同时只同步一次、
/// 做完操作跟着取一次。Mac 是假的（记下请求、按脚本回复）；真链路走一遍在 `RemoteConsoleTests`。
@MainActor
final class ConsoleRemoteChatTests: XCTestCase {
    private let console = UUID()

    private func item(_ id: String, _ text: String, role: ConsoleChatItem.Role = .claude) -> ConsoleChatItem {
        ConsoleChatItem(id: id, date: Date(timeIntervalSince1970: 1_795_000_000), role: role, kind: .message, text: text)
    }

    func test_reset_replaces_and_delta_merges_by_id() {
        let chat = ConsoleRemoteChat(consoleID: console) { _ in throw RemoteProtocolError.closed }
        chat.apply(RemoteConsoleReply(requestID: UUID(), revision: 10, items: [item("a", "一"), item("b", "二")],
                                      reset: true, hasEarlier: true))
        XCTAssertEqual(chat.items.map(\.text), ["一", "二"])
        XCTAssertTrue(chat.hasEarlier)

        // 改了一条（送达、卡片状态）就地换掉，新的一条接在后面。
        chat.apply(RemoteConsoleReply(requestID: UUID(), revision: 12, items: [item("a", "一（改）"), item("c", "三")],
                                      reset: false))
        XCTAssertEqual(chat.items.map(\.text), ["一（改）", "二", "三"])

        chat.apply(RemoteConsoleReply(requestID: UUID(), revision: 20, items: [item("z", "清空后")], reset: true))
        XCTAssertEqual(chat.items.map(\.text), ["清空后"], "聊天清空过：整份重来")
        XCTAssertFalse(chat.hasEarlier)
    }

    /// 第一次取最近一页（不带 since），之后带着手上的版本号只取变了的；版本号没变不去取。
    func test_sync_asks_only_for_what_changed() async {
        var requests: [RemoteConsoleRequest] = []
        var revision: Int64 = 5
        let chat = ConsoleRemoteChat(consoleID: console) { request in
            requests.append(request)
            revision += 1
            return RemoteConsoleReply(requestID: request.requestID, revision: revision,
                                      items: [self.item("m\(revision)", "第 \(revision) 条")], reset: request.since == nil)
        }
        await chat.sync()
        XCTAssertFalse(chat.isLoading)
        XCTAssertNil(requests.last?.since)
        XCTAssertEqual(requests.last?.knownAction, .history)

        await chat.sync()
        XCTAssertEqual(requests.last?.since, 6)
        XCTAssertEqual(chat.items.count, 2)

        let before = requests.count
        chat.listed(revision: 7)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests.count, before, "列表里的版本号不比手上的新：不取")
        chat.listed(revision: 9)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(requests.count, before + 1)
    }

    /// 发消息、按卡片、答权限：请求带对字段，做完跟着取一次；没做成的原因留给界面。
    func test_actions_send_the_right_fields_and_resync() async {
        var requests: [RemoteConsoleRequest] = []
        var fails = false
        let chat = ConsoleRemoteChat(consoleID: console) { request in
            requests.append(request)
            if fails, request.knownAction != .history { throw RemoteAttachError.rejected("Mac 上没有这个控制台了") }
            return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: [], reset: true)
        }
        let card = item("card", "计划")
        let sent = await chat.send(text: "  批准 2155 \n", files: [.init(name: "a.png", data: Data([1]))])
        XCTAssertTrue(sent)
        XCTAssertEqual(requests.map(\.action), ["send", "history"])
        XCTAssertEqual(requests.first?.text, "批准 2155")
        XCTAssertEqual(requests.first?.files?.first?.name, "a.png")
        let empty = await chat.send(text: "   ")
        XCTAssertFalse(empty, "没字也没附件：不发")

        requests = []
        await chat.planAction(item: card, key: "pr#1", action: .edit, draft: "LGTM")
        XCTAssertEqual(requests.first?.knownAction, .planAction)
        XCTAssertEqual(requests.first?.item, "card")
        XCTAssertEqual(requests.first?.key, "pr#1")
        XCTAssertEqual(requests.first?.planAction, "edit")
        XCTAssertEqual(requests.first?.draft, "LGTM")

        requests = []
        await chat.planAction(item: card, key: "probe_config", action: .choose, option: "hide")
        XCTAssertEqual(requests.first?.planAction, "choose")
        XCTAssertEqual(requests.first?.option, "hide")

        requests = []
        await chat.answerPermission(item: card, allow: true)
        XCTAssertEqual(requests.first?.allow, true)

        fails = true
        let failed = await chat.send(text: "x")
        XCTAssertFalse(failed)
        XCTAssertEqual(chat.error, "Mac 上没有这个控制台了")
        XCTAssertEqual(chat.pending, 0)
    }

    /// 附件取过一次就留着。
    func test_attachment_is_fetched_once() async {
        var fetches = 0
        let chat = ConsoleRemoteChat(consoleID: console) { request in
            fetches += 1
            return RemoteConsoleReply(requestID: request.requestID, data: Data([7, 7]))
        }
        let info = ConsoleAttachmentInfo(id: "img1", name: "a.png", mime: "image/png", size: 2, kind: "image")
        let first = await chat.attachment(info)
        let second = await chat.attachment(info)
        XCTAssertEqual(first, Data([7, 7]))
        XCTAssertEqual(second, Data([7, 7]))
        XCTAssertEqual(fetches, 1)
        let huge = ConsoleAttachmentInfo(id: "big", name: "b.mov", mime: "video/quicktime",
                                         size: Int64(RemoteConsoleLimits.attachmentBytes) + 1, kind: "file")
        let none = await chat.attachment(huge)
        XCTAssertNil(none, "太大：不经链路取")
        XCTAssertEqual(fetches, 1)
    }
}
