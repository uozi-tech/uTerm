import AppKit
import SwiftUI
import UDesignKit
import UPaneGroups
import XCTest
@testable import uTerm

/// 终端分屏不画活动格的强调色框（2026-11-30 用户定）：三个终端窗口（SSH、本机、远程 Mac）都经 `TerminalTabsAreaView`。
@MainActor
final class TerminalSplitRingTests: XCTestCase {
    func testSplitTerminalsHaveNoAccentRing() async throws {
        let workspace = WorkspaceModel()
        workspace.openServer(profileID: UUID(), title: "web-1")
        workspace.splitActivePane(direction: .horizontal)
        XCTAssertEqual(workspace.terminalTabs.panes.count, 2)

        for dark in [false, true] {
            let size = NSSize(width: 600, height: 300), host = NSView(frame: NSRect(origin: .zero, size: size))
            host.fill(with: FillView(dark ? .black : .white))
            host.fill(with: TerminalTabsAreaView(tabs: workspace.terminalTabs, content: { _, _ in FillView(dark ? .black : .white) }, onRequestClose: { _ in }))
            let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.borderless], contentView: host)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()

            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var saturated = 0
            for y in 0 ..< bitmap.pixelsHigh {
                for x in 0 ..< bitmap.pixelsWide {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
                    let parts = [c.redComponent, c.greenComponent, c.blueComponent]
                    if parts.max()! - parts.min()! > 0.35 { saturated += 1 }
                }
            }
            XCTAssertEqual(saturated, 0, "分屏里有 \(saturated) 个饱和色像素（dark=\(dark)）：活动格又画了框")
        }
    }
}
