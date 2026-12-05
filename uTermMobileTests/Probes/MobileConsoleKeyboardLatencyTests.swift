import SwiftUI
import XCTest
@testable import uTermMobile

/// 测量门（真机、单独跑，`TEST_RUNNER_UTERM_MEASURE=1`）：点控制台输入框到键盘开始动要多久，是系统键盘自己的时延还是
/// 这一页拖的。同一台机器上比两样：空白窗口里的一个 `UITextView`（系统的底线），和带 120 条聊天记录的控制台输入框
/// （`MobileConsoleTranscript` + `MobileConsoleComposer` + `MobileConsoleComposerDock`，同 `MobileConsoleView` 的摆法）。
/// 每次记：`becomeFirstResponder()` 自己花多久、到 `keyboardWillShow`、到 `keyboardDidShow`、其间主线程最长一次没跑到显示节拍。
/// 2026-12-04 用户报「键盘展开时延不小」时加的；Duo 上的读数写在这个文件末尾。
@MainActor
final class MobileConsoleKeyboardLatencyTests: XCTestCase {
    private struct Run {
        var callMS = 0.0
        var willMS = -1.0
        var didMS = -1.0
        var maxFrameGapMS = 0.0
    }

    private final class Clock: NSObject {
        var will: Double?
        var did: Double?
        var hidden = false
        var ticks: [Double] = []
        private var link: CADisplayLink?

        func start() {
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(willShow), name: UIResponder.keyboardWillShowNotification, object: nil)
            center.addObserver(self, selector: #selector(didShow), name: UIResponder.keyboardDidShowNotification, object: nil)
            center.addObserver(self, selector: #selector(didHide), name: UIResponder.keyboardDidHideNotification, object: nil)
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            link?.invalidate()
        }

        @objc private func willShow() { if will == nil { will = CACurrentMediaTime() } }
        @objc private func didShow() { if did == nil { did = CACurrentMediaTime() } }
        @objc private func didHide() { hidden = true }

        func reset() { will = nil; did = nil; hidden = false; ticks = [] }

        @objc private func tick() { ticks.append(CACurrentMediaTime()) }
    }

    private struct ConsoleHarness: View {
        let chat: ConsoleRemoteChat
        @FocusState private var focused: Bool
        @State private var bottomSafeArea: CGFloat = 0

        var body: some View {
            MobileConsoleTranscript(chat: chat)
                .simultaneousGesture(TapGesture().onEnded { focused = false }, isEnabled: focused)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    MobileConsoleComposer(chat: chat, focused: $focused)
                        .padding(.horizontal, 10)
                        .modifier(MobileConsoleComposerDock(bottomSafeArea: bottomSafeArea))
                }
                .background(M.bg)
                .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        }
    }

    func testFocusToKeyboardLatency() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量门探针：设 UTERM_MEASURE=1 才跑（真机、单独跑）")
        }

        // 底线：空白窗口里的系统输入框。
        let bare = UIViewController()
        bare.view.backgroundColor = .white
        let field = UITextView(frame: CGRect(x: 20, y: 120, width: 300, height: 44))
        field.backgroundColor = .systemGray6
        bare.view.addSubview(field)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let bareWindow = UIWindow(windowScene: scene)
        bareWindow.windowLevel = .alert + 10
        bareWindow.rootViewController = bare
        bareWindow.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(1))
        let baseline = try await measure(field, label: "bare", runs: 6)
        bareWindow.isHidden = true

        // 控制台：120 条记录 + 真输入框。
        let all = Self.items(120)
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: AnyView(ConsoleHarness(chat: chat)))
        defer { MobileProbeWindow.closeAll() }
        host.safeAreaRegions = .all
        try await Task.sleep(for: .seconds(2))
        window.layoutIfNeeded()
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        let sampler = MainThreadStallSampler(threshold: 0.012, interval: 0.008)
        sampler.start()
        let origin = CACurrentMediaTime()
        let console = try await measure(textView, label: "console", runs: 6)
        sampler.stop()
        let samples = sampler.drain()
        for line in sampler.report(samples, origin: origin) { print("[kb-latency] stall \(line)") }

        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        // 第一次是冷的（键盘进程刚起），不算进中位数。
        let warmBase = baseline.dropFirst(), warmConsole = console.dropFirst()
        print(String(format: "[kb-latency] median will: bare %.0f ms, console %.0f ms; did: bare %.0f ms, console %.0f ms; maxgap: bare %.0f ms, console %.0f ms",
                     median(warmBase.map(\.willMS)), median(warmConsole.map(\.willMS)),
                     median(warmBase.map(\.didMS)), median(warmConsole.map(\.didMS)),
                     median(warmBase.map(\.maxFrameGapMS)), median(warmConsole.map(\.maxFrameGapMS))))
    }

    /// 真键盘弹出 / 收回之后聊天记录还贴着底部（模拟器上的用例只拿「把底部垫高」当键盘，没碰过真键盘）。
    func testConversationFollowsTheRealKeyboard() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量门探针：设 UTERM_MEASURE=1 才跑（真机、单独跑）")
        }
        let all = Self.items(120)
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: AnyView(ConsoleHarness(chat: chat)))
        defer { MobileProbeWindow.closeAll() }
        host.safeAreaRegions = .all
        try await Task.sleep(for: .seconds(2))
        window.layoutIfNeeded()
        let scroll = try XCTUnwrap(tallestScroll(in: window))
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        func state(_ label: String) -> CGFloat {
            let gap = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
            print(String(format: "[kb-follow] %@ gap %.1f offset %.1f content %.1f bounds %.1f inset.bottom %.1f safe.bottom %.1f frame %@",
                         label, gap, scroll.contentOffset.y, scroll.contentSize.height, scroll.bounds.height,
                         scroll.adjustedContentInset.bottom, scroll.safeAreaInsets.bottom,
                         NSCoder.string(for: scroll.convert(scroll.bounds, to: nil))))
            return gap
        }
        let clock = Clock()
        clock.start()
        defer { clock.stop() }
        XCTAssertLessThanOrEqual(abs(state("open")), 2, "打开时在底部")

        XCTAssertTrue(textView.becomeFirstResponder())
        var deadline = CACurrentMediaTime() + 3
        while clock.did == nil, CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        _ = state("keyboard did show")
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertLessThanOrEqual(abs(state("keyboard up +1.2s")), 2, "键盘弹出：最后一条留在输入框上面")

        textView.resignFirstResponder()
        deadline = CACurrentMediaTime() + 3
        while !clock.hidden, CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertLessThanOrEqual(abs(state("keyboard down +1.2s")), 2, "键盘收回：还在最后一条")
    }

    /// 找「什么操作之后弹键盘就不跟底部了」：每种操作序列各开一扇新窗，做完再弹真键盘，看最后一条还在不在输入框上面。
    func testConversationFollowsTheKeyboardAfterTouches() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_MEASURE"] == "1" else {
            throw XCTSkip("测量门探针：设 UTERM_MEASURE=1 才跑（真机、单独跑）")
        }
        var failures: [String] = []

        func scenario(_ name: String, _ prepare: (UIWindow, UIScrollView, UITextView, SyntheticFinger) async throws -> Void) async throws {
            let all = Self.items(120)
            let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
                RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
            }
            await chat.sync()
            let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                        rootView: AnyView(ConsoleHarness(chat: chat)))
            defer { MobileProbeWindow.closeAll() }
            host.safeAreaRegions = .all
            try await Task.sleep(for: .seconds(2))
            window.layoutIfNeeded()
            let scroll = try XCTUnwrap(tallestScroll(in: window))
            let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
            let finger = try SyntheticFinger(window: window)
            try await prepare(window, scroll, textView, finger)
            let before = gap(scroll)
            if !textView.isFirstResponder { _ = textView.becomeFirstResponder() }
            try await Task.sleep(for: .milliseconds(1800))
            let up = gap(scroll)
            textView.resignFirstResponder()
            try await Task.sleep(for: .milliseconds(1500))
            let down = gap(scroll)
            print(String(format: "[kb-follow] %@: before %.1f, keyboard up %.1f, keyboard down %.1f", name, before, up, down))
            if abs(before) <= 2, abs(up) > 2 || abs(down) > 2 { failures.append(name) }
        }

        func tap(_ finger: SyntheticFinger, at point: CGPoint) async throws {
            try finger.down(at: point)
            try await Task.sleep(for: .milliseconds(60))
            try finger.up()
        }

        func drag(_ finger: SyntheticFinger, from start: CGPoint, by dy: CGFloat) async throws {
            try finger.down(at: start)
            for step in 1 ... 12 {
                try await Task.sleep(for: .milliseconds(12))
                try finger.move(to: CGPoint(x: start.x, y: start.y + dy * CGFloat(step) / 12))
            }
            try finger.hold()
            try await Task.sleep(for: .milliseconds(120))
            try finger.hold()
            try finger.up()
        }

        try await scenario("fresh") { _, _, _, _ in }
        try await scenario("tap transcript") { window, _, _, finger in
            try await tap(finger, at: CGPoint(x: window.bounds.midX, y: 220))
            try await Task.sleep(for: .milliseconds(700))
        }
        try await scenario("drag up then back down") { window, scroll, _, finger in
            let start = CGPoint(x: window.bounds.midX, y: 200)
            try await drag(finger, from: start, by: 220)
            try await Task.sleep(for: .milliseconds(900))
            print(String(format: "[kb-follow]   after drag up gap %.1f", self.gap(scroll)))
            try await drag(finger, from: CGPoint(x: start.x, y: 420), by: -320)
            try await Task.sleep(for: .milliseconds(1500))
            print(String(format: "[kb-follow]   after drag back gap %.1f", self.gap(scroll)))
        }
        try await scenario("tap composer with a finger") { _, _, textView, finger in
            let center = textView.convert(CGPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: nil)
            try await tap(finger, at: center)
            try await Task.sleep(for: .milliseconds(200))
        }
        try await scenario("keyboard up, tap transcript to dismiss, then again") { window, scroll, textView, finger in
            _ = textView.becomeFirstResponder()
            try await Task.sleep(for: .milliseconds(1500))
            print(String(format: "[kb-follow]   first keyboard up gap %.1f", self.gap(scroll)))
            try await tap(finger, at: CGPoint(x: window.bounds.midX, y: 180))
            try await Task.sleep(for: .milliseconds(1500))
            print(String(format: "[kb-follow]   after tap-dismiss gap %.1f firstResponder %@", self.gap(scroll), String(textView.isFirstResponder)))
        }
        try await scenario("keyboard up, drag transcript to dismiss, then again") { window, scroll, textView, finger in
            _ = textView.becomeFirstResponder()
            try await Task.sleep(for: .milliseconds(1500))
            try await drag(finger, from: CGPoint(x: window.bounds.midX, y: 120), by: 60)
            try await Task.sleep(for: .milliseconds(1800))
            print(String(format: "[kb-follow]   after drag-dismiss gap %.1f firstResponder %@", self.gap(scroll), String(textView.isFirstResponder)))
        }
        XCTAssertEqual(failures, [], "这些操作之后弹键盘不再跟着底部")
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

    private func measure(_ view: UIView, label: String, runs: Int) async throws -> [Run] {
        let clock = Clock()
        clock.start()
        defer { clock.stop() }
        var all: [Run] = []
        for index in 0 ..< runs {
            clock.reset()
            var run = Run()
            let start = CACurrentMediaTime()
            XCTAssertTrue(view.becomeFirstResponder(), "\(label) 聚焦")
            run.callMS = (CACurrentMediaTime() - start) * 1000
            let deadline = start + 3
            while clock.did == nil, CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(4)) }
            if let will = clock.will { run.willMS = (will - start) * 1000 }
            if let did = clock.did { run.didMS = (did - start) * 1000 }
            let end = clock.did ?? CACurrentMediaTime()
            let ticks = [start] + clock.ticks.filter { $0 > start && $0 <= end }
            run.maxFrameGapMS = zip(ticks, ticks.dropFirst()).map { ($1 - $0) * 1000 }.max() ?? 0
            print(String(format: "[kb-latency] %@ #%d call %.1f ms, will %.1f ms, did %.1f ms, max frame gap %.1f ms",
                         label, index, run.callMS, run.willMS, run.didMS, run.maxFrameGapMS))
            all.append(run)

            try await Task.sleep(for: .milliseconds(500))
            view.resignFirstResponder()
            let hideDeadline = CACurrentMediaTime() + 3
            while !clock.hidden, CACurrentMediaTime() < hideDeadline { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(600))
        }
        return all
    }

    private static func items(_ count: Int) -> [ConsoleChatItem] {
        (0 ..< count).map { index in
            let date = Date(timeIntervalSince1970: 1_795_000_000 + Double(index) * 60)
            if index % 2 == 0 {
                return ConsoleChatItem(id: "i\(index)", date: date, role: .user, kind: .message,
                                       text: "第 \(index) 条：看一下 #\(2100 + index)")
            }
            return ConsoleChatItem(id: "i\(index)", date: date, role: .claude, kind: .message, text: """
            ✅ **新建证书默认 P384** 已推 dev：`916ece5\(index)`，CI 全绿。

            - 只有新建的 ACME 证书默认改成 P384；已有证书续期时密钥类型不变，有测试固定这一点。
            - 顺带修了一个老问题：打开并保存一条密钥类型为空的证书，原来会被写成 EC256，下次续期就换了密钥，现在不会了。
            - 自签证书的默认值仍是 P256。

            今天的卡都处理完了，没有待批准项，也没有在跑的子代理。
            """)
        }
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }
}

// 读数（2026-12-04，iPhone Duo，iOS 27.2，Debug 构建，第一次冷启动的不算，各 5 次的中位数）：
//                      becomeFirstResponder   → keyboardWillShow   → keyboardDidShow
//   空白窗口 UITextView        约 30 ms               91 ms              501 ms
//   控制台（120 条记录）        约 30 ms              100 ms              494 ms
// 结论：聚焦到键盘开始动约 0.1 秒、整段约 0.5 秒，是系统键盘自己的节奏，这一页只多 10 ms 上下。
// 主线程这段时间忙的都在 UIKitCore / CoreText / RunningBoard（`becomeFirstResponder` 里面），没有我们的栈。
//
// 跟随底部（同一天，Duo，真键盘 + 合成手指，修之前）：刚打开、只点一下记录、点空白处收键盘之后再弹键盘都贴底；
// 「往上翻再翻回底部」之后弹键盘差 265pt（键盘那一截），「拖动记录收键盘」之后差 289pt。原因在
// `MobileConsoleTranscript.gap`：把底部垫的高度多算了一遍，回归用例是模拟器上的
// `MobileConsoleScrollTests.testFollowsAgainAfterScrollingUpAndBackToTheBottom`。修之后这里的两条跟随用例还没在真机上重跑。
