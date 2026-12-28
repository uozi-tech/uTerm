import AppKit
import XCTest
@testable import uTerm

/// 文件列表里一次操作占主线程多少：点一行、按一下 ↓。闸门只看「条目多 40 倍，按键不跟着涨」。
@MainActor
final class FileListInteractionCostTests: XCTestCase {
    private func cost(_ action: () throws -> Void) rethrows -> Double {
        let start = ProbeMetrics.threadCPUSeconds()
        try action()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    private func reading(rows: Int, size: NSSize, _ make: (FileBrowserModel) -> FileBrowserPage) async throws -> Double {
        let page = make(await FileBrowserProbeFixture.model(rows))
        _ = WelcomeFixture.mount(page, size: size, self)
        let visible = WelcomeFixture.views(FileRowView.self, in: page)
        let clicks = try visible.prefix(8).map { row in try cost { NSApp.sendEvent(try WelcomeFixture.mouse(.leftMouseDown, row)) } }
        page.list.select(page.entries[0].id)
        let down = try WelcomeFixture.key(125)
        let keys = (0..<60).map { _ in cost { page.list.keyDown(with: down) } }
        XCTAssertGreaterThan(page.list.table.documentVisibleRect.minY, 0, "方向键要把列表带走")
        XCTAssertEqual(page.list.selection.single, page.entries[60].id)
        print(String(format: "[file-list] rows=%d click-p50=%.1fms down-p50=%.1fms", rows, ProbeMetrics.percentile(clicks, 0.5), ProbeMetrics.percentile(keys, 0.5)))
        return ProbeMetrics.percentile(keys, 0.5)
    }

    func testClickAndArrowCost() async throws {
        for (size, make) in [
            (NSSize(width: 320, height: 760), { FileSidebarPage(model: $0) }),
            (NSSize(width: 1200, height: 780), { SFTPBrowserPage(model: $0, externalOpen: nil, openWorkspace: {}, openTerminal: nil) }),
        ] as [(NSSize, (FileBrowserModel) -> FileBrowserPage)] {
            let small = try await reading(rows: 500, size: size, make), large = try await reading(rows: 20_000, size: size, make)
            XCTAssertLessThan(large, small * 3 + 10, "条目多了，按一下 ↓ 跟着变贵")
        }
    }
}
