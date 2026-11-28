import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 终端区持久化：新格式往返 + 两种旧格式迁移 + 损坏快照的兜底。
///
/// 新格式 = `WorkspaceSnapshot.terminalTabs`：一条标签条，每个标签一棵分屏树（`TerminalTabsModel`）。
/// 上一版 = `terminalGroups`：全窗口一棵 VSCode 编辑组树。最早 = `tabs`：每个窗口级标签一棵窗格树。
@MainActor
final class TerminalGroupsPersistenceTests: XCTestCase {

    // MARK: 形状签名 —— 不含 UUID，可以逐项断言分屏形状 / fraction / 标签顺序

    /// 一棵分屏树摊成「树形 + 每格的标题」。组 id 与分屏节点 id 每次恢复都重新铸造，所以比签名。
    indirect enum PaneShape: Equatable {
        case pane(String)
        case split(SplitDirection, Double, PaneShape, PaneShape)
    }

    func shape(of groups: UPaneGroupsModel<PaneModel>) -> PaneShape {
        func walk(_ node: LayoutNode) -> PaneShape {
            switch node {
            case .leaf(let groupID):
                let titles = groups.groups[groupID]?.tabs.map { $0.payload.tabTitle ?? "" } ?? []
                return .pane(titles.joined(separator: "+"))
            case .split(let s):
                return .split(s.direction, s.fraction, walk(s.first), walk(s.second))
            }
        }
        return walk(groups.root)
    }

    /// 整个终端区：每个标签一棵树，按标签顺序。
    func shapes(of ws: WorkspaceModel) -> [PaneShape] { ws.terminalTabs.tabs.map { shape(of: $0.groups) } }

    func activeTabIndex(of ws: WorkspaceModel) -> Int? {
        ws.terminalTabs.tabs.firstIndex { $0.id == ws.terminalTabs.activeTab?.id }
    }

    /// 树里所有 split 节点的 id，深度优先 —— 测试要靠它调 `setFraction`。
    func splitIDs(of node: LayoutNode) -> [UUID] {
        guard case .split(let s) = node else { return [] }
        return [s.id] + splitIDs(of: s.first) + splitIDs(of: s.second)
    }

    /// 2×2 四宫格：外层横分，两侧各自纵分。四个 fraction 全部取非默认值。
    func quadSplit(_ a: UUID, _ b: UUID, _ c: UUID, _ d: UUID) -> NodeSnapshot {
        .split(direction: .horizontal, fraction: 0.35,
               first: .split(direction: .vertical, fraction: 0.62,
                             first: .leaf(serverProfileID: a),
                             second: .leaf(serverProfileID: b)),
               second: .split(direction: .vertical, fraction: 0.28,
                              first: .leaf(serverProfileID: c),
                              second: .leaf(serverProfileID: d)))
    }

    func quadShape(_ title: String) -> PaneShape {
        .split(.horizontal, 0.35,
               .split(.vertical, 0.62, .pane(title), .pane(title)),
               .split(.vertical, 0.28, .pane(title), .pane(title)))
    }

    /// 两个标签：第一个三格分屏（两个 split 都是非默认 fraction），第二个单格。当前标签停在第一个。
    func makeTwoTabWorkspace() -> WorkspaceModel {
        let ws = WorkspaceModel()
        ws.openServer(profileID: UUID(), title: "甲")
        ws.splitActivePane(direction: .vertical)
        ws.splitActivePane(direction: .horizontal)
        ws.openServer(profileID: UUID(), title: "乙")
        let first = ws.terminalTabs.tabs[0]
        let splits = splitIDs(of: first.groups.root)
        first.groups.setFraction(0.27, splitID: splits[0])
        first.groups.setFraction(0.73, splitID: splits[1])
        ws.terminalTabs.activateTab(first.id)
        return ws
    }

    // MARK: 新格式往返

    /// 每个标签的分屏形状 / fraction / 窗格顺序 / 当前标签 / 当前窗格逐项还原。
    func testNewFormatRoundTripPreservesEachTabsSplitsAndActiveTab() {
        let ws = makeTwoTabWorkspace()
        XCTAssertEqual(ws.terminalTabs.tabs.count, 2)
        XCTAssertEqual(ws.terminalTabs.tabs[0].groups.groupCount, 3)

        let snap = ws.snapshot()
        XCTAssertNotNil(snap.terminalTabs, "新格式必须写进快照")
        let restored = WorkspaceModel(snapshot: snap)

        XCTAssertEqual(shapes(of: restored), shapes(of: ws))
        XCTAssertEqual(activeTabIndex(of: restored), 0)
        XCTAssertEqual(restored.terminalTabs.panes.map(\.payload.serverProfileID),
                       ws.terminalTabs.panes.map(\.payload.serverProfileID))
        XCTAssertEqual(restored.terminalTabs.panes.map(\.payload.id), ws.terminalTabs.panes.map(\.payload.id),
                       "会话 id 跟着走，holder 里的会话才接得回来")
        XCTAssertEqual(restored.terminalTabs.activePane?.payload.serverProfileID,
                       ws.terminalTabs.activePane?.payload.serverProfileID)
    }

    /// 快照过一遍 JSON，形状不变。
    func testNewFormatSurvivesJSONEncoding() throws {
        let ws = makeTwoTabWorkspace()
        let data = try JSONEncoder().encode(ws.snapshot())
        let decoded = try JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
        XCTAssertEqual(shapes(of: WorkspaceModel(snapshot: decoded)), shapes(of: ws))
    }

    /// 再存再开两轮不能丢形状。
    func testLayoutSurvivesRepeatedRestarts() {
        let ws = makeTwoTabWorkspace()
        let second = WorkspaceModel(snapshot: ws.snapshot())
        let third = WorkspaceModel(snapshot: second.snapshot())
        XCTAssertEqual(shapes(of: third), shapes(of: ws))
    }

    // MARK: 降级回滚通道

    /// 仍写两种旧键：`tabs` 一个窗格一条（单叶）；`terminalGroups` 把全部窗格依次排进一个组。会话一条不丢。
    func testSnapshotStillWritesBothLegacyFormatsForDowngrade() throws {
        let ws = makeTwoTabWorkspace()
        let snap = ws.snapshot()
        let titles = ws.terminalTabs.panes.map { $0.payload.tabTitle ?? "" }

        XCTAssertEqual(snap.tabs.map(\.title), titles)
        for tab in snap.tabs {
            guard case .leaf = tab.layout else { return XCTFail("降级写的 layout 必须是单叶") }
        }
        let legacy = try XCTUnwrap(snap.terminalGroups)
        XCTAssertEqual(legacy.groups.count, 1)
        XCTAssertEqual(legacy.groups.first?.tabs.map(\.title), titles)
        XCTAssertEqual(legacy.groups.first?.tabs.map(\.sessionID), ws.terminalTabs.panes.map(\.payload.id))
    }

    // MARK: 上一版（一棵编辑组树）迁移

    /// 每个窗格变成一个标签，先后不变；旧的活动组前台标签成为当前标签。
    func testPreviousGroupTreeFormatBecomesOneTabPerPane() {
        let a = UUID(), b = UUID(), c = UUID()
        let snap = WorkspaceSnapshot(
            tabs: [], activeTabIndex: nil,
            terminalGroups: TerminalGroupsSnapshot(
                root: .split(direction: .horizontal, fraction: 0.4,
                             first: .leaf(groupIndex: 0), second: .leaf(groupIndex: 1)),
                groups: [
                    .init(tabs: [TerminalTabSnapshot(serverProfileID: a, title: "一"),
                                 TerminalTabSnapshot(serverProfileID: b, title: "二")], activeIndex: 0),
                    .init(tabs: [TerminalTabSnapshot(serverProfileID: c, title: "三")], activeIndex: 0),
                ],
                activeGroupIndex: 1))
        let ws = WorkspaceModel(snapshot: snap)
        XCTAssertEqual(shapes(of: ws), [.pane("一"), .pane("二"), .pane("三")])
        XCTAssertEqual(activeTabIndex(of: ws), 2)
        XCTAssertEqual(ws.terminalTabs.panes.map(\.payload.serverProfileID), [a, b, c])
    }

    /// 上一版写的 JSON 没有 `terminalTabs`，最早的没有 `terminalGroups`：解码不抛，键是 nil。
    func testOlderJSONDecodesWithNilNewKeys() throws {
        let json = #"""
        {"tabs":[{"title":"uozi","layout":{"leaf":{"serverProfileID":"00000000-0000-0000-0000-0000000000A1","kind":"terminal"}}}],"activeTabIndex":0}
        """#.data(using: .utf8)!
        let snap = try JSONDecoder().decode(WorkspaceSnapshot.self, from: json)
        XCTAssertNil(snap.terminalGroups)
        XCTAssertNil(snap.terminalTabs)
        XCTAssertEqual(snap.tabs.count, 1)
    }

    // MARK: 最早格式（每个标签一棵窗格树）转换

    /// 一一对应：每个标签的分屏原样保住（以前迁到编辑组树时非活动标签的分屏会丢，现在不丢）。
    func testOldestFormatKeepsEveryTabsSplits() {
        let q = (UUID(), UUID(), UUID(), UUID())
        let r = (UUID(), UUID(), UUID(), UUID())
        let lone = UUID()
        let snap = WorkspaceSnapshot(
            tabs: [
                TabSnapshot(title: "单格", layout: .leaf(serverProfileID: lone)),
                TabSnapshot(title: "四宫格", layout: quadSplit(q.0, q.1, q.2, q.3)),
                TabSnapshot(title: "又一个四宫格", layout: quadSplit(r.0, r.1, r.2, r.3)),
            ],
            activeTabIndex: 1)
        let ws = WorkspaceModel(snapshot: snap)
        XCTAssertEqual(shapes(of: ws), [.pane("单格"), quadShape("四宫格"), quadShape("又一个四宫格")])
        XCTAssertEqual(activeTabIndex(of: ws), 1)
        XCTAssertEqual(ws.terminalTabs.panes.map(\.payload.serverProfileID),
                       [lone, q.0, q.1, q.2, q.3, r.0, r.1, r.2, r.3])
    }

    /// `activeTabIndex` 缺失 / 越界 / 为负时当前标签取第 0 个，不能崩也不能空。
    func testOldestFormatFallsBackToFirstTabWhenActiveIndexIsUnusable() {
        let tabs = [
            TabSnapshot(title: "第一个", layout: quadSplit(UUID(), UUID(), UUID(), UUID())),
            TabSnapshot(title: "第二个", layout: .leaf(serverProfileID: UUID())),
        ]
        for bogus in [nil, 99, -1, 2] as [Int?] {
            let converted = WorkspaceSnapshot.convertingLegacyTabs(tabs, activeTabIndex: bogus)
            XCTAssertEqual(converted.tabs.count, 2, "\(String(describing: bogus))")
            XCTAssertEqual(converted.activeTab, 0, "\(String(describing: bogus))")
            XCTAssertEqual(converted.paneOrder.count, 5)
        }
    }

    // MARK: 白名单剪枝

    /// 指向已删除主机的窗格丢掉 → 分屏只剩一侧就上提 → 整个标签都没剩下就不留。
    func testUnknownServerPruningCollapsesSplitsAndDropsEmptyTabs() {
        let live1 = UUID(), live2 = UUID()
        let dead1 = UUID(), dead2 = UUID(), dead3 = UUID()
        let snap = WorkspaceSnapshot(
            tabs: [
                TabSnapshot(title: "四宫格", layout: quadSplit(live1, dead1, dead2, live2)),
                TabSnapshot(title: "全死", layout: .leaf(serverProfileID: dead3)),
            ],
            activeTabIndex: 0)
        let ws = WorkspaceModel()
        ws.restore(from: snap, knownServerIDs: [live1, live2])

        XCTAssertEqual(ws.terminalTabs.panes.map(\.payload.serverProfileID), [live1, live2])
        XCTAssertEqual(shapes(of: ws), [.split(.horizontal, 0.35, .pane("四宫格"), .pane("四宫格"))])
    }

    /// 全部主机都不认识：标签全剪光，终端区空着，由调用方兜底开新标签。
    func testPruningEverythingLeavesNoTabs() {
        let snap = WorkspaceSnapshot(
            tabs: [TabSnapshot(title: "坏的", layout: quadSplit(UUID(), UUID(), UUID(), UUID()))],
            activeTabIndex: 0)
        let ws = WorkspaceModel()
        ws.restore(from: snap, knownServerIDs: [UUID()])
        XCTAssertTrue(ws.terminalTabs.isEmpty)
        XCTAssertNil(ws.terminalTabs.activePane)
    }

    // MARK: 损坏 / 空 / 缺字段的快照

    func testEmptySnapshotRestoresToNoTabs() {
        let ws = WorkspaceModel()
        ws.restore(from: WorkspaceSnapshot(tabs: [], activeTabIndex: nil))
        XCTAssertTrue(ws.terminalTabs.isEmpty)
    }

    /// 标签里的分屏树引用了不存在的组、当前标签下标越界：不能崩，引用不到的一侧上提。
    func testNewFormatWithDanglingIndexesIsClamped() {
        let a = UUID(), b = UUID()
        let tree = UPaneGroupsSnapshot<TerminalTabSnapshot>(
            root: .split(direction: .horizontal, fraction: 0.5,
                         first: .leaf(groupIndex: 0), second: .leaf(groupIndex: 42)),
            groups: [.init(tabs: [TerminalTabSnapshot(serverProfileID: a, title: "一")], activeIndex: 99)],
            activeGroupIndex: -3)
        let broken = UPaneGroupsSnapshot<TerminalTabSnapshot>(root: .leaf(groupIndex: 0), groups: [],
                                                              activeGroupIndex: 7)
        let fine = UPaneGroupsSnapshot<TerminalTabSnapshot>(
            root: .leaf(groupIndex: 0),
            groups: [.init(tabs: [TerminalTabSnapshot(serverProfileID: b, title: "二")], activeIndex: 0)],
            activeGroupIndex: 0)
        let snap = WorkspaceSnapshot(tabs: [], activeTabIndex: nil,
                                     terminalTabs: TerminalTabsSnapshot(tabs: [tree, broken, fine], activeTab: 9))
        let ws = WorkspaceModel(snapshot: snap)
        XCTAssertEqual(ws.terminalTabs.panes.map(\.payload.serverProfileID), [a, b])
        XCTAssertEqual(ws.terminalTabs.tabs.count, 2, "一格都开不出来的标签不留")
        XCTAssertNotNil(ws.terminalTabs.activeTab, "当前标签越界时回落到第一个")
    }

    /// 半截 / 损坏的 JSON：`WorkspaceStore.load()` 返回 nil，不抛不崩。
    func testCorruptJSONLoadsAsNilInsteadOfCrashing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let serverID = UUID()
        let windowID = WorkspaceWindowID(serverID: serverID)
        let url = dir.appendingPathComponent("workspace-\(serverID.uuidString).json")

        let full = #"{"tabs":[],"activeTabIndex":null,"terminalTabs":{"tabs":[]}}"#
        for truncated in [String(full.prefix(30)), "", "{", "not json at all"] {
            try truncated.data(using: .utf8)!.write(to: url)
            XCTAssertNil(WorkspaceStore(windowID: windowID, directory: dir).load(),
                         "损坏快照必须解码失败并回落 nil：\(truncated)")
        }
    }

    // MARK: 真实老快照文件走完整落盘路径

    /// 一份形状照抄真实最早期 `workspace-<serverID>.json` 的快照（含 pane-types 时期才有的 `kind` 键），
    /// 磁盘 → `WorkspaceStore.load()` → `restore` → 再存 → 再读，全程走一遍。
    func testRealLegacyJSONFileOnDiskMigratesEndToEnd() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let serverID = UUID(uuidString: "9E7C3296-A11E-4095-B337-FAA36CE74E0F")!
        let other = UUID(uuidString: "070FAC8D-B30D-48D8-9F7D-7860C558C9A9")!
        let windowID = WorkspaceWindowID(serverID: serverID)
        let json = """
        {
          "tabs": [
            {"title": "demo-server",
             "layout": {"leaf": {"kind": "terminal", "serverProfileID": "\(serverID.uuidString)"}}},
            {"title": "四宫格",
             "layout": {"split": {"direction": "horizontal", "fraction": 0.35,
               "first": {"split": {"direction": "vertical", "fraction": 0.62,
                 "first": {"leaf": {"kind": "terminal", "serverProfileID": "\(serverID.uuidString)"}},
                 "second": {"leaf": {"kind": "terminal", "serverProfileID": "\(other.uuidString)"}}}},
               "second": {"split": {"direction": "vertical", "fraction": 0.28,
                 "first": {"leaf": {"kind": "terminal", "serverProfileID": "\(serverID.uuidString)"}},
                 "second": {"leaf": {"kind": "files", "serverProfileID": "\(other.uuidString)"}}}}}}},
            {"title": "旁边那个",
             "layout": {"leaf": {"kind": "terminal", "serverProfileID": "\(other.uuidString)"}}}
          ],
          "activeTabIndex": 1,
          "uiState": {"inspectorWidth": 300, "leftSidebarVisibility": "all",
                      "sidebarWidth": 300, "previewTerminalRatio": 0.667,
                      "rightInspectorPresented": true}
        }
        """
        try json.data(using: .utf8)!
            .write(to: dir.appendingPathComponent("workspace-\(serverID.uuidString).json"))

        guard let loaded = WorkspaceStore(windowID: windowID, directory: dir).load() else {
            return XCTFail("真实老快照必须能解码")
        }
        XCTAssertNil(loaded.terminalTabs, "老文件没有新键")

        let ws = WorkspaceModel()
        ws.restore(from: loaded, knownServerIDs: [serverID, other])
        XCTAssertEqual(shapes(of: ws), [.pane("demo-server"), quadShape("四宫格"), .pane("旁边那个")])
        XCTAssertEqual(activeTabIndex(of: ws), 1)
        XCTAssertEqual(ws.uiState.previewTerminalRatio, 0.667, accuracy: 0.0001)

        // 再存一次：新键写上了，两种旧键仍在（降级回滚）。
        let resaved = ws.snapshot()
        XCTAssertNotNil(resaved.terminalTabs)
        XCTAssertNotNil(resaved.terminalGroups)
        XCTAssertEqual(resaved.tabs.count, 6)
        try WorkspaceStore(windowID: windowID, directory: dir).save(resaved)
        let reloaded = try XCTUnwrap(WorkspaceStore(windowID: windowID, directory: dir).load())
        XCTAssertEqual(shapes(of: WorkspaceModel(snapshot: reloaded)), shapes(of: ws))
    }
}
