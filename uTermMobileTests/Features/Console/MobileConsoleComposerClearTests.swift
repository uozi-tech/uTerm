import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 控制台输入框：发出去之后要清空。
///
/// 2026-11-29 用户截图（Duo，拼音键盘）：发了 `/compact`，聊天里已经出现、Mac 也已读，输入框里还留着 `/compact`，发送键是灰的
/// （绑定的文字已经是空的，输入框里那个 `UITextView` 没跟着清）。这里在真窗口里挂真的 `MobileConsoleComposer`，往它的
/// `UITextView` 打字（含输入法还没上屏的那段），走发送，等 Mac 回了再看输入框里还剩什么。
@MainActor
final class MobileConsoleComposerClearTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    @Observable
    final class Trigger {
        var sends = 0
    }

    private struct Harness: View {
        let chat: ConsoleRemoteChat
        let trigger: Trigger
        @FocusState private var focused: Bool
        var body: some View {
            VStack {
                Spacer()
                MobileConsoleComposer(chat: chat, focused: $focused, sendSignal: trigger.sends)
            }
        }
    }

    /// 假的 Mac：记下发来的文字，回「做完了」；取记录回空的一页。
    private final class FakeMac {
        var sent: [String] = []
        /// Claude 还要出字的轮数：每取一次 Mac 都已经又变了，列表推来更新的版本号（一轮约 60 ms）。
        var busyRounds = 0
        var revision: Int64 = 1
        weak var chat: ConsoleRemoteChat?
        func perform(_ request: RemoteConsoleRequest) -> RemoteConsoleReply {
            switch request.knownAction {
            case .history:
                if busyRounds > 0 {
                    busyRounds -= 1
                    revision += 1
                    let next = revision + 1
                    Task { @MainActor [weak chat] in chat?.listed(revision: next) }
                }
                return RemoteConsoleReply(requestID: request.requestID, revision: revision, items: [], reset: true,
                                          hasEarlier: false)
            case .send:
                sent.append(request.text ?? "")
                // 发 `/compact` 这种：Claude 收到就开始一直出字。
                if request.text == "/compact" { busyRounds = 80 }
                return .done(request)
            default:
                return .done(request)
            }
        }
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }

    private func mount() async throws -> (FakeMac, Trigger, UITextView) {
        let mac = FakeMac()
        let trigger = Trigger()
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            // 先办（Mac 那边又变了的通知在回复之前到），再等一来一回。
            let reply = mac.perform(request)
            try? await Task.sleep(for: .milliseconds(60))
            return reply
        }
        mac.chat = chat
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 300),
                                                 placement: .visibleOnScreen, isolateHost: true,
                                                 rootView: AnyView(Harness(chat: chat, trigger: trigger)))
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        XCTAssertTrue(textView.becomeFirstResponder(), "聚焦控制台输入框")
        try await Task.sleep(for: .milliseconds(250))
        return (mac, trigger, textView)
    }

    private func waitUntilCleared(_ textView: UITextView, _ mac: FakeMac) async throws {
        for _ in 0..<100 {
            if !mac.sent.isEmpty, textView.text.isEmpty { return }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func testSendingClearsTheField() async throws {
        let (mac, trigger, textView) = try await mount()
        textView.insertText("/compact")
        try await Task.sleep(for: .milliseconds(200))

        trigger.sends += 1
        try await waitUntilCleared(textView, mac)
        XCTAssertEqual(mac.sent, ["/compact"])
        XCTAssertEqual(textView.text, "", "发出去之后输入框清空")
    }

    /// 发的这条让 Claude 一直出字（`/compact`）：Mac 一直在变，输入框照样马上清空（2026-11-29 截图里一直留着 `/compact`、发送键灰着）。
    func testSendingWhileClaudeKeepsWritingClearsTheField() async throws {
        let (mac, trigger, textView) = try await mount()
        textView.insertText("/compact")
        try await Task.sleep(for: .milliseconds(200))

        let start = ContinuousClock.now
        trigger.sends += 1
        try await waitUntilCleared(textView, mac)
        let waited = ContinuousClock.now - start
        XCTAssertEqual(mac.sent, ["/compact"])
        XCTAssertEqual(textView.text, "", "Mac 一直在变也要清空输入框")
        XCTAssertLessThan(waited, .milliseconds(1500), "发出去一来一回就清空，不等 Claude 停下来（等了 \(waited)）")
    }

    /// 拼音等输入法：最后一段还没上屏（marked text）就按了发送。
    func testSendingWithUncommittedInputMethodTextClearsTheField() async throws {
        let (mac, trigger, textView) = try await mount()
        textView.insertText("/")
        textView.setMarkedText("compact", selectedRange: NSRange(location: 7, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(textView.markedTextRange, "输入法那一段还没上屏")

        trigger.sends += 1
        try await waitUntilCleared(textView, mac)
        XCTAssertEqual(mac.sent, ["/compact"])
        XCTAssertEqual(textView.text, "", "发出去之后输入框清空，输入法没上屏的那段也不留")

        // 清空之后接着打字，发出去的是新打的，不夹着上一条。
        textView.insertText("next")
        try await Task.sleep(for: .milliseconds(200))
        trigger.sends += 1
        for _ in 0..<100 where mac.sent.count < 2 { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(mac.sent.last, "next")
    }
}
