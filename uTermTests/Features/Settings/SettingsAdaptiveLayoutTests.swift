import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 设置每一页在最窄（窗口最小 880）、默认和很宽时：内容列占满可用宽度、最宽 640，控件不被压没，同一行控件等高。
@MainActor
final class SettingsAdaptiveLayoutTests: XCTestCase {
    func testEveryPageFillsTheColumnAndKeepsControlsIntact() async throws {
        for section in SettingsView.sections where section != .about {
            let session = try UICatalogStage().session()
            let host = NSHostingView(rootView: UICatalog.settingsEnvironment(SettingsView.page(for: section), session))
            let window = NSWindow(contentRect: NSRect(x: 0, y: -20_000, width: 680, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                window.contentView = NSView()
                window.close()
            }
            window.orderFrontRegardless()
            for width in [CGFloat(679), 739, 1200] {   // 窗口宽减去 200 的侧栏和 1pt 的线
                window.setContentSize(NSSize(width: width, height: 600))
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                let context = "\(section.rawValue) @\(Int(width))"
                let groups = LayoutProbe.descendants(of: host).compactMap { $0 as? UDSettingsGroupView }.filter { LayoutProbe.isShown($0, in: host) }
                XCTAssertFalse(groups.isEmpty, "\(context)：没有分组")
                let available = section == .providers ? width - 241 - 64 : width - 64
                for group in groups {
                    XCTAssertEqual(group.frame.width, min(available, UDSettingsMetrics.contentMaxWidth), accuracy: 1, "\(context)：分组宽度")
                }
                LayoutProbe.assertControlsIntact(in: host, context)
                LayoutProbe.assertEvenControls(in: host, context)
            }
        }
    }
}
