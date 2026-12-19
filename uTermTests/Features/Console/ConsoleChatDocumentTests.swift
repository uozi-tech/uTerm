import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 控制台聊天整段一个 Metal 文档（`ConsoleChatFeed`）：每种记录换成什么（文档里的字、嵌入槽、淡字的一行）；裸网址、路径写成
/// 链接（`ConsoleAutolink`）；几条消息的字能一起选；「待你处理 ↑」按宿主报的可见范围出、点了跳过去；挂载的主线程开销。
@MainActor
final class ConsoleChatDocumentTests: XCTestCase {
    private var directory: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-doc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private func makeHub() -> ConsoleChatHub {
        ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
    }

    private func mount(_ hub: ConsoleChatHub, feed: ConsoleChatFeed? = nil, control: AgentTranscriptMetalControl? = nil,
                       size: NSSize = NSSize(width: 760, height: 620)) -> NSHostingView<ConsoleChatView> {
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {},
                                                           directory: "/srv/app", chatFeed: feed, chatControl: control))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen)
        windows.append(window)
        return host
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func documentView(_ host: NSView) async throws -> MarkdownDocumentView {
        var found: MarkdownDocumentView?
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            found = host.firstScrollView()?.superview as? MarkdownDocumentView
            return found?.hasDocument == true
        }
        return try XCTUnwrap(found, "聊天区不是一个 Metal 文档")
    }

    private func plan(_ id: String) -> ConsolePlanCard {
        ConsolePlanCard(planID: id, title: "计划 \(id)", items: [
            ConsolePlanItem(key: "issue#1", summary: "关闭：判为重复", detail: "细节", draft: "感谢反馈"),
        ])
    }

    // MARK: 换成什么

    func testEachKindMapsToTextSlotsOrALine() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var user = ConsoleChatItem(id: "u1", date: date, role: .user, kind: .message, text: "看一下 internal/a.go",
                                   attachments: [ConsoleStoredAttachment(
                                       info: ConsoleAttachmentInfo(id: "f1", name: "a.png", mime: "image/png", size: 10, kind: "image"),
                                       fileName: "f1-a.png")])
        var kinds = ConsoleChatFeed.items(of: user, statusShowsTime: true).map(\.kind)
        XCTAssertEqual(kinds.count, 3)
        XCTAssertEqual(kinds[0], .userText("看一下 internal/a.go"), "你的消息是文档里的气泡（原样，不改写链接）")
        XCTAssertEqual(kinds[1], .slot(ConsoleChatFeed.Slot.attachments("u1").id))
        XCTAssertEqual(kinds[2], .slot(ConsoleChatFeed.Slot.footer("u1").id))

        user.recalled = true
        XCTAssertEqual(ConsoleChatFeed.items(of: user, statusShowsTime: true).map(\.kind),
                       [.slot(ConsoleChatFeed.Slot.footer("u1").id)], "撤回了的只剩下面那一行")

        let reply = ConsoleChatItem(id: "c1", date: date, role: .claude, kind: .notify, text: "改了 internal/a.go")
        kinds = ConsoleChatFeed.items(of: reply, statusShowsTime: true).map(\.kind)
        guard case .speaker(let speaker) = kinds.first else { return XCTFail("没有说话人那一行：\(kinds)") }
        XCTAssertTrue(speaker.text.hasPrefix("Claude 提醒"))
        XCTAssertEqual(speaker.symbol, "bell")
        XCTAssertEqual(kinds.last, .assistantText("改了 [internal/a.go](<uterm-path:internal/a.go>)"),
                       "Claude 的消息里裸的路径写成链接")

        let status = ConsoleChatItem(id: "s1", date: date, role: .system, kind: .status, text: "Claude 已连上聊天")
        guard case .status(let line) = ConsoleChatFeed.items(of: status, statusShowsTime: false).first?.kind else {
            return XCTFail("状态行不是淡字的一行")
        }
        XCTAssertEqual(line.text, "Claude 已连上聊天")

        let planItem = ConsoleChatItem(id: "p1", role: .claude, kind: .plan, text: "", plan: plan("P1"))
        XCTAssertEqual(ConsoleChatFeed.items(of: planItem, statusShowsTime: true).map(\.kind),
                       [.slot(ConsoleChatFeed.Slot.plan("p1").id)])

        let request = ConsolePermissionRequest(requestID: "abcde", toolName: "Bash", description: "跑测试")
        var permission = ConsoleChatItem(id: "q1", role: .claude, kind: .permission, text: "", permission: request)
        XCTAssertEqual(ConsoleChatFeed.items(of: permission, statusShowsTime: true).map(\.kind),
                       [.slot(ConsoleChatFeed.Slot.permission("q1").id)], "没答的权限是卡片（槽）")
        permission.verdict = "allow"
        guard case .status(let answered) = ConsoleChatFeed.items(of: permission, statusShowsTime: true).first?.kind else {
            return XCTFail("答过的权限不是一行")
        }
        XCTAssertEqual(answered.symbol, "checkmark.shield")
        XCTAssertEqual(answered.text, ConsoleCopy.permissionVerdict("allow", tool: "Bash"))
    }

    func testSlotIDsRoundTrip() {
        for slot in [ConsoleChatFeed.Slot.plan("a"), .permission("b"), .attachments("c"), .footer("d")] {
            XCTAssertEqual(ConsoleChatFeed.Slot(id: slot.id), slot)
        }
        XCTAssertNil(ConsoleChatFeed.Slot(id: "tool:1"))
        XCTAssertEqual(ConsoleChatFeed.itemID(ofEntry: ConsoleChatFeed.entryID("abc", "text")), "abc")
    }

    // MARK: 在界面里

    /// 几条消息的字能一起选、一起拷；卡片是嵌在文档里的原生视图。
    func testSelectsAcrossMessagesAndCardsAreSlots() async throws {
        defer { closeAllWindows() }
        let hub = makeHub()
        try hub.send(text: "第一个问题", files: [])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第一条回答 Alpha。"), files: [])
        try hub.send(text: "第二个问题", files: [])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P9")), files: [])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第二条回答 Omega。"), files: [])
        let host = mount(hub)
        let view = try await documentView(host)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-console-doc-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        await waitUntil { view.pageRectForTesting(ofText: "Omega") != nil }
        let planID = try XCTUnwrap(hub.items.first { $0.kind == .plan }?.id)
        await waitUntil { view.liveSlotIDsForTesting.contains(ConsoleChatFeed.Slot.plan(planID).id) }
        XCTAssertTrue(view.liveSlotIDsForTesting.contains(ConsoleChatFeed.Slot.plan(planID).id), "计划卡片没嵌进文档")

        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        let window = try XCTUnwrap(host.window)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        page.mouseDown(with: event(.leftMouseDown, NSPoint(x: first.minX + 1, y: first.midY)))
        page.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: last.maxX - 1, y: last.midY)))
        page.mouseUp(with: event(.leftMouseUp, NSPoint(x: last.maxX - 1, y: last.midY)))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string), "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("第二个问题") && copied.contains("Omega"), copied)
        XCTAssertFalse(copied.contains("关闭：判为重复"), "卡片里的字不跟着文档一起选")
    }

    /// 停在底上时最后一条紧挨着输入区：页面在垫底的那一点的顶上收尾（`trimsLastBlock`），下面只剩一段的段距。
    /// 换过去之前（SwiftUI 列表）最后一条下面垫 4pt；改之前的 Metal 文档在这里空着 86pt（段距 11 + 垫底那一点连同
    /// 文档末尾两个空行 57 + 核心在页面最后留的一个栏边距 18）。
    func testLastMessageSitsRightAboveTheComposer() async throws {
        defer { closeAllWindows() }
        let hub = makeHub()
        for index in 0 ..< 10 {
            try hub.send(text: "问题 \(index)", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "最后一条回答 \(index)。"), files: [])
        }
        let host = mount(hub)
        let view = try await documentView(host)
        await waitUntil { view.pageRectForTesting(ofText: "最后一条回答 9") != nil }
        try await Task.sleep(for: .milliseconds(500))
        let scroll = try XCTUnwrap(view.firstScrollView())
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "最后一条回答 9"))
        let gap = scroll.documentVisibleRect.maxY - last.maxY
        print(String(format: "[console-gap] 最后一行到视口底 %.1fpt", gap))
        XCTAssertGreaterThanOrEqual(gap, 0, "最后一行被视口底边切掉了")
        XCTAssertLessThan(gap, 16, "最后一条下面空了一大截")
    }

    /// 视口上面有没处理的卡片：「待你处理」按宿主报的可见范围算出来；跳过去之后那张卡片进了视口，上面就没有了。
    func testPendingCardsAboveTheViewportAndJump() async throws {
        defer { closeAllWindows() }
        let hub = makeHub()
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P1")), files: [])
        for index in 0 ..< 30 {
            try hub.send(text: "问题 \(index)", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply,
                                     text: (0 ..< 4).map { "第 \(index) 条回答的第 \($0) 段，写长一些占高度。" }.joined(separator: "\n\n")),
                         files: [])
        }
        let feed = ConsoleChatFeed(items: { [hub] in hub.items })
        let host = mount(hub, feed: feed)
        let view = try await documentView(host)
        let planID = try XCTUnwrap(hub.items.first?.id)
        await waitUntil { !feed.pendingAbove.isEmpty }
        XCTAssertEqual(feed.pendingAbove, [planID], "停在底部，上面那张没批的计划卡片要提示")

        // 同胶囊的动作：按那张卡片的条目编号滚过去。
        let entry = try XCTUnwrap(feed.cardEntryID(planID))
        let control = AgentTranscriptMetalControl()
        control.view = view as? AgentTranscriptMetalView
        let slot = MarkdownDocumentSlot.markdown(id: ConsoleChatFeed.Slot.plan(planID).id)
        let found = try XCTUnwrap(view.sourceText.range(of: slot))
        let start = view.sourceText.utf8.distance(from: view.sourceText.startIndex, to: found.lowerBound)
        view.reveal(start..<start + slot.utf8.count)
        await waitUntil { feed.pendingAbove.isEmpty }
        XCTAssertEqual(feed.pendingAbove, [], "跳到那张卡片之后上面就没有了")
        XCTAssertTrue(entry.hasPrefix(planID))
    }

    /// 一打开只交最近一页（`ChatTailWindow.pageSize`）：顶上是「加载更早的消息」，滚到顶上附近往前接一页，读者看着的字
    /// 不动。视口上面有一张还没载进来的卡片：「待你处理」照样算它，跳过去时先把那一段载进来再滚到它。
    func testOpensWithTheLatestPageAndLoadsEarlierAndJumpsToUnloadedCards() async throws {
        defer { closeAllWindows() }
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        let hub = makeHub()
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P0")), files: [])
        for index in 0 ..< 450 {
            try hub.send(text: "问题 \(index)", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第 \(index) 条回答。"), files: [])
        }
        let feed = ConsoleChatFeed(items: { [hub] in hub.items })
        let host = mount(hub, feed: feed)
        let view = try await documentView(host)
        XCTAssertFalse(feed.reachedStart)
        XCTAssertTrue(view.sourceText.contains("加载更早的消息"), "顶上没有「加载更早的消息」")
        XCTAssertFalse(view.sourceText.contains("问题 0\n"), "一打开交了全部消息")
        XCTAssertTrue(view.sourceText.contains("第 449 条回答"))
        let planID = try XCTUnwrap(hub.items.first?.id)
        await waitUntil { feed.pendingAbove == [planID] }
        XCTAssertEqual(feed.pendingAbove, [planID], "没载进来的卡片也要算进「待你处理」")

        // 往前接一页：读者看着的字留在原处。往前接是在滚到顶上附近（离顶 600pt 内）或点了顶上「加载更早的消息」时，
        // 这里同样先停在载进来的最前面几条（协调器的做法：先不跟末尾，再往前接），读回画面比前后两帧。
        feed.setFollowsTail(false)
        let scroll = try XCTUnwrap(view.firstScrollView())
        scroll.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY + 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(500))
        let beforeFrame = try await settledFrame(view)
        let before = try XCTUnwrap(beforeFrame)
        await feed.loadEarlier()
        await waitUntil { view.sourceText.contains("问题 100\n") }
        XCTAssertFalse(feed.reachedStart, "901 条：接了一页还没到头")
        try await Task.sleep(for: .milliseconds(500))
        let middleFrame = try await settledFrame(view)
        let middle = try XCTUnwrap(middleFrame)
        let changed = Self.movedFraction(before, middle)
        print(String(format: "[console-window] 往前接一页前后画面变了 %.1f%%", changed * 100))
        XCTAssertLessThan(changed, 0.01, "往前接一页时视口跳了")
        await feed.loadEarlier()
        await waitUntil { feed.reachedStart && view.sourceText.contains("问题 0\n") }
        XCTAssertTrue(feed.reachedStart)
        XCTAssertFalse(view.sourceText.contains("加载更早的消息"), "接到头了顶上还有「加载更早的消息」")

        // 重新开一份（窗口回到最近一页），跳到那张没载进来的卡片（同胶囊的动作，经协调器）。
        closeAllWindows()
        let fresh = ConsoleChatFeed(items: { [hub] in hub.items })
        let control = AgentTranscriptMetalControl()
        let host2 = mount(hub, feed: fresh, control: control)
        let view2 = try await documentView(host2)
        XCTAssertFalse(fresh.reachedStart)
        await waitUntil { fresh.pendingAbove == [planID] }
        fresh.jump(toCard: planID) { control.reveal(itemID: $0) }
        let slot = ConsoleChatFeed.Slot.plan(planID).id
        await waitUntil {
            guard let frame = view2.slotFramesForTesting[slot], let scroll2 = view2.firstScrollView() else { return false }
            return scroll2.documentVisibleRect.intersects(frame)
        }
        let frame = try XCTUnwrap(view2.slotFramesForTesting[slot], "那张卡片没载进来")
        XCTAssertTrue(try XCTUnwrap(view2.firstScrollView()).documentVisibleRect.intersects(frame), "没滚到那张卡片")
        await waitUntil { fresh.pendingAbove.isEmpty }
        XCTAssertEqual(fresh.pendingAbove, [], "跳过去之后上面就没有了")
    }

    /// 画布上一帧（没有等着画的、连着四次一样才算停稳）。
    private func settledFrame(_ view: MarkdownDocumentView) async throws -> CGImage? {
        var last: CGImage?, same = 0
        for _ in 0 ..< 60 {
            try await Task.sleep(for: .milliseconds(50))
            guard view.frameIsCurrent, let next = UICatalogRenderer.metalImage(view) else { same = 0; continue }
            same = last.map { Self.changedFraction($0, next) == 0 } == true ? same + 1 : 0
            if same == 3 { return next }
            last = next
        }
        return last
    }

    /// 往前接一页时画面不动，停在哪都一样：最顶上、顶上附近、早滚过一段又停下的地方。2026-12-19 只测了离顶 300pt 一处，
    /// 550pt、8000pt 其实跳了好几条（摆槽时排到上面没排过的部分，把视口里的字推走了），停在最顶上的跳到了接上来那一页的开头。
    func testLoadingEarlierKeepsTheViewportWhereverTheReaderIs() async throws {
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        for offset in [0.0, 100, 300, 550, 2000, 8000] {
            defer { closeAllWindows() }
            let hub = makeHub()
            for index in 0 ..< 450 {
                try hub.send(text: "问题 \(index)", files: [])
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "第 \(index) 条回答。"), files: [])
            }
            let feed = ConsoleChatFeed(items: { [hub] in hub.items })
            let view = try await documentView(mount(hub, feed: feed))
            feed.setFollowsTail(false)
            let scroll = try XCTUnwrap(view.firstScrollView())
            scroll.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY + offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            let before = try await settledFrame(view)
            let first = try XCTUnwrap(before)
            let rows = feed.visibleRows.ids
            await feed.loadEarlier()
            await waitUntil { view.sourceText.contains("问题 100\n") }
            let after = try await settledFrame(view)
            let changed = Self.movedFraction(first, try XCTUnwrap(after))
            print(String(format: "[console-prepend] 离顶 %.0f：画面变了 %.3f%%", offset, changed * 100))
            // 停在顶上时「加载更早的消息」那一行换成了接上来的最后一条，只有那一小条变。
            XCTAssertLessThan(changed, offset < 60 ? 0.02 : 0.001, "离顶 \(offset) 往前接一页时视口跳了")
            if offset >= 60 { XCTAssertEqual(feed.visibleRows.ids, rows, "离顶 \(offset)：看着的不是原来那几条了") }
        }
    }

    /// 前后两帧里有多少像素对不上。上下差一个设备像素的算对上：滚动位置带小数，核心把字、气泡各自对齐到像素，
    /// 挪过之后各自可能差一个。
    static func movedFraction(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow,
              let da = a.dataProvider?.data as Data?, let db = b.dataProvider?.data as Data? else { return 1 }
        let pa = [UInt8](da), pb = [UInt8](db)
        var moved = 0, total = 0
        for y in stride(from: 1, to: a.height - 1, by: 2) {
            for x in stride(from: 0, to: a.width, by: 2) {
                let i = y * a.bytesPerRow + x * 4
                total += 1
                let same = [0, -a.bytesPerRow, a.bytesPerRow].contains { shift in
                    (0 ..< 4).allSatisfy { abs(Int(pa[i + $0]) - Int(pb[i + shift + $0])) <= 2 }
                }
                if !same { moved += 1 }
            }
        }
        return total == 0 ? 1 : Double(moved) / Double(total)
    }

    /// 两帧里有多少像素不一样（隔 2 个取一个）。
    static func changedFraction(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height,
              let da = a.dataProvider?.data as Data?, let db = b.dataProvider?.data as Data? else { return 1 }
        var changed = 0, total = 0
        for y in stride(from: 0, to: a.height, by: 2) {
            for x in stride(from: 0, to: a.width, by: 2) {
                let i = y * a.bytesPerRow + x * 4
                total += 1
                if da[i] != db[i] || da[i + 1] != db[i + 1] || da[i + 2] != db[i + 2] || da[i + 3] != db[i + 3] { changed += 1 }
            }
        }
        return total == 0 ? 1 : Double(changed) / Double(total)
    }

    private func utf8Range(of text: String, in source: String) -> Range<Int>? {
        guard let range = source.range(of: text) else { return nil }
        let start = source.utf8.distance(from: source.startIndex, to: range.lowerBound)
        return start ..< start + text.utf8.count
    }

    // MARK: 挂载开销

    /// 打开一个有 500 / 2000 条消息的控制台：从建视图到画出第一帧的主线程时间。
    ///
    /// 读数（2026-12-19，本机，Debug、透明在屏窗口）：一打开只交最近 400 条（`ChatTailWindow`）之后，500 条挂载 51.4ms、
    /// 第一帧 45.1ms，2000 条挂载 50.2ms、第一帧 43.5ms，和条数无关。分页之前 2000 条挂载 258.9ms。只打印、不设闸门。
    func testMountCostFor500And2000Messages() async throws {
        var readings: [String] = []
        for count in [500, 2000] {
            defer { closeAllWindows() }
            let hub = makeHub()
            for index in 0 ..< count / 2 {
                try hub.send(text: "看一下第 \(index) 项", files: [])
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply,
                                         text: "## 第 \(index) 项\n\n结论：改动只涉及 `go.mod` 与 internal/cert/issue.go:\(index)。\n\n- 证据一\n- 证据二"),
                             files: [])
            }
            XCTAssertEqual(hub.items.count, count)
            let start = CACurrentMediaTime()
            let host = mount(hub)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let mountMS = (CACurrentMediaTime() - start) * 1000
            let view = try await documentView(host)
            let deadline = ContinuousClock.now + .seconds(10)
            while view.firstFrameTime == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let firstFrameMS = ((view.firstFrameTime ?? CACurrentMediaTime()) - start) * 1000
            readings.append(String(format: "%d 条：挂载 %.1fms，第一帧 %.1fms", count, mountMS, firstFrameMS))
            XCTAssertNotNil(view.firstFrameTime, "\(count) 条没画出第一帧")
        }
        print("[console-mount] " + readings.joined(separator: "；"))
    }
}

/// 裸网址、路径写成显式的链接（核心不认裸的）；围栏代码、已有链接、尖括号链接原样。
final class ConsoleAutolinkTests: XCTestCase {
    func testBareURLsAndPathsBecomeLinks() {
        XCTAssertEqual(ConsoleAutolink.markdown("PR https://github.com/x/y/pull/1（开到 dev）"),
                       "PR [https://github.com/x/y/pull/1](<https://github.com/x/y/pull/1>)（开到 dev）")
        XCTAssertEqual(ConsoleAutolink.markdown("改了 internal/cert/issue.go:120 和 ~/.claude/settings.json，"),
                       "改了 [internal/cert/issue.go:120](<uterm-path:internal/cert/issue.go:120>) 和 "
                           + "[~/.claude/settings.json](<uterm-path:~/.claude/settings.json>)，")
        XCTAssertEqual(ConsoleAutolink.markdown("在 `go.mod` 里"), "在 [`go.mod`](<uterm-path:go.mod>) 里",
                       "整段行内代码是文件名：整段做成链接")
        XCTAssertEqual(ConsoleAutolink.markdown("跑 `gh pr merge 1 --squash`"), "跑 `gh pr merge 1 --squash`")
        XCTAssertEqual(ConsoleAutolink.markdown("my_file_name/a_b.go"),
                       "[my\\_file\\_name/a\\_b.go](<uterm-path:my_file_name/a_b.go>)", "链接文字里的下划线不当强调")
    }

    func testLeavesCodeBlocksAndExistingLinksAlone() {
        let fenced = "看：\n\n```\ncat internal/a.go\nhttps://example.com\n```\n\n完了"
        XCTAssertEqual(ConsoleAutolink.markdown(fenced), fenced)
        let indentedFence = "  ~~~sh\n  ls /etc/hosts\n  ~~~"
        XCTAssertEqual(ConsoleAutolink.markdown(indentedFence), indentedFence)
        XCTAssertEqual(ConsoleAutolink.markdown("见 [文档](https://example.com/a.md) 与 <https://example.com/b>"),
                       "见 [文档](https://example.com/a.md) 与 <https://example.com/b>")
        XCTAssertEqual(ConsoleAutolink.markdown("分支 fix/2150-seed，版本 v3.0.8，运行 /compact"),
                       "分支 fix/2150-seed，版本 v3.0.8，运行 /compact", "分支名、版本、斜杠命令不认")
        let plain = "没有链接的一段话。"
        XCTAssertEqual(ConsoleAutolink.markdown(plain), plain)
    }
}
