import AppKit
import XCTest
@testable import uTerm

/// 查找栏的 ↩：输入法还在组字时不能当成「往上找」接走（2026-12-18 用户报：拼音候选出来后按 ↩ 没反应）。
@MainActor
final class TerminalFindBarTests: XCTestCase {
    func testMarkedTextCountsAsComposing() {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        XCTAssertFalse(TerminalFindBar.isComposing(editor))

        editor.setMarkedText("sun li fe", selectedRange: NSRange(location: 9, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(TerminalFindBar.isComposing(editor), "组字中的 ↩ 要留给输入法")

        editor.insertText("孙俪分", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(TerminalFindBar.isComposing(editor), "上屏之后 ↩ 才是「往上找」")
    }

    func testNonTextRespondersAreNotComposing() {
        XCTAssertFalse(TerminalFindBar.isComposing(nil))
        XCTAssertFalse(TerminalFindBar.isComposing(NSView()))
    }
}
