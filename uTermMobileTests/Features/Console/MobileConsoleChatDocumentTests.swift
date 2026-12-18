import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 控制台的聊天整段一个 Metal 文档（共享的 `ConsoleChatFeed`）：几条消息的字能一起选；长按 Claude 的消息在选字的菜单里
/// 多一项「拷贝文字」，长按你的消息那个气泡只出「拷贝文字 / 编辑 / 撤回」（同原来的菜单）；拖动记录一拖就收键盘；
/// 只同步了最近一页时最上面一行「更早的记录在 Mac 上看」。
@MainActor
final class MobileConsoleChatDocumentTests: XCTestCase {
    private func chat(_ items: [ConsoleChatItem], hasEarlier: Bool = false) -> ConsoleRemoteChat {
        ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: items, reset: true, hasEarlier: hasEarlier)
        }
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func document(in root: UIView) -> MarkdownDocumentView? {
        if let view = root as? MarkdownDocumentView { return view }
        for child in root.subviews { if let found = document(in: child) { return found } }
        return nil
    }

    func testSelectsAcrossMessagesAndLongPressMenus() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let chat = chat([
            ConsoleChatItem(id: "u1", date: date, role: .user, kind: .message, text: "第一个问题"),
            ConsoleChatItem(id: "c1", date: date, role: .claude, kind: .message, text: "第一条回答 Alpha。"),
            ConsoleChatItem(id: "u2", date: date, role: .user, kind: .message, text: "第二个问题"),
            ConsoleChatItem(id: "c2", date: date, role: .claude, kind: .message, text: "第二条回答 Omega。"),
        ], hasEarlier: true)
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { window.isHidden = true }
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = document(in: host.view)
            return found?.hasDocument == true && found?.pageRectForTesting(ofText: "Omega") != nil
        }
        let view = try XCTUnwrap(found, "聊天区不是一个 Metal 文档")
        XCTAssertEqual(view.keyboardDismissMode, .onDrag, "拖动聊天记录一拖就收键盘（同原来）")
        XCTAssertTrue(view.sourceText.contains("更早的记录在 Mac 上看") || view.accessibilityChildrenForTesting.contains {
            ($0 as? NSObject)?.accessibilityLabel?.contains("更早的记录在 Mac 上看") == true
        }, "只同步了最近一页：最上面一行说明")

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        view.pasteboard = pasteboard
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        view.dragSelectForTesting(from: CGPoint(x: first.minX + 1, y: first.midY),
                                  to: CGPoint(x: last.maxX - 1, y: last.midY))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string, "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("第二个问题") && copied.contains("Omega"), copied)
        view.tapForTesting(at: CGPoint(x: first.midX, y: first.midY))

        // Claude 的消息：照常选字，菜单里多一项「拷贝文字」。
        let claude = view.pressMenuForTesting(at: CGPoint(x: first.minX + 4, y: first.midY))
        XCTAssertFalse(claude.only)
        XCTAssertEqual(claude.titles, ["拷贝文字"])

        // 你的消息那个气泡：只出「拷贝文字 / 编辑 / 撤回」。
        let question = try XCTUnwrap(view.pageRectForTesting(ofText: "第二个问题"))
        let user = view.pressMenuForTesting(at: CGPoint(x: question.maxX - 10, y: question.midY))
        XCTAssertTrue(user.only, "长按气泡不该开始选字")
        XCTAssertEqual(user.titles, ["拷贝文字", ConsoleCopy.editMessage, ConsoleCopy.recallMessage])
    }
}
