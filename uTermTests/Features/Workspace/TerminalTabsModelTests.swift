import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 「一个窗口一条标签条、标签里套分屏」的标签模型（`TerminalTabsModel`）。
@MainActor
final class TerminalTabsModelTests: XCTestCase {

    private func pane(_ name: String) -> UPaneTab<String> { UPaneTab(payload: name) }

    private func model(splitPane: Bool = true) -> (TerminalTabsModel<String>, Box) {
        let model = TerminalTabsModel<String>()
        let box = Box()
        model.onPaneRemoved = { removed, _ in box.removed.append(removed.payload) }
        model.makePaneForSplit = splitPane ? { origin in
            box.splitOrigins.append(origin?.payload)
            return UPaneTab(payload: "split")
        } : { _ in nil }
        return (model, box)
    }

    final class Box {
        var removed: [String] = []
        var splitOrigins: [String?] = []
    }

    // MARK: 开 / 切

    func testOpeningAPaneOpensANewTabAfterTheCurrentOneAndActivatesIt() {
        let (m, _) = model()
        let a = m.openPane(pane("a"))
        let b = m.openPane(pane("b"))
        m.activateTab(a)
        let c = m.openPane(pane("c"))

        XCTAssertEqual(m.tabs.map(\.id), [a, c, b], "新标签排在当前标签后面，同浏览器")
        XCTAssertEqual(m.activeTabID, c)
        XCTAssertEqual(m.activePane?.payload, "c")
    }

    func testOpeningAPaneThatIsAlreadyThereOnlyActivatesIt() {
        let (m, _) = model()
        let p = pane("a")
        let a = m.openPane(p)
        m.openPane(pane("b"))

        XCTAssertEqual(m.openPane(p), a)
        XCTAssertEqual(m.tabs.count, 2)
        XCTAssertEqual(m.activeTabID, a)
    }

    func testNumberAndAdjacentTabShortcuts() {
        let (m, _) = model()
        let ids = ["a", "b", "c"].map { m.openPane(pane($0)) }

        m.activateTab(at: 0)
        XCTAssertEqual(m.activeTabID, ids[0])
        m.activateTab(at: 7)
        XCTAssertEqual(m.activeTabID, ids[0], "越界不动")
        m.activateLastTab()
        XCTAssertEqual(m.activeTabID, ids[2])
        m.activateAdjacentTab(offset: 1)
        XCTAssertEqual(m.activeTabID, ids[0], "最后一个往后是第一个")
        m.activateAdjacentTab(offset: -1)
        XCTAssertEqual(m.activeTabID, ids[2])
    }

    // MARK: 分屏

    func testSplittingAddsAPaneInsideTheCurrentTab() throws {
        let (m, box) = model()
        let a = m.openPane(pane("a"))
        m.openPane(pane("b"))
        m.activateTab(a)

        m.splitActivePane(direction: .horizontal)

        XCTAssertEqual(m.tabs.count, 2, "分屏不开新标签")
        let tab = try XCTUnwrap(m.tab(a))
        XCTAssertEqual(tab.groups.groupCount, 2)
        XCTAssertEqual(tab.groups.allTabs.map(\.payload), ["a", "split"])
        XCTAssertEqual(box.splitOrigins, ["a"], "新窗格知道是从哪个窗格分出来的（同一台主机）")
        XCTAssertEqual(m.activePane?.payload, "split")
        XCTAssertTrue(tab.groups.groups.values.allSatisfy { $0.tabs.count == 1 }, "一个组只装一个窗格")
    }

    func testSplitIsSkippedWhenTheSeedIsNil() throws {
        let (m, _) = model(splitPane: false)
        let a = m.openPane(pane("a"))
        m.splitActivePane(direction: .vertical)
        XCTAssertEqual(try XCTUnwrap(m.tab(a)).groups.allTabs.count, 1)
    }

    func testInsertPaneNextToAnotherSplitsThatTab() throws {
        let (m, _) = model()
        let a = m.openPane(pane("a"))
        let target = try XCTUnwrap(m.activePane).id
        m.openPane(pane("b"))

        m.insertPane(pane("file"), nextTo: target, zone: .trailing)

        XCTAssertEqual(m.activeTabID, a)
        XCTAssertEqual(try XCTUnwrap(m.tab(a)).groups.allTabs.map(\.payload), ["a", "file"])
    }

    // MARK: 关

    func testClosingTheLastPaneOfATabRemovesTheTabAndActivatesItsRightNeighbour() {
        let (m, box) = model()
        let a = m.openPane(pane("a"))
        let b = m.openPane(pane("b"))
        let c = m.openPane(pane("c"))
        m.activateTab(b)
        let paneB = m.activePane!.id

        XCTAssertTrue(m.closePane(paneB))

        XCTAssertEqual(m.tabs.map(\.id), [a, c])
        XCTAssertEqual(m.activeTabID, c, "关掉当前标签切到右边那个")
        XCTAssertEqual(box.removed, ["b"])
    }

    func testClosingOnePaneOfASplitKeepsTheTab() throws {
        let (m, box) = model()
        let a = m.openPane(pane("a"))
        m.splitActivePane(direction: .horizontal)
        let split = try XCTUnwrap(m.activePane).id

        m.closePane(split)

        XCTAssertEqual(m.tabs.map(\.id), [a])
        XCTAssertEqual(try XCTUnwrap(m.tab(a)).groups.groupCount, 1)
        XCTAssertEqual(box.removed, ["split"])
    }

    func testClosingATabClosesEveryPaneInIt() {
        let (m, box) = model()
        let a = m.openPane(pane("a"))
        m.splitActivePane(direction: .horizontal)
        m.openPane(pane("b"))

        m.closeTab(a)

        XCTAssertEqual(m.tabs.count, 1)
        XCTAssertEqual(Set(box.removed), ["a", "split"])
    }

    func testClosingTheOnlyTabEmptiesTheModel() {
        let (m, _) = model()
        m.openPane(pane("a"))
        m.closePane(m.activePane!.id)
        XCTAssertTrue(m.isEmpty)
        XCTAssertNil(m.activeTabID)
    }

    // MARK: 排序 / 换窗口

    func testMoveTabToSlot() {
        let (m, _) = model()
        let ids = ["a", "b", "c"].map { m.openPane(pane($0)) }

        m.moveTab(ids[2], to: .before(ids[0]))
        XCTAssertEqual(m.tabs.map(\.id), [ids[2], ids[0], ids[1]])
        m.moveTab(ids[2], to: .end)
        XCTAssertEqual(m.tabs.map(\.id), [ids[0], ids[1], ids[2]])
    }

    func testDetachAndAdoptMoveATabWithoutClosingItsPanes() throws {
        let (source, sourceBox) = model()
        let (target, targetBox) = model()
        let a = source.openPane(pane("a"))
        source.splitActivePane(direction: .horizontal)
        source.openPane(pane("b"))
        target.openPane(pane("x"))

        let tab = try XCTUnwrap(source.detachTab(a))
        target.adoptTab(tab, at: .end)

        XCTAssertTrue(sourceBox.removed.isEmpty, "换窗口不是关")
        XCTAssertEqual(source.tabs.count, 1)
        XCTAssertEqual(target.tabs.last?.id, a)
        XCTAssertEqual(target.activeTabID, a)

        // 接过来之后的钩子归新窗口：分屏种子、关窗格都走 target 的。
        target.splitActivePane(direction: .vertical)
        XCTAssertEqual(targetBox.splitOrigins.count, 1)
        target.closeTab(a)
        XCTAssertEqual(Set(targetBox.removed), ["a", "split"])
        XCTAssertTrue(sourceBox.removed.isEmpty)
    }

    func testDroppingATabOnAPaneIsHandedToTheHook() throws {
        let (m, _) = model()
        m.openPane(pane("a"))
        let group = try XCTUnwrap(m.activeTab?.groups.activeGroupID)
        var seen: (UUID, UUID, UPaneGroups.PaneDropZone)?
        m.onTabDroppedOnPane = { id, gid, zone in
            seen = (id, gid, zone)
            return true
        }
        let dragged = UUID()

        m.activeTab?.groups.moveTab(dragged, toGroup: group, zone: .leading)

        XCTAssertEqual(seen?.0, dragged)
        XCTAssertEqual(seen?.1, group)
        XCTAssertEqual(seen?.2, .leading)
    }

    // MARK: 共用一条标签条（终端窗口里 SSH 与本机混排）

    func testTwoModelsSharingAStripInterleaveTabsAndNewTabsGoAfterTheCurrentOne() {
        let strip = TerminalTabStrip()
        let (ssh, _) = model()
        let (local, _) = model()
        ssh.share(strip)
        local.share(strip)

        let a = ssh.openPane(pane("ssh-a"))
        let b = local.openPane(pane("local-b"))
        ssh.activateTab(a)
        let c = ssh.openPane(pane("ssh-c"))

        XCTAssertEqual(strip.order, [a, c, b], "新标签排在当前标签后面，不管当前的是哪种")
        XCTAssertEqual(ssh.tabs.map(\.id), [a, c])
        XCTAssertEqual(local.tabs.map(\.id), [b])
        XCTAssertEqual(strip.activeID, c)
        XCTAssertNil(local.activeTab, "当前的是 SSH 标签：本机模型没有当前标签")
        XCTAssertNil(local.activePane)

        local.activateTab(b)
        XCTAssertNil(ssh.activeTab)
        XCTAssertEqual(local.activePane?.payload, "local-b")
    }

    func testClosingTheCurrentTabActivatesItsRightNeighbourOfEitherKind() {
        let strip = TerminalTabStrip()
        let (ssh, _) = model()
        let (local, _) = model()
        ssh.share(strip)
        local.share(strip)
        let a = ssh.openPane(pane("ssh-a"))
        let b = ssh.openPane(pane("ssh-b"))
        let c = local.openPane(pane("local-c"))
        ssh.activateTab(b)

        ssh.closeTab(b)

        XCTAssertEqual(strip.order, [a, c])
        XCTAssertEqual(strip.activeID, c, "右边那个是本机标签也切过去")
    }

    func testShortcutsCountTheWholeStrip() {
        let strip = TerminalTabStrip()
        let (ssh, _) = model()
        let (local, _) = model()
        ssh.share(strip)
        local.share(strip)
        let a = ssh.openPane(pane("ssh-a"))
        let b = local.openPane(pane("local-b"))

        ssh.activateTab(at: 1)
        XCTAssertEqual(strip.activeID, b)
        local.activateAdjacentTab(offset: 1)
        XCTAssertEqual(strip.activeID, a)
    }

    func testRestoringOneKindDoesNotTakeTheCurrentTabFromTheOther() {
        let strip = TerminalTabStrip()
        let (ssh, _) = model()
        let (local, _) = model()
        ssh.share(strip)
        local.share(strip)
        let a = ssh.openPane(pane("ssh-a"))
        let snap = TerminalTabsSnapshot(tabs: [
            UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: ["x"], activeIndex: 0)],
                                activeGroupIndex: 0),
        ], activeTab: nil)

        local.restore(snap) { UPaneTab(payload: $0) }

        XCTAssertEqual(strip.order.count, 2)
        XCTAssertEqual(strip.order.first, a)
        XCTAssertEqual(strip.activeID, a)
    }

    func testStripArrangeMovesRankedTabsBetweenTheirOwnSlotsAndLeavesTheRestInPlace() {
        let strip = TerminalTabStrip()
        let ids = (0..<4).map { _ in UUID() }
        ids.forEach(strip.append)
        strip.arrange { id in id == ids[3] ? 0 : id == ids[1] ? 1 : nil }
        XCTAssertEqual(strip.order, [ids[0], ids[3], ids[2], ids[1]])
    }

    // MARK: 快照

    func testSnapshotRoundTripKeepsTabsSplitsAndTheActiveTab() throws {
        let (m, _) = model()
        m.openPane(pane("a"))
        m.splitActivePane(direction: .vertical)
        let b = m.openPane(pane("b"))
        m.openPane(pane("c"))
        m.activateTab(b)

        let snap = m.snapshot { $0.payload }
        XCTAssertEqual(snap.tabs.count, 3)
        XCTAssertEqual(snap.activeTab, 1)
        XCTAssertEqual(snap.paneOrder, ["a", "split", "b", "c"])

        let (restored, _) = model()
        restored.restore(snap) { UPaneTab(payload: $0) }
        XCTAssertEqual(restored.tabs.count, 3)
        XCTAssertEqual(restored.panes.map(\.payload), ["a", "split", "b", "c"])
        XCTAssertEqual(restored.tabs[0].groups.groupCount, 2)
        XCTAssertEqual(restored.activePane?.payload, "b")
    }

    func testSnapshotDropsPanesWithoutAnIdAndTabsLeftEmpty() {
        let (m, _) = model()
        m.openPane(pane("a"))
        m.openPane(pane("file"))
        let snap = m.snapshot { $0.payload == "file" ? nil : $0.payload }
        XCTAssertEqual(snap.paneOrder, ["a"])
        XCTAssertEqual(snap.activeTab, 0)
    }

    func testRestoreSkipsPanesThatCannotBeMadeAndAppendsAfterExistingTabs() {
        let snap = TerminalTabsSnapshot(tabs: [
            UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: ["gone"], activeIndex: 0)],
                                activeGroupIndex: 0),
            UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: ["kept"], activeIndex: 0)],
                                activeGroupIndex: 0),
        ], activeTab: 0)
        let (m, _) = model()
        m.openPane(pane("existing"))

        m.restore(snap) { $0 == "gone" ? nil : UPaneTab(payload: $0) }

        XCTAssertEqual(m.panes.map(\.payload), ["existing", "kept"])
    }

    func testLegacyTreeMigrationTurnsEveryPaneIntoATab() {
        // 旧格式：左组 [a, b]（前台 b），右组 [c]；活动组是左组。
        let legacy = UPaneGroupsSnapshot<String>(
            root: .split(direction: .horizontal, fraction: 0.5, first: .leaf(groupIndex: 0), second: .leaf(groupIndex: 1)),
            groups: [.init(tabs: ["a", "b"], activeIndex: 1), .init(tabs: ["c"], activeIndex: 0)],
            activeGroupIndex: 0)

        let migrated = TerminalTabsSnapshot(legacy: legacy)

        XCTAssertEqual(migrated.tabs.count, 3)
        XCTAssertEqual(migrated.paneOrder, ["a", "b", "c"])
        XCTAssertEqual(migrated.activeTab, 1, "旧的活动组的前台标签成为当前标签")
    }

    func testLegacyTreeWrittenForOlderVersionsListsEveryPaneInOrder() {
        let snap = TerminalTabsSnapshot<String>(tabs: [
            UPaneGroupsSnapshot(
                root: .split(direction: .horizontal, fraction: 0.5, first: .leaf(groupIndex: 0), second: .leaf(groupIndex: 1)),
                groups: [.init(tabs: ["a"], activeIndex: 0), .init(tabs: ["b"], activeIndex: 0)],
                activeGroupIndex: 1),
            UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: ["c"], activeIndex: 0)],
                                activeGroupIndex: 0),
        ], activeTab: 1)

        let tree = snap.legacyTree

        XCTAssertEqual(tree.tabOrder, ["a", "b", "c"])
        XCTAssertEqual(tree.groups.first?.activeIndex, 2)
    }
}
