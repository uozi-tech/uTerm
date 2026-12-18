import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 点开一个控制台要停在最后一条（用户在 Duo 上报的：点开没有滚到底）。两种打开：第一次打开，记录在挂上之后才从 Mac 取回来；
/// 再次打开，记录已经在手上。记录是长 Markdown、计划卡片混排（懒栈按估的行高排，一步跳过去会落不准）。
/// 底下垫一块和输入框一样高的区域（`safeAreaInset`），最后一条要露在它上面。
@MainActor
final class MobileConsoleScrollTests: XCTestCase {
    private func items(_ count: Int) -> [ConsoleChatItem] { Self.mixedItems(count) }

    /// 长 Markdown、计划卡片、自己发的短消息混排（懒栈按估的行高排，落点不准的那种记录）。
    static func mixedItems(_ count: Int) -> [ConsoleChatItem] {
        (0 ..< count).map { index in
            let date = Date(timeIntervalSince1970: 1_795_000_000 + Double(index) * 60)
            if index % 9 == 4 {
                let plan = ConsolePlanCard(planID: "P\(index)", title: "nginx-ui：\(index % 3 + 2) 项待批准", items: (0 ..< 3).map {
                    ConsolePlanItem(key: "pr#\(2100 + index + $0)", summary: "squash 合并 #\(2100 + index + $0) 并评论",
                                    detail: "CI 全绿，改动只在 `internal/nginx`。", draft: "Thanks! Merged.")
                })
                return ConsoleChatItem(id: "i\(index)", date: date, role: .claude, kind: .plan, text: plan.title, plan: plan)
            }
            if index % 2 == 0 {
                return ConsoleChatItem(id: "i\(index)", date: date, role: .user, kind: .message, text: "第 \(index) 条：看一下 #\(2100 + index)")
            }
            var text = "## 第 \(index) 轮\n\n" + String(repeating: "检查了 CI、评论和最近的提交，没有新的风险。", count: index % 4 + 2)
            text += "\n\n- https://github.com/0xJacky/nginx-ui/pull/\(2100 + index)\n- `internal/nginx/config.go`"
            if index % 3 == 0 { text += "\n\n```bash\ngit log --oneline -5\ngo test ./...\n```" }
            return ConsoleChatItem(id: "i\(index)", date: date, role: .claude, kind: .message, text: text)
        }
    }

    private func chat(_ all: [ConsoleChatItem], delay: Duration, imageDelay: Duration = .zero) -> ConsoleRemoteChat {
        ConsoleRemoteChat(consoleID: UUID()) { request in
            if request.knownAction == .attachment {
                try? await Task.sleep(for: imageDelay)
                let size = CGSize(width: 600, height: 400)
                let png = UIGraphicsImageRenderer(size: size).image { context in
                    UIColor.systemOrange.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                }.pngData()
                return RemoteConsoleReply(requestID: request.requestID, data: png)
            }
            try? await Task.sleep(for: delay)
            return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: all, reset: true)
        }
    }

    /// 最后一条带一张截图（Claude 发来的），图要过一会儿才从 Mac 取到。
    private func itemsEndingWithScreenshot(_ count: Int) -> [ConsoleChatItem] {
        var all = items(count)
        let info = ConsoleAttachmentInfo(id: "shot", name: "shot.png", mime: "image/png", size: 4000, kind: "image")
        all.append(ConsoleChatItem(id: "last", date: Date(timeIntervalSince1970: 1_795_100_000), role: .claude,
                                   kind: .message, text: "截图在这里：",
                                   attachments: [ConsoleStoredAttachment(info: info, fileName: "shot.png")]))
        return all
    }

    private func mount(_ chat: ConsoleRemoteChat) -> (UIWindow, UIHostingController<AnyView>) {
        MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView: AnyView(
            MobileConsoleTranscript(chat: chat)
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.gray.frame(height: 96) }))
    }

    private func scrollView(in window: UIWindow) throws -> UIScrollView {
        var found: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(window)
        return try XCTUnwrap(found.max { $0.contentSize.height < $1.contentSize.height })
    }

    /// 视口底边离内容底边还差多少（扣掉输入框那一截）。
    private func gap(_ scroll: UIScrollView) -> CGFloat {
        scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
    }

    private func settledGap(_ window: UIWindow) async throws -> CGFloat {
        try? await Task.sleep(for: .milliseconds(1500))
        window.layoutIfNeeded()
        let scroll = try scrollView(in: window)
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height * 3, "记录够长")
        return gap(scroll)
    }

    func testFirstOpenLandsOnTheLastMessageAfterHistoryArrives() async throws {
        let chat = chat(items(80), delay: .milliseconds(300))
        let (window, _) = mount(chat)
        defer { window.isHidden = true }
        await chat.sync()
        let gap = try await settledGap(window)
        print("[console-scroll-ios] first open gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "记录取回来之后停在最后一条")
    }

    func testReopenStartsOnTheLastMessage() async throws {
        let chat = chat(items(80), delay: .zero)
        await chat.sync()
        let (window, _) = mount(chat)
        defer { window.isHidden = true }
        let gap = try await settledGap(window)
        print("[console-scroll-ios] reopen gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "再次打开：一开始就在最后一条")
    }

    /// 停在底部之后内容又变高（截图取回来了）：跟着补滚，最后一条还是整个露着。
    func testStaysAtTheBottomWhenTheLastImageArrivesLate() async throws {
        let chat = chat(itemsEndingWithScreenshot(80), delay: .milliseconds(100), imageDelay: .milliseconds(700))
        let (window, _) = mount(chat)
        defer { window.isHidden = true }
        await chat.sync()
        let gap = try await settledGap(window)
        print("[console-scroll-ios] late image gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "截图到了把底边挤出去：要补滚")
    }

    // MARK: 挂在 Code 标签页里（同 App：列表 + 详情、顶栏、输入区）

    /// 先露出列表，再点控制台那一行（同用户的操作），等记录取回来，看对话停在哪里。
    private func openFromCodeTab(width: CGFloat, count: Int = 80,
                                 then: ((UIWindow, UIViewController) async throws -> Void)? = nil) async throws -> CGFloat {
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
        tab.consoleChats[console] = chat(items(count), delay: .milliseconds(300))

        let (window, host) = MobileProbeWindow.make(size: CGSize(width: width, height: 760), rootView: AnyView(
            ClaudeHistorySessionBody(tab: tab, onRun: { _, _ in })
                // 探针窗口所在的场景不算前台；App 里露着的标签页是前台。
                .environment(\.scenePhase, .active)))
        defer { window.isHidden = true }
        try? await Task.sleep(for: .milliseconds(300))
        tab.selectConsole(console)
        try? await Task.sleep(for: .milliseconds(1800))
        host.view.layoutIfNeeded()
        try await then?(window, host)
        var visible: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, window.bounds.intersects(scroll.convert(scroll.bounds, to: window)) {
                visible.append(scroll)
            }
            view.subviews.forEach(walk)
        }
        walk(window)
        print("[console-scroll-ios] selected \(String(describing: tab.selectedConsole?.name)) items \(tab.consoleChats[console]?.items.count ?? -1) loading \(tab.consoleChats[console]?.isLoading ?? false) phase \(String(describing: tab.connection.history?.phase))")
        for s in visible { print("[console-scroll-ios] scroll \(s.frame) content \(s.contentSize)") }
        let scroll = try XCTUnwrap(visible.max { $0.contentSize.height < $1.contentSize.height })
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height * 3, "量的是对话")
        return gap(scroll)
    }

    func testOpeningFromTheCodeTabOnAPhoneLandsOnTheLastMessage() async throws {
        let gap = try await openFromCodeTab(width: 390, count: 300)
        print("[console-scroll-ios] code tab narrow gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2)
    }

    func testOpeningFromTheCodeTabSideBySideLandsOnTheLastMessage() async throws {
        let gap = try await openFromCodeTab(width: 900)
        print("[console-scroll-ios] code tab wide gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2)
    }

    // MARK: 转屏、弹键盘、发消息（用户报的：转一下屏、发一条就跑到中间去了）

    /// 假的 Mac：记录在这里，发消息就加一条，过一会儿 Claude 回一条。
    @MainActor
    private final class FakeMac {
        var items: [ConsoleChatItem]
        var revision: Int64 = 1
        init(_ items: [ConsoleChatItem]) { self.items = items }

        func perform(_ request: RemoteConsoleRequest) -> RemoteConsoleReply {
            if request.knownAction == .send {
                revision += 1
                items.append(ConsoleChatItem(id: "sent\(revision)", role: .user, kind: .message, text: request.text ?? ""))
                return .done(request)
            }
            return RemoteConsoleReply(requestID: request.requestID, revision: revision, items: items, reset: true)
        }

        func claudeReplies(_ text: String) {
            revision += 1
            items.append(ConsoleChatItem(id: "reply\(revision)", role: .claude, kind: .message, text: text))
        }

        /// 真实的一轮：回复、计划卡片、提醒几毫秒之内连着来。
        func claudePostsABurst(_ round: Int) {
            revision += 1
            items.append(ConsoleChatItem(id: "burst\(round)-reply", role: .claude, kind: .message,
                                         text: String(repeating: "复审没通过，已经退回修复子代理继续改。", count: 8)))
            let plan = ConsolePlanCard(planID: "B\(round)", title: "第 \(round) 轮：3 项待处理", items: (0 ..< 3).map {
                ConsolePlanItem(key: "ghsa:fix-\(round)-\($0)", summary: "定修复范围：第 \($0) 项要不要一起改",
                                detail: "复审发现的绕过，见附件。", options: [
                                    ConsolePlanOption(id: "include", label: "本次一起修", detail: "受限指令，2FA 管理员可用",
                                                      recommended: true),
                                    ConsolePlanOption(id: "later", label: "以后单独修", detail: "本次只修模块目录"),
                                ])
            })
            items.append(ConsoleChatItem(id: "burst\(round)-plan", role: .claude, kind: .plan, text: plan.title, plan: plan))
            items.append(ConsoleChatItem(id: "burst\(round)-notify", role: .claude, kind: .notify, text: "nginx-ui：3 项待批准"))
        }
    }

    /// 停在底部时 Mac 那边一下子来了几条（回复、计划卡片、提醒）：跟到最后一条（2026-11-29 用户报：手机上新消息来了不滚到底）。
    func testFollowsABurstFromTheMac() async throws {
        let mac = FakeMac(items(120))
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            try? await Task.sleep(for: .milliseconds(60))
            return mac.perform(request)
        }
        await chat.sync()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView: AnyView(
            Harness(chat: chat, composer: Composer())))
        defer { window.isHidden = true }
        _ = try await settledGap(window)
        for round in 0 ..< 3 {
            mac.claudePostsABurst(round)
            chat.listed(revision: mac.revision)
            let gap = try await settledGap(window)
            print("[console-scroll-ios] burst \(round) gap \(gap)")
            XCTAssertLessThanOrEqual(abs(gap), 2, "第 \(round) 轮几条连着来：停在最后一条")
        }
    }

    /// 停在底部时整页重取，顶上掉了一批旧的、末尾来了新的（重连后重取一页、超过上限裁掉旧的）：懒栈重估总高，
    /// 滚动位置被夹到新的底部，那一段一行都没排出来，要等手指动一下才出字
    /// （2026-12-16 用户报：控制台有时白屏，滚一下才出内容；Duo 上复现过整整 40 帧都是白的）。
    func testNeverStaysBlankAfterOlderMessagesDropOffTheTop() async throws {
        let mac = FakeMac(items(120))
        let chat = ConsoleRemoteChat(consoleID: UUID()) { mac.perform($0) }
        await chat.sync()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .visibleOnScreen,
                                                 rootView: AnyView(Harness(chat: chat, composer: Composer())))
        defer { MobileProbeWindow.closeAll() }
        _ = try await settledGap(window)
        for round in 0 ..< 3 {
            mac.items.removeFirst(10)
            mac.claudeReplies("## 第 \(round) 轮\n\n" + String(repeating: "复审没通过，已经退回修复子代理继续改。", count: 6))
            chat.apply(mac.perform(RemoteConsoleRequest(action: .history, console: chat.consoleID, since: nil)))
            var inks: [Double] = []
            for _ in 0 ..< 30 {
                try? await Task.sleep(for: .milliseconds(16))
                inks.append(Self.ink(window))
            }
            let blank = inks.suffix(20).filter { $0 < 0.06 }.count
            print("[console-blank-ios] round \(round): blank \(inks.filter { $0 < 0.06 }.count)/\(inks.count)")
            XCTAssertEqual(blank, 0, "第 \(round) 轮顶上掉了旧消息：聊天不能一直白着（\(inks.map { String(format: "%.2f", $0) }.joined(separator: " "))）")
            let gap = try await settledGap(window)
            XCTAssertLessThanOrEqual(abs(gap), 2, "第 \(round) 轮：补排之后还停在最后一条")
        }
    }

    /// 聊天区（顶上 60pt 与底下输入区之外）里和背景色差得多的像素占比。屏上这一帧（`afterScreenUpdates: false`，
    /// 不替它多排一次版，不然白屏截不到）。窗口要摆在屏上看得见（`.visibleOnScreen`）。
    static func ink(_ window: UIWindow) -> Double {
        let bounds = window.bounds
        let region = CGRect(x: 0, y: 60, width: bounds.width, height: bounds.height - 60 - 96 - 40)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: region, format: format).image { _ in
            window.drawHierarchy(in: CGRect(x: -region.minX, y: -region.minY, width: bounds.width, height: bounds.height),
                                 afterScreenUpdates: false)
        }
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        var counts: [Int: Int] = [:]
        var samples: [Int] = []
        for y in stride(from: 0, to: cg.height, by: 3) {
            for x in stride(from: 0, to: cg.width, by: 3) {
                let p = y * cg.bytesPerRow + x * 4
                let lum = Int(bytes[p]) + Int(bytes[p + 1]) + Int(bytes[p + 2])
                samples.append(lum)
                counts[lum, default: 0] += 1
            }
        }
        guard let background = counts.max(by: { $0.value < $1.value })?.key, !samples.isEmpty else { return 0 }
        return Double(samples.filter { abs($0 - background) > 60 }.count) / Double(samples.count)
    }

    /// 输入区的高度（弹键盘时输入区连同键盘一起顶上来，滚动区变矮）。
    @MainActor @Observable
    final class Composer { var height: CGFloat = 96 }

    struct Harness: View {
        let chat: ConsoleRemoteChat
        let composer: Composer
        var body: some View {
            MobileConsoleTranscript(chat: chat)
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.gray.frame(height: composer.height) }
        }
    }

    private func resize(_ window: UIWindow, _ host: UIViewController, to size: CGSize) {
        window.frame = CGRect(origin: window.frame.origin, size: size)
        host.view.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
    }

    func testRotatingKeepsTheLastMessageInView() async throws {
        let chat = chat(items(120), delay: .zero)
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView: AnyView(
            Harness(chat: chat, composer: Composer())))
        defer { window.isHidden = true }
        var gap = try await settledGap(window)
        XCTAssertLessThanOrEqual(abs(gap), 2, "打开时在底部")

        resize(window, host, to: CGSize(width: 760, height: 390))
        gap = try await settledGap(window)
        print("[console-scroll-ios] landscape gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "转成横屏：还在最后一条")

        resize(window, host, to: CGSize(width: 390, height: 760))
        gap = try await settledGap(window)
        print("[console-scroll-ios] portrait again gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "转回竖屏：还在最后一条")
    }

    func testSendingWithTheKeyboardUpKeepsTheConversationAtTheBottom() async throws {
        let mac = FakeMac(items(120))
        let chat = ConsoleRemoteChat(consoleID: UUID()) { request in
            try? await Task.sleep(for: .milliseconds(80))
            return mac.perform(request)
        }
        await chat.sync()
        let composer = Composer()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView: AnyView(
            Harness(chat: chat, composer: composer)))
        defer { window.isHidden = true }
        _ = try await settledGap(window)

        composer.height = 96 + 336
        var gap = try await settledGap(window)
        print("[console-scroll-ios] keyboard up gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "弹出键盘：最后一条留在键盘上面")

        await chat.send(text: "批准 2155，顺便看一下 #2160 的 CI")
        gap = try await settledGap(window)
        print("[console-scroll-ios] after send gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "发出去：自己那条露在最下面")

        mac.claudeReplies(String(repeating: "好的，已经合并 #2155，#2160 的 CI 还在跑。", count: 12))
        await chat.sync()
        composer.height = 96
        gap = try await settledGap(window)
        print("[console-scroll-ios] reply + keyboard down gap \(gap)")
        XCTAssertLessThanOrEqual(abs(gap), 2, "Claude 回了、键盘收起：还在最后一条")
    }

    /// 往上翻着看旧的：转屏、新消息都不把人拽回底部。
    func testDoesNotPullBackWhenScrolledUp() async throws {
        let mac = FakeMac(items(120))
        let chat = ConsoleRemoteChat(consoleID: UUID()) { mac.perform($0) }
        await chat.sync()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView: AnyView(
            Harness(chat: chat, composer: Composer())))
        defer { window.isHidden = true }
        _ = try await settledGap(window)
        let scroll = try scrollView(in: window)
        // 用户拖动往上翻（走真的拖动相位：程序设 contentOffset 不算用户在滚）。先开始拖、再挪、再松手（同真的拖动的先后：
        // 挪动之前用户已经接手，挪动中重排了也不再被当成跟着底部拉回去）。
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y - 3000), animated: false)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        try? await Task.sleep(for: .milliseconds(300))
        let before = scroll.contentOffset.y
        mac.claudeReplies("新的一条")
        await chat.sync()
        try? await Task.sleep(for: .milliseconds(800))
        print("[console-scroll-ios] scrolled up: before \(before) after \(scroll.contentOffset.y) gap \(gap(scroll))")
        XCTAssertGreaterThan(gap(scroll), 1000, "往上翻着：新消息来了不拽回底部")
    }

    /// 2026-12-04 用户报（Duo 录屏）：弹出键盘，最后几条被输入框和键盘盖住。往上翻过、再翻回底部之后就不跟了：
    /// 停下时算的「离底多远」把底部垫的那一截（输入区）多算了一遍，在底部也算成 105pt，超过容差，判成没在底部。
    /// 这里用合成手指真的拖一遍（拖动相位、回弹都是 UIKit 的），翻回底部后把输入区顶高，最后一条要留在它上面。
    func testFollowsAgainAfterScrollingUpAndBackToTheBottom() async throws {
        let chat = chat(items(120), delay: .zero)
        await chat.sync()
        let composer = Composer()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .visibleOnScreen,
                                                 rootView: AnyView(Harness(chat: chat, composer: composer)))
        defer { MobileProbeWindow.closeAll() }
        _ = try await settledGap(window)
        let scroll = try scrollView(in: window)
        let finger = try SyntheticFinger(window: window)

        try await drag(finger, from: CGPoint(x: 195, y: 200), by: 220)
        try? await Task.sleep(for: .milliseconds(900))
        XCTAssertGreaterThan(gap(scroll), 100, "往上翻了一截")
        try await drag(finger, from: CGPoint(x: 195, y: 420), by: -340)
        try? await Task.sleep(for: .milliseconds(1500))
        XCTAssertLessThanOrEqual(abs(gap(scroll)), 2, "翻回底部（回弹之后停在最后一条）")

        composer.height = 96 + 336
        let up = try await settledGap(window)
        print("[console-scroll-ios] back at bottom, keyboard up gap \(up)")
        XCTAssertLessThanOrEqual(abs(up), 2, "翻回底部之后弹出键盘：最后一条留在键盘上面")

        composer.height = 96
        let down = try await settledGap(window)
        XCTAssertLessThanOrEqual(abs(down), 2, "键盘收起：还在最后一条")
    }

    /// 2026-12-05 用户报（Duo 录屏）：点上面收起键盘时记录被系统带着动画滚上去一截，动画停下的那一刻被当成「用户翻上去了」，
    /// 之后再弹键盘就不跟底部，最后几条压在键盘下面。系统 / 程序带起来的滚动停下时不改「跟着底部」：这里用一次 UIKit 的
    /// 动画滚动顶替键盘带的那段，停下之后把输入区顶高，最后一条要留在它上面。
    func testAnAnimatedScrollThatStopsAwayFromTheBottomKeepsFollowing() async throws {
        let chat = chat(items(120), delay: .zero)
        await chat.sync()
        let composer = Composer()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), placement: .visibleOnScreen,
                                                 rootView: AnyView(Harness(chat: chat, composer: composer)))
        defer { MobileProbeWindow.closeAll() }
        _ = try await settledGap(window)
        let scroll = try scrollView(in: window)

        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y - 120), animated: true)
        try? await Task.sleep(for: .milliseconds(700))

        composer.height = 96 + 336
        let up = try await settledGap(window)
        print("[console-scroll-ios] after animated scroll, keyboard up gap \(up)")
        XCTAssertLessThanOrEqual(abs(up), 2, "动画滚动停在半路之后弹键盘：最后一条留在键盘上面")
    }

    private func drag(_ finger: SyntheticFinger, from start: CGPoint, by dy: CGFloat) async throws {
        try finger.down(at: start)
        for step in 1 ... 12 {
            try await Task.sleep(for: .milliseconds(12))
            try finger.move(to: CGPoint(x: start.x, y: start.y + dy * CGFloat(step) / 12))
        }
        // 停一下再松手：不带惯性，停在哪里由回弹定。
        try finger.hold()
        try await Task.sleep(for: .milliseconds(120))
        try finger.hold()
        try finger.up()
    }

    /// 在 Code 标签页里转屏：竖屏只有对话（窄），横屏列表与对话并排（宽过 700），对话的宽度跟着变。
    func testRotatingInTheCodeTabKeepsTheLastMessageInView() async throws {
        var portraitGap: CGFloat = .nan
        let gap = try await openFromCodeTab(width: 390, count: 120) { window, host in
            self.resize(window, host, to: CGSize(width: 844, height: 390))
            try? await Task.sleep(for: .milliseconds(1500))
            if let scroll = try? self.visibleConsoleScroll(in: window) { portraitGap = self.gap(scroll) }
            self.resize(window, host, to: CGSize(width: 390, height: 844))
            try? await Task.sleep(for: .milliseconds(1500))
        }
        print("[console-scroll-ios] code tab landscape gap \(portraitGap), back to portrait gap \(gap)")
        XCTAssertLessThanOrEqual(abs(portraitGap), 2, "转成横屏（列表与对话并排）：还在最后一条")
        XCTAssertLessThanOrEqual(abs(gap), 2, "转回竖屏：还在最后一条")
    }

    @MainActor @Observable
    final class ComposerFocusProbe {
        var dismissCount = 0
        var observedFocused = false
    }

    struct ComposerFocusHarness: View {
        let chat: ConsoleRemoteChat
        let probe: ComposerFocusProbe
        @FocusState private var focused: Bool

        var body: some View {
            MobileConsoleComposer(chat: chat, focused: $focused)
                .onChange(of: focused, initial: true) { _, value in probe.observedFocused = value }
                .onChange(of: probe.dismissCount) { _, _ in focused = false }
        }
    }

    /// 控制台聊天滚动时立即收起键盘（输入框挂在 safeAreaInset 里，用 `.interactively` 必须拖过整块输入区再滑进键盘才能收），
    /// 且聚焦输入框后 `@FocusState` 同步成 true（点上方空白处收键盘的手势按它开关）、清掉焦点后立刻交出第一响应者。
    /// 输入框里不放「收起键盘」按钮（2026-12-04 用户定：点上方空白处就收）。
    func testConsoleTranscriptDismissesKeyboardOnDragAndFocusStateFollowsTheField() async throws {
        let gap = try await openFromCodeTab(width: 390, count: 40) { window, _ in
            let scroll = try self.visibleConsoleScroll(in: window)
            XCTAssertTrue([.onDrag, .onDragWithAccessory].contains(scroll.keyboardDismissMode),
                          "拖动聊天记录即刻收起键盘，实际 \(scroll.keyboardDismissMode.rawValue)")
        }
        XCTAssertLessThanOrEqual(abs(gap), 2)

        let probe = ComposerFocusProbe()
        let chat = chat(items(10), delay: .zero)
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 200),
                                                 placement: .visibleOnScreen, isolateHost: true,
                                                 rootView: AnyView(ComposerFocusHarness(chat: chat, probe: probe)))
        defer { MobileProbeWindow.closeAll() }
        try? await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()

        let textView = try XCTUnwrap(firstView(ofType: UITextView.self, in: window), "控制台输入框")
        XCTAssertTrue(textView.becomeFirstResponder(), "聚焦控制台输入框")
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(textView.isFirstResponder)
        XCTAssertTrue(probe.observedFocused, "聚焦输入框后应同步 FocusState（点空白处收键盘靠它）")

        probe.dismissCount += 1
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(textView.isFirstResponder, "清掉 FocusState 后应交出第一响应者、收起键盘")
        XCTAssertFalse(probe.observedFocused)
    }

    private func firstView<T: UIView>(ofType _: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = firstView(ofType: T.self, in: subview) { return found }
        }
        return nil
    }

    private func visibleConsoleScroll(in window: UIWindow) throws -> UIScrollView {
        var visible: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, window.bounds.intersects(scroll.convert(scroll.bounds, to: window)) {
                visible.append(scroll)
            }
            view.subviews.forEach(walk)
        }
        walk(window)
        return try XCTUnwrap(visible.max { $0.contentSize.height < $1.contentSize.height })
    }
}
