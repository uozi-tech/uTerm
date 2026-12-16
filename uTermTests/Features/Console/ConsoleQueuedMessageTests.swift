import Foundation
import XCTest
@testable import uTerm

/// 排着的消息（Claude 正忙，回执 `queued`）上的「插进这一轮」与「打断」（2026-12-15 用户要的）。
/// 插进这一轮：App 请桥接把这条拿出来（`message_steer`），桥接回 `steer` 后 App 敲进控制台的终端——粘贴、回车之前各核一次，
/// 不对就不按（绝不替用户答确认）；桥接说插不进去（`blocked`）就照旧排着。打断：终端里按一下 Esc，排着的照常由桥接交。
@MainActor
final class ConsoleQueuedMessageTests: XCTestCase {
    private var directory: URL!
    /// 粘贴进终端的文字、按过的回车数、按过的 Esc 数。
    private var typed: [String] = []
    private var entered = 0
    private var escapes = 0
    /// Claude Code 会话文件里此刻的 `status`（nil = 读不到）。
    private var claudeStatus: String? = "busy"
    /// 粘贴之后、回车之前发生的事（弹出权限确认、这一轮结束……）。
    private var afterPaste: (() throws -> Void)?
    private var terminalPrompt = false
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-queued-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        typed = []
        entered = 0
        escapes = 0
        claudeStatus = "busy"
        afterPaste = nil
        terminalPrompt = false
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 终端那一侧照 `ConsoleRuntime.typeSteer` 的顺序走：粘贴前核一次、回车前核一次，核的是 hub 给的那一半。
    private func makeHub(bridge: String = "7", claudePid: Int32? = 4242, terminal: Bool = true) -> ConsoleChatHub {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                 now: { [unowned self] in clock },
                                 readClaudeStatus: { [unowned self] pid in pid == 4242 ? claudeStatus : nil })
        hub.hello(ConsoleBridgeHello(version: bridge, pid: 100, transport: "uterm", claudePid: claudePid))
        hub.typeSteer = { [unowned self] text, hold in
            guard terminal else { return .notTyped(.terminalGone) }
            if let reason = hold() { return .notTyped(reason) }
            typed.append(text)
            try? afterPaste?()
            if let reason = hold() { return .leftInInput(reason) }
            entered += 1
            return .sent
        }
        hub.interruptTurn = { [unowned self] in
            guard terminal else { return false }
            escapes += 1
            return true
        }
        hub.terminalAwaitsAnswer = { [unowned self] in terminalPrompt }
        return hub
    }

    /// 发一条、桥接取走、回 `queued`。返回这条和取走之后的游标。
    private func queuedMessage(_ hub: ConsoleChatHub, text: String,
                               files: [(name: String, data: Data)] = []) async throws -> (ConsoleChatItem, Int64) {
        try hub.send(text: text, files: files)
        let item = try XCTUnwrap(hub.items.last)
        let taken = await hub.poll(cursor: 0, waitSeconds: 0)
        receipt(hub, [item.id], ConsoleWire.Receipt.queued)
        return (try XCTUnwrap(hub.items.first { $0.id == item.id }), taken.cursor)
    }

    private func receipt(_ hub: ConsoleChatHub, _ ids: [String], _ state: String) {
        _ = try? hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt,
                                      receipt: ConsoleReceipt(messageIDs: ids, state: state)), files: [])
    }

    private func steerPost(_ id: String, _ status: String, reason: String? = nil) -> ConsolePost {
        ConsolePost(kind: ConsoleWire.PostKind.steer, replyTo: id, status: status, reason: reason)
    }

    /// 桥接回 `steer` 后在终端里敲（异步）：等到这条有了结果。
    private func steered(_ hub: ConsoleChatHub, _ id: String) async throws {
        try hub.post(steerPost(id, ConsoleWire.Steer.steer), files: [])
        for _ in 0..<200 where hub.pendingSteers.contains(id) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(hub.pendingSteers.contains(id), "敲完要有结果")
    }

    private func item(_ hub: ConsoleChatHub, _ id: String) throws -> ConsoleChatItem {
        try XCTUnwrap(hub.items.first { $0.id == id })
    }

    private func steerResults(_ hub: ConsoleChatHub, after cursor: Int64) async -> [String?] {
        await hub.poll(cursor: cursor, waitSeconds: 0).events
            .filter { $0.kind == ConsoleWire.EventKind.messageSteerResult }.map(\.action)
    }

    private func permissionRequest(_ hub: ConsoleChatHub) throws -> ConsoleChatItem {
        try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.permissionRequest, permission: ConsolePermissionRequest(
            requestID: "abcde", toolName: "Bash", description: "rm -rf build", inputPreview: "rm -rf build")), files: []))
    }

    func testSteerAsksTheBridgeThenTypesIntoTheTerminal() async throws {
        let hub = makeHub()
        let (queued, cursor) = try await queuedMessage(hub, text: "#2226\n顺便看一下")
        XCTAssertTrue(queued.isQueued)
        XCTAssertEqual(queued.steerable, true, "两端界面照着记录上的这个置灰")
        XCTAssertEqual(queued.interruptible, true)

        try hub.steer(messageID: queued.id)
        let asked = await hub.poll(cursor: cursor, waitSeconds: 0)
        XCTAssertEqual(asked.events.map(\.kind), [ConsoleWire.EventKind.messageSteer])
        XCTAssertEqual(asked.events.first?.messageID, queued.id)
        XCTAssertFalse(hub.canSteer(queued), "等桥接回话时不再要一次")
        XCTAssertEqual(try item(hub, queued.id).steerable, false)
        XCTAssertTrue(typed.isEmpty, "桥接回话之前不敲：只有它知道 Claude 这时在干什么")

        try await steered(hub, queued.id)
        XCTAssertEqual(typed, [ConsoleWire.steerText(messageID: queued.id, text: "#2226\n顺便看一下")])
        XCTAssertEqual(entered, 1)
        let after = try item(hub, queued.id)
        XCTAssertEqual(after.receipt, ConsoleWire.Receipt.read)
        XCTAssertEqual(after.steered, true)
        XCTAssertFalse(after.isQueued)
        XCTAssertNil(after.steerable, "不排着就没有这两个按钮")
        let results = await steerResults(hub, after: asked.cursor)
        XCTAssertEqual(results, [ConsoleWire.SteerResult.sent], "告诉桥接敲完了，它不再留着这条")
    }

    /// 安全（2026-12-16 审查）：桥接说可以敲之后、按回车之前弹出了权限确认。以前照样按回车——落进确认框就是替用户选了
    /// 默认的「Yes」。现在回车之前再核一次，不按：文字留在输入框里，交给用户在终端里处理；在那之前不再往终端里敲别的
    /// （另一条引导、`/compact` 都会和它拼成一段）。用户在终端里发出了（桥接在会话记录里看到、回已读）才放开。
    func testEnterIsNotPressedWhenAPromptComesUpAfterThePaste() async throws {
        let hub = makeHub()
        let (first, cursor) = try await queuedMessage(hub, text: "先看 #1")
        afterPaste = { [unowned self] in
            claudeStatus = "waiting"
            _ = try permissionRequest(hub)
        }
        try hub.steer(messageID: first.id)
        _ = await hub.poll(cursor: cursor, waitSeconds: 0)
        try await steered(hub, first.id)

        XCTAssertEqual(typed.count, 1, "粘贴进去了")
        XCTAssertEqual(entered, 0, "回车没按")
        let left = try item(hub, first.id)
        XCTAssertEqual(left.leftInTerminal, true)
        XCTAssertNotEqual(left.receipt, ConsoleWire.Receipt.read)
        XCTAssertFalse(left.isQueued, "桥接那边已经不攒它了，不再显示两个按钮")
        XCTAssertEqual(ConsoleCopy.delivery(delivered: left.delivered, receipt: left.receipt, steered: left.steered,
                                            leftInTerminal: left.leftInTerminal)?.symbol, "keyboard")
        XCTAssertTrue(hub.items.contains { $0.role == .system && $0.text == ConsoleCopy.steerLeftInTerminal(.awaitingAnswer) },
                      "聊天里说清楚文字在哪、要用户做什么")
        let results = await steerResults(hub, after: 0)
        XCTAssertEqual(results, [ConsoleWire.SteerResult.pasted], "告诉桥接：没发出，留在输入框里")
        XCTAssertTrue(hub.hasTerminalDraft)

        // 用户在卡片上答了确认、Claude 接着做：另一条照样排着，但输入框里还留着上一条，不再往终端里敲。
        hub.answerPermission(itemID: try XCTUnwrap(hub.items.last { $0.kind == .permission }).id, allow: false)
        claudeStatus = "busy"
        afterPaste = nil
        let (second, _) = try await queuedMessage(hub, text: "再看 #2")
        XCTAssertEqual(second.steerable, false)
        XCTAssertThrowsError(try hub.steer(messageID: second.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .terminalHasDraft)
        }
        nonisolated(unsafe) var compacted: [String] = []
        hub.typeCompact = { compacted.append($0); return true }
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.compact, text: "keep the plan"), files: [])
        XCTAssertTrue(compacted.isEmpty, "/compact 也不敲：会和输入框里的拼在一起")

        // 用户在终端里按了回车：桥接在会话记录里看到这条、回已读，放开。
        receipt(hub, [first.id], ConsoleWire.Receipt.read)
        XCTAssertFalse(hub.hasTerminalDraft)
        XCTAssertTrue(hub.canSteer(try item(hub, second.id)))
        XCTAssertEqual(try item(hub, second.id).steerable, true)
    }

    /// 粘贴之前就核到不对（终端停在提示上、Claude 已经不在做这一轮、读不到状态）：什么都不敲，这条照旧排着，
    /// 告诉桥接放回去（`kept`）。
    func testNothingIsTypedWhenTheStateIsWrongBeforeThePaste() async throws {
        let hub = makeHub()
        let (waiting, cursor) = try await queuedMessage(hub, text: "等一下")
        claudeStatus = "waiting"
        try hub.steer(messageID: waiting.id)
        _ = await hub.poll(cursor: cursor, waitSeconds: 0)
        try await steered(hub, waiting.id)
        XCTAssertTrue(typed.isEmpty)
        XCTAssertEqual(try item(hub, waiting.id).receipt, ConsoleWire.Receipt.queued, "照旧排着")
        XCTAssertNil(try item(hub, waiting.id).leftInTerminal)
        XCTAssertEqual(hub.items.last?.text, ConsoleCopy.steerNotTyped(.awaitingAnswer))
        let kept = await steerResults(hub, after: 0)
        XCTAssertEqual(kept, [ConsoleWire.SteerResult.kept])

        for status in ["idle", nil] {
            claudeStatus = status
            try hub.steer(messageID: waiting.id)
            try await steered(hub, waiting.id)
            XCTAssertTrue(typed.isEmpty, "状态 \(status ?? "读不到")：不敲")
        }
        XCTAssertFalse(hub.hasTerminalDraft)
    }

    /// 聊天里有没答的权限确认：引导、打断都不做（Esc 等于拒绝，敲字落进确认框）；答了就放开。Claude 之后接过用户的
    /// 消息（回执已读）的老卡片不算：那个提示早过去了，只是终端那边答的、卡片没收起来。
    func testAnUnansweredPermissionHoldsBothButtons() async throws {
        let hub = makeHub()
        let card = try permissionRequest(hub)
        let (queued, _) = try await queuedMessage(hub, text: "停一下")
        XCTAssertTrue(hub.isAwaitingPermission)
        XCTAssertEqual(queued.steerable, false)
        XCTAssertEqual(queued.interruptible, false)
        XCTAssertThrowsError(try hub.interrupt(messageID: queued.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .awaitingAnswer)
        }
        XCTAssertThrowsError(try hub.steer(messageID: queued.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .awaitingAnswer)
        }
        XCTAssertEqual(escapes, 0)

        hub.answerPermission(itemID: card.id, allow: true)
        XCTAssertEqual(try item(hub, queued.id).interruptible, true)
        try hub.interrupt(messageID: queued.id)
        XCTAssertEqual(escapes, 1)

        // 终端里停在提示上（OSC 7501 / 画面上的选项菜单），聊天里没有卡片：同样不按。
        try? FileManager.default.removeItem(at: directory)
        let other = makeHub()
        let (next, _) = try await queuedMessage(other, text: "x")
        terminalPrompt = true
        XCTAssertThrowsError(try other.interrupt(messageID: next.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .awaitingAnswer)
        }
        XCTAssertEqual(escapes, 1)

        // 卡片之后 Claude 接过一条用户的消息：那个提示早就过去了。
        try? FileManager.default.removeItem(at: directory)
        let stale = makeHub()
        _ = try permissionRequest(stale)
        let (read, _) = try await queuedMessage(stale, text: "read")
        receipt(stale, [read.id], ConsoleWire.Receipt.read)
        XCTAssertFalse(stale.isAwaitingPermission)
    }

    /// 连着按「打断」（两端、远控都走 hub）：只按一下 Esc，之后等 Claude 接手排着的消息、再缓一会儿才能再按。以前每按一下都发
    /// Esc——第二下赶上 Claude 刚接手，就打断了正在处理这条消息的那一轮；空闲时连着两下还会叫出回退菜单。
    func testRepeatedInterruptsSendOneEscUntilClaudeHasPickedUp() async throws {
        let hub = makeHub(bridge: "2")
        let (queued, _) = try await queuedMessage(hub, text: "停一下，先看这个")
        let (later, _) = try await queuedMessage(hub, text: "还有这个")
        try hub.interrupt(messageID: queued.id)
        XCTAssertEqual(escapes, 1)
        XCTAssertEqual(hub.items.last?.role, .system)
        XCTAssertEqual(try item(hub, queued.id).receipt, ConsoleWire.Receipt.queued, "打断不改这一条：桥接看 Claude 空下来照常交")
        XCTAssertEqual(try item(hub, later.id).interruptible, false, "两条上的「打断」都灰了")
        for id in [queued.id, later.id] {
            XCTAssertThrowsError(try hub.interrupt(messageID: id)) {
                XCTAssertEqual($0 as? ConsoleQueuedMessageError, .justInterrupted)
            }
        }
        XCTAssertEqual(escapes, 1)

        // Claude 接手了第一条：新的一轮刚开始，再缓一会儿。
        receipt(hub, [queued.id], ConsoleWire.Receipt.read)
        XCTAssertThrowsError(try hub.interrupt(messageID: later.id))
        clock += ConsoleChatHub.interruptCooldown + 0.1
        XCTAssertTrue(hub.canInterrupt(try item(hub, later.id)), "缓过了，存心再按就照办")
        try hub.interrupt(messageID: later.id)
        XCTAssertEqual(escapes, 2)

        // 一直没等到 Claude 接手：过了等的时限也放开。
        try? FileManager.default.removeItem(at: directory)
        let stuck = makeHub(bridge: "2")
        let (lone, _) = try await queuedMessage(stuck, text: "y")
        try stuck.interrupt(messageID: lone.id)
        clock += ConsoleChatHub.interruptPickupWait + 0.1
        try stuck.interrupt(messageID: lone.id)
        XCTAssertEqual(escapes, 4)
    }

    /// 2026-12-16 审查：控制台重启（shell 收掉、换了桥接进程）后，攒在旧桥接里的消息跟着没了，记录上却一直「排着」，两个按钮
    /// 一直在：按「打断」会往新起的 Claude 里按 Esc。现在记成没交给 Claude（要重新发送），按钮收掉。
    func testQueuedMessagesAreDroppedWhenTheBridgeGoesAway() async throws {
        let hub = makeHub()
        let (queued, _) = try await queuedMessage(hub, text: "排着的")
        hub.bridgeEnded()
        let dropped = try item(hub, queued.id)
        XCTAssertFalse(dropped.isQueued)
        XCTAssertEqual(dropped.dropped, true)
        XCTAssertNil(dropped.interruptible)
        XCTAssertEqual(ConsoleCopy.delivery(delivered: dropped.delivered, receipt: dropped.receipt,
                                            dropped: dropped.dropped)?.tone, .warning)
        XCTAssertThrowsError(try hub.interrupt(messageID: queued.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notQueued)
        }
        XCTAssertEqual(escapes, 0)

        // 终端里 /mcp 重连：同一个控制台换了桥接进程。App 自己重启后第一次 hello（之前没记过桥接）不算。
        try? FileManager.default.removeItem(at: directory)
        let other = makeHub()
        let (again, _) = try await queuedMessage(other, text: "又排着")
        other.hello(ConsoleBridgeHello(version: "7", pid: 100, transport: "uterm", claudePid: 4242))
        XCTAssertTrue(try item(other, again.id).isQueued, "同一个桥接再 hello：照旧排着")
        other.hello(ConsoleBridgeHello(version: "7", pid: 101, transport: "uterm", claudePid: 4242))
        XCTAssertEqual(try item(other, again.id).dropped, true)
    }

    /// 2026-12-16 审查：引导还没有结果（等桥接回话、正在敲）时撤回，以前桥接回 `steer` 后照样把「（已撤回）」敲进终端。
    /// 现在这期间不能改、不能撤回。
    func testAMessageBeingSteeredCannotBeEditedOrRecalled() async throws {
        let hub = makeHub()
        let (queued, _) = try await queuedMessage(hub, text: "原文")
        try hub.steer(messageID: queued.id)
        XCTAssertThrowsError(try hub.recall(messageID: queued.id)) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .steering)
        }
        XCTAssertThrowsError(try hub.edit(messageID: queued.id, text: "改了")) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .steering)
        }
        try await steered(hub, queued.id)
        XCTAssertEqual(typed, [ConsoleWire.steerText(messageID: queued.id, text: "原文")])
    }

    /// 桥接说插不进去：照旧排着，聊天里照它给的原因说。以前一律说「Claude 正停在终端里等确认」，其实常常只是它刚接到上一条、
    /// 还没开始新的一轮（2026-12-16 审查）。旧桥接不给原因，说得含糊些。
    func testBlockedSteerLeavesTheMessageQueuedAndSaysWhy() async throws {
        let hub = makeHub()
        let (queued, _) = try await queuedMessage(hub, text: "等一下")
        for reason in [ConsoleWire.SteerBlock.pickup, ConsoleWire.SteerBlock.prompt, nil] {
            try hub.steer(messageID: queued.id)
            try hub.post(steerPost(queued.id, ConsoleWire.Steer.blocked, reason: reason), files: [])
            XCTAssertEqual(hub.items.last?.text, ConsoleCopy.steerRefused(reason: reason))
            XCTAssertEqual(try item(hub, queued.id).receipt, ConsoleWire.Receipt.queued)
            XCTAssertTrue(hub.canSteer(queued), "可以再试")
        }
        XCTAssertTrue(typed.isEmpty)
        XCTAssertNotEqual(ConsoleCopy.steerRefused(reason: ConsoleWire.SteerBlock.pickup),
                          ConsoleCopy.steerRefused(reason: ConsoleWire.SteerBlock.prompt))
    }

    /// 没要过的 `steer` 不敲（桥接不该这么回，回了也不照办）；照常交了的（已读）不再等它回话。
    func testSteerPostsThatWereNotAskedForAreIgnored() async throws {
        let hub = makeHub()
        let (queued, _) = try await queuedMessage(hub, text: "x")
        try hub.post(steerPost(queued.id, ConsoleWire.Steer.steer), files: [])
        try hub.post(steerPost("someone-else", ConsoleWire.Steer.steer), files: [])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(typed.isEmpty)

        try hub.steer(messageID: queued.id)
        receipt(hub, [queued.id], ConsoleWire.Receipt.read)
        XCTAssertTrue(hub.pendingSteers.isEmpty, "Claude 正好空下来、桥接照常交了")
        try hub.post(steerPost(queued.id, ConsoleWire.Steer.steer), files: [])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(typed.isEmpty, "交过了就不再敲一遍")
    }

    /// 要桥接 7（报了 Claude 的进程号，App 才核得了会话状态）、排着、不带附件。
    func testSteerNeedsANewBridgeAQueuedMessageAndNoAttachments() async throws {
        for (version, pid) in [("5", Int32?(4242)), ("6", Int32?(4242)), ("7", nil)] {
            try? FileManager.default.removeItem(at: directory)
            let old = makeHub(bridge: version, claudePid: pid)
            let (queued, _) = try await queuedMessage(old, text: "x")
            XCTAssertFalse(old.canSteer(queued))
            XCTAssertThrowsError(try old.steer(messageID: queued.id)) {
                XCTAssertEqual($0 as? ConsoleQueuedMessageError, .bridgeTooOld)
            }
        }

        try? FileManager.default.removeItem(at: directory)
        let hub = makeHub()
        let (withFile, _) = try await queuedMessage(hub, text: "看图", files: [(name: "a.png", data: Data([1, 2, 3]))])
        XCTAssertThrowsError(try hub.steer(messageID: withFile.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .hasAttachments, "附件敲不进终端")
        }
        try hub.send(text: "还没排", files: [])
        let notQueued = try XCTUnwrap(hub.items.last)
        XCTAssertThrowsError(try hub.steer(messageID: notQueued.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notQueued)
        }
    }

    func testInterruptNeedsAQueuedMessageAndATerminal() async throws {
        let hub = makeHub(bridge: "2")
        try hub.send(text: "没排上", files: [])
        XCTAssertThrowsError(try hub.interrupt(messageID: try XCTUnwrap(hub.items.last).id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notQueued)
        }
        try? FileManager.default.removeItem(at: directory)
        let stopped = makeHub(terminal: false)
        let (other, _) = try await queuedMessage(stopped, text: "y")
        XCTAssertThrowsError(try stopped.interrupt(messageID: other.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notRunning)
        }
        XCTAssertEqual(escapes, 0)
    }

    /// 敲进终端的字按粘贴送：ESC 会提前结束粘贴、或被当成按键，去掉；回车统一成换行；头一行标出是聊天里哪一条。
    func testSteerTextIsSafeToPaste() {
        let text = ConsoleWire.steerText(messageID: "ab-12\u{1b}[201~", text: "a\r\nb\rc\u{1b}[201~\u{7}\td")
        XCTAssertEqual(text, "[uterm-chat message_id=ab-12201] a\nb\nc[201~\td")
        XCTAssertFalse(text.contains("\u{1b}"))
    }

    /// 终端画面上 Claude Code 的选项菜单（权限确认、问题）：认出来就不按。宁可认错，不可漏认。
    func testChoiceMenusOnScreenAreRecognized() {
        XCTAssertTrue(ConsoleRuntime.screenShowsChoice("""
         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for this command
           3. No, and tell Claude what to do differently (esc)
        """))
        XCTAssertTrue(ConsoleRuntime.screenShowsChoice("│ ❯ 2. No │"), "选中的不是第一项、带框线")
        XCTAssertTrue(ConsoleRuntime.screenShowsChoice("› 1) Allow"))
        XCTAssertFalse(ConsoleRuntime.screenShowsChoice("""
        ⏺ Plan:
          1. Read the file
          2. Fix it
        > [uterm-chat message_id=a-1] look at #2
        ✻ Working… (esc to interrupt)
        """), "Claude 自己写的编号列表、输入框里的字不是选项菜单")
        XCTAssertFalse(ConsoleRuntime.screenShowsChoice("❯ 1.5 GB used"))
    }
}
