import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 拖分栏（左右列宽、预览 | 终端分隔条）时工作区窗口根视图重不重算。
///
/// 拖动的手势每个指针事件写一次值。以前写的是 `WorkspaceModel.uiState`（一个结构体属性），窗口根视图读过它的
/// 显隐两项，于是每帧整个根视图（标题栏、三栏、状态栏、一串 modifier）重算一遍，快照自动保存还每帧重拼一份快照。
/// 现在拖动中写 `WorkspaceLayoutDrag`，只有分栏容器与中央列读，松手才写回 `uiState`。
///
/// 两臂同一轮对照：A 臂按旧路径写 `uiState`，B 臂按新路径写 `layoutDrag`，各 N 次、每次等 SwiftUI 处理完更新，
/// 数根视图求值次数（`WorkspaceWindowView.rootBodyEvaluations`）与主线程 CPU 时间。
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

    /// 写一次、让 SwiftUI 把更新做完（观察失效在下一轮 run loop 处理），再布局一遍。
    private func pump(_ host: NSView) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        host.layoutSubtreeIfNeeded()
    }

    private struct Reading {
        var rootEvaluations = 0
        var cpuMillis = 0.0
    }

    private func measure(_ rig: Rig, _ write: (Int) -> Void) -> Reading {
        pump(rig.host)
        let before = WorkspaceWindowView.rootBodyEvaluations
        let cpu0 = ProbeMetrics.threadCPUSeconds()
        for i in 0..<Self.steps {
            write(i)
            pump(rig.host)
        }
        return Reading(rootEvaluations: WorkspaceWindowView.rootBodyEvaluations - before,
                       cpuMillis: (ProbeMetrics.threadCPUSeconds() - cpu0) * 1000)
    }

    private static func width(_ i: Int) -> Double { 200 + Double(i % 40) * 2 }
    private static func ratio(_ i: Int) -> Double { 0.4 + Double(i % 20) * 0.01 }

    func testDraggingColumnWidthDoesNotReevaluateWindowRoot() async throws {
        let rig = try await makeRig()
        let ws = rig.workspace
        XCTAssertGreaterThan(WorkspaceWindowView.rootBodyEvaluations, 0, "根视图没挂上，读数无效")

        // ABBA：旧路径 → 新路径 → 新路径 → 旧路径。
        let a1 = measure(rig) { ws.uiState.sidebarWidth = Self.width($0) }
        let b1 = measure(rig) { ws.layoutDrag.sidebarWidth = Self.width($0) }
        ws.commitLayoutDrag()
        let b2 = measure(rig) { ws.layoutDrag.inspectorWidth = Self.width($0) + 60 }
        ws.commitLayoutDrag()
        let a2 = measure(rig) { ws.uiState.inspectorWidth = Self.width($0) + 60 }
        print(String(format: """
            [workspace-column-drag] steps=%d root-evals uiState=%d/%d layoutDrag=%d/%d \
            cpu uiState=%.1f/%.1fms layoutDrag=%.1f/%.1fms
            """, Self.steps, a1.rootEvaluations, a2.rootEvaluations, b1.rootEvaluations, b2.rootEvaluations,
                  a1.cpuMillis, a2.cpuMillis, b1.cpuMillis, b2.cpuMillis))

        // 探针自证：旧路径确实每步都让根视图重算（量不到就说明尺子坏了，下面的 0 没有意义）。
        XCTAssertGreaterThanOrEqual(a1.rootEvaluations, Self.steps / 2)
        XCTAssertGreaterThanOrEqual(a2.rootEvaluations, Self.steps / 2)
        // 新路径：拖动中根视图一次都不重算。
        XCTAssertEqual(b1.rootEvaluations, 0)
        XCTAssertEqual(b2.rootEvaluations, 0)
        // 松手写回了存档。
        XCTAssertEqual(ws.uiState.sidebarWidth, Self.width(Self.steps - 1))
        XCTAssertNil(ws.layoutDrag.sidebarWidth)
    }

    func testDraggingPreviewSplitDoesNotReevaluateWindowRoot() async throws {
        let rig = try await makeRig()
        let ws = rig.workspace

        let a1 = measure(rig) { ws.uiState.previewTerminalRatio = Self.ratio($0) }
        let b1 = measure(rig) { ws.layoutDrag.previewRatio = Self.ratio($0) }
        let b2 = measure(rig) { ws.layoutDrag.previewRatio = Self.ratio($0 + 7) }
        let a2 = measure(rig) { ws.uiState.previewTerminalRatio = Self.ratio($0 + 7) }
        ws.layoutDrag.previewRatio = 0.55
        ws.commitLayoutDrag()
        print(String(format: """
            [workspace-preview-drag] steps=%d root-evals uiState=%d/%d layoutDrag=%d/%d \
            cpu uiState=%.1f/%.1fms layoutDrag=%.1f/%.1fms
            """, Self.steps, a1.rootEvaluations, a2.rootEvaluations, b1.rootEvaluations, b2.rootEvaluations,
                  a1.cpuMillis, a2.cpuMillis, b1.cpuMillis, b2.cpuMillis))

        XCTAssertGreaterThanOrEqual(a1.rootEvaluations, Self.steps / 2)
        XCTAssertGreaterThanOrEqual(a2.rootEvaluations, Self.steps / 2)
        XCTAssertEqual(b1.rootEvaluations, 0)
        XCTAssertEqual(b2.rootEvaluations, 0)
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
