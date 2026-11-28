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

    // MARK: 换窗口

    func testMovingASSHTabToAnotherWindowKeepsTheSessionAndReRegistersIt() throws {
        let registry = TerminalSessionRegistry()
        let source = makeWindow(), target = makeWindow()
        let sourceID = UUID(), targetID = UUID()
        source.attach(registry: registry, windowID: sourceID)
        target.attach(registry: registry, windowID: targetID)
        defer {
            source.dispose(registry: registry, windowID: sourceID)
            target.dispose(registry: registry, windowID: targetID)
        }
        let moved = source.ssh.openServer(profileID: UUID(), title: "web")
        source.local.addTab()
        target.local.addTab()
        let pane = try XCTUnwrap(source.ssh.terminalTabs.pane(moved)?.payload)
        let tabID = try XCTUnwrap(source.ssh.terminalTabs.tabID(ofPane: moved))

        XCTAssertTrue(source.moveTab(tabID, to: target, at: .end))

        XCTAssertFalse(source.strip.order.contains(tabID))
        XCTAssertEqual(target.strip.order.last, tabID)
        XCTAssertEqual(target.strip.activeID, tabID, "搬过去的标签成为那个窗口的当前标签")
        XCTAssertTrue(target.ssh.terminalTabs.pane(moved)?.payload === pane, "同一个窗格，没重开")
        XCTAssertNotNil(pane.session.ghostty.view.delegate, "会话没被关掉")
        XCTAssertEqual(pane.registrar?.windowID, targetID, "之后在新窗口名下登记、写保持进程的归属")
    }

    func testMovingALocalTabCarriesItsCodeTabFactoryToTheNewWindow() throws {
        let registry = TerminalSessionRegistry()
        let source = makeWindow(), target = makeWindow()
        let targetID = UUID()
        source.attach(registry: registry, windowID: UUID())
        target.attach(registry: registry, windowID: targetID)
        defer {
            source.dispose(registry: nil, windowID: nil)
            target.dispose(registry: nil, windowID: nil)
        }
        source.local.addTab()
        let codeID = source.local.openCodeTab(directory: "/tmp")
        let code = try XCTUnwrap(source.local.tabs.pane(codeID)?.payload.codeTab)
        let tabID = try XCTUnwrap(source.local.tabs.tabID(ofPane: codeID))

        XCTAssertTrue(source.moveTab(tabID, to: target, at: .end))
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/tmp"))

        let shell = try XCTUnwrap(run.terminal as? LocalShellPane)
        XCTAssertEqual(shell.attributes?.windowID, targetID, "新会话由新窗口建")
        XCTAssertNotNil(target.local.pane(shell.id))
        XCTAssertNil(source.local.pane(shell.id))
    }

    func testMovingWithinTheSameWindowOnlyReorders() throws {
        let window = makeWindow()
        defer { window.dispose(registry: nil, windowID: nil) }
        window.ssh.openServer(profileID: UUID(), title: "web")
        let local = window.local.addTab()
        let localTab = try XCTUnwrap(window.local.tabs.tabID(ofPane: local))
        let first = try XCTUnwrap(window.strip.order.first)

        XCTAssertTrue(window.moveTab(localTab, to: window, at: .before(first)))

        XCTAssertEqual(window.strip.order.first, localTab)
        XCTAssertEqual(window.local.tabs.paneCount, 1)
    }

    func testDroppingATabOnAPaneOfAnotherWindowMergesOnlyTheSameKind() throws {
        let hub = TerminalTabHub()
        let source = makeWindow(), target = makeWindow()
        hub.register(windowID: UUID(), model: source)
        hub.register(windowID: UUID(), model: target)
        defer {
            source.dispose(registry: nil, windowID: nil)
            target.dispose(registry: nil, windowID: nil)
        }
        let sshPane = source.ssh.openServer(profileID: UUID(), title: "web")
        let localPane = source.local.addTab()
        target.ssh.openServer(profileID: UUID(), title: "db")
        let sshTab = try XCTUnwrap(source.ssh.terminalTabs.tabID(ofPane: sshPane))
        let localTab = try XCTUnwrap(source.local.tabs.tabID(ofPane: localPane))
        let targetTab = try XCTUnwrap(target.ssh.terminalTabs.tabs.first)
        let group = try XCTUnwrap(targetTab.groups.activeGroupID)

        targetTab.groups.moveTab(localTab, toGroup: group, zone: .trailing)
        XCTAssertNotNil(source.local.tabs.tab(localTab), "本机标签不能并进 SSH 格子旁边，留在原处")

        targetTab.groups.moveTab(sshTab, toGroup: group, zone: .trailing)
        XCTAssertNil(source.ssh.terminalTabs.tab(sshTab))
        XCTAssertEqual(targetTab.groups.groupCount, 2, "SSH 标签并成那个标签里的一格")
        XCTAssertNotNil(target.ssh.terminalTabs.pane(sshPane))
        XCTAssertEqual(target.strip.order.count, 1)
    }

    func testTearingOffMovesTheTabIntoTheNewWindowAndLeavesALoneTabAlone() throws {
        let hub = TerminalTabHub()
        let source = makeWindow(), torn = makeWindow()
        defer {
            source.dispose(registry: nil, windowID: nil)
            torn.dispose(registry: nil, windowID: nil)
        }
        let lone = source.local.addTab()
        let loneTab = try XCTUnwrap(source.local.tabs.tabID(ofPane: lone))
        XCTAssertNil(hub.prepareTearOff(loneTab, from: source), "只剩一个标签：拖出来还是这个样子，不拖")

        let other = source.ssh.openServer(profileID: UUID(), title: "web")
        let otherTab = try XCTUnwrap(source.ssh.terminalTabs.tabID(ofPane: other))
        let windowID = try XCTUnwrap(hub.prepareTearOff(otherTab, from: source))
        XCTAssertTrue(hub.claimTearOff(windowID: windowID, into: torn))

        XCTAssertEqual(torn.strip.order, [otherTab])
        XCTAssertEqual(source.strip.order, [loneTab])
        XCTAssertFalse(hub.claimTearOff(windowID: windowID, into: torn), "只认领一次")
    }

    func testMovingATabHandsItsOpenDocumentToTheNewWindow() async throws {
        let source = makeWindow(), target = makeWindow()
        defer {
            source.dispose(registry: nil, windowID: nil)
            target.dispose(registry: nil, windowID: nil)
        }
        let mock = MockSFTP()
        try await mock.write("/srv/plan.md", data: Data("# Plan".utf8))
        source.ssh.makeFileProvider = { _ in mock }
        let serverID = UUID()
        let tab = source.ssh.openServer(profileID: serverID, title: "web")
        let session = try XCTUnwrap(source.ssh.terminalTabs.pane(tab)?.payload.id)
        await source.ssh.openInTerminalArea("/srv/plan.md", serverID: serverID, besidePane: session)
        let buffer = try XCTUnwrap(source.ssh.terminalTabs.panes.compactMap(\.payload.fileBuffer).first)
        let tabID = try XCTUnwrap(source.ssh.terminalTabs.tabID(ofPane: tab))

        XCTAssertTrue(source.moveTab(tabID, to: target, at: .end))

        XCTAssertFalse(source.ssh.filePreviewModel.owns(buffer.id))
        XCTAssertTrue(target.ssh.filePreviewModel.isDetached(buffer.id), "⌘S、自动保存、关窗前存都归新窗口")
        XCTAssertEqual(target.ssh.terminalTabs.tabs.first?.groups.groupCount, 2, "文件那一格跟着标签过去")
    }
}
