import UPaneGroups
import XCTest
@testable import uTerm

/// 本机终端窗口的分屏布局。不起真 shell：`startShell` 只记账。
@MainActor
final class LocalShellWindowModelTests: XCTestCase {
    private var started: [UUID] = []

    private func makeModel() -> LocalShellWindowModel {
        LocalShellWindowModel(startShell: { [weak self] pane in self?.started.append(pane.id) })
    }

    func test_preset_tab_id_is_the_session_id_the_phone_waits_for() {
        let model = makeModel()
        let id = UUID()
        model.addTab(id: id)
        XCTAssertEqual(model.active?.id, id)
        XCTAssertEqual(model.tabs.pane(id)?.payload.id, id)
        XCTAssertEqual(started, [id])
    }

    func test_new_tab_keeps_the_directory_it_was_opened_in() throws {
        let model = makeModel()
        let home = model.addTab()
        let project = model.addTab(directory: "/opt/app")
        XCTAssertNil(model.tabs.pane(home)?.payload.workingDirectory)
        XCTAssertEqual(model.tabs.pane(project)?.payload.workingDirectory, "/opt/app")
    }

    func test_open_directories_put_the_active_tab_of_the_latest_window_first() {
        let router = LocalShellWindowRouter.shared
        let earlier = makeModel(), latest = makeModel()
        let earlierID = UUID(), latestID = UUID()
        defer {
            router.unregister(windowID: earlierID)
            router.unregister(windowID: latestID)
        }
        earlier.addTab(directory: "/earlier")
        let first = latest.addTab(directory: "/latest/first")
        latest.addTab(directory: "/latest/second")
        latest.addTab()   // 主目录的标签还没问到目录，不列。
        latest.reveal(first)
        router.register(windowID: earlierID, window: nil, model: earlier)
        router.register(windowID: latestID, window: nil, model: latest)
        router.markActive(windowID: latestID)

        XCTAssertEqual(router.openDirectories, ["/latest/first", "/latest/second", "/earlier"])
    }

    /// 标签条上的标签拖到另一个标签的终端边上：并成那个标签里的一格（同浏览器的分屏），shell 不换。
    func test_dropping_a_tab_on_another_tabs_pane_edge_splits_and_keeps_the_same_shell() throws {
        let model = makeModel()
        let first = model.addTab()
        let second = model.addTab()
        let secondPane = try XCTUnwrap(model.tabs.pane(second)?.payload)
        let target = try XCTUnwrap(model.tabs.locate(first))
        let dragged = try XCTUnwrap(model.tabs.tabID(ofPane: second))

        target.tab.groups.moveTab(dragged, toGroup: target.groupID, zone: .trailing)

        XCTAssertEqual(model.tabs.tabs.count, 1, "拖过去的标签并进来，标签条上少一个")
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 2)
        XCTAssertTrue(model.tabs.pane(second)?.payload === secondPane, "拖动不能换掉正在跑的 shell")
        XCTAssertEqual(model.tabs.activeTab?.groups.allTabs.map(\.id), [first, second])
        XCTAssertEqual(started, [first, second], "拖动不该多起 shell")
    }

    func test_dropping_a_tab_on_its_own_pane_does_nothing() throws {
        let model = makeModel()
        let only = model.addTab()
        let at = try XCTUnwrap(model.tabs.locate(only))

        at.tab.groups.moveTab(at.tab.id, toGroup: at.groupID, zone: .bottom)

        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 1)
        XCTAssertEqual(model.panes.map(\.id), [only])
        XCTAssertEqual(started.count, 1)
    }

    func test_split_opens_a_new_shell_next_to_the_active_one_in_the_same_tab() {
        let model = makeModel()
        model.addTab()

        model.splitActivePane(direction: .horizontal)

        XCTAssertEqual(model.tabs.tabs.count, 1, "分屏不开新标签")
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 2)
        XCTAssertEqual(started.count, 2)
        XCTAssertEqual(model.active?.id, started.last)
    }

    func test_split_opens_the_new_shell_in_the_directory_of_the_shell_it_was_split_from() {
        let model = makeModel()
        model.addTab(directory: "/opt/app")

        model.splitActivePane(direction: .vertical)

        XCTAssertEqual(model.active?.workingDirectory, "/opt/app")
    }

    func test_closing_a_split_pane_collapses_it_and_closing_everything_empties_the_window() {
        let model = makeModel()
        let first = model.addTab()
        model.splitActivePane(direction: .horizontal)
        let second = started[1]

        XCTAssertTrue(model.close(second))
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 1)
        XCTAssertFalse(model.tabs.isEmpty)
        XCTAssertFalse(model.close(second), "已经关了")

        XCTAssertTrue(model.close(first))
        XCTAssertTrue(model.tabs.isEmpty, "窗口靠这个判断要不要关")
    }

    func test_closing_a_split_tab_from_the_tab_strip_closes_every_pane_in_it() async throws {
        let model = makeModel()
        model.addTab()
        model.splitActivePane(direction: .horizontal)
        let other = model.addTab()
        let splitTab = model.tabs.tabs[0].id

        model.requestCloseTab(splitTab, window: nil)
        // 关之前探测前台程序是异步的（没有程序在跑，不弹框）。
        for _ in 0..<300 where model.panes.count != 1 { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(model.panes.map(\.id), [other])
    }

    func test_tab_names_stay_put_when_tabs_move_and_freed_numbers_get_reused() throws {
        let model = makeModel()
        let first = model.addTab()
        let second = model.addTab()
        let third = model.addTab()
        let name = try XCTUnwrap(model.tabs.pane(first)?.payload.shellName)
        func title(_ id: UUID) -> String? { model.tabs.pane(id)?.payload.defaultTitle }

        XCTAssertEqual(title(first), name)
        XCTAssertEqual(title(second), "\(name) 2")
        XCTAssertEqual(title(third), "\(name) 3")

        model.tabs.moveTab(try XCTUnwrap(model.tabs.tabID(ofPane: first)), to: .end)
        XCTAssertEqual(title(first), name, "标签顺序变了名字也不变")
        XCTAssertEqual(title(second), "\(name) 2")

        model.close(second)
        XCTAssertEqual(title(third), "\(name) 3", "关别的标签也不改名")
        XCTAssertEqual(title(model.addTab()), "\(name) 2", "空出来的序号复用")
    }

    // MARK: - 新建本机终端的路由

    func test_new_shell_opens_a_window_when_no_local_shell_window_exists() {
        var opened: [LocalShellWindowID] = []

        let paneID = LocalShellWindowRouter.shared.openShell { opened.append($0) }

        XCTAssertEqual(opened.map(\.firstPaneID), [paneID], "新窗口的第一个标签要用返回的会话 id")
    }

    func test_new_shell_joins_the_most_recently_active_window_instead_of_opening_another() {
        let router = LocalShellWindowRouter.shared
        let older = makeModel()
        let newer = makeModel()
        let olderWindow = UUID()
        let newerWindow = UUID()
        router.register(windowID: olderWindow, window: nil, model: older)
        router.register(windowID: newerWindow, window: nil, model: newer)
        defer {
            router.unregister(windowID: olderWindow)
            router.unregister(windowID: newerWindow)
        }
        router.markActive(windowID: olderWindow)

        let paneID = router.openShell { _ in XCTFail("已有本机终端窗口时不该再开窗口") }

        XCTAssertEqual(older.active?.id, paneID)
        XCTAssertTrue(newer.panes.isEmpty)
        XCTAssertEqual(started, [paneID])
    }
}
