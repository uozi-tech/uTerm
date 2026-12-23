import AppKit
@testable import uTerm

extension NSScrollView {
    /// 触控板式的一次滚动：began → 一串 changed → ended，事件直接交给这个滚动视图。`up` 是往上翻多少点。
    ///
    /// 用真的滚轮事件而不是直接挪 clip view：SwiftUI 的 `ScrollView` 停在底部（`defaultScrollAnchor(.bottom)`）时，
    /// 直接挪的位置下一次更新就被它拽回去，而且 `onScrollPhaseChange` 收不到，界面以为用户没动。
    @MainActor
    func simulateTrackpadScroll(up: Int, step: Int32 = 40) async throws {
        userScroll(0, phase: 1)   // began
        for _ in 0..<max(1, up / Int(step)) {
            try await Task.sleep(for: .milliseconds(8))
            userScroll(Int(step), phase: 2)   // changed
        }
        try await Task.sleep(for: .milliseconds(8))
        userScroll(0, phase: 4)   // ended
    }

    /// 用户滚的一个事件（往上翻为正）。`phase`：0 = 鼠标滚轮，1 / 2 / 4 = 触控板手势的开头 / 中间 / 结束。
    ///
    /// Metal 文档（`MarkdownDocumentView`）照真 App 里的样子来：鼠标滚轮先过 `DocumentWheelRouter` 再给滚动视图；
    /// 触控板手势只有开头过它，之后是 AppKit 自己接管（responsive scrolling）、前后各发一个 live scroll 通知。
    /// 接管的那一段从事件队列外面读事件，合成的喂不进去，这里用不带 phase 的滚轮事件挪同样多。
    @MainActor
    func userScroll(_ delta: Int, phase: Int64 = 0) {
        guard superview is MarkdownDocumentView else {
            if let event = Self.wheelEvent(delta, phase: phase) { scrollWheel(with: event) }
            return
        }
        if phase == 0 || phase == 1, let event = Self.wheelEvent(delta, phase: phase),
           DocumentWheelRouter.takes(event, over: self) { return }
        if phase == 1 { NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: self) }
        if delta != 0, let event = Self.wheelEvent(delta, phase: 0) { scrollWheel(with: event) }
        if phase == 4 { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: self) }
    }

    private static func wheelEvent(_ delta: Int, phase: Int64) -> NSEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(delta), wheel2: 0, wheel3: 0) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        return NSEvent(cgEvent: event)
    }
}
