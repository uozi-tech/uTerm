import AppKit
import CodeEditTextView
import SwiftUI
import XCTest
@testable import uTerm

/// 只给颜色变了的文字换色（`EditorHighlightWindow.changes`）。
final class EditorHighlightChangesTests: XCTestCase {
    private let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    private let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    private let base = NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)

    private func text(_ length: Int) -> NSMutableAttributedString {
        NSMutableAttributedString(string: String(repeating: "x", count: length), attributes: [.foregroundColor: base])
    }

    private func apply(_ runs: [(NSRange, NSColor)], to text: NSMutableAttributedString, target: NSRange) -> [(NSRange, NSColor)] {
        let changes = EditorHighlightWindow.changes(in: text, target: target, runs: runs, base: base)
        for (range, color) in changes { text.addAttribute(.foregroundColor, value: color, range: range) }
        return changes
    }

    func testWritesOnlyWhatDiffers() {
        let text = text(20)
        let all = NSRange(location: 0, length: 20)
        let runs = [(NSRange(location: 2, length: 3), red), (NSRange(location: 10, length: 4), blue)]
        XCTAssertEqual(apply(runs, to: text, target: all).map(\.0), runs.map(\.0))
        XCTAssertTrue(apply(runs, to: text, target: all).isEmpty, "已经对的不再写")
        // 前面插了两个字：后面的颜色跟着文字挪了，本来就是对的，只有新字要管（插进来带着正文色）。
        text.insert(NSAttributedString(string: "yy", attributes: [.foregroundColor: base]), at: 0)
        let shifted = runs.map { (NSRange(location: $0.0.location + 2, length: $0.0.length), $0.1) }
        XCTAssertTrue(apply(shifted, to: text, target: NSRange(location: 0, length: 22)).isEmpty)
        // 一段不再上色：还原成正文色。
        let changes = apply([shifted[1]], to: text, target: NSRange(location: 0, length: 22))
        XCTAssertEqual(changes.map(\.0), [NSRange(location: 4, length: 3)])
        XCTAssertTrue(changes[0].1 === base)
    }

    func testStaysInsideTheTargetAndTheText() {
        let text = text(20)
        let runs = [(NSRange(location: 0, length: 8), red), (NSRange(location: 15, length: 30), blue)]
        XCTAssertEqual(apply(runs, to: text, target: NSRange(location: 5, length: 12)).map(\.0),
                       [NSRange(location: 5, length: 3), NSRange(location: 15, length: 2)])
        XCTAssertEqual(EditorHighlightWindow.changes(in: text, target: NSRange(location: 12, length: 50), runs: runs, base: base).map(\.0),
                       [NSRange(location: 17, length: 3)], "段比文本长（文本刚改短）时只到文本末尾")
        XCTAssertTrue(EditorHighlightWindow.changes(in: text, target: NSRange(location: 20, length: 5), runs: runs, base: base).isEmpty)
    }
}

@MainActor
final class EditorIncrementalHighlightTests: XCTestCase {
    /// 防抖期间连着改了几处：每一处都要告诉语法树，不然后面的位置全错开。和从头解析的结果比。
    func testEditsDroppedByTheDebounceStillReachTheTree() async {
        var text = "package main\n\nfunc a() int { return 1 }\n\nvar s = \"x\"\n\nfunc b() int { return 2 }\n"
        let highlighter = TreeSitterHighlighter(languageID: "go", debounceMs: 30)
        let first = expectation(description: "initial")
        highlighter.initialHighlight(text: text) { _ in first.fulfill() }
        await fulfillment(of: [first], timeout: 10)

        var pairs: [(NSRange, NSColor)] = []
        let done = expectation(description: "edited")
        let edits: [(find: String, insert: String)] = [("func a", "// 说明 one\n"), ("var s", "const n = 42\n"), ("func b", "type T struct{}\n")]
        for (index, edit) in edits.enumerated() {
            let at = (text as NSString).range(of: edit.find).location
            text = (text as NSString).replacingCharacters(in: NSRange(location: at, length: 0), with: edit.insert)
            highlighter.didEdit(range: NSRange(location: at, length: 0), replacement: edit.insert, fullText: text) {
                pairs = $0
                XCTAssertEqual(index, edits.count - 1, "被后面的编辑顶掉的不该上色")
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 10)

        var expected: [(NSRange, NSColor)] = []
        let fresh = TreeSitterHighlighter(languageID: "go", debounceMs: 0)
        let whole = expectation(description: "fresh")
        fresh.initialHighlight(text: text) { expected = $0; whole.fulfill() }
        await fulfillment(of: [whole], timeout: 10)
        XCTAssertEqual(pairs.map(\.0), expected.map(\.0))
        XCTAssertEqual(pairs.map(\.1), expected.map(\.1))
        XCTAssertFalse(pairs.isEmpty)
    }

    /// 打开一份长文件只给看得见的那几行排版、建视图（曾经给全文每一行都建一个，1.5 MB 打开要三十多秒）。
    func testOpeningALongFileOnlyLaysOutWhatIsVisible() throws {
        let buffer = FileBuffer(remotePath: "/tmp/long.txt", kind: .plainText)
        buffer.text = (0..<20_000).map { "line \($0)" }.joined(separator: "\n")
        let host = NSHostingView(rootView: CodeEditorView(buffer: buffer))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .offScreen)
        defer { window.contentView = NSView(); window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(host.firstScrollView())
        let textView = try XCTUnwrap(scroll.documentView as? TextView)
        XCTAssertEqual(scroll.frame.size, host.frame.size, "编辑器占满给它的地方")
        XCTAssertGreaterThan(textView.frame.height, 200_000, "整篇的高度照旧")
        XCTAssertLessThan(textView.subviews.count, 300, "只该有视口附近那几十行的视图")
        XCTAssertTrue(textView.subviews.contains { $0 is LineFragmentView && !$0.isHidden }, "看得见的行要画出来")
        // 滚到最后：那里的行照样排得出来。
        scroll.contentView.scroll(to: NSPoint(x: 0, y: textView.frame.height - 600))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.layoutSubtreeIfNeeded()
        let bottom = textView.frame.height - 100
        XCTAssertTrue(textView.subviews.contains { $0 is LineFragmentView && !$0.isHidden && $0.frame.minY > bottom - 400 })
        XCTAssertLessThan(textView.subviews.count, 600)
    }
}
