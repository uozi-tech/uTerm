import XCTest
@testable import uTerm

/// 端到端：旧版 Code 在保持进程里留下的会话（真的 `uterm-holder` + 登录 shell，归属照旧版的样子写），这一版打开之后接回成
/// 普通终端标签页，接的是同一个 shell；还在跑的占着那份记录，App 不在时跑完的不占。
///
/// 会话放在测试自己的命名空间里（同 `LocalShellHolderIntegrationTests`），不碰正式版与开发版的会话。
@MainActor
final class CodeTabHolderRestoreTests: XCTestCase {
    private static let namespace = "integration-test"
    private let client = LocalShellAgentClient()
    private var sessionIDs: Set<UUID> = []

    override func tearDown() async throws {
        for id in sessionIDs { await HolderProbe.terminate(id, client: client, namespace: Self.namespace) }
        client.invalidate()
        try await super.tearDown()
    }

    /// 和 `LocalShellPane.start()` 一样，只是用测试的命名空间；归属由 `attributes` 给（写成旧版的样子）。
    private func model(attributes: ((UUID) -> LocalShellSessionAttributes?)? = nil) -> LocalShellWindowModel {
        LocalShellWindowModel(startShell: { [weak self] pane in
            guard let self else { return }
            self.sessionIDs.insert(pane.id)
            let backend = LocalShellBackend(client: self.client, namespace: Self.namespace, sessionID: pane.id,
                                            directory: pane.workingDirectory, columns: 80, rows: 24)
            Task {
                await pane.session.connect(using: backend)
                if let stored = attributes?(pane.id), let data = try? JSONEncoder().encode(stored) { await backend.setAttributes(data) }
            }
        })
    }

    private func wait(timeout: TimeInterval = 15, for condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await condition()
    }

    func testOldCodeSessionsComeBackAsTerminals() async throws {
        let windowID = UUID(), codeID = UUID()
        let ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        var runs: [CodeRunRecord] = []
        let before = model { id in
            LocalShellSessionAttributes(windowID: windowID, ordinal: (runs.firstIndex { $0.session == id } ?? 0) + 1, layout: HeldSessionLayout(
                revision: 1, tabs: .init(tabs: [.init(root: .leaf(groupIndex: 0), groups: [.init(tabs: [codeID], activeIndex: 0)], activeGroupIndex: 0)], activeTab: 0),
                codeTabs: [CodeTabRecord(id: codeID, host: nil, hostName: nil, directory: "/tmp", runs: runs)]))
        }
        let sessions = [before.addTab(directory: "/tmp"), before.addTab(directory: "/tmp")]
        runs = zip(sessions, ids).map { CodeRunRecord(session: $0, tool: .claude, sessionID: $1, directory: "/tmp", startedAt: Date()) }
        let panes = try sessions.map { try XCTUnwrap(before.pane($0)) }
        // 一个一直在跑，一个在 App 不在时跑完。
        for (pane, command) in zip(panes, ["sleep 600", "sleep 4"]) {
            pane.session.startTrackedRun(command)
            let running = await wait { await pane.session.foregroundActivity() == .running("sleep") }
            XCTAssertTrue(running, "命令没跑起来")
        }
        let written = await wait {
            for id in sessions {
                guard let reply = await HolderProbe.hello(id, client: self.client, namespace: Self.namespace),
                      let stored = try? JSONDecoder().decode(LocalShellSessionAttributes.self, from: Data(reply.attributes)),
                      stored.layout?.codeTabs?.first?.runs.count == 2 else { return false }
            }
            return true
        }
        XCTAssertTrue(written, "归属没写进保持进程")

        // App 退出：只断开，shell 留着。
        for pane in panes {
            await (pane.session.backend as? LocalShellBackend)?.detach()
            pane.session.detach()
        }
        try await Task.sleep(for: .seconds(5))

        let restorer = LocalShellRestorer(client: client, namespace: Self.namespace, gateTimeout: .milliseconds(50), reopenDelay: .milliseconds(10))
        var opened: Set<UUID> = []
        restorer.install(openWindow: { id, _ in opened.insert(id) })
        await restorer.restore()
        XCTAssertEqual(opened, [windowID], "开回原来那扇窗口")
        let after = model()
        XCTAssertTrue(restorer.adoptPending(windowID: windowID, into: after))
        XCTAssertEqual(after.panes.map(\.id), sessions)

        func isWriting(_ index: Int) -> Bool { AgentSessionWriters.shared.isTerminalWriting(.init(tool: .claude, sessionID: ids[index])) }
        let same = await wait { await after.pane(sessions[0])?.session.foregroundActivity() == .running("sleep") }
        XCTAssertTrue(same, "接回的是同一个 shell")
        let released = await wait { !isWriting(1) }
        XCTAssertTrue(released, "App 不在时跑完的：不占着")
        XCTAssertTrue(isWriting(0), "还在跑的占着")
        after.disposeAll()
    }
}
