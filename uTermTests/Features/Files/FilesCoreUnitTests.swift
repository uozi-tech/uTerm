import UDesignKit
import XCTest
@testable import uTerm

/// 两端共用的条目展示文案（`RemoteEntry+Display`）。
@MainActor
final class RemoteEntryDisplayTests: XCTestCase {
    private func entry(_ name: String, _ mode: UInt32?, size: UInt64?) -> RemoteEntry {
        RemoteEntry(name: name, posixPermissions: mode, size: size, modifiedAt: nil)
    }

    func testKindFollowsNameAndType() {
        XCTAssertEqual(entry("src", 0o040755, size: 4096).kind, .folder)
        XCTAssertEqual(entry("link", 0o120777, size: 7).kind, .symlink)
        XCTAssertEqual(entry("a.py", 0o100644, size: 1).kind.label, "Python 脚本")
    }

    func testSizeTextUsesPlaceholderForDirectoryAndMissingSize() {
        XCTAssertEqual(entry("d", 0o040755, size: 4096).sizeText, UFormat.placeholder)
        XCTAssertEqual(entry("f", 0o100644, size: nil).sizeText, UFormat.placeholder)
        XCTAssertEqual(entry("f", 0o100644, size: 2048).sizeText, UFormat.bytes(2048))
    }

    func testSizeOrKindText() {
        XCTAssertEqual(entry("d", 0o040755, size: 4096).sizeOrKindText, "文件夹")
        XCTAssertEqual(entry("f", 0o100644, size: nil).sizeOrKindText, UFormat.placeholder)
        XCTAssertEqual(entry("f", 0o100644, size: 10).sizeOrKindText, UFormat.bytes(10))
    }

    func testPermissionTexts() {
        let setuid = entry("sudo", 0o104755, size: 1)
        XCTAssertEqual(setuid.octalText, "4755")
        XCTAssertEqual(setuid.symbolicText, "-rwxr-xr-x")
        let unknown = entry("x", nil, size: nil)
        XCTAssertEqual(unknown.octalText, "—")
        XCTAssertEqual(unknown.symbolicText, "----------")
    }

    func testFullPath() {
        XCTAssertEqual(entry("a", 0o100644, size: 1).fullPath(in: "/"), "/a")
        XCTAssertEqual(entry("a", 0o100644, size: 1).fullPath(in: "/srv"), "/srv/a")
    }
}

final class RemoteEntryTests: XCTestCase {
    func testFileEntry() {
        let e = RemoteEntry(name: "readme.txt", posixPermissions: 0o100644,
                            size: 1234, modifiedAt: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(e.name, "readme.txt")
        XCTAssertFalse(e.isDirectory)
        XCTAssertEqual(e.size, 1234)
        XCTAssertEqual(e.modifiedAt, Date(timeIntervalSince1970: 1000))
    }

    func testDirectoryEntry() {
        let e = RemoteEntry(name: "etc", posixPermissions: 0o040755,
                            size: nil, modifiedAt: nil)
        XCTAssertTrue(e.isDirectory)
        XCTAssertNil(e.size)
        XCTAssertNil(e.modifiedAt)
    }

    func testMissingPermissionsIsNotDirectory() {
        let e = RemoteEntry(name: "x", posixPermissions: nil, size: 0, modifiedAt: nil)
        XCTAssertFalse(e.isDirectory)
    }

    func testEquatable() {
        let a = RemoteEntry(name: "a", posixPermissions: 0o040755, size: nil, modifiedAt: nil)
        let b = RemoteEntry(name: "a", posixPermissions: 0o040755, size: nil, modifiedAt: nil)
        XCTAssertEqual(a, b)
    }
}

final class SFTPWriteStatTests: XCTestCase {

    // MARK: - write → read round-trip

    func test_mockWriteThenRead_roundtrips() async throws {
        let mock = MockSFTP()
        let payload = Data("hello".utf8)
        try await mock.write("/x", data: payload)
        let result = try await mock.read("/x")
        XCTAssertEqual(result, payload)
    }

    // MARK: - stat 返回正确的 size 和 mtime

    func test_mockStat_returnsSizeAndMtime() async throws {
        let mock = MockSFTP()
        let payload = Data("12345".utf8)
        try await mock.write("/y", data: payload)
        let stat = try await mock.stat("/y")
        XCTAssertEqual(stat.size, 5)
        XCTAssertLessThanOrEqual(abs(stat.mtime.timeIntervalSinceNow), 1)
    }

    // MARK: - stat 文件不存在抛错

    func test_mockStat_missingFileThrows() async {
        let mock = MockSFTP()
        do {
            _ = try await mock.stat("/nope")
            XCTFail("应抛错")
        } catch {
            // 任何错误都算 pass
        }
    }
}

final class TransferProgressEmitterTests: XCTestCase {
    func testLargeTransfersEmitFirstChunkBeforePercentChanges() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var emitter = TransferProgressEmitter(
            totalBytes: Int64(4) * 1024 * 1024 * 1024,
            minimumInterval: 0.25)

        XCTAssertTrue(emitter.shouldEmit(bytesDone: 0, at: start))
        XCTAssertTrue(emitter.shouldEmit(bytesDone: 32 * 1024,
                                         at: start.addingTimeInterval(0.01)))
        XCTAssertFalse(emitter.shouldEmit(bytesDone: 64 * 1024,
                                          at: start.addingTimeInterval(0.10)))
        XCTAssertTrue(emitter.shouldEmit(bytesDone: 96 * 1024,
                                         at: start.addingTimeInterval(0.27)))
    }

    func testCompletionAlwaysEmitsWhenTotalKnown() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let total = Int64(8 * 1024 * 1024)
        var emitter = TransferProgressEmitter(totalBytes: total, minimumInterval: 0.25)

        XCTAssertTrue(emitter.shouldEmit(bytesDone: 0, at: start))
        XCTAssertTrue(emitter.shouldEmit(bytesDone: 32 * 1024,
                                         at: start.addingTimeInterval(0.01)))
        XCTAssertTrue(emitter.shouldEmit(bytesDone: total,
                                         at: start.addingTimeInterval(0.02)))
    }
}
