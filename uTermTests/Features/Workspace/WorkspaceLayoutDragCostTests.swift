import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 拖分栏（左右列宽、预览 | 终端分隔条）时只挪位置，不重建里面的界面。
///
/// 拖动的每个指针事件写一次 `WorkspaceLayoutDrag`，松手才写回 `uiState`：快照自动保存盯着 `uiState`，每帧写它就每帧重拼一份快照。
@MainActor
final class WorkspaceLayoutDragCostTests: XCTestCase {

    private static let steps = 60
    private static let size = CGSize(width: 1440, height: 900)

    private struct Rig {
        let window: NSWindow
        let host: NSView
        let workspace: WorkspaceModel
    }

    private func makeRig() async throws -> Rig {
        _ = ProbeWindow.terminationAnchor
        let stage = UICatalogStage()
        let s = try stage.session()
        let server = s.host("prod-web-01")
        let files = FileBrowserModel(testProvider: MockSFTP(tree: UICatalogFiles.tree), startPath: "/etc/nginx",
                                     resolvesOwnerNames: false)
        await files.load("/etc/nginx")
        let ws = WorkspaceModel(windowID: nil, fileBrowserModel: files)
        ws.bindDefaultServer(id: server.id, title: server.name)
        ws.openServer(profileID: server.id, title: server.name)
        // 已连上的假后端：视图出现时不真去连。
        for pane in ws.terminalPanes where pane.fileBuffer == nil {
            pane.session.attentionSink = { _ in }
            await pane.session.connect(using: MockBackend())
        }
        let view = s.wrap(WorkspaceWindowView(windowID: WorkspaceWindowID(id: UUID(), serverID: server.id),
                                              catalogModel: ws))
            .frame(width: Self.size.width, height: Self.size.height)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: Self.size)
        let window = UICatalogWindow.make(size: Self.size, host: host, live: false, trafficLights: true)
        await UICatalogRenderer.settle(host, limit: .milliseconds(2000))
        addTeardownBlock { @MainActor in
            window.contentView = NSView()
            window.orderOut(nil)
            ws.dispose()
        }
        return Rig(window: window, host: host, workspace: ws)
    }

    /// 观察在主队列的下一轮才重跑：让出去等它做完，再布局一遍。
    private func pump(_ host: NSView) async {
        try? await Task.sleep(for: .milliseconds(2))
        host.layoutSubtreeIfNeeded()
    }

    /// 写 `steps` 次，每次布局一遍；返回主线程 CPU 毫秒数。
    private func measure(_ rig: Rig, _ write: (Int) -> Void) async -> Double {
        await pump(rig.host)
        let start = ProbeMetrics.threadCPUSeconds()
        for i in 0..<Self.steps {
            write(i)
            await pump(rig.host)
        }
        return (ProbeMetrics.threadCPUSeconds() - start) * 1000
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private static func width(_ i: Int) -> Double { 200 + Double(i % 40) * 2 }
    private static func ratio(_ i: Int) -> Double { 0.4 + Double(i % 20) * 0.01 }

    func testDraggingColumnsOnlyMovesThem() async throws {
        let rig = try await makeRig(), ws = rig.workspace
        let sidebar = try XCTUnwrap(Self.views(FileSidebarPage.self, in: rig.host).first), terminal = try XCTUnwrap(Self.views(TerminalAreaPage.self, in: rig.host).first)

        let left = await measure(rig) { ws.layoutDrag.sidebarWidth = Self.width($0) }
        XCTAssertEqual(sidebar.frame.width, Self.width(Self.steps - 1), accuracy: 0.5)
        XCTAssertNotEqual(ws.uiState.sidebarWidth, Self.width(Self.steps - 1), "拖动中不该写存档")
        ws.commitLayoutDrag()
        XCTAssertEqual(ws.uiState.sidebarWidth, Self.width(Self.steps - 1))
        XCTAssertNil(ws.layoutDrag.sidebarWidth)

        let right = await measure(rig) { ws.layoutDrag.inspectorWidth = Self.width($0) + 60 }
        ws.commitLayoutDrag()
        print(String(format: "[workspace-column-drag] steps=%d cpu left=%.1fms right=%.1fms", Self.steps, left, right))
        XCTAssertTrue(Self.views(FileSidebarPage.self, in: rig.host).first === sidebar)
        XCTAssertTrue(Self.views(TerminalAreaPage.self, in: rig.host).first === terminal)
    }

    /// 收起文件树：中间那块占满；再打开还是原来的宽、从顶到底。
    func testCollapsingTheSidebarGivesItsRoomToTheCenter() async throws {
        let rig = try await makeRig(), ws = rig.workspace
        let sidebar = try XCTUnwrap(Self.views(FileSidebarPage.self, in: rig.host).first), center = try XCTUnwrap(Self.views(WorkspaceCenter.self, in: rig.host).first)
        let width = sidebar.frame.width, height = sidebar.frame.height, centerWidth = center.frame.width

        ws.toggleLeftSidebar()
        try await Task.sleep(for: .milliseconds(400))
        await pump(rig.host)
        XCTAssertTrue(sidebar.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(center.frame.width, centerWidth + width + 1, accuracy: 1)

        ws.toggleLeftSidebar()
        try await Task.sleep(for: .milliseconds(400))
        await pump(rig.host)
        XCTAssertFalse(sidebar.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(sidebar.frame.width, width, accuracy: 0.5)
        XCTAssertEqual(sidebar.frame.height, height, accuracy: 0.5)
        XCTAssertEqual(center.frame.width, centerWidth, accuracy: 1)
    }

    func testDraggingPreviewSplitOnlyMovesIt() async throws {
        let rig = try await makeRig(), ws = rig.workspace
        let preview = try XCTUnwrap(Self.views(PreviewArea.self, in: rig.host).first), before = preview.frame.height

        let cpu = await measure(rig) { ws.layoutDrag.previewRatio = Self.ratio($0) }
        ws.layoutDrag.previewRatio = 0.55
        await pump(rig.host)
        print(String(format: "[workspace-preview-drag] steps=%d cpu=%.1fms", Self.steps, cpu))
        XCTAssertNotEqual(preview.frame.height, before)
        XCTAssertTrue(Self.views(PreviewArea.self, in: rig.host).first === preview)
        // 没有按着鼠标：马上写回。
        for _ in 0..<50 where ws.layoutDrag.previewRatio != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(ws.uiState.previewTerminalRatio, 0.55, accuracy: 0.0001)
    }

    // MARK: - 松手写回（纯逻辑）

    func testCommitWritesLiveValuesAndClears() {
        let ws = WorkspaceModel(windowID: nil)
        ws.layoutDrag.sidebarWidth = 222
        ws.layoutDrag.inspectorWidth = 333
        ws.layoutDrag.previewRatio = 0.95   // 超出存档范围：写回时夹到 0.9
        ws.commitLayoutDrag()
        XCTAssertEqual(ws.uiState.sidebarWidth, 222)
        XCTAssertEqual(ws.uiState.inspectorWidth, 333)
        XCTAssertEqual(ws.uiState.previewTerminalRatio, 0.9, accuracy: 0.0001)
        XCTAssertNil(ws.layoutDrag.sidebarWidth)
        XCTAssertNil(ws.layoutDrag.inspectorWidth)
        XCTAssertNil(ws.layoutDrag.previewRatio)
        XCTAssertEqual(ws.snapshot().uiState?.sidebarWidth, 222)
        ws.dispose()
    }

    func testCommitWithoutDragLeavesStateUntouched() {
        let ws = WorkspaceModel(windowID: nil)
        ws.uiState.sidebarWidth = 250
        ws.commitLayoutDrag()
        XCTAssertEqual(ws.uiState.sidebarWidth, 250)
        XCTAssertEqual(ws.uiState.inspectorWidth, WorkspaceUIState().inspectorWidth)
        ws.dispose()
    }
}
