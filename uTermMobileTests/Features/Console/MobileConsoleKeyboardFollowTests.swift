import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 2026-12-07 用户报（Duo 展开横屏录屏，控制台聊天）：
/// 1. 点输入框弹键盘：输入框跟着键盘上去，聊天记录原地不动，最后几条被输入框和键盘盖住，键盘到位之后才一下跳到底；
/// 2. 把记录甩回底部（带回弹）马上点输入框：记录一直不跟，最后几条压在键盘下面；
/// 3. 这之后点上面收起键盘、再点输入框：还是不跟。
///
/// 挂和 `MobileConsoleView` 同样摆法的一页，真键盘 + 合成手指，逐帧（读图层的呈现值）量「最后一条的底边压进输入框多少」。
/// 要真键盘，在真机上跑（模拟器接着硬件键盘时不弹软键盘，跳过）。
@MainActor
final class MobileConsoleKeyboardFollowTests: XCTestCase {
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

    /// 一页的现场：窗口、记录的滚动视图、输入框、合成手指。
    private struct Stage {
        let window: UIWindow
        let scroll: UIScrollView
        let textView: UITextView
        let finger: SyntheticFinger

        /// 内容底边在输入框顶边下面多少（窗口坐标，读呈现图层：动画半路上的位置也算）。停在底部时是个负的常数（留白）。
        @MainActor var overlap: CGFloat {
            let root = window.layer.presentation() ?? window.layer
            let scrollLayer = scroll.layer.presentation() ?? scroll.layer
            let fieldLayer = textView.layer.presentation() ?? textView.layer
            let contentBottom = scrollLayer.convert(CGPoint(x: 0, y: scroll.contentSize.height), to: root).y
            let fieldTop = fieldLayer.convert(CGPoint(x: 0, y: fieldLayer.bounds.minY), to: root).y
            return contentBottom - fieldTop
        }

        @MainActor var gap: CGFloat {
            scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
        }

        @MainActor var fieldCenter: CGPoint {
            textView.convert(CGPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: nil)
        }

        @MainActor var keyboardIsUp: Bool {
            textView.isFirstResponder && (window.safeAreaInsets.bottom > 200 || scroll.adjustedContentInset.bottom > 200)
        }
    }

    /// 每帧记一次「压进去多少」。
    @MainActor private final class OverlapSampler: NSObject {
        private let read: @MainActor () -> CGFloat
        private(set) var values: [CGFloat] = []
        private var link: CADisplayLink?

        init(_ read: @escaping @MainActor () -> CGFloat) { self.read = read }

        func start() {
            values = []
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() { link?.invalidate() }

        @objc private func tick() { values.append(read()) }
    }

    private func open(_ count: Int = 60) async throws -> Stage {
        let all = MobileConsoleScrollTests.mixedItems(count)
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: AnyView(ConsoleHarness(chat: chat)))
        host.safeAreaRegions = .all
        try await Task.sleep(for: .seconds(2))
        window.layoutIfNeeded()
        let scroll = try XCTUnwrap(tallestScroll(in: window))
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        let stage = Stage(window: window, scroll: scroll, textView: textView, finger: try SyntheticFinger(window: window))
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "打开时在底部")
        return stage
    }

    /// 别处的键盘还在收的时候打开控制台（带着键盘从别的标签页切过来）：停稳之后在最后一条。
    /// 这一页没赶上键盘的通知，可见区却一帧一帧在变高。
    func testOpeningWhileAKeyboardIsGoingAwayLandsOnTheLastMessage() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let other = UIWindow(windowScene: scene)
        other.rootViewController = UIViewController()
        other.windowLevel = .normal + 50
        let field = UITextField(frame: CGRect(x: 20, y: 120, width: 200, height: 40))
        other.rootViewController?.view.addSubview(field)
        other.makeKeyAndVisible()
        let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil) { note in
            ((note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0) > 200
        }
        field.becomeFirstResponder()
        let keyboardWasUp = await XCTWaiter().fulfillment(of: [shown], timeout: 2) == .completed
        try await Task.sleep(for: .milliseconds(300))
        field.resignFirstResponder()
        other.isHidden = true
        try XCTSkipUnless(keyboardWasUp, "没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑")

        let stage = try await open()
        print(String(format: "[console-follow] open during keyboard fall: gap %.1f", stage.gap))
    }

    /// 录屏第一段：弹键盘的整段里，最后一条一直露在输入框上面（跟着键盘走），不是等键盘到位再跳过去。
    func testTranscriptRisesWithTheKeyboard() async throws {
        try await riseWithTheKeyboard(hold: .milliseconds(60))
    }

    /// 同上，手指按得久一点才抬（真手指点一下常有一百多毫秒）：键盘已经开始动了手指才离开。
    func testTranscriptRisesWithTheKeyboardAfterASlowTap() async throws {
        try await riseWithTheKeyboard(hold: .milliseconds(220))
    }

    /// 同上，挂在真的 Code 标签页里（左边会话列表、右边控制台，同录屏里 Duo 展开横屏的样子）。
    func testTranscriptRisesWithTheKeyboardInTheCodeTab() async throws {
        try await riseWithTheKeyboard(hold: .milliseconds(120), stage: try await openInCodeTab())
    }

    /// 真的 Code 标签页：假的 Mac 上有一个控制台，点它那一行，等记录取回来。
    private func openInCodeTab(_ count: Int = 60) async throws -> Stage {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.adoptFeaturesForTesting([RemoteFeature.consoles])
        let console = UUID()
        client.receiveConsoles(.init(consoles: [RemoteConsoleInfo(
            id: console, name: "nginx-ui", directory: "/srv/nginx-ui", state: "running", connected: true,
            revision: 1, waiting: 0, lastActivity: nil, attention: nil)]))
        let tree = MobileFakeClaudeTree(home: MobileClaudeFixture.home, files: [])
        let tab = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false) { _ in tree },
                                   remoteMac: client)
        await tab.connection.open()
        await MobileFakeClaudeHistory.settle(tab)
        let all = MobileConsoleScrollTests.mixedItems(count)
        tab.consoleChats[console] = ConsoleRemoteChat(consoleID: console) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
        let (window, host) = MobileProbeWindow.make(placement: .visibleOnScreen, isolateHost: true, rootView: AnyView(
            ClaudeHistorySessionBody(tab: tab, onRun: { _, _ in })
                .environment(\.scenePhase, .active)))
        host.safeAreaRegions = .all
        try await Task.sleep(for: .milliseconds(300))
        tab.selectConsole(console)
        try await Task.sleep(for: .milliseconds(2500))
        window.layoutIfNeeded()
        let scroll = try XCTUnwrap(tallestScroll(in: window))
        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        let stage = Stage(window: window, scroll: scroll, textView: textView, finger: try SyntheticFinger(window: window))
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height * 2, "量的是对话")
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "打开时在底部")
        return stage
    }

    /// 录屏第一段的成因：跟着底部、但停的地方离最后一条还差一点（容差以内，没人拖过）。系统的贴底这时不管用，
    /// 修之前记录原地不动、压进输入框 285pt，约 0.9 秒后才跳到底。现在跟着键盘上去、落到最后一条。
    func testTranscriptRisesWithTheKeyboardFromJustShortOfTheBottom() async throws {
        let stage = try await open()
        stage.scroll.setContentOffset(CGPoint(x: 0, y: stage.scroll.contentOffset.y - 20), animated: false)
        try await Task.sleep(for: .milliseconds(600))
        print(String(format: "[console-follow] short: gap before %.1f", stage.gap))
        XCTAssertEqual(stage.gap, 20, accuracy: 3, "停在离最后一条 20pt 的地方")
        // 滚动比键盘晚一帧起步，半路上最多差一帧的路程（Duo 上量到 43pt 一帧，其余 ≤ 26pt）。
        try await riseWithTheKeyboard(hold: .milliseconds(60), stage: stage, worstAllowed: 60)
    }

    private func riseWithTheKeyboard(hold: Duration, stage given: Stage? = nil, worstAllowed: CGFloat = 24) async throws {
        let stage: Stage
        if let given { stage = given } else { stage = try await open() }
        let rest = stage.overlap
        let sampler = OverlapSampler { stage.overlap }
        sampler.start()
        try stage.finger.down(at: stage.fieldCenter)
        try await Task.sleep(for: hold)
        try stage.finger.up()
        try await Task.sleep(for: .milliseconds(1500))
        sampler.stop()
        guard stage.keyboardIsUp else { throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑") }

        let covered = sampler.values.map { $0 - rest }
        let worst = covered.max() ?? 0
        let framesCovered = covered.filter { $0 > 24 }.count
        print(String(format: "[console-follow] rise: rest %.1f, worst covered %.1f, frames covered %d / %d, final gap %.1f",
                     rest, worst, framesCovered, covered.count, stage.gap))
        print("[console-follow] rise covered \(covered.map { Int($0.rounded()) })")
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "键盘到位：最后一条露在输入框上面")
        // 键盘和记录各有各的动画曲线，半路上允许差一点；整段被盖住上百点、停几十帧再跳就是录屏里的样子。
        assertRisesTogether(covered, worstAllowed: worstAllowed)

        stage.textView.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(800))
    }

    /// 收键盘的整段里记录也跟着输入框下去：不先空出一截再补，也不被盖住。
    func testTranscriptFollowsTheKeyboardDown() async throws {
        let stage = try await open()
        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1500))
        guard stage.keyboardIsUp else { throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑") }
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "键盘到位：最后一条露在输入框上面")

        let rest = stage.overlap
        let sampler = OverlapSampler { stage.overlap }
        sampler.start()
        let frame = stage.scroll.convert(stage.scroll.bounds, to: nil)
        try await tap(stage.finger, at: CGPoint(x: frame.minX + 6, y: frame.minY + 60))
        try await Task.sleep(for: .milliseconds(1500))
        sampler.stop()

        let covered = sampler.values.map { $0 - rest }
        print(String(format: "[console-follow] fall: worst covered %.1f, widest hole %.1f, final gap %.1f",
                     covered.max() ?? 0, -(covered.min() ?? 0), stage.gap))
        print("[console-follow] fall covered \(covered.map { Int($0.rounded()) })")
        XCTAssertFalse(stage.textView.isFirstResponder, "点上面收起键盘")
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "收起之后还在最后一条")
        XCTAssertLessThanOrEqual(covered.max() ?? 0, 24, "键盘收起的半路上，最后一条不被输入框盖住")
    }

    /// 录屏第三、四段：往上翻一截，甩回底部，回弹还没停稳就点输入框——最后一条要露在输入框上面；
    /// 再点上面收起、再点输入框，也一样。
    func testTappingTheFieldRightAfterFlingingBackToTheBottomFollows() async throws {
        let stage = try await open()
        let rest = stage.overlap
        let frame = stage.scroll.convert(stage.scroll.bounds, to: nil)
        let x = frame.midX

        try await drag(stage.finger, from: CGPoint(x: x, y: frame.minY + 80), by: 260, fling: false)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertGreaterThan(stage.gap, 100, "往上翻了一截")

        // 甩回去：带着速度松手，撞到底回弹。
        try await drag(stage.finger, from: CGPoint(x: x, y: frame.minY + 340), by: -300, fling: true)
        try await Task.sleep(for: .milliseconds(250))
        print(String(format: "[console-follow] fling: gap at tap %.1f, decelerating %@", stage.gap,
                     String(stage.scroll.isDecelerating)))
        let sampler = OverlapSampler { stage.overlap }
        sampler.start()
        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1800))
        sampler.stop()
        guard stage.keyboardIsUp else { throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑") }
        let covered = sampler.values.map { $0 - rest }
        print(String(format: "[console-follow] fling: keyboard up gap %.1f, worst covered %.1f, frames covered %d / %d",
                     stage.gap, covered.max() ?? 0, covered.filter { $0 > 24 }.count, covered.count))
        print("[console-follow] fling covered \(covered.map { Int($0.rounded()) })")
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "甩回底部马上弹键盘：最后一条露在输入框上面")
        // 这一趟是键盘起来时才判定要跟的：也得跟着键盘上去，不是等键盘到位再跳（录屏第一段，修之前压进去 236pt、
        // 停 54 帧才跳）。判定在可见区变了之后，比键盘晚一帧起步，半路上最多差一帧的路程（Duo 上量到 34pt 一帧、其余 ≤ 26pt）。
        assertRisesTogether(covered, worstAllowed: 60)

        try await tap(stage.finger, at: CGPoint(x: frame.minX + 6, y: frame.minY + 60))
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertFalse(stage.textView.isFirstResponder, "点上面收起键盘")
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "收起之后还在最后一条")

        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1800))
        print(String(format: "[console-follow] fling: second keyboard up gap %.1f", stage.gap))
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "再弹键盘：最后一条露在输入框上面")

        stage.textView.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(800))
    }

    /// 弹着键盘时轻轻带一下记录（键盘立即收起），松手后离最后一条不到容差：眼前就是底部，再弹键盘要跟。
    func testRefocusAfterANudgeThatDismissesTheKeyboardFollows() async throws {
        let stage = try await open()
        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1500))
        guard stage.keyboardIsUp else { throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑") }

        // 从记录左边的留白里拖（中间可能正好按在卡片的按钮上）。
        let frame = stage.scroll.convert(stage.scroll.bounds, to: nil)
        try await drag(stage.finger, from: CGPoint(x: frame.minX + 8, y: frame.minY + 30), by: 34, fling: false)
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertFalse(stage.textView.isFirstResponder, "拖动记录收起键盘")
        print(String(format: "[console-follow] nudge: gap after %.1f", stage.gap))
        XCTAssertLessThanOrEqual(stage.gap, MobileConsoleTranscript.followTolerance, "带了一下，还在底部附近")

        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1800))
        print(String(format: "[console-follow] nudge: keyboard up gap %.1f", stage.gap))
        XCTAssertLessThanOrEqual(abs(stage.gap), 2, "眼前是底部，再弹键盘：最后一条露在输入框上面")

        stage.textView.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(800))
    }

    /// 往上翻着看旧的时候弹键盘：不把人拽回底部。
    func testKeyboardDoesNotPullBackWhenScrolledUp() async throws {
        let stage = try await open()
        let frame = stage.scroll.convert(stage.scroll.bounds, to: nil)
        try await drag(stage.finger, from: CGPoint(x: frame.midX, y: frame.minY + 80), by: 260, fling: false)
        try await Task.sleep(for: .milliseconds(900))
        let before = stage.scroll.contentOffset.y
        XCTAssertGreaterThan(stage.gap, 100, "往上翻了一截")

        try await tap(stage.finger, at: stage.fieldCenter)
        try await Task.sleep(for: .milliseconds(1800))
        guard stage.keyboardIsUp else { throw XCTSkip("没弹出软键盘（模拟器接着硬件键盘？）：这条要在真机上跑") }
        XCTAssertEqual(stage.scroll.contentOffset.y, before, accuracy: 2, "翻上去看旧的，弹键盘不动位置")

        stage.textView.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(800))
    }

    /// 键盘升起的半路上最后一条不被输入框盖住。修之前的样子是压进去两百多点、停三十到一百帧（60Hz 采样）再跳，或者一直不跳；
    /// 修之后 Duo 上六轮量到最多 25–44pt、压过 30pt 的不超过 3 帧。
    /// 逐帧差多少只在真机上判（模拟器的帧节奏不一样，同一段在 iPhone 18 Pro 模拟器上差到 77pt、8 帧）；
    /// 模拟器上只拦「一直盖着、等键盘到位才跳」。
    private func assertRisesTogether(_ covered: [CGFloat], worstAllowed: CGFloat,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let framesCovered = covered.filter { $0 > 30 }.count
        #if targetEnvironment(simulator)
        XCTAssertLessThanOrEqual(framesCovered, 15, "键盘升起的半路上，最后一条不被输入框盖住", file: file, line: line)
        #else
        XCTAssertLessThanOrEqual(covered.max() ?? 0, worstAllowed, "键盘升起的半路上，最后一条不被输入框盖住", file: file, line: line)
        XCTAssertLessThanOrEqual(framesCovered, 6, "键盘升起的半路上，最后一条不被输入框盖住", file: file, line: line)
        #endif
    }

    // MARK: 手

    private func tap(_ finger: SyntheticFinger, at point: CGPoint) async throws {
        try finger.down(at: point)
        try await Task.sleep(for: .milliseconds(60))
        try finger.up()
    }

    /// `fling`：带着速度松手（有惯性、撞到底回弹）；否则停一下再松，停在哪里就是哪里。
    private func drag(_ finger: SyntheticFinger, from start: CGPoint, by dy: CGFloat, fling: Bool) async throws {
        try finger.down(at: start)
        for step in 1 ... 12 {
            try await Task.sleep(for: .milliseconds(12))
            try finger.move(to: CGPoint(x: start.x, y: start.y + dy * CGFloat(step) / 12))
        }
        if !fling {
            try finger.hold()
            try await Task.sleep(for: .milliseconds(120))
            try finger.hold()
        }
        try finger.up()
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
