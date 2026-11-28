import Foundation
import XCTest
@testable import uTerm

/// 真桥接、真沙盒：测试宿主（带沙盒）在 `console.sock` 上起聊天服务，沙盒外的
/// `scripts/tests/console-bridge-live-driver.py` 扮演 Claude Code、拉起真的 `scripts/uterm-console-bridge` 连进来。
/// 核的是单元测试碰不到的那一层：沙盒外的进程连容器里的 socket、fd 跨过沙盒边界、长轮询真能把事件推过去。
///
/// 默认跳过。跑法（两边同时起，顺序无所谓）：
///
///     TEST_RUNNER_UTERM_CONSOLE_LIVE=1 xcodebuild test-without-building … -only-testing:uTermTests/ConsoleLiveBridgeTests
///     python3 scripts/tests/console-bridge-live-driver.py
@MainActor
final class ConsoleLiveBridgeTests: XCTestCase {
    /// 驱动脚本用同一个 id（写死在两边）。
    static let consoleID = UUID(uuidString: "C0A50000-0000-4000-8000-00000000C0A5")!

    func testRoundTripWithARealBridge() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_CONSOLE_LIVE"] == "1",
                          "设 TEST_RUNNER_UTERM_CONSOLE_LIVE=1 并同时跑 scripts/tests/console-bridge-live-driver.py")
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-live-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hub = ConsoleChatHub(consoleID: Self.consoleID, storage: ConsoleChatStorage(directory: directory))
        let service = ConsoleChatService.shared
        service.hubLookup = { $0 == Self.consoleID ? hub : nil }
        service.nameLookup = { _ in "live" }
        service.startIfNeeded()
        defer { service.stop() }
        XCTAssertNil(service.startupError)
        print("console live socket: \(service.socketURL.path)")

        // 1. 桥接连上。
        try await waitUntil(seconds: 120, "桥接没连上（驱动脚本在跑吗？）") { hub.bridge != nil }

        // 2. 用户发一张图；驱动脚本读到图，回一条带文件的消息。
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        try hub.send(text: "look", files: [("shot.png", png)])
        try await waitUntil(seconds: 30, "没收到带附件的回复") {
            hub.items.contains { $0.role == .claude && $0.kind == .message && !$0.attachments.isEmpty }
        }
        let reply = try XCTUnwrap(hub.items.last { $0.role == .claude && $0.kind == .message })
        XCTAssertEqual(reply.text, "got the image")
        XCTAssertEqual(try String(contentsOf: hub.url(for: try XCTUnwrap(reply.attachments.first)), encoding: .utf8),
                       "image bytes: \(png.count)")
        XCTAssertEqual(hub.items.first { $0.role == .user }?.delivered, true)

        // 3. 计划卡片：批准一项，驱动脚本回执行结果。
        try await waitUntil(seconds: 30, "没收到计划卡片") { hub.items.contains { $0.kind == .plan } }
        let card = try XCTUnwrap(hub.items.last { $0.kind == .plan })
        hub.planAction(itemID: card.id, key: "pr#123", action: .approve)
        try await waitUntil(seconds: 30, "计划项没被标成已执行") {
            hub.items.last { $0.kind == .plan }?.itemStates?["pr#123"]?.status == ConsoleWire.ItemStatus.executed
        }

        // 4. 权限确认：驱动脚本经桥接发请求，这边点允许，驱动脚本核到 verdict 后发 notify 收尾。
        try await waitUntil(seconds: 30, "没收到权限确认") { hub.items.contains { $0.kind == .permission } }
        let permission = try XCTUnwrap(hub.items.last { $0.kind == .permission })
        XCTAssertEqual(permission.permission?.requestID, "abcde")
        hub.answerPermission(itemID: permission.id, allow: true)
        try await waitUntil(seconds: 30, "驱动脚本没回收尾的提醒") {
            hub.items.contains { $0.kind == .notify && $0.text == "verdict received: allow" }
        }
    }

    private func waitUntil(seconds: Double, _ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail(message) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
