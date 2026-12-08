import Darwin
import Foundation
import XCTest
@testable import uTerm

final class AtomicDownloadDestinationTests: XCTestCase {
    /// 真实沙盒回归：`NSSavePanel` 选在容器外（如真实 `~/Downloads/…`）时，父目录没有写权限；
    /// 暂存目录必须落在沙盒可写的替换目录里，不能落到目标同级目录。
    func testStagesOutsideUnauthorizedDestinationDirectoryInSandbox() throws {
        let realHome: String
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            realHome = String(cString: dir)
        } else {
            realHome = NSHomeDirectory()
        }
        let downloadsDir = URL(fileURLWithPath: realHome, isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
        let target = downloadsDir.appendingPathComponent("uterm-sandbox-probe-\(UUID().uuidString).bin")

        let destination = try AtomicDownloadDestination(for: target)
        defer { destination.cleanup() }

        XCTAssertNotEqual(
            destination.stagingDirectory.standardizedFileURL,
            downloadsDir.standardizedFileURL,
            "暂存目录不能落在未获授权的目标父目录里"
        )

        let handle = try destination.openTemporaryFileHandle()
        let payload = Data("sandbox-safe staging".utf8)
        try handle.write(contentsOf: payload)
        try handle.synchronize()
        try handle.close()

        XCTAssertEqual(try Data(contentsOf: destination.temporaryURL), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))

        destination.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.stagingDirectory.path))
    }

    func testCommitCreatesNewDestinationAndCleansUpStagingDirectory() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("archive.tar.gz")
        let payload = Data((0..<(300 * 1024)).map { UInt8($0 & 0xFF) })

        let destination = try AtomicDownloadDestination(for: target)
        let stagingDir = destination.stagingDirectory
        do {
            defer { destination.cleanup() }
            let handle = try destination.openTemporaryFileHandle()
            try handle.write(contentsOf: payload)
            try handle.synchronize()
            try handle.close()

            // 提交前目标父目录里不能出现任何 `.part` 兄弟文件。
            let beforeCommit = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertTrue(beforeCommit.isEmpty, "提交前不应在目标目录创建任何兄弟临时文件：\(beforeCommit)")

            try destination.commit()
        }

        XCTAssertEqual(try Data(contentsOf: target), payload)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["archive.tar.gz"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testCommitReplacesExistingDestinationAtomically() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("config.json")
        try Data("old-content".utf8).write(to: target)

        let updated = Data("new-downloaded-content".utf8)
        let destination = try AtomicDownloadDestination(for: target)
        let stagingDir = destination.stagingDirectory
        do {
            defer { destination.cleanup() }
            let handle = try destination.openTemporaryFileHandle()
            try handle.write(contentsOf: updated)
            try handle.synchronize()
            try handle.close()
            try destination.commit()
        }

        XCTAssertEqual(try Data(contentsOf: target), updated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testCleanupWithoutCommitPreservesExistingDestination() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("important.db")
        let original = Data("intact-before-failure".utf8)
        try original.write(to: target)

        let destination = try AtomicDownloadDestination(for: target)
        let stagingDir = destination.stagingDirectory
        let handle = try destination.openTemporaryFileHandle()
        try handle.write(contentsOf: Data("half-written".utf8))
        try handle.close()
        destination.cleanup()

        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    /// 跨卷或目标父目录禁止新建交换项时，已存在的可写目标文件仍能通过流式覆写回退完成落盘。
    func testCommitFallsBackToInPlaceOverwriteWhenParentDirectoryForbidsReplacementSwap() throws {
        guard getuid() != 0 else { return }
        let root = try makeTempDirectory()
        defer {
            _ = Darwin.chmod(root.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }
        let target = root.appendingPathComponent("existing.bin")
        try Data("before".utf8).write(to: target)
        XCTAssertEqual(Darwin.chmod(target.path, 0o600), 0)
        // 锁死父目录写权限：模拟「只有目标文件本身可写、父目录不可新建/重命名项」的跨卷沙盒目标。
        XCTAssertEqual(Darwin.chmod(root.path, 0o500), 0)

        let fallbackRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: fallbackRoot) }
        let payload = Data(repeating: 0x5A, count: 600 * 1024 + 37)

        let destination = try AtomicDownloadDestination(for: target) { _ in
            let dir = fallbackRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        do {
            defer { destination.cleanup() }
            let handle = try destination.openTemporaryFileHandle()
            try handle.write(contentsOf: payload)
            try handle.synchronize()
            try handle.close()
            try destination.commit()
        }

        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AtomicDownloadDestinationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
