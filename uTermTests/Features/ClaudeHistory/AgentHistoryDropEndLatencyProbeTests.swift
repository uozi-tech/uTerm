import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 松手后拖动的卡片要停多久才消失：发真的鼠标事件走一遍系统的拖动（`NSDraggingSession`），
/// 量「松手 → 落点收到 → 拖动会话结束」。用户录屏与系统日志里，侧栏拖动置顶每次都是落点收到后约 325ms 会话才结束，
/// 这段时间卡片停在原地、列表不重画。
///
/// 会动真光标、在屏上点按，默认跳过；`TEST_RUNNER_UTERM_REAL_DRAG=1` 打开。按下前核对光标底下最上面的窗口是这个探针窗口，
/// 不是就不按（不会点到别的 App）。
@MainActor
final class AgentHistoryDropEndLatencyProbeTests: XCTestCase {
    /// 一次拖动的读数（都从松手那一刻算，ms）。
    struct Reading {
        var performDrop: Double?
        var ended: Double?
        var operation: NSDragOperation = []
    }

    final class Clock {
        var mouseUp: CFAbsoluteTime = 0
        var performDrop: CFAbsoluteTime?
        var ended: CFAbsoluteTime?
        var operation: NSDragOperation = []
    }

    /// 拖动源：按下拖过 4pt 起一个系统拖动会话，载荷同侧栏。
    final class SourceView: NSView, NSDraggingSource {
        let clock: Clock
        var configure: (NSDraggingSession) -> Void = { _ in }
        private var start: NSPoint?

        init(clock: Clock) {
            self.clock = clock
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.3).cgColor
        }

        required init?(coder: NSCoder) { fatalError() }

        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }

        override func mouseDragged(with event: NSEvent) {
            guard let start, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
            self.start = nil
            let item = NSDraggingItem(pasteboardWriter: AgentHistoryPinDragPayload.pasteboardItem())
            let image = NSImage(size: NSSize(width: 200, height: 30), flipped: false) { rect in
                NSColor.white.setFill()
                rect.fill()
                return true
            }
            item.setDraggingFrame(NSRect(x: 0, y: 0, width: 200, height: 30), contents: image)
            let session = beginDraggingSession(with: [item], event: event, source: self)
            configure(session)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            clock.ended = CFAbsoluteTimeGetCurrent()
            clock.operation = operation
        }
    }

    /// AppKit 自己的落点（对照）。
    final class AppKitTarget: NSView {
        let clock: Clock
        init(clock: Clock) {
            self.clock = clock
            super.init(frame: .zero)
            registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.utermAgentHistoryPin.identifier)])
        }

        required init?(coder: NSCoder) { fatalError() }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .move }
        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { .move }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            clock.performDrop = CFAbsoluteTimeGetCurrent()
            return true
        }
    }

    /// SwiftUI 的落点（侧栏用的就是这种）。
    struct SwiftUITarget: View {
        let clock: Clock
        struct Delegate: DropDelegate {
            let clock: Clock
            func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
            func performDrop(info: DropInfo) -> Bool {
                clock.performDrop = CFAbsoluteTimeGetCurrent()
                return true
            }
        }

        var body: some View {
            Color.green.opacity(0.3)
                .contentShape(Rectangle())
                .onDrop(of: [.utermAgentHistoryPin], delegate: Delegate(clock: clock))
        }
    }

    private func requireRealDrag() throws {
        guard ProcessInfo.processInfo.environment["UTERM_REAL_DRAG"] == "1" else {
            throw XCTSkip("会动真光标：TEST_RUNNER_UTERM_REAL_DRAG=1 打开")
        }
        guard CGPreflightPostEventAccess() else { throw XCTSkip("测试宿主没有发鼠标事件的权限（辅助功能）") }
    }

    /// 窗口里上半是拖动源、下半是落点，从源拖到落点松手。
    private func drag(target: (Clock) -> NSView, configure: @escaping (NSDraggingSession) -> Void = { _ in })
        async throws -> Reading {
        let clock = Clock()
        let size = NSSize(width: 300, height: 400)
        let screen = try XCTUnwrap(NSScreen.main)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: screen.visibleFrame.minX + 60,
                                                                  y: screen.visibleFrame.minY + 60), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        let source = SourceView(clock: clock)
        source.configure = configure
        source.frame = NSRect(x: 0, y: 300, width: 300, height: 100)
        let drop = target(clock)
        drop.frame = NSRect(x: 0, y: 0, width: 300, height: 250)
        root.addSubview(source)
        root.addSubview(drop)
        window.contentView = root
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(400))

        let primaryHeight = NSScreen.screens[0].frame.height
        func global(_ p: NSPoint) -> CGPoint {
            let s = window.convertPoint(toScreen: p)
            return CGPoint(x: s.x, y: primaryHeight - s.y)
        }
        let from = NSPoint(x: 150, y: 350)
        let to = NSPoint(x: 150, y: 120)
        // 光标底下最上面的窗口得是这个探针窗口，否则不按。
        let screenFrom = window.convertPoint(toScreen: from)
        let top = NSWindow.windowNumber(at: screenFrom, belowWindowWithWindowNumber: 0)
        guard top == window.windowNumber else { throw XCTSkip("探针窗口被别的窗口盖住了，不按") }

        let start = global(from)
        let end = global(to)
        clock.mouseUp = await Task.detached { () -> CFAbsoluteTime in
            func post(_ type: CGEventType, _ point: CGPoint) {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
            }
            post(.mouseMoved, start)
            usleep(80_000)
            post(.leftMouseDown, start)
            usleep(80_000)
            for step in 1...30 {
                let t = CGFloat(step) / 30
                post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
                usleep(16_000)
            }
            usleep(200_000)
            let up = CFAbsoluteTimeGetCurrent()
            post(.leftMouseUp, end)
            return up
        }.value
        for _ in 0..<200 where clock.ended == nil { try await Task.sleep(for: .milliseconds(10)) }
        func ms(_ t: CFAbsoluteTime?) -> Double? { t.map { ($0 - clock.mouseUp) * 1000 } }
        return Reading(performDrop: ms(clock.performDrop), ended: ms(clock.ended), operation: clock.operation)
    }

    private func describe(_ label: String, _ r: Reading) -> String {
        String(format: "[drop-end] %@ performDrop=%@ ended=%@ op=%lu", label,
               r.performDrop.map { String(format: "%.0fms", $0) } ?? "—",
               r.ended.map { String(format: "%.0fms", $0) } ?? "—", r.operation.rawValue)
    }

    func testDropEndLatency() async throws {
        try requireRealDrag()
        for round in 0..<3 {
            let appKit = try await drag(target: { AppKitTarget(clock: $0) })
            print(describe("appkit#\(round)", appKit))
            let swiftUI = try await drag(target: { NSHostingView(rootView: SwiftUITarget(clock: $0)) })
            print(describe("swiftui#\(round)", swiftUI))
            let swiftUINoAnim = try await drag(target: { NSHostingView(rootView: SwiftUITarget(clock: $0)) },
                                               configure: { $0.animatesToStartingPositionsOnCancelOrFail = false })
            print(describe("swiftui-noanim#\(round)", swiftUINoAnim))
        }
    }
}
