import SwiftUI
import XCTest
@testable import uTermMobile

/// 2026-12-04 用户报（Duo 横屏录屏）：点控制台的输入框，键盘还没动，输入框先往上跳 21pt，停 230ms 才跟着键盘上去。
/// 原因是底边距按「聚焦没有」在 −13（压进 Home 条那一截）和 +8（贴着键盘）之间切，聚焦是当场的，键盘晚一拍才起。
/// 这里在真窗口里挂真的输入框：聚焦本身不动它的位置，键盘起来、收回去时才换边距。
@MainActor
final class MobileConsoleKeyboardDockTests: XCTestCase {
    /// 模拟的 Home 条安全区。
    private static let homeBar: CGFloat = 34

    @MainActor @Observable
    final class Probe {
        /// 安全区下沿、输入框下沿（全局坐标）。
        var safeBottom: CGFloat = 0
        var composerBottom: CGFloat = 0
        var focused = false
        /// 输入框下沿在安全区下沿上面多少（负的 = 压进安全区）。
        var paddingBelowComposer: CGFloat { safeBottom - composerBottom }
    }

    struct Harness: View {
        let chat: ConsoleRemoteChat
        let probe: Probe
        @FocusState private var focused: Bool

        var body: some View {
            ZStack {
                Color.clear
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { probe.safeBottom = $0 }
                Color.clear
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        MobileConsoleComposer(chat: chat, focused: $focused)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { probe.composerBottom = $0 }
                            .modifier(MobileConsoleComposerDock(bottomSafeArea: MobileConsoleKeyboardDockTests.homeBar))
                    }
            }
            .safeAreaPadding(.bottom, MobileConsoleKeyboardDockTests.homeBar)
            .onChange(of: focused, initial: true) { _, value in probe.focused = value }
        }
    }

    func testFocusAloneDoesNotMoveTheComposerButTheKeyboardDoes() async throws {
        let probe = Probe()
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: [], reset: true)
        }
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 500),
                                                 placement: .visibleOnScreen, isolateHost: true,
                                                 rootView: AnyView(Harness(chat: chat, probe: probe)))
        defer { MobileProbeWindow.closeAll() }
        try await settle(window)
        XCTAssertEqual(probe.paddingBelowComposer, -13, accuracy: 0.5, "键盘没弹：压进 Home 条那一截")

        // 空的 inputView：聚焦了但系统键盘不出来，单看「聚焦」这一件事。
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        textView.inputView = UIView()
        XCTAssertTrue(textView.becomeFirstResponder(), "聚焦控制台输入框")
        try await settle(window)
        XCTAssertTrue(probe.focused)
        XCTAssertEqual(probe.paddingBelowComposer, -13, accuracy: 0.5, "只是聚焦、键盘没起来：输入框不动")

        let screen = try XCTUnwrap(window.windowScene?.screen)
        postKeyboard(height: 336, on: screen)
        try await settle(window)
        XCTAssertEqual(probe.paddingBelowComposer, 8, accuracy: 0.5, "键盘起来：离键盘 8")

        postKeyboard(height: 0, on: screen)
        try await settle(window)
        XCTAssertEqual(probe.paddingBelowComposer, -13, accuracy: 0.5, "键盘收回：回到 Home 条那一截")
        XCTAssertTrue(probe.focused, "键盘收回时焦点还在（外接键盘、别处收了键盘）：位置看键盘，不看焦点")
    }

    func testKeyboardCountsOnlyWhenItTakesTheBottomOfTheScreen() {
        func up(_ minY: CGFloat) -> Bool {
            MobileConsoleComposerDock.keyboardTakesBottom(frame: CGRect(x: 0, y: minY, width: 400, height: 900 - minY),
                                                         screenHeight: 900)
        }
        XCTAssertTrue(up(564), "系统键盘")
        XCTAssertTrue(up(845), "外接键盘时底下那条快捷栏：安全区也是它，不能压进去")
        XCTAssertFalse(up(900), "收到屏幕外")
        XCTAssertFalse(up(1236))
    }

    private func postKeyboard(height: CGFloat, on screen: UIScreen) {
        let frame = CGRect(x: 0, y: screen.bounds.height - height, width: screen.bounds.width, height: max(height, 336))
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: frame])
    }

    private func settle(_ window: UIWindow) async throws {
        try await Task.sleep(for: .milliseconds(600))
        window.layoutIfNeeded()
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }
}
