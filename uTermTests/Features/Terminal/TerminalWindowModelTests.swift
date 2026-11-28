import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 终端窗口：SSH 标签与本机标签混在一条标签条上（`TerminalWindowModel`）。
@MainActor
final class TerminalWindowModelTests: XCTestCase {

    /// 本机 shell 不真的起（只要标签与会话 id）。
    private func makeWindow() -> TerminalWindowModel {
        TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testSSHAndLocalTabsShareOneStrip() throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        let ssh = window.ssh.openServer(profileID: UUID(), title: "web")
        let local = window.local.addTab()
        let sshTab = try XCTUnwrap(window.ssh.terminalTabs.tabID(ofPane: ssh))
        let localTab = try XCTUnwrap(window.local.tabs.tabID(ofPane: local))

        XCTAssertEqual(window.strip.order, [sshTab, localTab])
        XCTAssertEqual(window.kind(of: sshTab), .ssh)
        XCTAssertEqual(window.kind(of: localTab), .local)
        XCTAssertEqual(window.activeKind, .local)
        XCTAssertEqual(window.focusedSessionID, local)
        XCTAssertNil(window.ssh.focusedTerminalSessionID, "当前的是本机标签：SSH 那边没有前台会话")

        window.strip.activeID = sshTab
        XCTAssertEqual(window.activeKind, .ssh)
        XCTAssertEqual(window.focusedSessionID, window.ssh.terminalTabs.pane(ssh)?.payload.id)
    }

    func testSplitGoesToTheActiveKind() {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        window.local.addTab()

        window.splitActivePane(direction: .horizontal)

        XCTAssertEqual(window.local.tabs.paneCount, 2, "当前是本机标签：分出一个本机 shell")
        XCTAssertEqual(window.ssh.terminalTabs.paneCount, 1)
        XCTAssertEqual(window.strip.order.count, 2, "分屏不开新标签")
    }

    func testCommandWClosesThePaneAndOnlyTheLastOneClosesTheWindow() async throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        window.local.addTab()
        var windowCloses = 0

        window.handleCloseShortcut(window: nil) { windowCloses += 1 }
        try await waitUntil { window.local.tabs.isEmpty }

        XCTAssertTrue(window.local.tabs.isEmpty, "关掉本机那一格，不关窗口")
        XCTAssertEqual(windowCloses, 0)
        XCTAssertEqual(window.activeKind, .ssh, "切到剩下的 SSH 标签")

        window.handleCloseShortcut(window: nil) { windowCloses += 1 }
        XCTAssertEqual(windowCloses, 1, "整个窗口只剩一格：关窗口")
    }

    func testClosingATabFromTheStripGoesToItsOwner() async throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        let local = window.local.addTab()
        let localTab = try XCTUnwrap(window.local.tabs.tabID(ofPane: local))

        window.requestCloseTab(localTab, window: nil)
        try await waitUntil { window.local.tabs.isEmpty }

        XCTAssertEqual(window.strip.order.count, 1)
        XCTAssertEqual(window.activeKind, .ssh)
    }

    func testRemoteOrderSpansBothKindsAndArrangesTheWholeStrip() throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        let ssh = window.ssh.openServer(profileID: UUID(), title: "web")
        let sshSession = try XCTUnwrap(window.ssh.terminalTabs.pane(ssh)?.payload.id)
        let local = window.local.addTab()

        XCTAssertEqual(window.sessionOrder(), [sshSession, local])

        window.arrange(sessionOrder: [local, sshSession])

        XCTAssertEqual(window.sessionOrder(), [local, sshSession])
        XCTAssertEqual(window.activeKind, .local, "排序不换当前标签")
    }

    func testClosingAndRevealingBySessionIDFindsEitherKind() throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        let ssh = window.ssh.openServer(profileID: UUID(), title: "web")
        let sshSession = try XCTUnwrap(window.ssh.terminalTabs.pane(ssh)?.payload.id)
        let local = window.local.addTab()

        XCTAssertTrue(window.revealSession(sshSession))
        XCTAssertEqual(window.activeKind, .ssh)
        XCTAssertTrue(window.closeSession(local))
        XCTAssertTrue(window.local.tabs.isEmpty)
        XCTAssertFalse(window.closeSession(UUID()))
    }

    /// 重启接回：两边各自接回自己的会话，再按布局里记着的整条标签条的先后排回去。
    func testHeldWindowOrderPutsBothKindsBackInPlace() throws {
        let server = UUID(), sshSession = UUID(), localSession = UUID()
        let single = { (id: UUID) in
            TerminalTabsSnapshot(tabs: [UPaneGroupsSnapshot(root: .leaf(groupIndex: 0),
                                                            groups: [.init(tabs: [id], activeIndex: 0)],
                                                            activeGroupIndex: 0)], activeTab: 0)
        }
        let order = [localSession, sshSession]
        let sshLayout = HeldSessionLayout(revision: 2, tabs: single(sshSession), windowOrder: order)
        let localLayout = HeldSessionLayout(revision: 1, tabs: single(localSession), windowOrder: order)

        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.adoptHeldSessions([SSHSessionRestorer.Session(id: sshSession, serverID: server, title: "web",
                                                                 order: 1, layout: sshLayout)])
        window.local.adopt([(id: localSession, ordinal: 1)], layout: localLayout)

        XCTAssertEqual(window.sessionOrder(), [localSession, sshSession])
        XCTAssertEqual(window.layoutOrder(), order, "写回去的也是这个先后")
    }
}
