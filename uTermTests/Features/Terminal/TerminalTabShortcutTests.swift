import AppKit
import Carbon.HIToolbox
import XCTest
@testable import uTerm

@MainActor
final class TerminalTabShortcutTests: XCTestCase {
    func testKeyMapping() {
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: .command), .select(index: 0))
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_8, modifiers: .command), .select(index: 7))
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_9, modifiers: .command), .selectLast)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_RightBracket, modifiers: [.command, .shift]), .next)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_LeftBracket, modifiers: [.command, .shift]), .previous)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_Tab, modifiers: .control), .next)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_Tab, modifiers: [.control, .shift]), .previous)
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_W, modifiers: [.command, .shift]), .closeTab)
        // 大写锁、数字键盘这类无关的标志不影响。
        XCTAssertEqual(TerminalTabShortcut.action(keyCode: kVK_ANSI_2, modifiers: [.command, .capsLock]), .select(index: 1))
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_W, modifiers: .command), "⌘W 归关当前格那一边")
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: [.command, .option]), "⌥⌘1 是别的命令")
        XCTAssertNil(TerminalTabShortcut.action(keyCode: kVK_ANSI_1, modifiers: []), "不带修饰键的数字留给终端")
    }

    func testShortcutsCountTheWholeStripAcrossKinds() throws {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        window.local.addTab()
        window.ssh.openServer(profileID: UUID(), title: "db")
        let order = window.strip.order

        window.perform(.select(index: 1), window: nil)
        XCTAssertEqual(window.strip.activeID, order[1])
        XCTAssertEqual(window.activeKind, .local)
        window.perform(.next, window: nil)
        XCTAssertEqual(window.strip.activeID, order[2])
        window.perform(.next, window: nil)
        XCTAssertEqual(window.strip.activeID, order[0], "最后一个往后是第一个")
        window.perform(.selectLast, window: nil)
        XCTAssertEqual(window.strip.activeID, order[2])
        window.perform(.select(index: 6), window: nil)
        XCTAssertEqual(window.strip.activeID, order[2], "没有第 7 个：不动")
    }
}
