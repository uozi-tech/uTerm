import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 控制台的聊天整段一个 Metal 文档（共享的 `ConsoleChatFeed`）：几条消息的字能一起选；长按 Claude 的消息在选字的菜单里
/// 多一项「拷贝文字」，长按你的消息那个气泡只出「拷贝文字 / 编辑 / 撤回」（同原来的菜单）；拖动记录一拖就收键盘；
/// 只同步了最近一页时最上面一行「更早的记录在 Mac 上看」；计划卡片的说明是按内容定高的 Metal 文档。
@MainActor
final class MobileConsoleChatDocumentTests: XCTestCase {
    private func chat(_ items: [ConsoleChatItem], hasEarlier: Bool = false) -> ConsoleRemoteChat {
        ConsoleRemoteChat(consoleID: UUID()) { request in
            RemoteConsoleReply(requestID: request.requestID, revision: 1, items: items, reset: true, hasEarlier: hasEarlier)
        }
    }

    func testSelectsAcrossMessagesAndLongPressMenus() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let chat = chat([
            ConsoleChatItem(id: "u1", date: date, role: .user, kind: .message, text: "第一个问题"),
            ConsoleChatItem(id: "c1", date: date, role: .claude, kind: .message, text: "第一条回答 Alpha。"),
            ConsoleChatItem(id: "u2", date: date, role: .user, kind: .message, text: "第二个问题"),
            ConsoleChatItem(id: "c2", date: date, role: .claude, kind: .message, text: "第二条回答 Omega。"),
        ], hasEarlier: true)
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { window.isHidden = true }
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = host.view.metalDocuments().first
            return found?.hasDocument == true && found?.pageRectForTesting(ofText: "Omega") != nil
        }
        let view = try XCTUnwrap(found, "聊天区不是一个 Metal 文档")
        XCTAssertEqual(view.keyboardDismissMode, .onDrag, "拖动聊天记录一拖就收键盘（同原来）")
        XCTAssertTrue(view.sourceText.contains("更早的记录在 Mac 上看") || view.accessibilityChildrenForTesting.contains {
            ($0 as? NSObject)?.accessibilityLabel?.contains("更早的记录在 Mac 上看") == true
        }, "只同步了最近一页：最上面一行说明")

        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        view.pasteboard = pasteboard
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "第一条回答"))
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "Omega"))
        view.dragSelectForTesting(from: CGPoint(x: first.minX + 1, y: first.midY),
                                  to: CGPoint(x: last.maxX - 1, y: last.midY))
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string, "拖选没选上字")
        XCTAssertTrue(copied.contains("Alpha") && copied.contains("第二个问题") && copied.contains("Omega"), copied)
        view.tapForTesting(at: CGPoint(x: first.midX, y: first.midY))

        // Claude 的消息：照常选字，菜单里多一项「拷贝文字」。
        let claude = view.pressMenuForTesting(at: CGPoint(x: first.minX + 4, y: first.midY))
        XCTAssertFalse(claude.only)
        XCTAssertEqual(claude.titles, ["拷贝文字"])

        // 你的消息那个气泡：只出「拷贝文字 / 编辑 / 撤回」。
        let question = try XCTUnwrap(view.pageRectForTesting(ofText: "第二个问题"))
        let user = view.pressMenuForTesting(at: CGPoint(x: question.maxX - 10, y: question.midY))
        XCTAssertTrue(user.only, "长按气泡不该开始选字")
        XCTAssertEqual(user.titles, ["拷贝文字", ConsoleCopy.editMessage, ConsoleCopy.recallMessage])
    }

    /// 回复里的网址能点；文件路径是 Mac 上的，手机打不开，照原样显示，不做成点了没反应的链接。
    func testPathsAreNotLinksAndURLsAre() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let chat = chat([ConsoleChatItem(id: "c1", date: date, role: .claude, kind: .message,
                                         text: "改了 internal/cert/issue.go，说明见：https://example.com/a。")])
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { window.isHidden = true }
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = host.view.metalDocuments().first
            return found?.hasDocument == true
        }
        let source = try XCTUnwrap(found).sourceText
        XCTAssertFalse(source.contains("uterm-path:"), source)
        XCTAssertTrue(source.contains("改了 internal/cert/issue.go，说明见：[https://example.com/a](<https://example.com/a>)。"), source)
    }

    private func picture(_ view: UIView) -> Data {
        view.layoutIfNeeded()
        return UIGraphicsImageRenderer(bounds: view.bounds).pngData { view.layer.render(in: $0.cgContext) }
    }

    /// 你的消息下面那一行滚动时重用视图：滚一遍之后，摆着的每一行都是自己那条的时间、回执、「已编辑」（和新建的一份比）。
    func testReusedFootersShowTheirOwnMessage() async throws {
        let receipts = [nil, ConsoleWire.Receipt.read, ConsoleWire.Receipt.queued]
        let items = (0..<90).map { index in
            var item = ConsoleChatItem(id: "u\(index)", date: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 420),
                                       role: .user, kind: .message, text: "第 \(index) 条")
            item.receipt = receipts[index % 3]
            item.edited = index % 4 == 1
            item.recalled = index % 7 == 5
            return item
        }
        let chat = chat(items)
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 420),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { MobileProbeWindow.close(window) }
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = host.view.metalDocuments().first
            return found.map { !$0.liveSlotIDsForTesting.isEmpty } == true
        }
        let view = try XCTUnwrap(found)
        func slide(by distance: CGFloat) async throws {
            let scroll = view.scrollViewForTesting, from = scroll.contentOffset.y
            for step in 1...Int(abs(distance) / 60) {
                scroll.setContentOffset(CGPoint(x: 0, y: from + CGFloat(step) * 60 * (distance < 0 ? -1 : 1)), animated: false)
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        func check(_ when: String) throws {
            var seen: Set<Data> = []
            let live = view.liveSlotIDsForTesting
            XCTAssertGreaterThan(live.count, 4, when)
            for id in live {
                let slot = try XCTUnwrap(ConsoleChatFeed.Slot(id: id)), shown = try XCTUnwrap(view.liveSlotViewForTesting(id))
                let item = try XCTUnwrap(items.first { $0.id == slot.itemID })
                let fresh = UIHostingController(rootView: MobileConsoleSlots.content(slot, item: item, chat: chat, answers: ConsolePlanAnswers()) { _ in }
                    .frame(width: shown.bounds.width, height: shown.bounds.height, alignment: .topLeading))
                fresh.safeAreaRegions = []
                fresh.view.backgroundColor = .clear
                fresh.view.frame = shown.bounds
                window.addSubview(fresh.view)
                defer { fresh.view.removeFromSuperview() }
                let image = picture(shown)
                XCTAssertEqual(image, picture(fresh.view), "\(when)：\(id) 画的不是自己那条")
                seen.insert(image)
            }
            XCTAssertGreaterThan(seen.count, live.count / 2, "\(when)：几行画得都一样，比不出来")
        }
        try check("刚打开")
        try await slide(by: -1_800)
        XCTAssertFalse(view.spareSlotViewsForTesting.isEmpty, "没有重用，用例不作数")
        try check("往上滚")
        try await slide(by: 900)
        try check("滚回来一半")
    }

    /// 关掉之后聊天的数据放掉。
    func testClosingReleasesTheChat() async throws {
        weak var chat: ConsoleRemoteChat?
        do {
            let made = self.chat([ConsoleChatItem(id: "u1", role: .user, kind: .message, text: "问题")])
            chat = made
            await made.sync()
            let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                        rootView: AnyView(MobileConsoleTranscript(chat: made)))
            await waitUntil {
                window.layoutIfNeeded()
                return host.view.metalDocuments().first?.hasDocument == true
            }
            MobileProbeWindow.close(window)
        }
        await waitUntil { chat == nil }
        XCTAssertNil(chat, "视图拆掉了，聊天的数据还在")
    }

    /// 停在底上时最后一条紧挨着输入区：页面在垫底的那一点的顶上收尾（`trimsLastBlock`），下面只剩一段的段距
    /// （改之前空着一大截：垫底那一点连同文档末尾的空行、核心在页面最后留的一个栏边距）。
    func testLastMessageSitsAtTheBottomEdge() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var items: [ConsoleChatItem] = []
        for index in 0 ..< 12 {
            items.append(ConsoleChatItem(id: "u\(index)", date: date, role: .user, kind: .message, text: "问题 \(index)"))
            items.append(ConsoleChatItem(id: "c\(index)", date: date, role: .claude, kind: .message,
                                         text: "最后一条回答 \(index)。"))
        }
        let chat = chat(items)
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { window.isHidden = true }
        var found: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            found = host.view.metalDocuments().first
            return found?.pageRectForTesting(ofText: "最后一条回答 11") != nil
        }
        let view = try XCTUnwrap(found)
        try await Task.sleep(for: .milliseconds(500))
        let scroll = try XCTUnwrap(view.firstScrollView())
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "最后一条回答 11"))
        let bottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
        let gap = bottom - last.maxY
        print(String(format: "[console-gap] 最后一行到视口底 %.1fpt", gap))
        XCTAssertGreaterThanOrEqual(gap, 0, "最后一行被视口底边切掉了")
        XCTAssertLessThan(gap, 20, "最后一条下面空了一大截")
    }

    /// 往前接一页时读者看着的字不动，停在哪都一样（同 Mac 的 `testLoadingEarlierKeepsTheViewportWhereverTheReaderIs`）。
    func testLoadingEarlierKeepsTheReaderWhereTheyAre() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let items = (0 ..< 900).map { index in
            ConsoleChatItem(id: "m\(index)", date: date, role: index % 2 == 0 ? .user : .claude, kind: .message,
                            text: "第 \(index) 条消息")
        } + [ConsoleChatItem(id: "p", date: date, role: .claude, kind: .plan, text: "",
                             // 有没处理的卡片，宿主才报看得见哪几条。
                             plan: ConsolePlanCard(planID: "P1", title: "计划", items: [
                                 ConsolePlanItem(key: "step#1", summary: "一步", detail: nil, draft: nil),
                             ]))]
        for offset in [0.0, 100, 300, 550, 2000, 8000] {
            let feed = ConsoleChatFeed(items: { items })
            let (window, host) = MobileProbeWindow.make(
                size: CGSize(width: 390, height: 760),
                rootView: AnyView(AgentTranscriptMetalMessages(transcript: feed, style: .consoleMobile,
                                                                behavior: MobileConsoleTranscript.behavior)))
            defer { window.isHidden = true }
            var found: MarkdownDocumentView?
            await waitUntil {
                window.layoutIfNeeded()
                found = host.view.metalDocuments().first
                return found?.hasDocument == true && found?.frameIsCurrent == true && !feed.visibleRows.ids.isEmpty
            }
            let view = try XCTUnwrap(found)
            feed.setFollowsTail(false)
            let scroll = view.scrollViewForTesting
            let end = scroll.contentOffset.y
            scroll.contentOffset = CGPoint(x: 0, y: -scroll.contentInset.top + offset)
            await waitUntil { view.frameIsCurrent && scroll.contentOffset.y != end }
            try await Task.sleep(for: .milliseconds(300))
            // 视口里头一条有字的：它在屏幕上的高度前后要一样。
            let visible = items.filter { feed.visibleRows.ids.contains($0.id) }.map(\.text)
            func seen() -> (text: String, y: CGFloat)? {
                for text in visible {
                    guard let rect = view.pageRectForTesting(ofText: text + "\n") else { continue }
                    let y = rect.minY - scroll.contentOffset.y
                    if y >= 0, y < scroll.bounds.height - 40 { return (text, y) }
                }
                return nil
            }
            let before = try XCTUnwrap(seen(), "离顶 \(offset)：视口里没找到字")
            await feed.loadEarlier()
            await waitUntil { view.sourceText.contains("第 200 条消息\n") }
            XCTAssertTrue(view.sourceText.contains("第 200 条消息\n"), "没接上")
            try await Task.sleep(for: .milliseconds(500))
            let after = try XCTUnwrap(view.pageRectForTesting(ofText: before.text + "\n")).minY - scroll.contentOffset.y
            print(String(format: "[console-prepend] 离顶 %.0f：%@ 挪了 %.2fpt", offset, before.text, after - before.y))
            XCTAssertEqual(after, before.y, accuracy: 1, "离顶 \(offset) 往前接一页时视口跳了")
        }
    }

    /// 计划卡片的说明画成按内容定高的 Metal 文档（`MarkdownDocument(fitsContent:)`）：高度正好是整段字，最后一行不截，
    /// 自己不滚（滚的是外面的聊天）。
    func testPlanTextIsADocumentSizedToItsContent() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let plan = ConsolePlanCard(planID: "P1", title: "排查", items: [
            ConsolePlanItem(key: "step#1", summary: "看告警", detail: "细节", draft: nil),
        ])
        let intro = "先看 **三件事**，都只读：\n\n1. 列出最近一周的告警\n2. 对一下 `nginx -t` 的输出\n3. 写成说明\n\n> 有拿不准的会先停下来问你。"
        let chat = chat([
            ConsoleChatItem(id: "u1", date: date, role: .user, kind: .message, text: "看看告警"),
            ConsoleChatItem(id: "p1", date: date, role: .claude, kind: .plan, text: intro, plan: plan),
        ])
        await chat.sync()
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 390, height: 760),
                                                    rootView: AnyView(MobileConsoleTranscript(chat: chat)))
        defer { window.isHidden = true }
        var outer: MarkdownDocumentView?
        await waitUntil {
            window.layoutIfNeeded()
            outer = host.view.metalDocuments().first
            return outer?.liveSlotIDsForTesting.contains(ConsoleChatFeed.Slot.plan("p1").id) == true
        }
        let view = try XCTUnwrap(outer)
        let slot = try XCTUnwrap(view.liveSlotViewForTesting(ConsoleChatFeed.Slot.plan("p1").id), "计划卡片没嵌进文档")
        var nested: MarkdownDocumentView?
        await waitUntil {
            slot.layoutIfNeeded()
            nested = slot.metalDocuments(nested: true).first { $0.sourceText.contains("三件事") }
            return nested.map { $0.bounds.height > 0 && $0.frameIsCurrent } ?? false
        }
        let text = try XCTUnwrap(nested, "卡片的说明不是一个 Metal 文档")
        XCTAssertTrue(text.fitsContent)
        try await Task.sleep(for: .milliseconds(200))
        let last = try XCTUnwrap(text.pageRectForTesting(ofText: "有拿不准的"))
        print(String(format: "[plan-text] 视图高 %.1f，页面高 %.1f，最后一行底 %.1f",
                     text.bounds.height, text.pageHeightForTesting, last.maxY))
        XCTAssertGreaterThan(text.bounds.height, 100, "说明被截成一两行了")
        XCTAssertLessThanOrEqual(last.maxY, text.bounds.height + 1, "最后一行露在视图外面（高度量小了）")
        XCTAssertEqual(text.bounds.height, text.pageHeightForTesting, accuracy: 2, "视图高和整段字的高对不上")
        XCTAssertFalse(text.firstScrollView()?.isScrollEnabled ?? true, "卡片里的字自己能滚")
    }

}
