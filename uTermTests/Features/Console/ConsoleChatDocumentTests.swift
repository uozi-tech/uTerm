import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 控制台聊天整段一个 Metal 文档（`ConsoleChatFeed`）：每种记录换成什么（文档里的字、嵌入槽、淡字的一行）；裸网址、路径写成
/// 链接（`MarkdownAutolink`）；几条消息的字能一起选；「待你处理 ↑」按宿主报的可见范围出、点了跳过去；挂载的主线程开销。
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

    private func documentView(_ host: NSView) async throws -> MarkdownDocumentView {
        var found: MarkdownDocumentView?
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            found = host.metalDocuments().first
            // 视图建好时还没有大小，等排过一遍再交出去。
            return found?.hasDocument == true && (found?.pageFrame.height ?? 0) > 0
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
        XCTAssertEqual(kinds.last, .assistantText("改了 internal/a.go"), "原样：路径写成链接是拼文档的一步")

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

    /// 没有要处理的卡片时宿主不问可见范围（问一次核心的显示列表就作废）；来了一张，不用滚动就知道看得见哪几条。
    func testVisibleRowsAreReportedOnlyWhileACardWaits() async throws {
        let hub = makeHub()
        for index in 0 ..< 30 { try hub.send(text: "问题 \(index)", files: []) }
        let feed = ConsoleChatFeed(items: { [hub] in hub.items })
        let view = try await documentView(mount(hub, feed: feed))
        XCTAssertNil(view.onVisibleRange)
        XCTAssertEqual(feed.visibleRows.ids, [])
        feed.setFollowsTail(false)
        let scroll = try XCTUnwrap(view.firstScrollView())
        scroll.contentView.scroll(to: NSPoint(x: 0, y: view.pageFrame.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P1")), files: [])
        await waitUntil { feed.visibleRows.ids.contains(hub.items[0].id) }
        XCTAssertTrue(feed.visibleRows.ids.contains(hub.items[0].id), "停在最上面，看得见的是第一条")
        XCTAssertEqual(feed.pendingAbove, [], "卡片在下面，不是上面")
    }

    /// 每条消息变了都换上新内容：同一条改两次，第二次打开的编辑框是最新的字（2026-12-19：版本是手抄的几个字段，漏了 `text`，
    /// 第二次改时「改过」本来就是真的，页脚那一槽不刷新，编辑框里还是第一次改完的字）。附件、回执、卡片的状态照旧也算。
    func testAnyChangeOfAMessageRefreshesItsSlots() throws {
        var item = ConsoleChatItem(id: "u1", role: .user, kind: .message, text: "第一版")
        var plan = ConsoleChatItem(id: "p1", role: .claude, kind: .plan, text: "", plan: plan("P1"))
        let feed = ConsoleChatFeed(items: { [item, plan] })
        var shown: [String] = []
        feed.slotView = { slot, message in
            if case .footer = slot { shown.append(message.text) }
            return AnyView(EmptyView())
        }
        let source = try XCTUnwrap(feed.slotSource)
        let footer = ConsoleChatFeed.Slot.footer("u1").id, card = ConsoleChatFeed.Slot.plan("p1").id
        _ = feed.items
        var last = (footer: source.slotVersion(footer), card: source.slotVersion(card))
        func step(_ what: String, footerChanges: Bool, cardChanges: Bool, _ change: () -> Void) {
            change()
            _ = feed.items
            let now = (footer: source.slotVersion(footer), card: source.slotVersion(card))
            XCTAssertEqual(now.footer != last.footer, footerChanges, "\(what)：页脚")
            XCTAssertEqual(now.card != last.card, cardChanges, "\(what)：卡片")
            last = now
        }
        step("第一次改", footerChanges: true, cardChanges: false) { item.text = "第二版"; item.edited = true }
        step("第二次改", footerChanges: true, cardChanges: false) { item.text = "第三版" }
        _ = source.slotContent(footer)
        XCTAssertEqual(shown.last, "第三版")
        step("什么都没变", footerChanges: false, cardChanges: false) {}
        step("回执变了", footerChanges: true, cardChanges: false) { item.receipt = ConsoleWire.Receipt.read }
        step("卡片换状态", footerChanges: false, cardChanges: true) {
            plan.itemStates = ["issue#1": ConsoleItemState(status: ConsoleWire.ItemStatus.approved)]
        }
    }

    /// 关掉控制台的聊天之后，聊天记录不再被抓着。
    func testClosingReleasesTheFeed() async throws {
        let hub = makeHub()
        try hub.send(text: "问题", files: [])
        weak var feed: ConsoleChatFeed?
        do {
            let made = ConsoleChatFeed(items: { [weak hub] in hub?.items ?? [] })
            feed = made
            _ = try await documentView(mount(hub, feed: made))
        }
        closeAllWindows()
        await waitUntil { feed == nil }
        XCTAssertNil(feed, "视图拆掉了，聊天的数据源还在")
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
            // 有没处理的卡片，宿主才报看得见哪几条。
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P1")), files: [])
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
            // 各用各的目录：上一轮的存档晚一步落盘，同一个目录下一轮会读进来。
            let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory.appending(path: "\(count)")))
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

    // MARK: 你的消息下面那一行重用

    /// 逐个像素比的两边都用它开窗：窗口自己先显示过一次，再放内容。还没显示过的窗口里第一次画着色的系统图标（排着的那一行的
    /// 沙漏），颜色的取整和显示过的差 1 级（在外接的 DELL U2720Q 上量到的），画好的那张还一直留着：内容一样也比不相等。
    private func settledWindow(_ content: NSView) -> NSWindow {
        let window = ProbeWindow.make(contentRect: content.frame, placement: .transparentOnScreen)
        window.displayIfNeeded()
        window.contentView = content
        return window
    }

    /// 每条的时间、回执、「已编辑」都不一样的几十条，直接交给文档（不经 hub，回执能写死）。
    private func mountFooters(_ count: Int) -> (host: NSView, items: [ConsoleChatItem], hub: ConsoleChatHub) {
        let hub = makeHub()
        let receipts = [nil, ConsoleWire.Receipt.read, ConsoleWire.Receipt.queued]
        let items = (0..<count).map { index in
            var item = ConsoleChatItem(id: "u\(index)", date: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 420),
                                       role: .user, kind: .message, text: "第 \(index) 条")
            item.receipt = receipts[index % 3]
            item.edited = index % 4 == 1
            item.recalled = index % 7 == 5
            return item
        }
        let feed = ConsoleChatFeed(items: { items })
        feed.slotView = { slot, item in ConsoleChatSlots.content(slot, item: item, hub: hub, answers: ConsolePlanAnswers()) { _ in } }
        let host = NSHostingView(rootView: AgentTranscriptMetalMessages(
            transcript: feed, style: .console, behavior: .chat(followTolerance: AgentScrollPolicy.bottomTolerance),
            control: AgentTranscriptMetalControl()))
        host.frame = NSRect(x: 0, y: 0, width: 760, height: 320)
        windows.append(settledWindow(host))
        return (host, items, hub)
    }

    private func picture(_ view: NSView) throws -> Data {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try XCTUnwrap(rep.tiffRepresentation)
    }

    /// 同一条新建一份、一样大，画出来什么样。
    private func freshFooter(_ item: ConsoleChatItem, hub: ConsoleChatHub, size: NSSize) throws -> Data {
        let id = ConsoleChatFeed.Slot.footer(item.id)
        let host = NSHostingView(rootView: ConsoleChatSlots.content(id, item: item, hub: hub, answers: ConsolePlanAnswers()) { _ in }
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        host.frame = NSRect(origin: .zero, size: size)
        let window = settledWindow(host)
        defer { window.orderOut(nil) }
        return try picture(host)
    }

    private func slide(_ view: MarkdownDocumentView, by distance: CGFloat) async throws {
        let scroll = try XCTUnwrap(view.firstScrollView())
        let from = scroll.contentView.bounds.minY
        for step in 1...max(1, Int(abs(distance) / 60)) {
            let y = from + CGFloat(step) * 60 * (distance < 0 ? -1 : 1)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(view.pageFrame.minY, min(y, view.pageFrame.maxY - scroll.bounds.height))))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(200))
    }

    /// 滚一遍之后，摆着的每一行都是自己那条的时间、回执、「已编辑」（和新建的一份逐个像素比）。
    func testReusedFootersShowTheirOwnMessage() async throws {
        defer { closeAllWindows() }
        let (host, items, hub) = mountFooters(90)
        let view = try await documentView(host)
        await waitUntil { view.frameIsCurrent && !view.liveSlotIDsForTesting.isEmpty }
        func check(_ when: String) throws {
            var seen: Set<Data> = []
            let live = view.liveSlotIDsForTesting
            XCTAssertGreaterThan(live.count, 4, when)
            for id in live {
                let slot = try XCTUnwrap(ConsoleChatFeed.Slot(id: id)), shown = try XCTUnwrap(view.liveSlotViewForTesting(id))
                let item = try XCTUnwrap(items.first { $0.id == slot.itemID })
                let image = try picture(shown)
                XCTAssertEqual(image, try freshFooter(item, hub: hub, size: shown.bounds.size), "\(when)：\(id) 画的不是自己那条")
                seen.insert(image)
            }
            XCTAssertGreaterThan(seen.count, live.count / 2, "\(when)：几行画得都一样，比不出来")
        }
        try check("刚打开")
        try await slide(view, by: -1_500)
        XCTAssertFalse(view.spareSlotViewsForTesting.isEmpty, "没有重用，用例不作数")
        try check("往上滚")
        try await slide(view, by: 900)
        try check("滚回来一半")
    }

    /// 悬停着的那一行滚走、视图换给别的消息用了：别的行不亮，滚回来也不亮（每一行和没悬停的新建一份比）。
    func testHoverDoesNotCarryOverToAnotherMessage() async throws {
        defer { closeAllWindows() }
        let hub = makeHub()
        for index in 0..<60 { try hub.send(text: "第 \(index) 条", files: []) }
        let host = mount(hub)
        let view = try await documentView(host)
        await waitUntil { view.frameIsCurrent && view.liveSlotIDsForTesting.count > 4 }
        func picture(of id: String) throws -> Data { try self.picture(XCTUnwrap(view.liveSlotViewForTesting(id))) }
        func plain(_ id: String) throws -> Data {
            let slot = try XCTUnwrap(ConsoleChatFeed.Slot(id: id)), item = try XCTUnwrap(hub.items.first { $0.id == slot.itemID })
            return try freshFooter(item, hub: hub, size: XCTUnwrap(view.liveSlotViewForTesting(id)).bounds.size)
        }
        let id = try XCTUnwrap(view.liveSlotIDsForTesting.first { view.slotFramesForTesting[$0].map { $0.minY > view.scrollOffsetForTesting } == true })
        let row = try XCTUnwrap(view.liveSlotViewForTesting(id)), window = try XCTUnwrap(row.window)
        XCTAssertEqual(try picture(of: id), try plain(id), "还没悬停就不一样，比不了")
        let before = try plain(id)
        // 直接告诉这一行「指针进来了」（不发离开：滚走时要是没收到，正是会串到别的行上的情形）。
        // 进入事件要带上真的追踪区编号，SwiftUI 按它认。
        let point = row.convert(NSPoint(x: row.bounds.maxX - 20, y: row.bounds.midY), to: nil)
        func areas(_ view: NSView) -> [NSTrackingArea] { view.trackingAreas + view.subviews.flatMap(areas) }
        for area in areas(row) where area.options.contains(.mouseEnteredAndExited) {
            (area.owner as? NSResponder)?.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(
                with: .mouseEntered, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil)))
        }
        await waitUntil { (try? picture(of: id)) != before }
        XCTAssertNotEqual(try picture(of: id), before, "没悬停上，下面的不作数")
        for distance in [-1_800, 1_800] as [CGFloat] {
            try await slide(view, by: distance)
            for id in view.liveSlotIDsForTesting { XCTAssertEqual(try picture(of: id), try plain(id), "\(id) 还亮着别的行的悬停") }
        }
    }

    /// 点「编辑」开的单子挂在聊天上：那一行滚远了、视图换给别的消息用了，单子和打了一半的字都还在。
    func testEditorSurvivesItsRowScrollingAway() async throws {
        defer { closeAllWindows() }
        let hub = makeHub()
        for index in 0..<60 { try hub.send(text: "第 \(index) 条", files: []) }
        let host = mount(hub)
        let view = try await documentView(host)
        await waitUntil { view.frameIsCurrent && !view.liveSlotIDsForTesting.isEmpty }
        let last = try XCTUnwrap(hub.items.last { $0.role == .user })
        let id = ConsoleChatFeed.Slot.footer(last.id).id
        await waitUntil { view.liveSlotViewForTesting(id) != nil }
        let row = try XCTUnwrap(view.liveSlotViewForTesting(id)), window = try XCTUnwrap(row.window)
        // 「编辑」是这一行最左边的按钮：从左往右点，先碰到的就是它。
        for x in stride(from: row.bounds.maxX - 260, to: row.bounds.maxX, by: 6) where window.attachedSheet == nil {
            let point = row.convert(NSPoint(x: x, y: row.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        await waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet, "「编辑」没开出单子")
        func editor(_ view: NSView?) -> NSTextView? {
            (view as? NSTextView) ?? view?.subviews.lazy.compactMap { editor($0) }.first
        }
        await waitUntil { editor(sheet.contentView)?.string == last.text }
        let text = try XCTUnwrap(editor(sheet.contentView))
        XCTAssertEqual(text.string, last.text)
        text.insertText("，打了一半", replacementRange: NSRange(location: (text.string as NSString).length, length: 0))
        try await slide(view, by: -2_400)
        XCTAssertFalse(view.liveSlotIDsForTesting.contains(id), "那一行还在，用例不作数")
        XCTAssertTrue(window.attachedSheet === sheet, "滚远了，单子关了")
        XCTAssertEqual(editor(sheet.contentView)?.string, last.text + "，打了一半")
        window.endSheet(sheet)
    }

    /// 只有你的消息下面那一行重用：卡片、附件自己带着状态。
    func testOnlyFootersAreReused() {
        let feed = ConsoleChatFeed(items: { [] })
        XCTAssertNotNil(feed.slotReuseKey(ConsoleChatFeed.Slot.footer("a").id))
        for slot in [ConsoleChatFeed.Slot.plan("a"), .permission("a"), .attachments("a")] { XCTAssertNil(feed.slotReuseKey(slot.id)) }
    }

    /// 滚动一步做了什么、两段各多久（毫秒）。
    private struct ScrollStep {
        var built: Int
        var removed: Int
        var frames: Int
        var resized: Bool
        var scroll: Double
        var layout: Double
        var total: Double { scroll + layout }

        /// 按这一步新建了几个槽分组。
        static func summary(_ steps: [ScrollStep]) -> String {
            let groups: [(String, (ScrollStep) -> Bool)] = [
                ("没建没拆", { $0.built == 0 && $0.removed == 0 }), ("只拆", { $0.built == 0 && $0.removed > 0 }),
                ("建 1 个", { $0.built == 1 }), ("建 2 个以上", { $0.built > 1 }),
            ]
            return groups.map { name, belongs in
                let group = steps.filter(belongs)
                guard !group.isEmpty else { return "[console-scroll-steps] \(name)：0 步" }
                func p(_ q: Double, _ value: (ScrollStep) -> Double) -> Double { ProbeMetrics.percentile(group.map(value), q) }
                return String(format: "[console-scroll-steps] %@：%d 步，p50 %.2f / p95 %.2f；滚 p50 %.2f / p95 %.2f，排 p50 %.2f / p95 %.2f；同步画了帧的 %d 步，页面高变了的 %d 步",
                              name, group.count, p(0.5) { $0.total }, p(0.95) { $0.total }, p(0.5) { $0.scroll }, p(0.95) { $0.scroll },
                              p(0.5) { $0.layout }, p(0.95) { $0.layout }, group.filter { $0.frames > 0 }.count, group.filter(\.resized).count)
            }.joined(separator: "\n")
        }
    }

    /// 滚动的开销：500 条的控制台，视口上面有 / 没有没处理的卡片（「待你处理 ↑」要知道看得见哪几条）。量主线程上每挪一步
    /// 的时间，和画帧线程上每一帧画多久（显示列表作废了要重建）。读数在 `docs/scroll-perf-findings.md`。
    func testScrollCostWithAndWithoutPendingCards() async throws {
        for pending in [false, true] {
            defer { closeAllWindows() }
            let hub = makeHub()
            if pending { try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan("P0")), files: []) }
            for index in 0 ..< 250 {
                try hub.send(text: "看一下第 \(index) 项", files: [])
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply,
                                         text: "## 第 \(index) 项\n\n结论：改动只涉及 `go.mod` 与 internal/cert/issue.go:\(index)。\n\n- 证据一\n- 证据二"),
                             files: [])
            }
            let host = mount(hub)
            let view = try await documentView(host)
            await waitUntil { view.firstFrameTime != nil }
            let scroll = try XCTUnwrap(view.firstScrollView())
            let bottom = view.scrollOffsetForTesting
            // 先来回一趟把这几屏排出来，量的是滚动，不是第一次排版。
            for step in stride(from: 0.0, through: 3000, by: 60) {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom - step))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(8))
            }
            await waitUntil { view.frameIsCurrent }
            _ = view.takeDrawDurations()
            var steps: [Double] = []
            var parts: [ScrollStep] = []
            for step in 0 ..< 300 {
                let wave = 0.5 * (1 + cos(Double(step) / 300 * 4 * .pi))
                let live = view.liveSlotIDsForTesting, drawn = view.mainThreadFrames, height = view.pageFrame.height
                let start = CACurrentMediaTime()
                scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom - 3000 * wave))
                scroll.reflectScrolledClipView(scroll.contentView)
                let scrolled = CACurrentMediaTime()
                host.layoutSubtreeIfNeeded()
                let end = CACurrentMediaTime()
                steps.append((end - start) * 1000)
                let now = view.liveSlotIDsForTesting
                parts.append(.init(built: now.subtracting(live).count, removed: live.subtracting(now).count,
                                   frames: view.mainThreadFrames - drawn, resized: view.pageFrame.height != height,
                                   scroll: (scrolled - start) * 1000, layout: (end - scrolled) * 1000))
                try await Task.sleep(for: .milliseconds(8))
            }
            await waitUntil { view.frameIsCurrent }
            let draws = view.takeDrawDurations()
            print(String(format: "[console-scroll-cost] %@：主线程每步 p50 %.3f / p95 %.3fms，平均 %.3fms，超过 8.33ms 的 %d 步；画 %d 帧，每帧 p50 %.3f / p95 %.3fms",
                         pending ? "上面有没处理的卡片" : "没有没处理的卡片",
                         ProbeMetrics.percentile(steps, 0.5), ProbeMetrics.percentile(steps, 0.95),
                         steps.reduce(0, +) / Double(steps.count), steps.filter { $0 > 8.33 }.count,
                         draws.count, ProbeMetrics.percentile(draws, 0.5), ProbeMetrics.percentile(draws, 0.95)))
            print(ScrollStep.summary(parts))
            XCTAssertGreaterThan(draws.count, 60, "滚了 300 步只画出 \(draws.count) 帧，读数不作数")
        }
    }
}

/// 裸网址、路径写成显式的链接（核心不认裸的）；围栏代码、已有链接、尖括号链接原样。
final class MarkdownAutolinkDocumentTests: XCTestCase {
    /// 按字节找（`containsBytes`）和 `contains` 的结果一样：空串、在开头 / 末尾、紧挨着多字节字符、子串、从 Objective-C 来的字。
    func testByteSearchAgreesWithContains() {
        let pieces = ["", "a", "好", ":", "/", "://", "`", "```", "~~", "~~~", "👍", "é", "\n", "\r\n"]
        var texts = ["", "://", "://a", "a://", "好://好", "👍```", "```👍", "://" + String(repeating: "长", count: 3000),
                     String(repeating: "长", count: 3000) + "://"]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            texts.append((0..<Int.random(in: 0...12, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined())
        }
        for text in texts {
            for value in [text, NSString(string: text) as String] {
                let part = value.dropFirst()
                XCTAssertEqual(value.containsBytes("://"), value.contains("://"), text.debugDescription)
                XCTAssertEqual(value.containsBytes("/"), value.contains("/"), text.debugDescription)
                XCTAssertEqual(value.containsBytes("`"), value.contains("`"), text.debugDescription)
                XCTAssertEqual(value.containsBytes("```"), value.contains("```"), text.debugDescription)
                XCTAssertEqual(value.containsBytes("~~~"), value.contains("~~~"), text.debugDescription)
                XCTAssertEqual(part.containsBytes("://"), part.contains("://"), text.debugDescription)
            }
        }
    }

    func testBareURLsAndPathsBecomeLinks() {
        XCTAssertEqual(MarkdownAutolink.markdown("PR https://github.com/x/y/pull/1（开到 dev）", paths: true),
                       "PR [https://github.com/x/y/pull/1](<https://github.com/x/y/pull/1>)（开到 dev）")
        XCTAssertEqual(MarkdownAutolink.markdown("改了 internal/cert/issue.go:120 和 ~/.claude/settings.json，", paths: true),
                       "改了 [internal/cert/issue.go:120](<uterm-path:internal/cert/issue.go:120>) 和 "
                           + "[~/.claude/settings.json](<uterm-path:~/.claude/settings.json>)，")
        XCTAssertEqual(MarkdownAutolink.markdown("在 `go.mod` 里", paths: true), "在 [`go.mod`](<uterm-path:go.mod>) 里",
                       "整段行内代码是文件名：整段做成链接")
        XCTAssertEqual(MarkdownAutolink.markdown("跑 `gh pr merge 1 --squash`", paths: true), "跑 `gh pr merge 1 --squash`")
        XCTAssertEqual(MarkdownAutolink.markdown("my_file_name/a_b.go", paths: true),
                       "[my\\_file\\_name/a\\_b.go](<uterm-path:my_file_name/a_b.go>)", "链接文字里的下划线不当强调")
    }

    func testLeavesCodeBlocksAndExistingLinksAlone() {
        let fenced = "看：\n\n```\ncat internal/a.go\nhttps://example.com\n```\n\n完了"
        XCTAssertEqual(MarkdownAutolink.markdown(fenced, paths: true), fenced)
        let indentedFence = "  ~~~sh\n  ls /etc/hosts\n  ~~~"
        XCTAssertEqual(MarkdownAutolink.markdown(indentedFence, paths: true), indentedFence)
        XCTAssertEqual(MarkdownAutolink.markdown("见 [文档](https://example.com/a.md) 与 <https://example.com/b>", paths: true),
                       "见 [文档](https://example.com/a.md) 与 <https://example.com/b>")
        XCTAssertEqual(MarkdownAutolink.markdown("分支 fix/2150-seed，版本 v3.0.8，运行 /compact", paths: true),
                       "分支 fix/2150-seed，版本 v3.0.8，运行 /compact", "分支名、版本、斜杠命令不认")
        let plain = "没有链接的一段话。"
        XCTAssertEqual(MarkdownAutolink.markdown(plain, paths: true), plain)
    }

    /// 中文标点后面紧跟着的网址核心自己认不出来（它要求前面是空白或括号），在这里写成链接；没开路径时路径原样。
    func testURLsRightAfterChinesePunctuation() {
        XCTAssertEqual(MarkdownAutolink.markdown("说明见：https://example.com/a。改了 internal/a.go", paths: false),
                       "说明见：[https://example.com/a](<https://example.com/a>)。改了 internal/a.go")
        XCTAssertEqual(MarkdownAutolink.markdown("（https://example.com/b）", paths: false),
                       "（[https://example.com/b](<https://example.com/b>)）")
        XCTAssertEqual(MarkdownAutolink.markdown("|https://example.com/t|说明|", paths: false),
                       "|[https://example.com/t](<https://example.com/t>)|说明|", "表格的竖线不算进网址")
        XCTAssertEqual(MarkdownAutolink.markdown("**https://example.com/s**", paths: false),
                       "**[https://example.com/s](<https://example.com/s>)**")
        let definition = "见 [说明][1]\n\n[1]: https://example.com/c"
        XCTAssertEqual(MarkdownAutolink.markdown(definition, paths: false), definition, "链接的定义不能改写")
    }

    /// 写成链接是拼文档的一步：回答总认网址，路径要开了才认；拷整条、读屏、搜索用的还是原来的字。
    func testDocumentLinksAnswersWithoutChangingWhatIsCopiedOrRead() {
        let answer = "说明见：https://example.com/a。改了 internal/a.go"
        let item = AgentTranscriptItem(id: "a1", kind: .assistantText(answer))
        let layout = AgentTranscriptLayout(items: [item])
        var labels = AgentTranscriptDocument.Labels.plain
        var document = AgentTranscriptDocument(rows: layout.rows, labels: labels)
        XCTAssertTrue(document.markdown.hasPrefix("说明见：[https://example.com/a](<https://example.com/a>)。改了 internal/a.go"),
                      document.markdown)
        XCTAssertEqual(document.plainText(ofRow: document.rowIDs[0]), answer)
        XCTAssertEqual(document.accessibilityEntries().first?.text, answer)
        labels.linksPaths = true
        XCTAssertTrue(AgentTranscriptDocument(rows: layout.rows, labels: labels).markdown
            .contains("[internal/a.go](<uterm-path:internal/a.go>)"))
    }
}
