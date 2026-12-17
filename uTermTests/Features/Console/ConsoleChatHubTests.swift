import Darwin
import Foundation
import Observation
import XCTest
@testable import uTerm

/// 聊天的状态机：用户发、桥接取、Claude 回、卡片与权限确认的去重，加上经 `ConsoleChatService` 的整条路（含 fd）。
@MainActor
final class ConsoleChatHubTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-hub-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeHub(now: @escaping () -> Date = Date.init) -> ConsoleChatHub {
        ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory), now: now)
    }

    // MARK: 控制台自己的 Claude 会话

    /// 桥接在 hello 里报所在的 Claude Code 会话：记一次（重复的不记），存盘后还在，`/clear` 换的新 ID 接在后面；
    /// 老的 chat.json 没有这个键也读得出来。Code 标签页靠它把控制台自己的会话从历史列表里藏掉。
    func testHelloRecordsTheClaudeSessionsAndKeepsThem() throws {
        let hub = makeHub()
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        XCTAssertEqual(hub.sessionIDs, [], "还没读到会话：不记")
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: "s1"))
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: " s1 "))
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: "s2"))
        XCTAssertEqual(hub.sessionIDs, ["s1", "s2"])
        XCTAssertEqual(hub.items.filter { $0.kind == .status }.count, 1, "再报一次 hello 不重复记「已连上」")
        hub.saveNow()
        XCTAssertEqual(makeHub().sessionIDs, ["s1", "s2"], "重开之后还在")

        let legacy = try JSONEncoder().encode(ConsoleChatArchive())
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("sessionIDs"))
        XCTAssertNil(try JSONDecoder().decode(ConsoleChatArchive.self, from: Data(#"{"items":[],"inbox":{"pending":[],"nextSeq":1}}"#.utf8)).sessionIDs)
    }

    // MARK: 用户 → Claude

    func testSentMessageIsPolledAndMarkedDelivered() async throws {
        let hub = makeHub()
        try hub.send(text: "  hello  ", files: [("shot.png", Data([0x89, 0x50]))])
        let first = await hub.poll(cursor: 0, waitSeconds: 0)
        XCTAssertEqual(first.events.count, 1)
        let event = try XCTUnwrap(first.events.first)
        XCTAssertEqual(event.kind, ConsoleWire.EventKind.message)
        XCTAssertEqual(event.text, "hello")
        XCTAssertEqual(event.attachments?.first?.kind, ConsoleWire.AttachmentKind.image)
        XCTAssertEqual(hub.items.first?.delivered, false, "取走之前算没送达")

        let second = await hub.poll(cursor: first.cursor, waitSeconds: 0)
        XCTAssertEqual(second.events, [])
        XCTAssertEqual(hub.items.first?.delivered, true)
        XCTAssertEqual(hub.undeliveredCount, 0)
    }

    /// 已读回执（桥接 2 起）：Claude 正忙时桥接攒着消息、回「排队」，交给 Claude 时回「已读」。只改用户自己的消息，
    /// 已读不会退回排队；聊天的版本号跟着变（手机据此取到）。
    func testReceiptsMarkMessagesQueuedThenRead() async throws {
        let hub = makeHub()
        try hub.send(text: "合并，然后继续修复", files: [])
        try hub.send(text: "另外看一下 #2161", files: [])
        let first = try XCTUnwrap(hub.items.first), second = try XCTUnwrap(hub.items.last)
        XCTAssertNil(first.receipt)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "好"), files: [])
        let reply = try XCTUnwrap(hub.items.last)

        let before = hub.revision
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt, receipt: ConsoleReceipt(
            messageIDs: [first.id, second.id, reply.id, "nope"], state: ConsoleWire.Receipt.queued)), files: [])
        XCTAssertGreaterThan(hub.revision, before)
        XCTAssertEqual(hub.items.map(\.receipt), [ConsoleWire.Receipt.queued, ConsoleWire.Receipt.queued, nil])
        XCTAssertEqual(hub.items.first?.delivered, true, "桥接回了回执就是取走了")

        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt, receipt: ConsoleReceipt(
            messageIDs: [first.id], state: ConsoleWire.Receipt.read)), files: [])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt, receipt: ConsoleReceipt(
            messageIDs: [first.id], state: ConsoleWire.Receipt.queued)), files: [])
        XCTAssertEqual(hub.items.first?.receipt, ConsoleWire.Receipt.read, "已读不退回排队")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt, receipt: ConsoleReceipt(
            messageIDs: [second.id], state: "seen-by-martians")), files: [])
        XCTAssertEqual(hub.items[1].receipt, ConsoleWire.Receipt.queued, "不认识的状态不收")
    }

    // MARK: 改 / 撤回自己发过的消息

    /// 桥接还没拿到：在排队里当场改掉 / 拿掉，Claude 永远看不到原来的；撤回的附件跟着删。
    func testEditAndRecallBeforeTheBridgeTakesTheMessage() async throws {
        let hub = makeHub()
        try hub.send(text: "部署到 prod", files: [])
        try hub.send(text: "token 是 abc", files: [("key.txt", Data("abc".utf8))])
        let edited = try XCTUnwrap(hub.items.first), secret = try XCTUnwrap(hub.items.last)
        let file = hub.url(for: try XCTUnwrap(secret.attachments.first))
        XCTAssertTrue(hub.canRevise(edited))

        try hub.edit(messageID: edited.id, text: "  部署到 staging  ")
        try hub.recall(messageID: secret.id)
        XCTAssertEqual(hub.items.first?.text, "部署到 staging")
        XCTAssertEqual(hub.items.first?.edited, true)
        XCTAssertNil(hub.items.first?.revisedAfterRead)
        XCTAssertEqual(hub.items.last?.recalled, true)
        XCTAssertEqual(hub.items.last?.text, ConsoleCopy.recalledPlaceholder, "旧版设备看到「已撤回」")
        XCTAssertEqual(hub.items.last?.attachments, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "撤回的附件删掉")
        XCTAssertFalse(hub.canRevise(try XCTUnwrap(hub.items.last)), "撤回过的不能再改")

        let polled = await hub.poll(cursor: 0, waitSeconds: 0)
        XCTAssertEqual(polled.events.map(\.kind), [ConsoleWire.EventKind.message])
        XCTAssertEqual(polled.events.map(\.text), ["部署到 staging"], "交出去的只有改过的，撤回的不交")
    }

    /// 桥接已经拿到（poll 交出去了，确认之前也算）：发 `message_revision`，Claude 看过的记下来。
    func testEditAndRecallAfterTheBridgeTookTheMessage() async throws {
        let hub = makeHub()
        hub.hello(ConsoleBridgeHello(version: "5", transport: "uterm"))
        try hub.send(text: "先修 #12", files: [])
        try hub.send(text: "再修 #13", files: [])
        let first = try XCTUnwrap(hub.items.first { $0.text == "先修 #12" })
        let second = try XCTUnwrap(hub.items.first { $0.text == "再修 #13" })
        let taken = await hub.poll(cursor: 0, waitSeconds: 0)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt, receipt: ConsoleReceipt(
            messageIDs: [first.id], state: ConsoleWire.Receipt.read)), files: [])

        try hub.edit(messageID: first.id, text: "先修 #14")
        try hub.recall(messageID: second.id)
        let next = await hub.poll(cursor: taken.cursor, waitSeconds: 0)
        XCTAssertEqual(next.events.map(\.kind), [ConsoleWire.EventKind.messageRevision, ConsoleWire.EventKind.messageRevision])
        XCTAssertEqual(next.events.map(\.messageID), [first.id, second.id])
        XCTAssertEqual(next.events.map(\.action), [ConsoleWire.MessageRevision.edit, ConsoleWire.MessageRevision.recall])
        XCTAssertEqual(next.events.map(\.text), ["先修 #14", nil])
        XCTAssertEqual(hub.items.first { $0.id == first.id }?.revisedAfterRead, true, "Claude 看过原来的")
        XCTAssertNil(hub.items.first { $0.id == second.id }?.revisedAfterRead, "还在桥接手上排着：Claude 没看过")
    }

    /// 旧桥接不认 `message_revision`：它拿到的消息改不了（菜单不出），还排在 App 里的照样能改。
    func testOldBridgeCannotReviseWhatItAlreadyTook() async throws {
        let hub = makeHub()
        hub.hello(ConsoleBridgeHello(version: "4", transport: "uterm"))
        try hub.send(text: "a", files: [])
        let taken = try XCTUnwrap(hub.items.last)
        _ = await hub.poll(cursor: 0, waitSeconds: 0)
        try hub.send(text: "b", files: [])
        let queued = try XCTUnwrap(hub.items.last)

        XCTAssertFalse(hub.canRevise(taken))
        XCTAssertThrowsError(try hub.edit(messageID: taken.id, text: "c")) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .bridgeTooOld)
        }
        XCTAssertTrue(hub.canRevise(queued))
        try hub.recall(messageID: queued.id)
    }

    /// 改出来一样 / 空的不改；Claude 的消息、系统提示不能改。
    func testOnlyRealChangesToOwnMessagesAreAccepted() throws {
        let hub = makeHub()
        try hub.send(text: "hi", files: [])
        let mine = try XCTUnwrap(hub.items.last)
        XCTAssertThrowsError(try hub.edit(messageID: mine.id, text: " hi ")) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .unchanged)
        }
        XCTAssertThrowsError(try hub.edit(messageID: mine.id, text: "  ")) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .unchanged)
        }
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "好"), files: [])
        let reply = try XCTUnwrap(hub.items.last)
        XCTAssertFalse(hub.canRevise(reply))
        XCTAssertThrowsError(try hub.recall(messageID: reply.id)) {
            XCTAssertEqual($0 as? ConsoleMessageRevisionError, .notRevisable)
        }
        XCTAssertThrowsError(try hub.recall(messageID: "nope"))
        XCTAssertEqual(hub.items.first?.edited, nil)
    }

    func testEmptyMessagesAreNotSent() async throws {
        let hub = makeHub()
        try hub.send(text: "   ", files: [])
        XCTAssertTrue(hub.items.isEmpty)
        let result = await hub.poll(cursor: 0, waitSeconds: 0)
        XCTAssertEqual(result.events, [])
    }

    /// 挂着的 poll 在用户发消息时马上回，不等到时限。
    func testWaitingPollWakesOnSend() async throws {
        let hub = makeHub()
        let started = Date()
        async let result = hub.poll(cursor: 0, waitSeconds: 20)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(hub.isBridgeConnected, "挂着 poll 就算连着")
        try hub.send(text: "ping", files: [])
        let events = await result.events
        XCTAssertEqual(events.map(\.text), ["ping"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testPollTimesOutWithNoEvents() async {
        let hub = makeHub()
        let result = await hub.poll(cursor: 0, waitSeconds: 0.2)
        XCTAssertEqual(result.events, [])
        XCTAssertEqual(result.cursor, 0)
    }

    func testBridgeCountsAsDisconnectedAfterSilence() {
        var clock = Date()
        let hub = makeHub(now: { clock })
        XCTAssertFalse(hub.isBridgeConnected)
        hub.hello(ConsoleBridgeHello(version: "1"))
        XCTAssertTrue(hub.isBridgeConnected)
        clock = clock.addingTimeInterval(ConsoleChatHub.bridgeTimeout + 1)
        XCTAssertFalse(hub.isBridgeConnected)
    }

    /// 2026-12-04 用户报：手机上点控制台的「重新启动」，新的 Claude 在终端里等确认，手机却不跳到终端。
    /// 原因在 Mac 这头：旧桥接跟着 shell 一起没了，但「连着」只按最近一次联系算（75 秒内都算），重启后这段时间里
    /// 报给手机的仍是「Claude 已连上聊天」，手机就不开终端（`RemoteConsoleInfo.terminalAwaitingClaude`）。
    /// 控制台的 shell 被收掉时当场算断开，之后要新的桥接 hello 才再算连上。
    func testBridgeCountsAsDisconnectedAsSoonAsTheConsoleShellEnds() async throws {
        let expected = "0123456789abcdef"
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                 expectedBridgeDigest: expected)
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        let hanging = Task { await hub.poll(cursor: 0, waitSeconds: 20) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(hub.isBridgeConnected)
        XCTAssertTrue(hub.isBridgeOutdated)

        let changed = expectation(description: "读 isBridgeConnected 的收到变化")
        withObservationTracking {
            _ = hub.isBridgeConnected
        } onChange: {
            changed.fulfill()
        }
        hub.bridgeEnded()
        XCTAssertFalse(hub.isBridgeConnected, "shell 收掉了：不等 75 秒")
        XCTAssertFalse(hub.isBridgeOutdated, "「还在运行旧版桥接」的提示也跟着收掉")
        await fulfillment(of: [changed], timeout: 1)

        // 旧桥接挂着的那次 poll 回来、它死之前又问了一次、又投了一条：都不算重新连上。
        hanging.cancel()
        _ = await hanging.value
        XCTAssertFalse(hub.isBridgeConnected, "旧 poll 回来不算")
        _ = await hub.poll(cursor: 0, waitSeconds: 0)
        XCTAssertFalse(hub.isBridgeConnected, "没 hello 过的 poll 不算")
        let stray = Task { await hub.poll(cursor: 0, waitSeconds: 20) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hub.isBridgeConnected, "挂着的也不算")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "还在说"), files: [])
        XCTAssertFalse(hub.isBridgeConnected)
        let notes = hub.items.filter { $0.kind == .status }.count

        // 新起的 Claude 确认完、桥接 hello：连上了，聊天里记一条。
        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: expected))
        XCTAssertTrue(hub.isBridgeConnected)
        XCTAssertEqual(hub.items.filter { $0.kind == .status }.count, notes + 1, "重新连上要记「已连上聊天」")
        let next = Task { await hub.poll(cursor: 0, waitSeconds: 20) }
        try await Task.sleep(for: .milliseconds(100))
        // 重启前挂着的 poll 这时才回来：不能把新桥接挂着的那一次也减掉。
        stray.cancel()
        _ = await stray.value
        XCTAssertEqual(hub.waitingPolls, 1)
        XCTAssertTrue(hub.isBridgeConnected)
        next.cancel()
        _ = await next.value
        XCTAssertEqual(hub.waitingPolls, 0)
    }

    /// 正在跑的桥接不是当前 App 包里那一份（老桥接没报 digest，或摘要对不上）：连着时标过期，换上新桥接或断开后清掉。
    func testBridgeOutdatedDetectsMissingAndMismatchedDigest() throws {
        var clock = Date()
        let expected = "0123456789abcdef"
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                 now: { clock }, expectedBridgeDigest: expected)
        XCTAssertFalse(hub.isBridgeOutdated, "还没连上：不报过期")

        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        XCTAssertTrue(hub.isBridgeOutdated, "没报 digest 的旧桥接：算过期")

        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: "fedcba9876543210"))
        XCTAssertTrue(hub.isBridgeOutdated, "摘要不一致（脚本改过但控制台没重启）：算过期")

        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: expected))
        XCTAssertFalse(hub.isBridgeOutdated, "摘要一致：不再报过期")

        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        XCTAssertTrue(hub.isBridgeOutdated)
        clock = clock.addingTimeInterval(ConsoleChatHub.bridgeTimeout + 1)
        XCTAssertFalse(hub.isBridgeOutdated, "断开之后不报过期")

        let unchecked = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                       expectedBridgeDigest: nil)
        unchecked.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        XCTAssertFalse(unchecked.isBridgeOutdated, "包里读不到脚本时不误报")

        XCTAssertEqual(ConsoleRuntime.bridgeDigest(of: Data("abc".utf8)), "ba7816bf8f01cfea",
                       "和桥接的 hashlib.sha256(...).hexdigest()[:16] 一致")
        let bundled = try XCTUnwrap(ConsoleRuntime.bundledBridgeDigest)
        XCTAssertEqual(bundled.count, 16)
    }

    // MARK: 计划卡片

    private func postPlan(_ hub: ConsoleChatHub, id: String = "plan-1") throws -> ConsoleChatItem {
        let plan = ConsolePlanCard(planID: id, title: "Triage", items: [
            ConsolePlanItem(key: "pr#123", summary: "merge", draft: "Thanks!"),
            ConsolePlanItem(key: "ghsa:GHSA-x", summary: "publish", contested: true),
            ConsolePlanItem(key: "bad key", summary: "dropped"),
        ])
        return try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))
    }

    func testPlanCardDropsUnsafeKeys() throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        XCTAssertEqual(card.plan?.items.map(\.key), ["pr#123", "ghsa:GHSA-x"])
    }

    func testApproveSendsOnePlanActionAndLocksTheItem() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "pr#123", action: .approve)
        hub.planAction(itemID: card.id, key: "pr#123", action: .approve)
        hub.planAction(itemID: card.id, key: "pr#123", action: .skip)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.count, 1, "同一项只能处理一次")
        XCTAssertEqual(events.first?.planID, "plan-1")
        XCTAssertEqual(events.first?.itemKey, "pr#123")
        XCTAssertEqual(events.first?.action, "approve")
        XCTAssertNotNil(events.first?.actionID)
        XCTAssertEqual(hub.items.last?.itemStates?["pr#123"]?.status, ConsoleWire.ItemStatus.approved)
    }

    func testContestedItemsCannotBeApprovedButCanBeSkipped() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "ghsa:GHSA-x", action: .approve)
        var events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [])
        hub.planAction(itemID: card.id, key: "ghsa:GHSA-x", action: .skip)
        events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.action), ["skip"])
    }

    /// 改措辞不算批准：这一项还是待批，草稿换成新的，之后照样能批准。
    func testEditKeepsTheItemPending() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "pr#123", action: .edit, editedDraft: "  ")
        hub.planAction(itemID: card.id, key: "pr#123", action: .edit, editedDraft: "Thank you!")
        XCTAssertEqual(hub.items.last?.itemStates?["pr#123"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.pending, draft: "Thank you!"))
        hub.planAction(itemID: card.id, key: "pr#123", action: .approve)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.action), ["edit", "approve"])
        XCTAssertEqual(events.first?.text, "Thank you!")
    }

    /// 同一份计划再发一次：老卡片上没处理的项转到新卡片上，按钮不再能点。
    func testResentPlanRetiresTheOldCard() async throws {
        let hub = makeHub()
        let old = try postPlan(hub)
        _ = try postPlan(hub)
        XCTAssertEqual(hub.items.first(where: { $0.id == old.id })?.itemStates?["pr#123"]?.status,
                       ConsoleWire.ItemStatus.superseded)
        hub.planAction(itemID: old.id, key: "pr#123", action: .approve)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [])
    }

    /// 用户报的（2026-12-04）：Claude 把一项挪到另一张卡片上（新的 plan_id、同一个键），老卡片上那一项一直「已批准，待执行」
    /// 或者一直待批（p94g），分不清做没做。新卡片用了同一个键时，老卡片上还没结果的这一项转到新卡片；有结果的、别的项不动。
    func testNewCardWithTheSameKeySupersedesOpenItemsOnOlderCards() throws {
        let hub = makeHub()
        let first = try postPlan(hub, id: "plan-1")
        hub.planAction(itemID: first.id, key: "pr#123", action: .approve)
        let second = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-2", title: "Follow-up", items: [ConsolePlanItem(key: "issue#7", summary: "reply", draft: "Hi")])),
                                                files: []))
        hub.planAction(itemID: second.id, key: "issue#7", action: .edit, editedDraft: "Hello")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: ConsoleWire.ItemStatus.inProgress, note: "subagent")), files: [])

        _ = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-3", title: "Again", items: [
                ConsolePlanItem(key: "pr#123", summary: "merge at new head"),
                ConsolePlanItem(key: "issue#7", summary: "reply"),
            ])), files: [])
        let firstStates = try XCTUnwrap(hub.items.first { $0.id == first.id }?.itemStates)
        XCTAssertEqual(firstStates["pr#123"]?.status, ConsoleWire.ItemStatus.superseded, "执行中的也转走")
        XCTAssertEqual(firstStates["pr#123"]?.note, "subagent", "原来的说明留着")
        XCTAssertNil(firstStates["ghsa:GHSA-x"], "新卡片上没有的项、又不是同一份计划：不动")
        let secondState = try XCTUnwrap(hub.items.first { $0.id == second.id }?.itemStates?["issue#7"])
        XCTAssertEqual(secondState.status, ConsoleWire.ItemStatus.superseded, "改过措辞、还待批的也转走")
        XCTAssertEqual(secondState.draft, "Hello")
        XCTAssertEqual(hub.waitingCount, 3, "只剩新卡片上的两项和老卡片上那项有争议的")
    }

    /// 同一份计划再发一次、新卡片里没有了的项：待批的作废（改过措辞的也算），批准过的不动（Claude 可能还在做）。
    func testResentPlanExpiresPendingItemsItDropped() throws {
        let hub = makeHub()
        let old = try postPlan(hub, id: "plan-1")
        hub.planAction(itemID: old.id, key: "pr#123", action: .edit, editedDraft: "Thanks a lot!")
        _ = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-1", title: "Triage", items: [ConsolePlanItem(key: "issue#9", summary: "new")])), files: [])
        let states = try XCTUnwrap(hub.items.first { $0.id == old.id }?.itemStates)
        XCTAssertEqual(states["pr#123"]?.status, ConsoleWire.ItemStatus.expired)
        XCTAssertEqual(states["ghsa:GHSA-x"]?.status, ConsoleWire.ItemStatus.expired)

        let approved = try postPlan(hub, id: "plan-4")
        hub.planAction(itemID: approved.id, key: "pr#123", action: .approve)
        _ = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-4", title: "Triage", items: [ConsolePlanItem(key: "issue#9", summary: "new")])), files: [])
        XCTAssertEqual(hub.items.first { $0.id == approved.id }?.itemStates?["pr#123"]?.status,
                       ConsoleWire.ItemStatus.approved)
    }

    /// 改措辞没改（和原来一字不差）不发：那不是改措辞，像是在找「批准」（2026-12-03 #2178）。
    func testEditWithUnchangedDraftIsIgnored() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "pr#123", action: .edit, editedDraft: " Thanks!\n")
        XCTAssertNil(hub.items.last?.itemStates?["pr#123"])
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [])
        XCTAssertTrue(ConsoleDraftEdit.isSubmittable("Thanks!!", current: "Thanks!"))
        XCTAssertFalse(ConsoleDraftEdit.isSubmittable("  ", current: "Thanks!"))
    }

    /// 用户报的（2026-12-04）：有争议的项卡片上只有「改措辞 / 跳过」，没法批准，只能跳过。Claude 核实完了用
    /// `card_update` 的 `contested: false` 解除，同一张卡片上「批准」回来、能批准。
    func testCardUpdateClearsContestedSoTheItemCanBeApproved() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "ghsa:GHSA-x", action: .approve)
        var events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [], "有争议：不能批准")

        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "ghsa:GHSA-x", status: ConsoleWire.ItemStatus.pending, note: "re-verified",
            draft: "Accepted as Low 3.3", contested: false)), files: [])
        let item = try XCTUnwrap(hub.planItem(itemID: card.id, key: "ghsa:GHSA-x"))
        XCTAssertNil(item.contested)
        XCTAssertEqual(hub.items.last?.itemStates?["ghsa:GHSA-x"]?.draft, "Accepted as Low 3.3")
        hub.planAction(itemID: card.id, key: "ghsa:GHSA-x", action: .approve)
        events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.action), ["approve"])

        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: ConsoleWire.ItemStatus.pending, contested: true)), files: [])
        XCTAssertEqual(hub.planItem(itemID: card.id, key: "pr#123")?.contested, true, "也能标上")
    }

    /// 对不上卡片的 `card_update` 报错、什么都不改（以前不吭声，Claude 以为改上了）。
    func testCardUpdateRejectsUnknownPlanItemOrStatus() throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        let before = hub.items
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-x", itemKey: "pr#123", status: ConsoleWire.ItemStatus.executed)), files: [])) { error in
            XCTAssertEqual(error as? ConsoleCardUpdateError, .unknownPlan("plan-x"))
        }
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#999", status: ConsoleWire.ItemStatus.executed)), files: [])) { error in
            guard case .unknownItem("pr#999", planID: "plan-1", keys: let keys) = error as? ConsoleCardUpdateError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(keys, ["pr#123", "ghsa:GHSA-x"])
        }
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: "done")), files: [])) { error in
            XCTAssertEqual(error as? ConsoleCardUpdateError, .unknownStatus("done"))
        }
        XCTAssertEqual(hub.items, before)
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "pr#123"), ConsoleWire.ItemStatus.pending)
    }

    func testCardUpdateShowsTheOutcome() throws {
        let hub = makeHub()
        _ = try postPlan(hub)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: ConsoleWire.ItemStatus.executed, note: "merged abc1234def")),
                     files: [])
        XCTAssertEqual(hub.items.last?.itemStates?["pr#123"]?.status, ConsoleWire.ItemStatus.executed)
        XCTAssertEqual(hub.items.last?.itemStates?["pr#123"]?.note, "merged abc1234def")
    }

    // MARK: 多选

    private func choicePlan(_ options: [ConsolePlanOption], contested: Bool? = nil) -> ConsolePlanCard {
        ConsolePlanCard(planID: "plan-2", title: "Decide", items: [
            ConsolePlanItem(key: "probe_config", summary: "probe_config 对 api:write", options: options, contested: contested),
            ConsolePlanItem(key: "pr#9", summary: "merge"),
        ])
    }

    private let hideOrKeep = [
        ConsolePlanOption(id: "hide", label: "隐藏", detail: "只读 token 看不到", recommended: true),
        ConsolePlanOption(id: "keep", label: "保持", detail: "照旧返回"),
    ]

    /// 带选项的一项：只能按某个选项（不能直接批准），按下的选项随事件交给 Claude、记在这一项上，之后不能再选。
    func testChoosingAnOptionSendsItAndLocksTheItem() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: choicePlan(hideOrKeep)),
                                              files: []))
        hub.planAction(itemID: card.id, key: "probe_config", action: .approve)
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose)
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "delete")
        hub.planAction(itemID: card.id, key: "pr#9", action: .choose, option: "hide")
        var events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [], "要选的项不能直接批准；没给选项、选项不在卡片上、没有选项的项都不发")

        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "hide")
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "keep")
        events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.action), ["choose"], "同一项只能选一次")
        XCTAssertEqual(events.first?.itemKey, "probe_config")
        XCTAssertEqual(events.first?.option, "hide")
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, option: "hide"))
        XCTAssertEqual(hub.waitingCount, 1, "选过的那项不再算待处理")
    }

    func testContestedChoicesCannotBeChosenButCanBeSkipped() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard,
                                                          plan: choicePlan(hideOrKeep, contested: true)), files: []))
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "hide")
        hub.planAction(itemID: card.id, key: "probe_config", action: .skip)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.action), ["skip"])
    }

    /// 选项不像样（少于两个、id 重复或带空白、标题是空的）：留下像样的，这一项按有争议处理——不能选，也不能当成普通的一项直接批准。
    func testMalformedOptionsMakeTheItemContested() throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: choicePlan([
            ConsolePlanOption(id: "hide", label: " 隐藏 "),
            ConsolePlanOption(id: "hide", label: "又一个隐藏"),
            ConsolePlanOption(id: "bad id", label: "坏的"),
            ConsolePlanOption(id: "blank", label: "  "),
        ])), files: []))
        let item = try XCTUnwrap(card.plan?.items.first)
        XCTAssertEqual(item.options?.map(\.id), ["hide"])
        XCTAssertEqual(item.options?.first?.label, "隐藏")
        XCTAssertEqual(item.contested, true)

        let fine = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard,
                                                          plan: choicePlan(hideOrKeep)), files: []))
        XCTAssertNil(fine.plan?.items.first?.contested)
        let tooMany = (1...5).map { ConsolePlanOption(id: "o\($0)", label: "选项 \($0)") }
        let crowded = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard,
                                                             plan: choicePlan(tooMany)), files: []))
        XCTAssertEqual(crowded.plan?.items.first?.contested, true, "超过 \(ConsoleWire.maxPlanOptions) 个：不悄悄丢掉，整项不让选")
    }

    /// Claude 回报结果时选过的选项留着；维护者打字回答的，Claude 可以在回报里补上选了哪个。
    func testCardUpdateKeepsOrSetsTheChosenOption() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: choicePlan(hideOrKeep)),
                                              files: []))
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "hide")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.executed, note: "done")), files: [])
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"]?.option, "hide")

        let typed = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard,
                                                           plan: ConsolePlanCard(planID: "plan-3", title: "Decide",
                                                                                 items: choicePlan(hideOrKeep).items)),
                                               files: []))
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-3", itemKey: "probe_config", status: ConsoleWire.ItemStatus.approved, option: "keep")), files: [])
        XCTAssertEqual(hub.items.first { $0.id == typed.id }?.itemStates?["probe_config"]?.option, "keep")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-3", itemKey: "probe_config", status: ConsoleWire.ItemStatus.executed, option: "nope")), files: [])
        XCTAssertEqual(hub.items.first { $0.id == typed.id }?.itemStates?["probe_config"]?.option, "keep",
                       "卡片上没有的选项不认")
    }

    /// 用户提的（2026-12-06）：选项里加一个「其他」，自己写怎么处理。答复记在这一项上、这一项算处理过了（不能再选），
    /// 交给 Claude 的是一条普通消息（旧桥接会丢掉不认识的按钮动作），里面有哪一项、哪份计划和答复原文。
    func testOwnAnswerOnAChoiceIsRecordedAndSentAsAMessage() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: choicePlan(hideOrKeep)),
                                              files: []))
        XCTAssertFalse(hub.planAnswer(itemID: card.id, key: "probe_config", text: "  \n "), "空的不收")
        XCTAssertFalse(hub.planAnswer(itemID: card.id, key: "nope", text: "x"))
        var events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events, [])
        XCTAssertEqual(hub.waitingCount, 2)

        XCTAssertTrue(hub.planAnswer(itemID: card.id, key: "probe_config", text: " 先隐藏，\n下个大版本再删 ```x``` \n"))
        XCTAssertFalse(hub.planAnswer(itemID: card.id, key: "probe_config", text: "再来一次"), "同一项只能处理一次")
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "keep")
        hub.planAction(itemID: card.id, key: "probe_config", action: .skip)
        events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.kind), [ConsoleWire.EventKind.message], "答复过之后选项、跳过都不再发")
        let event = try XCTUnwrap(events.first)
        XCTAssertNil(event.action)
        XCTAssertNotEqual(event.messageID, card.id, "不借卡片那条记录的 id：送达标记、已读回执都按 id 找记录")
        let text = try XCTUnwrap(event.text)
        XCTAssertTrue(text.hasPrefix("[plan-answer] probe_config plan=plan-2\n"), text)
        XCTAssertTrue(text.contains("update_plan_item"))
        XCTAssertTrue(text.hasSuffix("```\n先隐藏，\n下个大版本再删 '''x'''\n```"), "答复原文在代码块里，里面的 ``` 换掉：\(text)")
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, answer: "先隐藏，\n下个大版本再删 ```x```"))
        XCTAssertEqual(hub.waitingCount, 1, "答复过的那项不再算待处理")
        XCTAssertEqual(hub.items.filter { $0.role == .user }.count, 0, "聊天里不另出一条用户消息，答复写在卡片上")

        // Claude 回报结果、把这件事挪到新卡片上：答复都留着。
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.inProgress, note: "在改")), files: [])
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"]?.answer, "先隐藏，\n下个大版本再删 ```x```")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-9", title: "Decide again", items: choicePlan(hideOrKeep).items)), files: [])
        let old = try XCTUnwrap(hub.items.first { $0.id == card.id }?.itemStates?["probe_config"])
        XCTAssertEqual(old.status, ConsoleWire.ItemStatus.superseded)
        XCTAssertEqual(old.answer, "先隐藏，\n下个大版本再删 ```x```")
    }

    /// 用户提的（2026-12-14）：没有选项的项上「改措辞」换成「其他」，不直接改草稿，写下想法交给 Claude。
    /// 这一项算处理过了（按钮收起、等 Claude），但消息里说清楚这**不是批准**：草稿不能照原样发。
    ///
    /// 用户报的（2026-12-16）：Claude 改完稿放回同一张卡、改回待批，卡片上「你的答复」和新稿挤在一起又要批一遍，
    /// 看着像意见没被收下。改成：按过的项不能在原卡片上改回待批（报错），新稿发一张新卡片，旧卡片上那项「已转到新卡片」。
    func testOwnAnswerOnAPlainItemIsNotAnApprovalAndTheRevisionGoesOnANewCard() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-7", title: "Reply", items: [
                ConsolePlanItem(key: "discussion#161", summary: "回复 #161", draft: "The link works."),
                ConsolePlanItem(key: "issue#5", summary: "关掉", contested: true),
            ])), files: []))
        XCTAssertTrue(hub.planAnswer(itemID: card.id, key: "discussion#161", text: "语气再客气一点，顺便感谢他"))
        hub.planAction(itemID: card.id, key: "discussion#161", action: .approve)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.kind), [ConsoleWire.EventKind.message], "写过想法之后「批准」不再发：等 Claude 改完")
        let text = try XCTUnwrap(events.first?.text)
        XCTAssertTrue(text.hasPrefix("[plan-answer] discussion#161 plan=plan-7\n"), text)
        XCTAssertTrue(text.contains("NOT an approval"), text)
        XCTAssertTrue(text.contains("(a new plan_id, the same key discussion#161)"), text)
        XCTAssertFalse(text.contains("status pending"), text)
        XCTAssertTrue(ConsoleWire.planAnswerText(key: "k", planID: "p", answer: "a").contains("so they can still choose"),
                      "要选的项上写的是问题：答完要把这一项重发成新卡片，不然再也选不了")
        XCTAssertTrue(text.hasSuffix("```\n语气再客气一点，顺便感谢他\n```"), text)
        XCTAssertFalse(ConsoleWire.planAnswerText(key: "k", planID: "p", answer: "a").contains("NOT an approval"),
                       "要选的项上的答复还是原来那段说明：那是决定，照做")
        XCTAssertEqual(hub.items.last?.itemStates?["discussion#161"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, answer: "语气再客气一点，顺便感谢他"))

        // 在原卡片上改回待批：报错，什么都不改。
        let before = hub.items
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-7", itemKey: "discussion#161", status: ConsoleWire.ItemStatus.pending,
            draft: "Thanks for checking! The link works.")), files: [])) { error in
            XCTAssertEqual(error as? ConsoleCardUpdateError,
                           .alreadyDecided("discussion#161", planID: "plan-7", status: ConsoleWire.ItemStatus.approved))
            XCTAssertTrue(error.localizedDescription.contains("new plan_id"), error.localizedDescription)
        }
        XCTAssertEqual(hub.items, before)

        // 新稿发新卡片（同一个键）：旧卡片上那项收起、留着你写的意见；新卡片上照样能批准。
        let revised = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-8", title: "Reply (revised)", items: [
                ConsolePlanItem(key: "discussion#161", summary: "回复 #161", draft: "Thanks for checking! The link works."),
            ])), files: []))
        let old = try XCTUnwrap(hub.items.first { $0.id == card.id }?.itemStates?["discussion#161"])
        XCTAssertEqual(old.status, ConsoleWire.ItemStatus.superseded)
        XCTAssertEqual(old.answer, "语气再客气一点，顺便感谢他")
        hub.planAction(itemID: revised.id, key: "discussion#161", action: .approve)
        let approved = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(approved.last?.action, ConsoleWire.PlanAction.approve.rawValue)
        XCTAssertEqual(approved.last?.planID, "plan-8")

        // 有争议、没有选项的项只剩「其他 / 跳过」：想法照收。
        XCTAssertTrue(hub.planAnswer(itemID: card.id, key: "issue#5", text: "先别关，等他回复"))
    }

    /// 用户报的（2026-12-16）：选了「先做独立安全审查」，审查有发现，Claude 把结果写回原卡片、改回待批，
    /// 「选了…」底下旧选项又亮起来（含「直接批准并合并」，按下去就绕过了刚查出的问题）。选过的项不能在原卡片上
    /// 重新打开：结果用 executed / failed 报，新的决定发新卡片。没人按过的项照旧能改回待批（解除「有争议」要用）。
    func testChosenItemCannotReopenOnTheSameCard() async throws {
        let hub = makeHub()
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: choicePlan(hideOrKeep)),
                                              files: []))
        hub.planAction(itemID: card.id, key: "probe_config", action: .choose, option: "hide")
        _ = await hub.poll(cursor: 0, waitSeconds: 0)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.inProgress, note: "审查中")), files: [])

        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.pending, note: "审查有发现")),
                                          files: [])) { error in
            XCTAssertEqual(error as? ConsoleCardUpdateError,
                           .alreadyDecided("probe_config", planID: "plan-2", status: ConsoleWire.ItemStatus.inProgress))
        }
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "probe_config"), ConsoleWire.ItemStatus.inProgress)

        // 报结果照常；报完之后也不能再改回待批。
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.failed,
            note: "审查发现 1 个阻塞问题，没合并")), files: [])
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "probe_config", status: ConsoleWire.ItemStatus.pending)), files: []))
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "probe_config"), ConsoleWire.ItemStatus.failed)

        // 没人按过的项：改回待批（带 note）照收。
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-2", itemKey: "pr#9", status: ConsoleWire.ItemStatus.pending, note: "CI 重跑过了")), files: [])
        XCTAssertEqual(hub.items.last?.itemStates?["pr#9"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.pending, note: "CI 重跑过了"))
    }

    /// 改回待批只认还在待批的项：「改措辞」之后（还是待批）照收新稿；跳过的、转到新卡片的报错，说明里带着它现在的状态。
    /// 发新卡片要换 plan_id：用旧的 plan_id 会把旧卡片上没动过的项改成过期。
    func testOnlyPendingItemsTakePendingUpdates() async throws {
        let hub = makeHub()
        let card = try postPlan(hub)
        hub.planAction(itemID: card.id, key: "pr#123", action: .edit, editedDraft: "Thanks a lot!")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: ConsoleWire.ItemStatus.pending, draft: "Thanks a lot, merged!")),
                     files: [])
        XCTAssertEqual(hub.items.last?.itemStates?["pr#123"]?.draft, "Thanks a lot, merged!")

        hub.planAction(itemID: card.id, key: "ghsa:GHSA-x", action: .skip)
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "ghsa:GHSA-x", status: ConsoleWire.ItemStatus.pending)), files: [])) { error in
            XCTAssertEqual(error as? ConsoleCardUpdateError,
                           .alreadyDecided("ghsa:GHSA-x", planID: "plan-1", status: ConsoleWire.ItemStatus.skipped))
            XCTAssertTrue(error.localizedDescription.contains("status: skipped"), error.localizedDescription)
        }

        // 新 plan_id、同一个键：旧卡片上这一项转走，别的项不动。
        _ = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-1b", title: "Revised", items: [ConsolePlanItem(key: "pr#123", summary: "merge", draft: "x")])),
                         files: [])
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "pr#123"), ConsoleWire.ItemStatus.superseded)
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "ghsa:GHSA-x"), ConsoleWire.ItemStatus.skipped)
        XCTAssertThrowsError(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-1", itemKey: "pr#123", status: ConsoleWire.ItemStatus.pending)), files: []))
    }

    /// 有争议的项选项按不了，「其他」也一样（卡片上整组选项是灰的）；太长的答复截断。
    func testOwnAnswerIsRefusedOnContestedChoicesAndCapped() async throws {
        let hub = makeHub()
        let contested = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard,
                                                               plan: choicePlan(hideOrKeep, contested: true)), files: []))
        XCTAssertFalse(hub.planAnswer(itemID: contested.id, key: "probe_config", text: "隐藏"))
        let empty = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(empty, [])

        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "plan-5", title: "Decide", items: [choicePlan(hideOrKeep).items[0]])), files: []))
        XCTAssertTrue(hub.planAnswer(itemID: card.id, key: "probe_config",
                                     text: String(repeating: "长", count: ConsoleWire.maxPlanAnswerLength + 50)))
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"]?.answer?.count, ConsoleWire.maxPlanAnswerLength)
    }

    /// 自己写过答复的项状态写「已答复」，不写「已选定」（没有选任何一个选项）；旧记录里没有 `answer` 照样解得开。
    func testAnsweredItemsHaveTheirOwnStatusTitleAndOldStatesStillDecode() throws {
        let answered = ConsoleCopy.itemStatus(ConsoleWire.ItemStatus.approved, contested: false, choice: true, answered: true)
        let chosen = ConsoleCopy.itemStatus(ConsoleWire.ItemStatus.approved, contested: false, choice: true)
        XCTAssertNotEqual(answered.title, chosen.title)
        let done = ConsoleCopy.itemStatus(ConsoleWire.ItemStatus.executed, contested: false, choice: true, answered: true)
        XCTAssertEqual(done.title, ConsoleCopy.itemStatus(ConsoleWire.ItemStatus.executed, contested: false).title)

        let old = try JSONDecoder().decode(ConsoleItemState.self, from: Data(#"{"status":"approved","option":"hide"}"#.utf8))
        XCTAssertEqual(old, ConsoleItemState(status: ConsoleWire.ItemStatus.approved, option: "hide"))
        let new = try JSONDecoder().decode(ConsoleItemState.self,
                                           from: JSONEncoder().encode(ConsoleItemState(status: "approved", answer: "都不要")))
        XCTAssertEqual(new.answer, "都不要")
    }

    // MARK: 权限确认

    // MARK: 压缩上下文

    /// Claude 自己敲不了 /compact（2026-11-29：它只能请维护者去终端敲）。桥接的 `compact` 工具交来一行说明，
    /// 聊天把它交给终端去敲、记一条系统提示；说明里的控制字符（敲进终端就是按键）去掉、换行折成一行。
    func testCompactIsTypedIntoTheTerminalAsOneSafeLine() async throws {
        let hub = makeHub()
        var typed: [String] = []
        hub.typeCompact = { typed.append($0); return true }
        let item = try XCTUnwrap(hub.post(ConsolePost(kind: ConsoleWire.PostKind.compact,
                                                      text: " 保留 state.json\n pending_plan\u{1b}[2J\u{7}  "), files: []))
        XCTAssertEqual(typed, ["保留 state.json pending_plan [2J"])
        XCTAssertEqual(item.role, .system)
        XCTAssertEqual(item.kind, .status)
        XCTAssertTrue(item.text.contains("/compact"))
        let polled = await hub.poll(cursor: 0, waitSeconds: 0)
        XCTAssertEqual(polled.events, [], "这是给终端的，不发回给 Claude")

        XCTAssertNil(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.compact, text: " \n "), files: []), "空的不敲")
        XCTAssertNil(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.compact,
                                              text: String(repeating: "x", count: ConsoleWire.maxCompactInstructions + 1)),
                                  files: []), "太长的不敲")
        XCTAssertEqual(typed.count, 1)
    }

    /// 控制台没在跑（终端不在）：不敲，聊天里照实说没执行。
    func testCompactWithoutATerminalSaysItWasNotRun() throws {
        let hub = makeHub()
        let item = try XCTUnwrap(hub.post(ConsolePost(kind: ConsoleWire.PostKind.compact, text: "keep"), files: []))
        XCTAssertFalse(item.text.contains("已在终端里执行"))
    }

    func testPermissionVerdictIsSentOnce() async throws {
        let hub = makeHub()
        let request = ConsolePermissionRequest(requestID: "abcde", toolName: "Bash", description: "run gh",
                                               inputPreview: "gh pr merge")
        let item = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.permissionRequest,
                                                          permission: request), files: []))
        hub.answerPermission(itemID: item.id, allow: true)
        hub.answerPermission(itemID: item.id, allow: false)
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.requestID), ["abcde"])
        XCTAssertEqual(events.map(\.behavior), ["allow"])
    }

    func testMalformedPermissionRequestsAreIgnored() throws {
        let hub = makeHub()
        let bad = ConsolePermissionRequest(requestID: "ABC", toolName: "Bash", description: "x")
        XCTAssertNil(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.permissionRequest, permission: bad), files: []))
        XCTAssertNil(try hub.post(ConsolePost(kind: "from-the-future"), files: []), "不认识的种类忽略，不报错")
    }

    // MARK: 持久化

    func testHistoryAndQueuedEventsSurviveARestart() async throws {
        let id = UUID()
        let storage = ConsoleChatStorage(directory: directory)
        let hub = ConsoleChatHub(consoleID: id, storage: storage)
        try hub.send(text: "queued", files: [("a.txt", Data("abc".utf8))])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "**hi**"), files: [("b.log", nil, Data("log".utf8))])
        hub.saveNow()

        let reopened = ConsoleChatHub(consoleID: id, storage: storage)
        XCTAssertEqual(reopened.items.map(\.text), ["queued", "**hi**"])
        XCTAssertEqual(reopened.undeliveredCount, 1)
        let attachment = try XCTUnwrap(reopened.items.first?.attachments.first)
        XCTAssertEqual(try Data(contentsOf: reopened.url(for: attachment)), Data("abc".utf8))
        let events = await reopened.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.text), ["queued"])
    }

    func testOversizedAttachmentsAreRefused() {
        let hub = makeHub()
        let big = Data(count: Int(ConsoleWire.maxAttachmentBytes) + 1)
        XCTAssertThrowsError(try hub.send(text: "x", files: [("big.bin", big)])) { error in
            XCTAssertEqual(error as? ConsoleAttachmentError, .tooLarge)
        }
        XCTAssertTrue(hub.items.isEmpty)
    }

    // MARK: 经服务端（含 fd）

    private func service(for hub: ConsoleChatHub) -> ConsoleChatService {
        let service = ConsoleChatService()
        service.hubLookup = { $0 == hub.consoleID ? hub : nil }
        service.nameLookup = { _ in "demo" }
        return service
    }

    private func request(_ action: ControlAction, _ payload: ConsoleWireRequest) -> ControlRequest {
        var request = ControlRequest(action: action)
        request.console = payload
        return request
    }

    private func tempFile(_ contents: Data) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "f-\(UUID().uuidString.prefix(6))")
        try contents.write(to: url)
        return url
    }

    func testPostWithPassedFilesStoresThem() async throws {
        let hub = makeHub()
        let service = service(for: hub)
        let file = try tempFile(Data("report body".utf8))
        let fd = open(file.path, O_RDONLY)
        let post = ConsolePost(kind: ConsoleWire.PostKind.reply, text: "done",
                               files: [ConsoleOutgoingFile(name: "report.txt")])
        let response = await ControlRequestContext.$current.withValue(ControlRequestContext(fileDescriptors: [fd])) {
            await service.handle(request(.consolePost, ConsoleWireRequest(console: hub.consoleID.uuidString, post: post)))
        }
        XCTAssertTrue(response.ok, response.message)
        let attachment = try XCTUnwrap(hub.items.last?.attachments.first)
        XCTAssertEqual(attachment.info.name, "report.txt")
        XCTAssertEqual(try Data(contentsOf: hub.url(for: attachment)), Data("report body".utf8))
    }

    func testFetchWritesTheAttachmentIntoThePassedFD() async throws {
        let hub = makeHub()
        try hub.send(text: "", files: [("shot.png", Data([1, 2, 3]))])
        let id = try XCTUnwrap(hub.items.first?.attachments.first?.info.id)
        let target = try tempFile(Data())
        let fd = open(target.path, O_WRONLY | O_TRUNC)
        let response = await ControlRequestContext.$current.withValue(ControlRequestContext(fileDescriptors: [fd])) {
            await service(for: hub).handle(request(.consoleFetch,
                                                   ConsoleWireRequest(console: hub.consoleID.uuidString, attachment: id)))
        }
        XCTAssertTrue(response.ok, response.message)
        XCTAssertEqual(response.console?.attachment?.name, "shot.png")
        XCTAssertEqual(try Data(contentsOf: target), Data([1, 2, 3]))
    }

    /// 对不上卡片的 `card_update` 经服务端回失败，桥接据此报错给 Claude（不再回「updated」）。
    func testRefusedCardUpdateIsAFailureResponse() async throws {
        let hub = makeHub()
        _ = try postPlan(hub)
        let post = ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "plan-x", itemKey: "pr#123", status: ConsoleWire.ItemStatus.executed))
        let response = await service(for: hub).handle(request(.consolePost,
                                                             ConsoleWireRequest(console: hub.consoleID.uuidString, post: post)))
        XCTAssertFalse(response.ok)
        XCTAssertTrue(response.message.contains("plan-x"), response.message)
    }

    func testUnknownConsoleAndForeignActionsAreRejected() async {
        let hub = makeHub()
        let service = service(for: hub)
        let unknown = await service.handle(request(.consoleHello, ConsoleWireRequest(console: UUID().uuidString)))
        XCTAssertFalse(unknown.ok)
        XCTAssertEqual(unknown.code, ControlErrorCode.invalid_request.rawValue)
        let foreign = await service.handle(ControlRequest(action: .hosts))
        XCTAssertFalse(foreign.ok, "控制台的 socket 不接命令行接口的动作")
        let hello = await service.handle(request(.consoleHello, ConsoleWireRequest(
            console: hub.consoleID.uuidString, hello: ConsoleBridgeHello(version: "1", transport: "uterm"))))
        XCTAssertTrue(hello.ok)
        XCTAssertEqual(hello.console?.name, "demo")
        XCTAssertEqual(hub.bridge?.transport, "uterm")
    }
}
