import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 计划卡片的「其他」就在卡片里写，不弹单子（2026-12-20 用户提）：展开、拿到焦点、键盘起来之后输入框整个露在键盘上面，
/// 交出去的请求带着写的字。规则本身（没收下不丢字等）在 Mac 的 `ConsolePlanAnswerInlineTests`（同一份 `ConsolePlanAnswers`）。
@MainActor
final class MobileConsolePlanAnswerInlineTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    func testOtherOpensInsideTheCardAboveTheKeyboard() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var items = (0 ..< 20).map { index in
            ConsoleChatItem(id: "c\(index)", date: date, role: .claude, kind: .message, text: "第 \(index) 条回答。\n\n多一段字。")
        }
        let plan = ConsolePlanCard(planID: "P1", title: "排查", items: [
            ConsolePlanItem(key: "choice", summary: "导出超时怎么处理", options: [
                ConsolePlanOption(id: "stream", label: "流式导出", detail: "接口不变"),
                ConsolePlanOption(id: "job", label: "后台任务", detail: "导出完发通知"),
            ]),
            ConsolePlanItem(key: "plain", summary: "关闭：判为重复", draft: "感谢反馈"),
        ])
        let card = ConsoleChatItem(id: "card", date: date, role: .claude, kind: .plan, text: plan.title, plan: plan)
        items.append(card)
        var requests: [RemoteConsoleRequest] = []
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            requests.append(request)
            return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: items, reset: true)
        }
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        host.safeAreaRegions = .all
        window.makeKey()
        let slotID = ConsoleChatFeed.Slot.plan("card").id
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = host.view.metalDocuments().first
            return found?.liveSlotIDsForTesting.contains(slotID) == true
        }
        let view = try XCTUnwrap(found)
        let slot = try XCTUnwrap(view.liveSlotViewForTesting(slotID), "计划卡片没嵌进文档")
        let feed = try XCTUnwrap(view.slotSource as? ConsoleChatFeed)
        let before = try XCTUnwrap(view.slotSizeForTesting(slotID)).height

        var keyboard: CGRect?
        let observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil,
                                                              queue: .main) { note in
            let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            MainActor.assumeIsolated { keyboard = frame }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let id = ConsolePlanAnswers.ID(itemID: "card", key: "choice")
        feed.planAnswers.open(id)
        await waitUntil { self.textView(in: slot)?.isFirstResponder == true }
        let field = try XCTUnwrap(textView(in: slot), "卡片里没有输入框")
        XCTAssertTrue(field.isFirstResponder, "输入框没拿到焦点")
        XCTAssertNil(host.presentedViewController, "还是弹了单子")
        field.insertText("先只给只读用户关掉")
        await waitUntil { (view.slotSizeForTesting(slotID)?.height ?? 0) > before + 20 }
        XCTAssertGreaterThan(view.slotSizeForTesting(slotID)?.height ?? 0, before + 20, "卡片没跟着变高")
        XCTAssertEqual(feed.planAnswers.text(id).wrappedValue, "先只给只读用户关掉")

        await waitUntil(.seconds(3)) { (keyboard?.height ?? 0) > 200 }
        if let keyboard, keyboard.height > 200 {
            func heldBottom() -> CGFloat {
                guard let held = feed.heldArea else { return .infinity }
                return slot.convert(held.rect, to: nil).maxY
            }
            await waitUntil { heldBottom() <= keyboard.minY + 1 }
            print(String(format: "[plan-answer] 输入区底边 %.1f，键盘顶边 %.1f", heldBottom(), keyboard.minY))
            XCTAssertLessThanOrEqual(heldBottom(), keyboard.minY + 1, "「交给 Claude」被键盘盖住了")
        } else {
            print("[plan-answer] 没弹出软键盘，键盘那一段没核")
        }

        let picture = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(data: picture, uniformTypeIdentifier: "public.png")
        attachment.name = "console-plan-answer-inline"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
            try? picture.write(to: URL(fileURLWithPath: directory).appending(path: "console-plan-answer-inline.png"))
        }

        // 收起再打开：接着写，不冲掉写了的。
        feed.planAnswers.cancel(id)
        await waitUntil { self.textView(in: slot) == nil }
        feed.planAnswers.open(id)
        await waitUntil { self.textView(in: slot)?.isFirstResponder == true }
        try XCTUnwrap(textView(in: slot)).insertText("，别的不动")
        await waitUntil { feed.planAnswers.text(id).wrappedValue.hasSuffix("别的不动") }
        XCTAssertEqual(feed.planAnswers.text(id).wrappedValue, "先只给只读用户关掉，别的不动")

        feed.planAnswers.submit(id) { await chat.planAnswer(item: card, key: "choice", text: $0) }
        await waitUntil { !feed.planAnswers.isOpen(id) }
        let sent = try XCTUnwrap(requests.first { $0.action == RemoteConsoleRequest(action: .answer, console: chat.consoleID).action })
        XCTAssertEqual(sent.text, "先只给只读用户关掉，别的不动")
        XCTAssertEqual(sent.key, "choice")
    }

    private func textView(in view: UIView) -> UITextView? {
        if let text = view as? UITextView { return text }
        return view.subviews.lazy.compactMap { self.textView(in: $0) }.first
    }
}
