import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 文件列表（SFTP 窗口的表、工作区侧栏）里一次操作占主线程多少：点一行、按一下 ↓、筛选框敲一个字。
///
/// 读数是主线程 CPU 时间，含操作引起的后续主循环；闸门只看「条目多 40 倍，按键不跟着涨」。
@MainActor
final class FileListInteractionCostTests: XCTestCase {
    private let rig = FileBrowserProbeRig()

    private func cost(settle: Double = 0.06, _ action: () throws -> Void) rethrows -> Double {
        let start = ProbeMetrics.threadCPUSeconds()
        try action()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    private func click(_ window: NSWindow, at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }

    private func pressDown(_ window: NSWindow) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [.function, .numericPad],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125)))
        }
    }

    /// 返回按一下 ↓ 的中位数。
    private func reading(_ label: String, rows: Int, size: NSSize, _ view: (FileBrowserModel) -> AnyView) async throws -> Double {
        let model = await FileBrowserProbeFixture.model(rows)
        let fixture = try rig.mount(view(model), size: size)
        try await Task.sleep(for: .milliseconds(300))
        let area = fixture.scroll.convert(fixture.scroll.bounds, to: nil)
        var clicks: [Double] = []
        for step in 0..<8 {
            let point = NSPoint(x: area.minX + 120, y: area.maxY - 100 - CGFloat(step) * 40)
            clicks.append(try cost { try click(fixture.window, at: point) })
        }
        let before = fixture.scroll.documentVisibleRect.minY
        var keys: [Double] = []
        for _ in 0..<40 { keys.append(try cost(settle: 0.03) { try pressDown(fixture.window) }) }
        XCTAssertNotEqual(fixture.scroll.documentVisibleRect.minY, before, "方向键没把列表带走，量的不是滚动")
        let key = ProbeMetrics.percentile(keys, 0.5)
        print(String(format: "[file-list] %@ rows=%d first-click=%.1fms click-p50=%.1fms down-p50=%.1fms down-p95=%.1fms",
                     label, rows, clicks[0], ProbeMetrics.percentile(clicks, 0.5), key, ProbeMetrics.percentile(keys, 0.95)))
        if label == "sftp" {
            var typed: [Double] = []
            for character in ["m", "o", "d", "1", "2"] {
                typed.append(try cost { _ = try rig.typeIntoFilter(fixture, character) })
            }
            print("[file-list] sftp rows=\(rows) filter-keys=" + typed.map { String(format: "%.1f", $0) }.joined(separator: " "))
        }
        await rig.closeWindowsAndSettle()
        return key
    }

    func testClickAndArrowCost() async throws {
        defer { rig.closeAllWindows() }
        for (label, size, view) in [
            ("sidebar", NSSize(width: 320, height: 760), { AnyView(FileBrowserContent(model: $0)) }),
            ("sftp", NSSize(width: 1200, height: 780),
             { AnyView(SFTPBrowserView(model: $0, server: ServerProfile(), openWorkspace: {})) }),
        ] as [(String, NSSize, (FileBrowserModel) -> AnyView)] {
            let small = try await reading(label, rows: 500, size: size, view)
            let large = try await reading(label, rows: 20_000, size: size, view)
            XCTAssertLessThan(large, small * 3 + 10, "\(label)：条目多了，按一下 ↓ 跟着变贵")
        }
    }
}
