import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 点 bot 到看得见聊天、能打字：聊天按真实规模造（一千条，最近四百条里一百多张计划卡片、四十来个附件）。
@MainActor
final class BotEnterCostTests: XCTestCase {
    private var directory: URL!
    private var suite = ""
    private var window: NSWindow?
    private let agentd = FakeAgentd()

    override func setUp() async throws {
        suite = "BotEnterCostTests-\(UUID().uuidString)"
        directory = FileManager.default.temporaryDirectory.appending(path: suite)
    }

    override func tearDown() async throws {
        CodeTabBots.catalog = nil
        window?.contentView = nil
        window?.orderOut(nil)
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private static func archive(_ count: Int) -> ConsoleChatArchive {
        var archive = ConsoleChatArchive()
        let line = "检查服务账号的权限，`internal/cert/issue.go` 在主分支上已经修过，见提交 `29a2fd1`。"
        archive.items = (0..<count).map { index in
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 60)
            switch index % 10 {
            case 1, 4, 7:
                let items = (0..<[1, 1, 2, 1, 3][index % 5]).map { item in
                    ConsolePlanItem(key: "pr#\(index)-\(item)", summary: "合并 Renovate #\(index)：升级依赖，没有破坏性变更",
                                    detail: String(repeating: "- " + line + "\n", count: 7), draft: item == 0 ? String(repeating: "Thanks! This looks good to me. ", count: 3) : nil,
                                    options: item % 2 == 1 ? [.init(id: "a", label: "现在合并"), .init(id: "b", label: "等下个版本")] : nil)
                }
                var card = ConsoleChatItem(date: date, role: .claude, kind: .plan, text: "", plan: ConsolePlanCard(planID: "P\(index)", title: "第 \(index) 批", items: items))
                if index < count - 12 {
                    card.itemStates = Dictionary(uniqueKeysWithValues: items.map { ($0.key, ConsoleItemState(status: ConsoleWire.ItemStatus.executed)) })
                }
                return card
            case 3, 8: return ConsoleChatItem(date: date, role: .system, kind: .status, text: "任务「第 \(index) 项」已完成")
            case 5:
                let name = "报告-\(index).md"
                let info = ConsoleAttachmentInfo(id: "a\(index)", name: name, mime: "text/markdown", size: 4000, kind: ConsoleWire.AttachmentKind.file)
                return ConsoleChatItem(date: date, role: .claude, kind: .message, text: line + line, attachments: [.init(info: info, fileName: name)])
            case 9 where index % 50 == 9: return ConsoleChatItem(date: date, role: .user, kind: .message, text: "看一下第 \(index) 项")
            case 6: return ConsoleChatItem(date: date, role: .claude, kind: .notify, text: line)
            default: return ConsoleChatItem(date: date, role: .claude, kind: .message, text: line + "\n\n" + line)
            }
        }
        return archive
    }

    private struct Rig {
        let code: CodeTabModel
        let bot: BotProfile
        let other: BotProfile
        let runtime: BotRuntime
        let view: NSView
        let window: NSWindow
    }

    private func open(connect: AgentdHost.Connect? = nil, messages: Int = 1000) async throws -> Rig {
        let store = BotStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let bot = BotProfile(name: "nginx-ui", directory: "/srv/nginx-ui", startPrompt: "")
        let other = BotProfile(name: "docs", directory: "/srv/docs", startPrompt: "")
        store.upsert(bot)
        store.upsert(other)
        let base = directory!
        for bot in [bot, other] { try ConsoleChatStorage(directory: base.appending(path: bot.id.uuidString)).save(Self.archive(messages)) }
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: connect ?? { [agentd] in try agentd.connect() })
        let runtime = BotRuntime(store: store, environment: .fake(host: host), makeHub: { ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(directory: base.appending(path: $0.uuidString))) })
        CodeTabBots.catalog = CodeTabBots(store: store, runtime: runtime)
        let history = AgentHistoryModel(source: AgentHistoryFakeSource(tool: .claude, sessions: []), preferredDirectory: "/srv", followsCurrentProject: false)
        await history.start()
        let code = CodeTabModel(hostName: "Mac", directory: "/srv") { _ in nil }
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, isOpenInProcess: { _ in false }, defaults: UserDefaults(suiteName: suite)!)
        code.install(AgentHistoryConnection(history: history))
        let rect = NSRect(x: 0, y: 0, width: 1180, height: 780)
        let view = NSHostingView(rootView: CodeTabView(code: code, makeConnection: { AgentHistoryConnection(history: history) },
                                                       terminal: { _, _ in Color.black }, bots: .live))
        view.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: view, placement: .transparentOnScreen, keepsDrawing: true)
        self.window = window
        try await Task.sleep(for: .milliseconds(600))
        return Rig(code: code, bot: bot, other: other, runtime: runtime, view: view, window: window)
    }

    private func all<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
        ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    /// 从点下去到第一帧上屏（钟表、主线程 CPU），之后半秒里主线程一共还忙多久、最长一口气占多久。
    private func measure(_ name: String, _ rig: Rig, _ action: () -> Void) async throws -> (first: Double, longest: Double) {
        let watch = MainThreadWatch(limit: 0.2)
        defer { watch.stop() }
        let cpu = ProbeMetrics.threadCPUSeconds(), start = CACurrentMediaTime()
        action()
        rig.window.displayIfNeeded()
        CATransaction.flush()
        let first = (CACurrentMediaTime() - start) * 1000, firstCPU = (ProbeMetrics.threadCPUSeconds() - cpu) * 1000
        var longest = 0.0, shown: Double?
        func look() {
            if shown == nil, all(AgentTranscriptMetalView.self, in: rig.view).contains(where: { ($0.firstFrameTime ?? 0) > start }) {
                shown = (CACurrentMediaTime() - start) * 1000
            }
        }
        look()
        let end = CACurrentMediaTime() + 0.8
        while CACurrentMediaTime() < end {
            watch.beat()
            let before = ProbeMetrics.threadCPUSeconds()
            try await Task.sleep(for: .milliseconds(2))
            longest = max(longest, (ProbeMetrics.threadCPUSeconds() - before) * 1000)
            look()
        }
        let busy = (ProbeMetrics.threadCPUSeconds() - cpu) * 1000
        print(String(format: "[bot-enter] %@ | 点下去那一下 %.0f ms（CPU %.0f）| 聊天露出来 %.0f ms | 之后最长一段 %.0f ms | 一共忙 %.0f ms",
                     name, first, firstCPU, shown ?? -1, longest, busy))
        if longest > 200 { for (count, function) in watch.report(140) { print("[bot-enter] 卡住时 \(count) \(function)") } }
        return (first, longest)
    }

    /// 一打开只排最近的一小段：卡片、附件要逐个量高，多了每次点进去都卡。往上翻再往前接。
    func testOpensWithAFewCards() async throws {
        let messages = Self.archive(1000).items
        let feed = ConsoleChatFeed(items: { messages })
        func slots() -> Int { feed.items.reduce(0) { if case .slot = $1.kind { $0 + 1 } else { $0 } } }
        let first = slots(), count = feed.items.count
        XCTAssertGreaterThanOrEqual(first, 5, "还是有好几屏")
        XCTAssertLessThanOrEqual(first, 20)
        XCTAssertFalse(feed.reachedStart)
        await feed.loadEarlier()
        XCTAssertGreaterThan(feed.items.count, count)
        XCTAssertLessThanOrEqual(slots(), 40, "一次接一页")
        while !feed.reachedStart { await feed.loadEarlier() }
        XCTAssertEqual(slots(), messages.reduce(0) { $0 + ($1.plan == nil && $1.attachments.isEmpty ? 0 : 1) + ($1.role == .user ? 1 : 0) })
    }

    /// 往上翻的前一页先量好：接上来的那一下不再逐张量卡片。
    func testMeasuresTheEarlierPageAheadOfTime() async throws {
        let rig = try await open()
        rig.code.selectBot(rig.bot.id)
        await waitFor("聊天") { self.all(AgentTranscriptMetalView.self, in: rig.view).contains { $0.firstFrameTime != nil } }
        let view = try XCTUnwrap(all(AgentTranscriptMetalView.self, in: rig.view).first)
        for _ in 0..<3 {
            let ahead = try XCTUnwrap(view.slots.aheadOfTime)
            await ahead.value
            let fits = view.slots.fits, length = view.sourceText.count
            view.onNearTop?()
            await waitFor("接上一页") { view.sourceText.count > length }
            XCTAssertEqual(view.slots.fits, fits, "接的时候又量了一遍")
        }
    }

    /// `agentd` 迟迟起不来：聊天马上就在，也能打字、发，先排着。
    func testShowsTheChatBeforeAgentdAnswers() async throws {
        let rig = try await open(connect: {
            try await Task.sleep(for: .seconds(60))
            throw AgentdWire.Failure.notReady
        }, messages: 60)
        rig.runtime.start(rig.bot.id)
        rig.code.selectBot(rig.bot.id)
        await waitFor("聊天", within: 1) { self.all(AgentTranscriptMetalView.self, in: rig.view).contains { $0.firstFrameTime != nil } }
        XCTAssertEqual(rig.runtime.state(for: rig.bot.id), .starting)
        func composer() -> NSView? {
            all(NSView.self, in: rig.view).first { view in
                ((view as? NSTextView)?.isEditable == true || (view as? NSTextField)?.isEditable == true) && view.bounds.width > 400
            }
        }
        await waitFor("输入框", within: 1) { composer() != nil }
        rig.window.makeFirstResponder(try XCTUnwrap(composer()))
        let editor = try XCTUnwrap(rig.window.firstResponder as? NSTextView)
        editor.insertText("先记着", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.string, "先记着")
        let hub = try XCTUnwrap(rig.runtime.hub(for: rig.bot.id))
        try hub.send(text: "先记着", files: [])
        XCTAssertEqual(hub.undeliveredCount, 1)
    }

    /// 快速往上翻到顶：每一帧主线程用了多久。一帧 8.3 毫秒（120 Hz）。
    func testScrollUpCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOT_ENTER_COST"] == "1", "量耗时，默认不跑")
        let rig = try await open()
        rig.code.selectBot(rig.bot.id)
        try await Task.sleep(for: .milliseconds(500))
        let view = try XCTUnwrap(all(AgentTranscriptMetalView.self, in: rig.view).first { $0.firstFrameTime != nil })
        let scroll = try XCTUnwrap(view.firstScrollView())
        var frames: [Double] = [], jumps = 0, travelled = 0.0
        scroll.userScroll(0, phase: 1)
        while frames.count < 1500 {
            let before = ProbeMetrics.threadCPUSeconds(), next = CACurrentMediaTime() + 1 / 120
            let fromTop = scroll.contentView.bounds.minY - view.pageFrame.minY
            if fromTop < 1, frames.count > 20, !view.sourceText.contains("加载更早的消息") { break }
            scroll.userScroll(120, phase: 2)
            travelled += 120
            repeat { try await Task.sleep(for: .milliseconds(1)) } while CACurrentMediaTime() < next
            frames.append((ProbeMetrics.threadCPUSeconds() - before) * 1000)
            if fromTop < 1 { jumps += 1 }
        }
        scroll.userScroll(0, phase: 4)
        func over(_ limit: Double) -> Int { frames.filter { $0 > limit }.count }
        print(String(format: "[bot-enter] 往上翻到顶 %d 帧 | p50 %.1f p99 %.1f 最长 %.0f ms | 超过 8.3 ms %d 帧，超过 16.7 ms %d 帧，超过 33 ms %d 帧 | 撞到顶等加载 %d 帧",
                     frames.count, ProbeMetrics.percentile(frames, 0.5), ProbeMetrics.percentile(frames, 0.99), frames.max() ?? 0, over(8.3), over(16.7), over(33), jumps))
    }

    /// 普通会话、派出的任务也是点一下就换过去：几百次工具调用的一轮，上面还有很长的记录。
    func testChatCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOT_ENTER_COST"] == "1", "量耗时，默认不跑")
        let parts: [[String: Any]] = (0..<600).map { index in
            index % 3 == 0 ? FakeAgentd.text("第 \(index) 步：`ListOrders` 按 `created_at` 排序，**没有索引**可用。先看执行计划，再加索引。", id: "p\(index)")
                : FakeAgentd.tool(["id": "c\(index)", "name": "Bash", "status": "completed", "command": "go test ./internal/\(index)/...", "output": "ok"], id: "p\(index)")
        }
        agentd.states = ["s1", "s2"].map { id in
            FakeAgentd.state(id, ["directory": "/srv", "turn": ["turnId": "t" + id, "status": "completed", "prompt": "查一下", "transcript": ["parts": parts]]])
        } + [FakeAgentd.state("k1", provider: "codex", ["task": FakeAgentd.task("k1", session: "k1", status: "completed"),
                                                       "turn": ["turnId": "tk", "status": "completed", "prompt": "查一下", "transcript": ["parts": parts]]])]
        let rig = try await open(messages: 10)
        await rig.code.connectChats()
        for round in 1...3 {
            for chat in rig.code.chats { _ = try await measure("\(chat.task == nil ? "会话" : "任务")，第 \(round) 轮", rig) { rig.code.selectChat(chat.id) } }
        }
    }

    func testCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOT_ENTER_COST"] == "1", "量耗时，默认不跑")
        let rig = try await open()
        if let pause = ProcessInfo.processInfo.environment["BOT_ENTER_PAUSE"].flatMap(Double.init) { try await Task.sleep(for: .seconds(pause)) }
        _ = try await measure("什么都不点", rig) {}
        for round in 1...(Int(ProcessInfo.processInfo.environment["BOT_ENTER_ROUNDS"] ?? "") ?? 3) {
            _ = try await measure("第 \(round) 次进入，没连 agentd", rig) { rig.code.selectBot(rig.bot.id) }
            _ = try await measure("离开", rig) { rig.code.showNewSessionPage() }
        }
        for round in 1...3 {
            for bot in [rig.bot, rig.other] { _ = try await measure("两个 bot 来回切，第 \(round) 轮", rig) { rig.code.selectBot(bot.id) } }
        }
        rig.code.selectBot(rig.bot.id)
        try await Task.sleep(for: .milliseconds(300))
        let feedView = try XCTUnwrap(all(AgentTranscriptMetalView.self, in: rig.view).first)
        for round in 1...3 { _ = try await measure("往前接第 \(round) 页", rig) { feedView.onNearTop?() } }
        rig.code.showNewSessionPage()
        rig.runtime.start(rig.bot.id)
        await waitFor("连上") { rig.runtime.state(for: rig.bot.id) == .running }
        _ = try await measure("连着 agentd 再进入", rig) { rig.code.selectBot(rig.bot.id) }
    }
}
