import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import XCTest
@testable import uTerm

/// 标题栏里的标签条：按住标签拖动不能拖动窗口（同浏览器，拖的是标签），标题栏空白处照旧拖窗口，
/// 标签上的 × 照常关标签。
///
/// 判据是 `NSWindow.performDrag(with:)` 有没有被调：标题栏的拖窗都经 `WindowDragHandle` 调它
///（WindowServer 那一层的拖动区已由 `TitlebarDragRegion` 摘掉）。合成事件直接 `sendEvent`。
@MainActor
final class TerminalTabBarWindowDragTests: XCTestCase {
    nonisolated(unsafe) private static var windowDrags = 0

    @MainActor private final class Rig {
        let window: NSWindow
        let frameView: NSView
        let ids: [UUID]
        var closed: [UUID] = []
        let restore: () -> Void

        init() throws {
            let ids = [UUID(), UUID()]
            self.ids = ids
            let strip = TerminalTabStrip()
            for id in ids { strip.append(id) }
            strip.activeID = ids[0]
            var onClose: (UUID) -> Void = { _ in }
            // 同终端窗口：内容铺到顶，`TitlebarDragRegion` 挂在最外层。
            let root = AppKitHost {
                let bar = TerminalTabBar(windowID: UUID(), strip: strip, descriptor: { _ in UPaneTabDescriptor(title: "zsh tab title") }, onRequestCloseTab: { onClose($0) },
                                         newTab: NewTabButton.make("+"), trailing: NSView(), tabMenu: { _ in nil })
                let content = FillView(.white)
                content.setContentHuggingPriority(.init(1), for: .vertical)
                return UDDialogStack.group([bar, content], spacing: 0)
            }
            .ignoresSafeArea(.container, edges: .top)
            .modifier(TitlebarDragRegion())
            window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = NSHostingView(rootView: root)
            for _ in 0..<20 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
                window.displayIfNeeded()
            }
            frameView = try XCTUnwrap(window.contentView?.superview)
            let sel = #selector(NSWindow.performDrag(with:))
            let original = method_getImplementation(try XCTUnwrap(class_getInstanceMethod(NSWindow.self, sel)))
            let block: @convention(block) (AnyObject, NSEvent) -> Void = { _, _ in
                TerminalTabBarWindowDragTests.windowDrags += 1
                if ProcessInfo.processInfo.environment["PROBE_STACK"] != nil {
                    print("[drag-stack]\n" + Thread.callStackSymbols.prefix(25).joined(separator: "\n"))
                }
            }
            class_replaceMethod(NSWindow.self, sel, imp_implementationWithBlock(block), "v@:@")
            restore = { class_replaceMethod(NSWindow.self, sel, original, "v@:@") }
            onClose = { [weak self] in self?.closed.append($0) }
        }

        func tearDown() {
            restore()
            window.orderOut(nil)
        }

        private func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }

        /// 在离窗口顶 19pt（标签条中线）处按下、挪 2pt（死区以内）、松开。返回窗口被拖了几次。
        func pressAndNudge(x: CGFloat) -> Int {
            TerminalTabBarWindowDragTests.windowDrags = 0
            let p = NSPoint(x: x, y: frameView.bounds.height - 19)
            window.sendEvent(event(.leftMouseDown, p))
            window.sendEvent(event(.leftMouseDragged, NSPoint(x: p.x + 2, y: p.y)))
            window.sendEvent(event(.leftMouseUp, NSPoint(x: p.x + 2, y: p.y)))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            return TerminalTabBarWindowDragTests.windowDrags
        }
    }

    func testPressingATabDoesNotDragTheWindow() throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        // 两个标签大约在 x 80…353（红绿灯让出 76pt）。
        for x in [CGFloat(110), 150, 260, 300] {
            XCTAssertEqual(rig.pressAndNudge(x: x), 0, "x=\(x)")
        }
    }

    func testTheEmptyTitleBarStillDragsTheWindow() throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        XCTAssertEqual(rig.pressAndNudge(x: 600), 1)
    }

    func testTheCloseButtonOnATabStillCloses() throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        // × 在活动标签（第一个）右端；按位置扫一遍，按到它就会收到关闭请求。
        for x in stride(from: CGFloat(170), through: 215, by: 3) where rig.closed.isEmpty {
            _ = rig.pressAndNudge(x: x)
        }
        XCTAssertEqual(rig.closed, [rig.ids[0]])
    }
}
