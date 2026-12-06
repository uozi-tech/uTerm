import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 2026-12-05 用户报（Duo 录屏）：控制台聊天弹着键盘时点上面收起，右边的聊天记录上下抖好几下；再点输入框弹键盘，记录没跟到底部，
/// 最后几条压在键盘下面。记录里混着计划卡片（懒栈估的行高和真的差很多）。
///
/// 这里挂和 `MobileConsoleView` 同样摆法的一页（记录 + 输入区 + `MobileConsoleComposerDock` + 点记录收键盘），用真键盘、
/// 合成手指走一遍：弹键盘 → 点记录收起 → 再点输入框。收起那一段逐帧记滚动位置，来回反向就是抖；两次弹出后最后一条都要露在
/// 输入框上面。要真键盘，在真机上跑（模拟器接着硬件键盘时不弹软键盘，跳过）。
@MainActor
final class MobileConsoleKeyboardJitterTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    private struct ConsoleHarness: View {
        let chat: ConsoleRemoteChat
        @FocusState private var focused: Bool
        @State private var bottomSafeArea: CGFloat = 0

        var body: some View {
            VStack(spacing: 0) {
                // 顶栏（名字、状态），同 `MobileConsoleView`：点它也收键盘。
                Text(verbatim: "nginx-ui-console").font(.headline).frame(maxWidth: .infinity, minHeight: 60)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { focused = false }, isEnabled: focused)
                MobileConsoleTranscript(chat: chat)
                    .simultaneousGesture(TapGesture().onEnded { focused = false }, isEnabled: focused)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        MobileConsoleComposer(chat: chat, focused: $focused)
                            .padding(.horizontal, 10)
                            .modifier(MobileConsoleComposerDock(bottomSafeArea: bottomSafeArea))
                    }
            }
            .background(M.bg)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        }
    }

    /// 每帧记一次滚动位置与内容高。
    private final class FrameSampler: NSObject {
        let scroll: UIScrollView
        var offsets: [CGFloat] = []
        var heights: [CGFloat] = []
        private var link: CADisplayLink?

        init(_ scroll: UIScrollView) { self.scroll = scroll }

        func start() {
            offsets = []
            heights = []
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() { link?.invalidate() }

        @objc private func tick() {
            offsets.append(scroll.contentOffset.y)
            heights.append(scroll.contentSize.height)
        }

        /// 滚动方向反过来的次数（忽略 1pt 以内的抖动）。键盘收起时记录只该朝一个方向挪（或者不动）。
        var reversals: Int {
            var count = 0
            var last: CGFloat = 0
            for (a, b) in zip(offsets, offsets.dropFirst()) {
                let delta = b - a
                guard abs(delta) > 1 else { continue }
                if last != 0, (delta > 0) != (last > 0) { count += 1 }
                last = delta
            }
            return count
        }
    }

    /// 长记录（远超一屏）。
    func testLongConversation() async throws {
        try await runTapDismissAndRefocus(MobileConsoleScrollTests.mixedItems(60), label: "long")
    }

    /// 录屏里的情形：记录只比一屏高一点，最上面是一张计划卡片（懒栈估的高和真的差很多）。收起键盘后视口变高，
    /// 几乎装得下全部，卡片进出视口时内容高跟着变。行数按视口高凑：不弹键盘时比视口高 15% 到 40%。
    func testConversationJustTallerThanTheScreen() async throws {
        for count in [3, 4, 5, 6, 7] {
            try await runTapDismissAndRefocus(Self.shortItems(count), label: "short-\(count)")
            MobileProbeWindow.closeAll()
            try await Task.sleep(for: .milliseconds(400))
        }
    }

    /// 一张计划卡片，后面几条 Claude 的回复和提醒（同录屏里那一页）。
    static func shortItems(_ replies: Int) -> [ConsoleChatItem] {
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        let plan = ConsolePlanCard(planID: "P0", title: "插件审核：technitium-sync 重新提交", items: [
            ConsolePlanItem(key: "plugin:technitium-sync", summary: "批准上架插件 technitium-sync 0.4.1（community 信任级别）",
                            detail: "评论末尾加上面那句：下个版本可去掉 nginx.config.read，推荐：帮作者收窄权限",
                            draft: "Approved. Next version can drop nginx.config.read."),
        ])
        var all = [ConsoleChatItem(id: "plan", date: base, role: .claude, kind: .plan, text: plan.title, plan: plan)]
        for index in 0 ..< replies {
            let text = index % 2 == 0
                ? "#2192 已合并到 dev (2558a9e8ed)，worktree 和分支都清掉了。GHSA-p94g 里答应报告者的「列表设置清不空」这件事算兑现了，下次在通告里发「修复已上 dev」时一并提。\n\n1 张卡等你按：插件 technitium-sync 上架。"
                : "technitium-sync 0.4.1 已批准上架（community），评论带了 server_names 那句提示。catalog 提交 1f88c8e149，nginxui/plugins#9 已合并。\n\n现在没有待按的卡了，sentinel 继续盯着。"
            all.append(ConsoleChatItem(id: "r\(index)", date: base.addingTimeInterval(Double(index + 1) * 60), role: .claude,
                                       kind: .message, text: text))
        }
        return all
    }

    private func runTapDismissAndRefocus(_ all: [ConsoleChatItem], label: String) async throws {
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
        await chat.sync()
        // 整屏：键盘盖住下面一大截（录屏里 Duo 横屏，键盘盖住对话栏的一半，弹着键盘时记录只剩 150pt 上下高）。
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: AnyView(ConsoleHarness(chat: chat)))
        host.safeAreaRegions = .all
        try await Task.sleep(for: .seconds(2))
        window.layoutIfNeeded()
        let scroll = try XCTUnwrap(tallestScroll(in: window))
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        let finger = try SyntheticFinger(window: window)
        print(String(format: "[console-jitter] %@ content %.0f viewport %.0f", label, scroll.contentSize.height,
                     scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom))
        XCTAssertLessThanOrEqual(abs(gap(scroll)), 2, "打开时在底部")

        try await tap(finger, at: center(of: textView))
        try await Task.sleep(for: .milliseconds(1500))
        guard textView.isFirstResponder, window.safeAreaInsets.bottom > 200 || scroll.adjustedContentInset.bottom > 200 else {
            throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑")
        }
        let firstUp = gap(scroll)
        print(String(format: "[console-jitter] \(label) first keyboard up gap %.1f", firstUp))
        XCTAssertLessThanOrEqual(abs(firstUp), 2, "弹出键盘：最后一条露在输入框上面")

        let sampler = FrameSampler(scroll)
        sampler.start()
        // 点上面收起：点在记录左边的留白里（点在中间可能正好点中卡片里的按钮，按钮自己接了这一下）。
        let scrollFrame = scroll.convert(scroll.bounds, to: nil)
        try await tap(finger, at: CGPoint(x: scrollFrame.minX + 6, y: scrollFrame.minY + 60))
        try await Task.sleep(for: .milliseconds(1500))
        sampler.stop()
        let down = gap(scroll)
        let heightChanges = Set(sampler.heights.map { ($0 * 2).rounded() }).count
        print(String(format: "[console-jitter] \(label) tap-dismiss: reversals %d, content heights %d, gap %.1f, first responder %@",
                     sampler.reversals, heightChanges, down, String(textView.isFirstResponder)))
        print("[console-jitter] \(label) offsets \(sampler.offsets.map { Int($0) })")
        XCTAssertFalse(textView.isFirstResponder, "点上面收起键盘")
        XCTAssertEqual(sampler.reversals, 0, "收键盘时记录不来回抖")
        XCTAssertLessThanOrEqual(abs(down), 2, "收起之后还在最后一条")

        sampler.start()
        try await tap(finger, at: center(of: textView))
        try await Task.sleep(for: .milliseconds(1500))
        sampler.stop()
        let secondUp = gap(scroll)
        print(String(format: "[console-jitter] \(label) second keyboard up: reversals %d, gap %.1f", sampler.reversals, secondUp))
        XCTAssertTrue(textView.isFirstResponder)
        XCTAssertLessThanOrEqual(abs(secondUp), 2, "再弹键盘：最后一条露在输入框上面")
        XCTAssertLessThanOrEqual(sampler.reversals, 0, "弹键盘时记录不来回抖")
        textView.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(800))
    }

    private func tap(_ finger: SyntheticFinger, at point: CGPoint) async throws {
        try finger.down(at: point)
        try await Task.sleep(for: .milliseconds(60))
        try finger.up()
    }

    private func center(of view: UIView) -> CGPoint {
        view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    private func gap(_ scroll: UIScrollView) -> CGFloat {
        scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
    }

    private func tallestScroll(in root: UIView) -> UIScrollView? {
        var found: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, !(view is UITextView) { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found.max { $0.contentSize.height < $1.contentSize.height }
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }
}
