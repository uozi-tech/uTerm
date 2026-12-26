import UPaneGroups
import UPaneTree
import XCTest
@testable import uTerm

/// 旧版的 Code 把会话跑在终端里。升级之后第一次打开：那些会话照普通终端标签页接回（一个不少，不开 Code 窗口），记着它是
/// 哪个会话；它没退出之前 Code 里不能再接着同一份记录写；再重启一次也还记得。
///
/// 不碰 holder：会话的归属直接交给恢复器（`distribute` / `ingest`），shell 不起、SSH 不连。真的接一遍见
/// `CodeTabHolderRestoreTests`。
@MainActor
final class CodeWindowRestoreTests: XCTestCase {
    private func run(_ session: UUID, id: String?, preset: String? = nil) -> CodeRunRecord {
        CodeRunRecord(session: session, tool: .claude, sessionID: id, directory: "/Users/me/shop",
                      startedAt: Date(timeIntervalSince1970: 1_800_000_000), marker: "abcd1234", presetSessionID: preset)
    }

    /// 旧版写的布局：树里只有终端标签和 Code 标签页自己的 id，会话记在 `codeTabs` 里；Code 窗口写的还带着 `windowRole`。
    private func oldLayout(tabs: [UUID], code: UUID, host: UUID? = nil, runs: [CodeRunRecord], isCodeWindow: Bool = false) throws -> HeldSessionLayout {
        let layout = HeldSessionLayout(
            revision: 1,
            tabs: TerminalTabsSnapshot(tabs: [UPaneGroupsSnapshot(root: .leaf(groupIndex: 0), groups: [.init(tabs: tabs, activeIndex: 0)],
                                                                  activeGroupIndex: 0)], activeTab: 0),
            codeTabs: [CodeTabRecord(id: code, host: host, hostName: "web", directory: "/Users/me/shop", runs: runs)])
        guard isCodeWindow else { return layout }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(layout)) as? [String: Any])
        object["windowRole"] = "code"
        return try JSONDecoder().decode(HeldSessionLayout.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func key(_ id: String) -> AgentSessionWriters.Key { .init(tool: .claude, sessionID: id) }

    func testLocalSessionsComeBackAsTerminalTabs() throws {
        let window = UUID(), shell = UUID(), code = UUID(), known = UUID(), fresh = UUID()
        let (knownID, freshID) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        let layout = try oldLayout(tabs: [shell, code], code: code, runs: [run(known, id: knownID), run(fresh, id: nil, preset: freshID)])
        let restorer = LocalShellRestorer(gateTimeout: .milliseconds(10))
        restorer.distribute([shell, known, fresh].enumerated().map { ($1, LocalShellSessionAttributes(windowID: window, ordinal: $0 + 1, layout: layout)) })

        let model = LocalShellWindowModel(startShell: { _ in })
        XCTAssertTrue(restorer.adoptPending(windowID: window, into: model))
        XCTAssertEqual(model.tabs.tabs.count, 3, "各是一个标签页")
        XCTAssertEqual(Set(model.panes.map(\.id)), [shell, known, fresh], "一个不少")
        XCTAssertNil(model.tabs.panes.first { $0.payload.codeTab != nil }, "不把 Code 开在终端窗口里")
        XCTAssertEqual(model.active?.id, shell, "前台还是原来那个")
        XCTAssertNil(model.pane(shell)?.agentRun)
        for id in [knownID, freshID] { XCTAssertTrue(AgentSessionWriters.shared.isTerminalWriting(key(id)), "它还在写") }

        // 又退出了一次：归属里记着，不靠旧布局。
        let saved = try XCTUnwrap(model.pane(known)).agentRun
        let attributes = LocalShellSessionAttributes(windowID: window, ordinal: 1, agentRun: saved)
        model.disposeAll()
        XCTAssertFalse(AgentSessionWriters.shared.isTerminalWriting(key(knownID)), "终端关了就不占着")
        let decoded = try JSONDecoder().decode(LocalShellSessionAttributes.self, from: JSONEncoder().encode(attributes))
        let second = LocalShellWindowModel(startShell: { _ in })
        LocalShellRestorer.adopt([(known, decoded)], windowID: window, into: second)
        XCTAssertTrue(AgentSessionWriters.shared.isTerminalWriting(key(knownID)))
        second.disposeAll()
    }

    /// 旧版单独的 Code 窗口：开成一扇终端窗口。
    func testOldCodeWindowComesBackAsATerminalWindow() throws {
        let window = UUID(), code = UUID(), a = UUID(), b = UUID()
        let layout = try oldLayout(tabs: [code], code: code, runs: [run(a, id: nil), run(b, id: nil)], isCodeWindow: true)
        let model = LocalShellWindowModel(startShell: { _ in })
        LocalShellRestorer.adopt([(a, .init(windowID: window, ordinal: 1, layout: layout)), (b, .init(windowID: window, ordinal: 2, layout: layout))],
                                 windowID: window, into: model)
        XCTAssertEqual(model.tabs.panes.map(\.id), [a, b])
        XCTAssertEqual(model.panes.compactMap(\.agentRun?.session), [a, b])
        model.disposeAll()
    }

    /// SSH 主机上的：按主机分开记，别的主机上同一个 ID 不受影响。
    func testSSHSessionsComeBackAsTerminalTabs() throws {
        let window = UUID(), server = UUID(), code = UUID(), terminal = UUID(), session = UUID(), id = UUID().uuidString.lowercased()
        let layout = try oldLayout(tabs: [terminal, code], code: code, host: server, runs: [run(session, id: id)])
        let restorer = SSHSessionRestorer(gateTimeout: .milliseconds(10))
        restorer.ingest([terminal, session].enumerated().map { index, id in
            (id, SSHSessionAttributes(windowID: window, windowKind: TerminalWindowKind.terminal, serverID: server, title: "web",
                                      order: Double(index), layout: layout))
        })
        let workspace = WorkspaceModel()
        workspace.adoptHeldSessions(restorer.takePending(windowID: window))
        defer { workspace.dispose() }
        XCTAssertEqual(workspace.terminalPanes.map(\.id), [terminal, session])
        XCTAssertEqual(workspace.terminalPanes.last?.agentRun?.sessionID, id)
        XCTAssertTrue(AgentSessionWriters.server(server).isTerminalWriting(key(id)))
        XCTAssertFalse(AgentSessionWriters.shared.isTerminalWriting(key(id)))
        // 程序退出了（终端还开着）：Code 里就能接着聊。
        workspace.terminalPanes.last?.session.trackedRun?.phase = .finished(0)
        XCTAssertFalse(AgentSessionWriters.server(server).isTerminalWriting(key(id)))
    }

    /// 旧布局里的 `codeTabs` 只读：新写的布局里没有 Code 会话。
    func testNewLayoutsCarryNoCodeSessions() throws {
        let window = TerminalWindowModel(role: .code(.local))
        window.local.openCodeTab(directory: "/tmp")
        XCTAssertNil(window.local.tabs.panes.first.flatMap(LocalShellWindowModel.layoutTabID))
        window.dispose(registry: nil, windowID: nil)
    }
}
