import XCTest
@testable import uTerm

/// 排着的消息上的两个按钮：「插进这一轮」「打断」。真的交给会话那一段见 `BotDriverTests`。
@MainActor
final class ConsoleQueuedMessageTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "console-queued-\(UUID().uuidString.prefix(6))")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    /// 正忙，排着一条。
    private func queued(_ text: String = "顺便看 #12") throws -> (ConsoleChatHub, ConsoleChatItem) {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        try hub.send(text: text, files: [])
        hub.markQueued()
        return (hub, try XCTUnwrap(hub.items.first))
    }

    func testSteeringHandsTheMessageOver() async throws {
        let (hub, item) = try queued()
        XCTAssertEqual(item.steerable, true)
        var steered: [String?] = []
        hub.steerTurn = { steered.append($0.text) }
        try hub.steer(messageID: item.id)
        XCTAssertFalse(hub.canRevise(item), "正在交：改不了")
        XCTAssertThrowsError(try hub.steer(messageID: item.id), "连点两下只交一次")
        await waitFor("交过去") { hub.items.first?.steered == true }
        XCTAssertEqual(steered, ["顺便看 #12"])
        XCTAssertEqual(hub.items.first?.receipt, ConsoleWire.Receipt.read)
        XCTAssertTrue(hub.pendingEvents.isEmpty, "不会再当成新的一轮交一遍")
    }

    /// 这一轮正好结束了：照旧排着，说一声。
    func testAFailedSteerKeepsTheMessage() async throws {
        let (hub, item) = try queued()
        hub.steerTurn = { _ in throw ConsoleQueuedMessageError.notRunning }
        try hub.steer(messageID: item.id)
        await waitFor("说一声") { hub.items.last?.kind == .status }
        XCTAssertEqual(hub.items.first?.receipt, ConsoleWire.Receipt.queued)
        XCTAssertNil(hub.items.first?.steered)
        XCTAssertEqual(hub.pendingEvents.count, 1)
        XCTAssertTrue(hub.canRevise(hub.items[0]))
    }

    /// 有没答的确认：插进去的话要等它答完才看得到，不让按；打断可以。
    func testAnUnansweredPermissionHoldsSteering() throws {
        let (hub, item) = try queued()
        hub.postPermission(ConsolePermissionRequest(requestID: "a1", toolName: "Bash", description: "x"))
        XCTAssertEqual(hub.items.first?.steerable, false)
        XCTAssertEqual(hub.items.first?.interruptible, true)
        XCTAssertThrowsError(try hub.steer(messageID: item.id)) { XCTAssertEqual($0 as? ConsoleQueuedMessageError, .awaitingAnswer) }
        hub.answerPermission(itemID: try XCTUnwrap(hub.items.last).id, allow: true)
        XCTAssertEqual(hub.items.first?.steerable, true)
    }

    func testInterruptNeedsARunningTurn() throws {
        let (hub, item) = try queued()
        var isRunning = false
        hub.interruptTurn = { isRunning }
        XCTAssertThrowsError(try hub.interrupt(messageID: item.id)) { XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notRunning) }
        isRunning = true
        try hub.interrupt(messageID: item.id)
        XCTAssertEqual(hub.items.last?.text, ConsoleCopy.interrupted(agent: "Claude"))
        hub.complete(hub.pendingEvents)
        XCTAssertThrowsError(try hub.interrupt(messageID: item.id)) { XCTAssertEqual($0 as? ConsoleQueuedMessageError, .notQueued) }
    }

    /// 旧版控制台写的两种状态照样有说法：连着旧版 Mac 的设备、迁来的记录都会遇到。
    func testDeliveryTextForOlderRecords() {
        XCTAssertEqual(ConsoleCopy.delivery(delivered: true, receipt: nil, leftInTerminal: true)?.tone, .warning)
        XCTAssertEqual(ConsoleCopy.delivery(delivered: true, receipt: nil, dropped: true)?.tone, .warning)
        XCTAssertEqual(ConsoleCopy.delivery(delivered: true, receipt: ConsoleWire.Receipt.queued, agent: "Codex")?.text.contains("Codex"), true)
    }
}
