import Foundation
import XCTest
@testable import uTerm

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
