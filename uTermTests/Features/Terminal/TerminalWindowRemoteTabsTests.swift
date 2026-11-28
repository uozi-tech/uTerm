import UPaneGroups
import XCTest
@testable import uTerm

/// 终端窗口里的配对的 Mac：一台 Mac 一组标签，和本机、SSH 的标签混排在同一条标签条上。
@MainActor
final class TerminalWindowRemoteTabsTests: XCTestCase {
    private func client(_ name: String = "Studio") -> RemoteMacClient {
        RemoteMacClient(macName: name, endpoint: .hostPort(host: "127.0.0.1", port: 1),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }

    private func info(_ id: UUID, order: Int) -> RemoteSessionInfo {
        RemoteSessionInfo(id: id, serverID: UUID(), serverName: "测试主机", title: "zsh",
                          windowKind: TerminalWindowKind.terminal, connectedAt: nil, order: order)
    }

    private func window() -> TerminalWindowModel {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        addTeardownBlock { window.dispose(registry: nil, windowID: nil) }
        return window
    }

    /// 刚加进来：一枚占位标签（不是终端），排在已有标签后面、切过去；连上接管之后第一个终端标签顶替它的位置。
    func testAddedMacShowsAStatusTabThatTheFirstTerminalReplaces() throws {
        let window = window()
        let localID = window.local.addTab()
        let localTab = try XCTUnwrap(window.local.tabs.tabID(ofPane: localID))
        let mac = client()
        let remote = window.addRemote(macID: "m1", client: mac) { _ in }

        XCTAssertEqual(window.strip.order.count, 2)
        XCTAssertEqual(window.strip.order.first, localTab)
        XCTAssertEqual(window.activeKind, .remote("m1"))
        XCTAssertTrue(remote.active?.isStatus == true)
        XCTAssertTrue(remote.panes.isEmpty, "占位标签不算这台 Mac 的终端")

        let a = UUID(), b = UUID()
        mac.receiveSessions([info(a, order: 0), info(b, order: 1)])
        remote.takeOver()
        XCTAssertNil(remote.statusPaneID)
        XCTAssertEqual(remote.panes.map(\.id), [a, b])
        XCTAssertEqual(window.strip.order.count, 3, "占位标签没了，两个终端标签")
        XCTAssertEqual(window.strip.order.first, localTab, "本机标签不动")
        XCTAssertEqual(remote.active?.id, a, "占位标签正看着：看第一个终端")
    }

    /// 占位标签不在看着的时候被顶替：不抢别的标签。
    func testReplacingABackgroundStatusTabDoesNotStealFocus() throws {
        let window = window()
        let mac = client()
        let remote = window.addRemote(macID: "m1", client: mac) { _ in }
        let localID = window.local.addTab()
        let localTab = try XCTUnwrap(window.local.tabs.tabID(ofPane: localID))
        XCTAssertEqual(window.strip.activeID, localTab)

        let a = UUID()
        mac.receiveSessions([info(a, order: 0)])
        // 后台跟进（不是接管）开出来的第一个终端顶替占位标签，不抢本机标签。
        remote.open(a, activate: false)
        XCTAssertEqual(window.strip.activeID, localTab)
        XCTAssertEqual(remote.panes.map(\.id), [a])
        XCTAssertNil(remote.statusPaneID)
    }

    /// 标签是谁的、×、⌘W：关的是那台 Mac 的标签就只断开；标签都关了这台 Mac 从窗口里拿掉、放掉连接。
    func testClosingAllOfAMacsTabsDropsItFromTheWindow() throws {
        let window = window()
        window.local.addTab()
        let mac = client()
        let remote = window.addRemote(macID: "m1", client: mac) { _ in }
        let a = UUID(), b = UUID()
        mac.receiveSessions([info(a, order: 0), info(b, order: 1)])
        remote.takeOver()
        var dropped: [String] = []
        window.onRemoteDropped = { dropped.append($0) }

        let tabA = try XCTUnwrap(remote.tabs.tabID(ofPane: a))
        XCTAssertEqual(window.kind(of: tabA), .remote("m1"))
        window.requestCloseTab(tabA)
        window.pruneRemotes()
        XCTAssertEqual(remote.panes.map(\.id), [b])
        XCTAssertTrue(dropped.isEmpty, "还剩一个标签，这台 Mac 留着")

        window.strip.activeID = remote.tabs.tabID(ofPane: b)
        window.handleCloseShortcut(window: nil) { XCTFail("窗口里还有本机标签，⌘W 不关窗口") }
        window.pruneRemotes()
        XCTAssertEqual(dropped, ["m1"])
        XCTAssertNil(window.remote("m1"))
        XCTAssertEqual(window.strip.order.count, 1, "只剩本机标签")
    }

    /// 关掉占位标签 = 不要这台 Mac 了。
    func testClosingTheStatusTabDropsTheMac() throws {
        let window = window()
        window.local.addTab()
        let remote = window.addRemote(macID: "m1", client: client()) { _ in }
        var dropped: [String] = []
        window.onRemoteDropped = { dropped.append($0) }
        let statusTab = try XCTUnwrap(remote.tabs.tabs.first?.id)
        window.requestCloseTab(statusTab)
        window.pruneRemotes()
        XCTAssertEqual(dropped, ["m1"])
        XCTAssertNil(remote.statusPaneID)
    }

    /// 同一台 Mac 再打开：不加第二组，切到它的标签。两台 Mac 各是一组。
    func testOpeningTheSameMacAgainFocusesItsTabs() throws {
        let window = window()
        let first = window.addRemote(macID: "m1", client: client()) { _ in }
        window.local.addTab()
        XCTAssertEqual(window.activeKind, .local)
        let again = window.addRemote(macID: "m1", client: client()) { _ in }
        XCTAssertTrue(first === again)
        XCTAssertEqual(window.activeKind, .remote("m1"))

        window.addRemote(macID: "m2", client: client("Mini")) { _ in }
        XCTAssertEqual(window.remotes.map(\.macID), ["m1", "m2"])
        XCTAssertEqual(window.activeKind, .remote("m2"))
        XCTAssertEqual(window.strip.order.count, 3)
    }

    /// 关窗口：每台 Mac 都放掉连接。配对的 Mac 上的会话不算关窗口前要问的。
    func testDisposingTheWindowReleasesEveryMac() {
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        let mac = client()
        let remote = window.addRemote(macID: "m1", client: mac) { _ in }
        mac.receiveSessions([info(UUID(), order: 0)])
        remote.takeOver()
        window.addRemote(macID: "m2", client: client("Mini")) { _ in }
        XCTAssertTrue(window.sessions.isEmpty)
        var dropped: [String] = []
        window.onRemoteDropped = { dropped.append($0) }
        window.dispose(registry: nil, windowID: nil)
        XCTAssertEqual(Set(dropped), ["m1", "m2"])
        XCTAssertTrue(window.remotes.isEmpty)
    }

    /// 搬到别的窗口：这台 Mac 的标签整台过去（连接、跟进状态跟着走，不放掉连接），分屏不拆；目标里已有这台 Mac 时不搬。
    func testMovingAMacsTabToAnotherWindowMovesTheWholeMac() throws {
        let source = window()
        source.local.addTab()
        let mac = client()
        let remote = source.addRemote(macID: "m1", client: mac) { _ in }
        let a = UUID(), b = UUID(), c = UUID()
        mac.receiveSessions([info(a, order: 0), info(b, order: 1), info(c, order: 2)])
        remote.takeOver()
        let tabB = try XCTUnwrap(remote.tabs.tabID(ofPane: b))
        XCTAssertTrue(remote.tabs.mergeTab(tabB, intoGroup: try XCTUnwrap(remote.tabs.locate(a)?.groupID), zone: .trailing))
        remote.tabs.activatePane(b)
        var dropped: [String] = []
        source.onRemoteDropped = { dropped.append($0) }

        let target = window()
        let targetLocal = target.local.addTab()
        let targetLocalTab = try XCTUnwrap(target.local.tabs.tabID(ofPane: targetLocal))
        let tabA = try XCTUnwrap(remote.tabs.tabID(ofPane: a))
        XCTAssertTrue(source.moveTab(tabA, to: target, at: .before(targetLocalTab)))

        XCTAssertNil(source.remote("m1"))
        XCTAssertTrue(target.remote("m1") === remote)
        XCTAssertEqual(source.strip.order.count, 1, "源窗口只剩本机标签")
        XCTAssertEqual(target.strip.order.count, 3)
        XCTAssertEqual(target.strip.order.last, targetLocalTab, "两个标签按原来的先后放在落位")
        XCTAssertEqual(target.activeKind, .remote("m1"))
        XCTAssertEqual(remote.active?.id, b, "原来正看着的那一格")
        XCTAssertEqual(remote.tabs.tab(tabA)?.groups.allTabs.map(\.id), [a, b], "分屏不拆")
        XCTAssertTrue(dropped.isEmpty, "连接跟着走，不放掉")

        // 跟进照旧：新开的终端开在目标窗口里。
        let d = UUID()
        mac.receiveSessions([info(a, order: 0), info(b, order: 1), info(c, order: 2), info(d, order: 3)])
        remote.follow(mac.listedSessionIDs, order: mac.sessions.macTabOrder)
        XCTAssertTrue(remote.panes.contains { $0.id == d })
        XCTAssertTrue(target.strip.order.contains(try XCTUnwrap(remote.tabs.tabID(ofPane: d))))

        // 目标里已经有这台 Mac：不搬。
        let other = window()
        other.addRemote(macID: "m1", client: client()) { _ in }
        XCTAssertFalse(target.moveTab(tabA, to: other, at: .end))
        XCTAssertTrue(target.remote("m1") === remote)
    }
}
