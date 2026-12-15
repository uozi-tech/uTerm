import Foundation
import XCTest
@testable import uTerm

/// 排着的消息（Claude 正忙，回执 `queued`）上的「插进这一轮」与「打断」（2026-12-15 用户要的）。
/// 插进这一轮：App 请桥接把这条拿出来（`message_steer`），桥接回 `steer` 后 App 敲进控制台的终端；桥接说终端里停在等回答的
/// 提示上（`blocked`）就照旧排着。打断：终端里按一下 Esc，排着的照常由桥接交。
@MainActor
final class ConsoleQueuedMessageTests: XCTestCase {
    private var directory: URL!
    private var typed: [String] = []
    private var escapes = 0

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-queued-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        typed = []
        escapes = 0
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeHub(bridge: String = "6", terminal: Bool = true) -> ConsoleChatHub {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        hub.hello(ConsoleBridgeHello(version: bridge, transport: "uterm"))
        hub.typeSteer = { [weak self] text in
            guard terminal else { return false }
            self?.typed.append(text)
            return true
        }
        hub.interruptTurn = { [weak self] in
            guard terminal else { return false }
            self?.escapes += 1
            return true
        }
        return hub
    }

    /// 发一条、桥接取走、回 `queued`。返回这条和取走之后的游标。
    private func queuedMessage(_ hub: ConsoleChatHub, text: String,
                               files: [(name: String, data: Data)] = []) async throws -> (ConsoleChatItem, Int64) {
        try hub.send(text: text, files: files)
        let item = try XCTUnwrap(hub.items.last)
        let taken = await hub.poll(cursor: 0, waitSeconds: 0)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt,
                                 receipt: ConsoleReceipt(messageIDs: [item.id], state: ConsoleWire.Receipt.queued)), files: [])
        return (try XCTUnwrap(hub.items.first { $0.id == item.id }), taken.cursor)
    }

    private func steerPost(_ id: String, _ status: String) -> ConsolePost {
        ConsolePost(kind: ConsoleWire.PostKind.steer, replyTo: id, status: status)
    }

    func testSteerAsksTheBridgeThenTypesIntoTheTerminal() async throws {
        let hub = makeHub()
        let (item, cursor) = try await queuedMessage(hub, text: "#2226\n顺便看一下")
        XCTAssertTrue(item.isQueued)
        XCTAssertTrue(hub.canSteer(item))

        try hub.steer(messageID: item.id)
        let asked = await hub.poll(cursor: cursor, waitSeconds: 0)
        XCTAssertEqual(asked.events.map(\.kind), [ConsoleWire.EventKind.messageSteer])
        XCTAssertEqual(asked.events.first?.messageID, item.id)
        XCTAssertFalse(hub.canSteer(item), "等桥接回话时不再要一次")
        XCTAssertTrue(typed.isEmpty, "桥接回话之前不敲：只有它知道 Claude 这时在干什么")

        try hub.post(steerPost(item.id, ConsoleWire.Steer.steer), files: [])
        XCTAssertEqual(typed, [ConsoleWire.steerText(messageID: item.id, text: "#2226\n顺便看一下")])
        let after = try XCTUnwrap(hub.items.first { $0.id == item.id })
        XCTAssertEqual(after.receipt, ConsoleWire.Receipt.read)
        XCTAssertEqual(after.steered, true)
        XCTAssertFalse(after.isQueued)
        XCTAssertEqual(ConsoleCopy.delivery(delivered: after.delivered, receipt: after.receipt, steered: after.steered)?.symbol,
                       "arrow.turn.down.right")
        XCTAssertTrue(hub.pendingSteers.isEmpty)
    }

    /// 终端里停在等回答的提示上：敲字会落进确认框，桥接回 `blocked`，这条照旧排着，说一声为什么。
    func testBlockedSteerLeavesTheMessageQueuedAndSaysWhy() async throws {
        let hub = makeHub()
        let (item, _) = try await queuedMessage(hub, text: "等一下")
        try hub.steer(messageID: item.id)
        try hub.post(steerPost(item.id, ConsoleWire.Steer.blocked), files: [])
        XCTAssertTrue(typed.isEmpty)
        XCTAssertEqual(hub.items.first { $0.id == item.id }?.receipt, ConsoleWire.Receipt.queued)
        XCTAssertEqual(hub.items.last?.role, .system, "聊天里说一声")
        XCTAssertTrue(hub.canSteer(item), "可以再试")
    }

    /// 没要过的 `steer` 不敲（桥接不该这么回，回了也不照办）；照常交了的（已读）不再等它回话。
    func testSteerPostsThatWereNotAskedForAreIgnored() async throws {
        let hub = makeHub()
        let (item, _) = try await queuedMessage(hub, text: "x")
        try hub.post(steerPost(item.id, ConsoleWire.Steer.steer), files: [])
        try hub.post(steerPost("someone-else", ConsoleWire.Steer.steer), files: [])
        XCTAssertTrue(typed.isEmpty)

        try hub.steer(messageID: item.id)
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.receipt,
                                 receipt: ConsoleReceipt(messageIDs: [item.id], state: ConsoleWire.Receipt.read)), files: [])
        XCTAssertTrue(hub.pendingSteers.isEmpty, "Claude 正好空下来、桥接照常交了")
        try hub.post(steerPost(item.id, ConsoleWire.Steer.steer), files: [])
        XCTAssertTrue(typed.isEmpty, "交过了就不再敲一遍")
    }

    func testSteerNeedsANewBridgeAQueuedMessageAndNoAttachments() async throws {
        let old = makeHub(bridge: "5")
        let (item, _) = try await queuedMessage(old, text: "x")
        XCTAssertFalse(old.canSteer(item))
        XCTAssertThrowsError(try old.steer(messageID: item.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .bridgeTooOld)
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

    func testInterruptPressesEscOnceAndNotes() async throws {
        let hub = makeHub(bridge: "2")
        let (item, _) = try await queuedMessage(hub, text: "停一下，先看这个")
        try hub.interrupt(messageID: item.id)
        XCTAssertEqual(escapes, 1, "只按一下：连按两下是 Claude Code 的回退菜单")
        XCTAssertEqual(hub.items.last?.role, .system)
        XCTAssertEqual(hub.items.first { $0.id == item.id }?.receipt, ConsoleWire.Receipt.queued,
                       "打断不改这一条：桥接看 Claude 空下来照常交")

        try hub.send(text: "没排上", files: [])
        XCTAssertThrowsError(try hub.interrupt(messageID: try XCTUnwrap(hub.items.last).id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notQueued)
        }
        XCTAssertEqual(escapes, 1)

        try? FileManager.default.removeItem(at: directory)
        let stopped = makeHub(terminal: false)
        let (other, _) = try await queuedMessage(stopped, text: "y")
        XCTAssertThrowsError(try stopped.interrupt(messageID: other.id)) {
            XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notRunning)
        }
    }

    /// 敲进终端的字按粘贴送：ESC 会提前结束粘贴、或被当成按键，去掉；回车统一成换行；头一行标出是聊天里哪一条。
    func testSteerTextIsSafeToPaste() {
        let text = ConsoleWire.steerText(messageID: "ab-12\u{1b}[201~", text: "a\r\nb\rc\u{1b}[201~\u{7}\td")
        XCTAssertEqual(text, "[uterm-chat message_id=ab-12201] a\nb\nc[201~\td")
        XCTAssertFalse(text.contains("\u{1b}"))
    }
}
