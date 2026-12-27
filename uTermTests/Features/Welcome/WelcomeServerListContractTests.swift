import AppKit
import XCTest
@testable import uTerm

/// 主机列表的行为：选中、打开、读屏、右键、拖动、键盘，一条都不能少。
@MainActor
final class WelcomeServerListContractTests: XCTestCase {
    private final class Log { var actions: [(WelcomeModel.HostAction, String)] = [] }

    private func mount(_ hosts: [ServerProfile], groups: [String] = []) throws -> (model: WelcomeModel, list: ServerList, window: NSWindow, log: Log) {
        let model = try WelcomeFixture.model(hosts: hosts, groups: groups), log = Log()
        let list = ServerList(model: model) { log.actions.append(($0, $1.name)) }
        return (model, list, WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self), log)
    }

    private func mount(count: Int = 12) throws -> (model: WelcomeModel, list: ServerList, window: NSWindow, log: Log) {
        try mount(WelcomeServerListCostTests.makeProfiles(count: count, groups: 2), groups: ["group-0", "group-1"])
    }

    // MARK: - 读屏

    func testRowIsAButtonThatReadsNameAndEndpoint() throws {
        let (model, list, window, _) = try mount()
        let host = model.visibleHosts[3], row = WelcomeFixture.rows(in: list)[3]
        XCTAssertTrue(row.isAccessibilityElement())
        XCTAssertEqual(row.accessibilityRole(), .button)
        let label = try XCTUnwrap(row.accessibilityLabel())
        XCTAssertTrue(label.contains(host.name) && label.contains(host.displayEndpoint), label)
        XCTAssertTrue(row.accessibilityPerformPress())
        XCTAssertEqual(model.selectedID, host.id)
        WelcomeFixture.settle(window)
        XCTAssertTrue(row.isAccessibilitySelected(), "选中态要念得出来")
    }

    /// 双击在读屏下也要按得到。
    func testRowOffersOpenAsANamedAction() throws {
        let (model, list, _, log) = try mount()
        let open = try XCTUnwrap(WelcomeFixture.rows(in: list)[5].accessibilityCustomActions()?.first { $0.name == "打开" })
        XCTAssertEqual(open.handler?(), true)
        XCTAssertEqual(log.actions.map(\.0), [.connect])
        XCTAssertEqual(log.actions.map(\.1), [model.visibleHosts[5].name])
    }

    // MARK: - 选中

    func testFirstHostIsSelectedAndSelectionFollowsTheFilter() throws {
        let (model, _, window, _) = try mount()
        XCTAssertEqual(model.selectedID, model.visibleHosts.first?.id, "默认选中第一台")
        model.selectedID = model.visibleHosts[2].id
        model.filter.query = "web"
        WelcomeFixture.settle(window)
        XCTAssertEqual(model.selectedID, model.visibleHosts.first?.id, "选中的被筛掉了就落到第一台")
        model.filter.query = "没有这台"
        WelcomeFixture.settle(window)
        XCTAssertNil(model.selectedID)
    }

    /// 没有命中时详情栏收起，显示一句说明。
    func testNoMatchHidesTheDetail() throws {
        let (model, list, window, _) = try mount()
        XCTAssertFalse(try XCTUnwrap(WelcomeFixture.views(HostDetailPanel.self, in: list).first).isHiddenOrHasHiddenAncestor)
        model.filter.query = "没有这台"
        WelcomeFixture.settle(window)
        XCTAssertTrue(WelcomeFixture.views(HostDetailPanel.self, in: list).allSatisfy(\.isHiddenOrHasHiddenAncestor))
        XCTAssertTrue(WelcomeFixture.views(EmptyStateView.self, in: list).contains { !$0.isHiddenOrHasHiddenAncestor })
    }

    /// 选中变了不重建行：正接着鼠标的那一行被拆掉，双击的第二下和拖动就断了。
    func testSelectingKeepsTheSameRowViews() throws {
        let (model, list, window, _) = try mount()
        let before = WelcomeFixture.rows(in: list).map(ObjectIdentifier.init)
        model.selectedID = model.visibleHosts[4].id
        WelcomeFixture.settle(window)
        XCTAssertEqual(WelcomeFixture.rows(in: list).map(ObjectIdentifier.init), before)
    }

    // MARK: - 右键菜单

    func testContextMenu() throws {
        let hosts = WelcomeServerListCostTests.makeProfiles(count: 6, groups: 2)
        let (_, list, _, log) = try mount(hosts, groups: ["group-0", "group-1"])
        let titles = list.menu(for: hosts[0]).items.map(\.title)
        XCTAssertEqual(titles.first, "在工作区打开")
        XCTAssertFalse(titles.contains { $0.contains("复制 SSH 连接") })
        // 「仅 SFTP」的主机不给终端入口。
        let filesOnly = try XCTUnwrap(hosts.first(where: \.sftpOnly))
        XCTAssertEqual(list.menu(for: filesOnly).items.first?.title, "在 SFTP 中打开")

        let move = try XCTUnwrap(list.menu(for: hosts[0]).items.first { $0.title == "移动到分组" }?.submenu)
        XCTAssertEqual(move.items.map(\.title), ["group-0", "group-1", "", "未分组", "新分组…"])
        let target = move.items[1]
        _ = target.target?.perform(try XCTUnwrap(target.action))
        XCTAssertEqual(log.actions.map(\.0), [.moveToGroup("group-1")])
    }

    // MARK: - 键盘

    func testKeysMoveTheSelectionAndRouteActions() throws {
        let (model, _, _, _) = try mount()
        let hosts = model.visibleHosts
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(125)))
        XCTAssertEqual(model.selectedID, hosts[1].id)
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(125, "", .command)))
        XCTAssertEqual(model.selectedID, hosts.last?.id)
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(125)))
        XCTAssertEqual(model.selectedID, hosts.last?.id, "到头不回绕")
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(126, "", .command)))
        XCTAssertEqual(model.selectedID, hosts[0].id)
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(14, "e", .command)))
        guard case .edit(let edited)? = model.formRoute else { return XCTFail("⌘E 打开编辑表单") }
        XCTAssertEqual(edited.id, hosts[0].id)
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(51, "\u{7f}", .command)))
        XCTAssertEqual(model.pendingDelete?.id, hosts[0].id, "⌘⌫ 先问再删")
    }

    func testReturnOpensTheHostInDifferentPlaces() {
        XCTAssertEqual(WelcomeKeymap.openAction([], sftpOnly: false), .connect)
        XCTAssertEqual(WelcomeKeymap.openAction(.option, sftpOnly: false), .openTerminalWindow)
        XCTAssertEqual(WelcomeKeymap.openAction(.command, sftpOnly: false), .openSFTP)
        XCTAssertEqual(WelcomeKeymap.openAction(.shift, sftpOnly: false), .openCode)
        XCTAssertEqual(WelcomeKeymap.openAction([], sftpOnly: true), .openSFTP)
        XCTAssertNil(WelcomeKeymap.openAction(.option, sftpOnly: true), "「仅 SFTP」的主机没有终端")
    }

    func testSidebarKeysJumpAndStep() throws {
        let (model, _, _, _) = try mount()
        let targets = model.navTargets()
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(20, "3", .command)))
        XCTAssertEqual(model.currentTarget, targets[2])
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(125, "", .option)))
        XCTAssertEqual(model.currentTarget, targets[3])
        XCTAssertTrue(model.handleKey(try WelcomeFixture.key(126, "", .option)))
        XCTAssertEqual(model.currentTarget, targets[2])
        // 命令面板开着时按键全归它。
        model.palette.open(items: [])
        XCTAssertFalse(model.handleKey(try WelcomeFixture.key(125)))
    }

    /// 相对时间是纯函数：`ServerRow` 逐行调用它，不能现建任何 formatter。
    func testWelcomeRelativeTimeIsPureFunction() {
        let now = Date()
        let a = UTermFormat.relative(now.addingTimeInterval(-7200), now: now)
        let b = UTermFormat.relative(now.addingTimeInterval(-7200), now: now)
        XCTAssertEqual(a, b, "相对时间输出必须稳定")
        XCTAssertEqual(a, "2 小时前")
        XCTAssertEqual(UTermFormat.relative(nil), "从未")
        XCTAssertEqual(UTermFormat.relative(nil, fallback: "从未连接"), "从未连接")

        let source = try? String(contentsOf: Self.repoRoot.appendingPathComponent(
            "uTerm/Shared/Formatting/UTermFormat.swift"), encoding: .utf8)
        XCTAssertNotNil(source)
        XCTAssertFalse(source?.contains("RelativeDateTimeFormatter()") ?? true,
                       "别在 relative(_:) 里现建格式化器 —— 它是逐行调用的")
    }

    /// 键盘导航（↑↓ / ⌘↑↓ / ⌘E / ⌘⌫ / ⌘D）的键位映射不受行渲染方式影响 ——
    /// 它挂在窗口级监听上，不在行里。这条只是把「换行渲染没碰到键盘路径」钉住。
    func testListKeyboardNavigationMappingSurvives() {
        XCTAssertEqual(WelcomeKeymap.listAction(keyCode: 125, chars: "", command: false,
                                                option: false, control: false,
                                                isTextEditing: false), .next)
        XCTAssertEqual(WelcomeKeymap.listAction(keyCode: 126, chars: "", command: false,
                                                option: false, control: false,
                                                isTextEditing: false), .prev)
        XCTAssertEqual(WelcomeKeymap.listAction(keyCode: 126, chars: "", command: true,
                                                option: false, control: false,
                                                isTextEditing: false), .first)
        XCTAssertEqual(WelcomeKeymap.listAction(keyCode: 125, chars: "", command: true,
                                                option: false, control: false,
                                                isTextEditing: false), .last)
    }

    private static var repoRoot: URL {
        testRepoRoot()
    }
}
