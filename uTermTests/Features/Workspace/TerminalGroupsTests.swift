import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 终端区换成「一条标签条、标签里套分屏」（`TerminalTabsModel`）之后，标签与分屏树本身的开 / 关 / 挪 / 塌缩由
/// `TerminalTabsModelTests` 与 uAppKit 的 `UPaneGroupsTests` 覆盖。这里只钉 **工作区模型的接线**：
/// 会话释放、分屏种子、⌘W。
@MainActor
final class TerminalGroupsTests: XCTestCase {

    // MARK: 分屏

    /// 终端区不限分屏格数（uTable 才有 3 组封顶），分出来的都在当前标签里。
    func testSplitIsUncappedAndStaysInTheCurrentTab() {
        let ws = WorkspaceModel()
        ws.openServer(profileID: UUID(), title: "a")
        for _ in 0..<4 { ws.splitActivePane(direction: .horizontal) }
        XCTAssertEqual(ws.terminalTabs.tabs.count, 1)
        XCTAssertEqual(ws.terminalTabs.activeTab?.groups.groupCount, 5)
    }

    /// 分出来的新格里是一条**新会话**，连分屏起点那一格的主机，不是空格。
    func testSplitOpensANewSessionToTheSameHost() {
        let ws = WorkspaceModel()
        let server = UUID()
        ws.openServer(profileID: server, title: "a")
        let origin = ws.terminalTabs.activePane?.payload.id
        ws.splitActivePane(direction: .horizontal)
        XCTAssertEqual(ws.terminalTabs.panes.count, 2)
        XCTAssertNotEqual(ws.terminalTabs.activePane?.payload.id, origin)
        XCTAssertEqual(ws.terminalTabs.activePane?.payload.serverProfileID, server)
        XCTAssertTrue(ws.terminalTabs.activePane?.payload.isTerminal ?? false)
    }

    /// 一个标签都没有时分屏什么都不做（没有起点可分）。
    func testSplitOnEmptyAreaDoesNothing() {
        let ws = WorkspaceModel()
        ws.bindDefaultServer(id: UUID(), title: "prod")
        ws.splitActivePane(direction: .horizontal)
        XCTAssertTrue(ws.terminalTabs.isEmpty)
    }

    // MARK: 关

    /// `onPaneRemoved` = `pane.dispose()`：关窗格就关会话。
    func testClosingPaneDisposesItsSession() {
        let ws = WorkspaceModel()
        let tabID = ws.openServer(profileID: UUID(), title: "a")
        guard let pane = ws.terminalTabs.pane(tabID)?.payload else {
            return XCTFail("pane should exist")
        }
        XCTAssertTrue(ws.terminalTabs.closePane(tabID))

        XCTAssertNil(ws.terminalTabs.pane(tabID))
        // `TerminalSession.dispose()` 解开终端视图的 delegate 并丢掉 backend；
        // connectionState 是异步 close 才改的，所以判据取前者。
        XCTAssertNil(pane.session.ghostty.view.delegate)
    }

    /// 关一个**文件**窗格不能释放 buffer —— buffer 归 `FilePreviewModel` 所有，`PaneModel.dispose()` 自带守卫。
    func testClosingFilePaneKeepsBufferAlive() throws {
        let ws = WorkspaceModel()
        ws.openServer(profileID: UUID(), title: "a")
        let buffer = FileBuffer(remotePath: "/tmp/readme.md", kind: .markdown)
        let groupID = try XCTUnwrap(ws.terminalTabs.activeTab?.groups.activeGroupID)
        XCTAssertTrue(ws.dropFileBuffer(buffer, ontoGroup: groupID, zone: .center))
        let fileTab = try XCTUnwrap(ws.terminalTabs.panes.first { $0.payload.fileBuffer?.id == buffer.id })
        XCTAssertEqual(ws.terminalTabs.activeTab?.groups.groupCount, 2, "落在一格正中 = 放在它旁边")

        ws.terminalTabs.closePane(fileTab.id)

        XCTAssertNil(ws.terminalTabs.panes.first { $0.payload.fileBuffer?.id == buffer.id })
        XCTAssertFalse(buffer.isDirty, "buffer 本身不该被这次关闭动过")
    }

    // MARK: ⌘W

    /// 分了屏：⌘W 的目标是当前那一格，关掉后标签还在。
    func testCloseIntentTargetsTheActivePane() throws {
        let ws = WorkspaceModel()
        ws.openServer(profileID: UUID(), title: "a")
        ws.splitActivePane(direction: .horizontal)
        let active = try XCTUnwrap(ws.terminalTabs.activePane?.id)
        XCTAssertEqual(ws.closeIntent(focusedRegion: .terminal), .closeTerminalActiveTab(tabID: active))

        XCTAssertTrue(ws.closeActiveTerminalTab())
        XCTAssertEqual(ws.terminalTabs.tabs.count, 1)
        XCTAssertEqual(ws.terminalTabs.activeTab?.groups.groupCount, 1)
    }

    /// 终端区一个窗格都没有时，⌘W 在终端区没东西可关，回落到关窗口。
    func testCloseIntentFallsBackToWindowWhenAreaIsEmpty() {
        let ws = WorkspaceModel()
        XCTAssertEqual(ws.closeIntent(focusedRegion: .terminal), .closeWindow)
        XCTAssertFalse(ws.closeActiveTerminalTab())
    }

    /// 标签条上的 ×：分了屏的标签一次关掉里面每一格（没有程序在跑，不弹框）。
    func testClosingAWindowTabClosesEveryPaneInIt() async throws {
        let ws = WorkspaceModel()
        ws.openServer(profileID: UUID(), title: "a")
        ws.splitActivePane(direction: .horizontal)
        let other = ws.openServer(profileID: UUID(), title: "b")
        let splitTab = try XCTUnwrap(ws.terminalTabs.tabs.first?.id)

        ws.requestCloseWindowTab(splitTab, window: nil)
        for _ in 0..<300 where ws.terminalTabs.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(ws.terminalTabs.panes.map(\.id), [other])
    }
}
