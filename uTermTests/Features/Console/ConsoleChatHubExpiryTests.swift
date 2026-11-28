import Foundation
import Observation
import XCTest
@testable import uTerm

/// 桥接过了时限没再来：`isBridgeConnected` 不光算出来是 false，读它的界面也要收到变化（原来只按时间算，过了 75 秒
/// 没有任何可观察的变化，状态点和「正在等 Claude 连上」的横幅一直停在已连接）。
@MainActor
final class ConsoleChatHubExpiryTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-expiry-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testConnectionExpiresObservably() async throws {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                 bridgeTimeout: 0.2)
        hub.hello(ConsoleBridgeHello(version: "1"))
        XCTAssertTrue(hub.isBridgeConnected)

        let changed = expectation(description: "读 isBridgeConnected 的收到变化")
        withObservationTracking {
            _ = hub.isBridgeConnected
        } onChange: {
            changed.fulfill()
        }
        await fulfillment(of: [changed], timeout: 3)
        XCTAssertFalse(hub.isBridgeConnected, "过了时限算断开")
    }

    /// 时限内又来了：重新计时，不会在第一次的时限到点时翻成断开。
    func testNewContactRestartsTheWindow() async throws {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory),
                                 bridgeTimeout: 0.4)
        hub.hello(ConsoleBridgeHello(version: "1"))
        try await Task.sleep(for: .milliseconds(250))
        _ = await hub.poll(cursor: 0, waitSeconds: 0)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(hub.isBridgeConnected, "第二次来过之后还没到时限")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(hub.isBridgeConnected)
    }
}

/// 附件先看大小再读，有一个不行整条不发、已经存下的删掉。
final class ConsoleAttachmentImportTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-import-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ name: String, bytes: Int) throws -> URL {
        let url = directory.appending(path: name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func storedFiles(_ storage: ConsoleChatStorage) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: storage.filesDirectory.path)) ?? []
    }

    func testStoresFilesWithinTheLimit() async throws {
        let storage = ConsoleChatStorage(directory: directory.appending(path: "chat", directoryHint: .isDirectory))
        let small = try write("a.txt", bytes: 10)
        let stored = try await ConsoleAttachmentImport.store([small], in: storage, limit: 100)
        XCTAssertEqual(stored.map(\.info.name), ["a.txt"])
        XCTAssertEqual(storedFiles(storage).count, 1)
    }

    /// 第二个太大：整趟失败、报出是哪个文件，第一个已经存下的删掉，不留孤儿文件。
    func testTooLargeFileFailsAndRollsBack() async throws {
        let storage = ConsoleChatStorage(directory: directory.appending(path: "chat", directoryHint: .isDirectory))
        let small = try write("a.txt", bytes: 10)
        let big = try write("big.bin", bytes: 500)
        do {
            _ = try await ConsoleAttachmentImport.store([small, big], in: storage, limit: 100)
            XCTFail("应该失败")
        } catch let failure as ConsoleAttachmentImport.Failure {
            XCTAssertEqual(failure, ConsoleAttachmentImport.Failure(name: "big.bin", reason: .tooLarge))
        }
        XCTAssertEqual(storedFiles(storage), [], "先存下的那个删掉了")
    }

    func testMissingFileIsUnreadable() async throws {
        let storage = ConsoleChatStorage(directory: directory.appending(path: "chat", directoryHint: .isDirectory))
        let missing = directory.appending(path: "gone.png")
        do {
            _ = try await ConsoleAttachmentImport.store([missing], in: storage, limit: 100)
            XCTFail("应该失败")
        } catch let failure as ConsoleAttachmentImport.Failure {
            XCTAssertEqual(failure.reason, .unreadable)
        }
    }

    /// 经聊天发：失败时记录里不多出消息。
    @MainActor
    func testHubSendDoesNotAppendOnFailure() async throws {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
        let missing = directory.appending(path: "gone.png")
        do {
            try await hub.send(text: "看图", fileURLs: [missing])
            XCTFail("应该失败")
        } catch {}
        XCTAssertTrue(hub.items.isEmpty)
        let ok = try write("ok.txt", bytes: 3)
        try await hub.send(text: "看图", fileURLs: [ok])
        XCTAssertEqual(hub.items.last?.attachments.map(\.info.name), ["ok.txt"])
    }
}
