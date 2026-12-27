import AppKit
import XCTest
@testable import uTerm

/// 占一整扇窗口的 AppKit 页面共用的几条规矩：上屏、关掉各一次，关窗确认不会半路丢掉，命令面板关着时不挡下面的东西。
@MainActor
final class WindowPageTests: XCTestCase {
    private final class Page: WindowPage {
        var log: [String] = []
        override func appeared() { log.append("appeared") }
        override func closed() { log.append("closed") }
    }

    private func window(_ content: NSView) -> NSWindow {
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), contentView: content, key: false, placement: .offScreen)
        addTeardownBlock { @MainActor in window.orderOut(nil) }
        return window
    }

    func testAppearsAndClosesOnce() {
        let page = Page(), content = NSView(), window = window(content)
        XCTAssertEqual(page.log, [])
        content.addSubview(page)
        page.needsLayout = true
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(page.log, ["appeared"])
        window.contentView = NSView()
        XCTAssertEqual(page.log, ["appeared", "closed"])
    }

    /// 窗口只弱引用 delegate：没人留着代理，关窗前的确认就不出来了。
    func testCloseGuardOutlivesTheInstall() {
        let window = window(NSView())
        autoreleasepool { window.contentView?.addSubview(TerminalCloseGuardView { [] }) }
        XCTAssertTrue(window.delegate is WindowCloseProxy)
        autoreleasepool { window.contentView?.subviews.forEach { $0.removeFromSuperview() } }
        XCTAssertTrue(window.delegate is WindowCloseProxy)
    }

    /// 观察里直接抓住页面自己，页面就永远放不掉：每关一扇窗口漏一整份文件列表。
    func testFilePagesAreReleased() async throws {
        weak var sidebar: NSView?
        weak var browser: NSView?
        do {
            let content = NSView(), window = window(content), first = FileSidebarPage(model: FileBrowserModel())
            let second = SFTPBrowserPage(model: FileBrowserModel(), externalOpen: nil, openWorkspace: nil, openTerminal: nil)
            for page in [first, second] as [NSView] { content.fill(with: page) }
            content.layoutSubtreeIfNeeded()
            (sidebar, browser) = (first, second)
            window.contentView = NSView()
        }
        for _ in 0..<50 where sidebar != nil || browser != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(sidebar)
        XCTAssertNil(browser)
    }

    func testCommandKTogglesThePaletteAndOnlyThenTakesTheMouse() async throws {
        let model = CommandPaletteModel(), layer = CommandPaletteLayer(model: model) { [CommandPaletteItem(id: "a", kind: .command, title: "甲", detail: "", hint: "", group: nil) {}] }
        let content = NSView(), window = window(content)
        content.fill(with: layer)
        content.layoutSubtreeIfNeeded()
        func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags) throws -> Bool {
            layer.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                                            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 40)))
        }
        XCTAssertNil(layer.hitTest(NSPoint(x: 300, y: 200)), "关着时鼠标要穿过去")
        XCTAssertFalse(try press("k", [.command, .option]))
        XCTAssertTrue(try press("k", .command))
        XCTAssertTrue(model.isPresented)
        try await Task.sleep(for: .milliseconds(50))
        content.layoutSubtreeIfNeeded()
        XCTAssertNotNil(layer.hitTest(NSPoint(x: 10, y: 10)), "开着时点面板外面要能关掉它")
        XCTAssertTrue(try press("k", .command))
        XCTAssertFalse(model.isPresented)
    }
}
