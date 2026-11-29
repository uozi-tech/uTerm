import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 输入框里待发的附件摆在文字上面一排，文字照旧从卡片左边开始（2026-11-29 用户报：附件和文字挤在同一行，
/// 文字被推到卡片右半边）。量的是输入框（AppKit 的文字框）在有、无附件时的位置：有附件时左边不动、整个往下挪一排。
@MainActor
final class ConsoleComposerAttachmentTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "console-composer-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 输入框在窗口里的位置（窗口坐标，原点在左下）。
    private func inputFrame(pending: [URL]) async throws -> NSRect {
        let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory.appending(path: "chat")))
        let rect = NSRect(x: 0, y: 0, width: 760, height: 520)
        let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {},
                                                           catalogPendingFiles: pending))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(500))
        window.contentView?.layoutSubtreeIfNeeded()
        let editable = host.allDescendants.filter { view in
            (view as? NSTextField)?.isEditable == true || (view as? NSTextView)?.isEditable == true
        }
        let field = try XCTUnwrap(editable.first, "没找到输入框：\(host.allDescendants.map { type(of: $0) })")
        return field.convert(field.bounds, to: nil)
    }

    func testAttachmentsSitAboveTheTextNotBesideIt() async throws {
        let image = directory.appending(path: "error.png")
        try ConsoleCatalogFixture.samplePNG.write(to: image)
        let notes = directory.appending(path: "notes.md")
        try Data("# notes\n".utf8).write(to: notes)

        let bare = try await inputFrame(pending: [])
        let withFiles = try await inputFrame(pending: [image, notes])
        print("[composer] bare=\(bare) withFiles=\(withFiles)")
        XCTAssertEqual(withFiles.minX, bare.minX, accuracy: 1, "有附件时输入框的左边不该被推到右边")
        XCTAssertEqual(withFiles.width, bare.width, accuracy: 1, "有附件时输入框还是占满一行")
        // 卡片贴着窗口底往上长：缩略图那一排加在文字上面，文字框自己的高度和到底边的距离都不变。
        XCTAssertEqual(withFiles.minY, bare.minY, accuracy: 1, "输入框到底边（工具栏）的距离不变")
        XCTAssertEqual(withFiles.height, bare.height, accuracy: 1, "输入框自己的高度不变")
    }
}

private extension NSView {
    var allDescendants: [NSView] {
        subviews.flatMap { [$0] + $0.allDescendants }
    }
}
