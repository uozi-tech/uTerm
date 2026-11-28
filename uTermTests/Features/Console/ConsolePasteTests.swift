import AppKit
import XCTest
@testable import uTerm

/// 控制台输入框里 ⌘V 能粘文件、截图（2026-11-28 用户报：输入框里没法粘贴文件）。剪贴板用一次性的，不碰系统剪贴板。
@MainActor
final class ConsolePasteTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var directory: URL!

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("console-paste-\(UUID().uuidString)"))
        directory = FileManager.default.temporaryDirectory.appending(path: "console-paste-test-\(UUID().uuidString.prefix(6))")
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }

    func testFilesCopiedInFinderBecomeAttachments() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "report.txt")
        try Data("x".utf8).write(to: file)
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        // Finder 拷贝文件时还会放一份文件名文字：有文件就按文件算。
        pasteboard.addTypes([.string], owner: nil)
        pasteboard.setString("report.txt", forType: .string)
        XCTAssertEqual(ConsolePasteboard.attachments(from: pasteboard, directory: directory)?.map(\.lastPathComponent),
                       ["report.txt"])
    }

    func testImageDataBecomesAPNGAttachment() throws {
        let image = NSImage(size: NSSize(width: 20, height: 10), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill(); return true
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        let urls = try XCTUnwrap(ConsolePasteboard.attachments(from: pasteboard, directory: directory))
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(urls[0].pathExtension, "png")
        XCTAssertNotNil(NSImage(contentsOf: urls[0]), "存下来的是一张能读的图")
    }

    func testPlainTextIsLeftToTheTextField() {
        pasteboard.clearContents()
        pasteboard.setString("批准 2155", forType: .string)
        XCTAssertNil(ConsolePasteboard.attachments(from: pasteboard, directory: directory))
    }
}
