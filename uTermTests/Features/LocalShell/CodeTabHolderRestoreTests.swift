import XCTest
@testable import uTerm

/// 端到端：Code 里真的起本机 shell（真的 `uterm-holder` + 登录 shell）跑命令，模拟 App 重启（断开连接、丢掉整个
/// 窗口模型，按保持进程里存的归属重建），会话回到这台 Mac 的 Code 窗口里（旧版终端窗口里的 Code 标签页写的布局、
/// Code 窗口写的布局都是）；App 不在时跑完了的那条命令，接回后认出来并收尾。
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

    /// 和 `LocalShellPane.start()` 一样：连上之后把归属写进保持进程，只是用测试的命名空间。
    private func model(windowID: UUID) -> LocalShellWindowModel {
        let model = LocalShellWindowModel(startShell: { [weak self] pane in
            guard let self else { return }
            self.sessionIDs.insert(pane.id)
            let backend = LocalShellBackend(client: self.client, namespace: Self.namespace, sessionID: pane.id,
                                            directory: pane.workingDirectory, columns: 80, rows: 24)
            Task {
                await pane.session.connect(using: backend)
                if let attributes = pane.attributes, let data = try? JSONEncoder().encode(attributes) {
                    await backend.setAttributes(data)
                }
            }
        })
        model.attach(TerminalSessionRegistrar(registry: TerminalSessionRegistry(), windowID: windowID,
                                              windowKind: TerminalWindowKind.terminal))
        return model
    }

    private func wait(timeout: TimeInterval = 15, for condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await condition()
    }

    private func stored(_ id: UUID) async -> LocalShellSessionAttributes? {
        guard let reply = await HolderProbe.hello(id, client: client, namespace: Self.namespace) else { return nil }
        return try? JSONDecoder().decode(LocalShellSessionAttributes.self, from: Data(reply.attributes))
    }

    /// 旧版（Code 还是终端窗口里的标签页）写的布局：窗口里只有 Code 标签页，重启后开回这台 Mac 的 Code 窗口（沿用原来的
    /// 窗口 id），不开终端窗口，会话一个不少。
    func test_code_tab_runs_come_back_into_the_code_tab_after_restart() async throws {
        let windowID = UUID()
        let directory = NSTemporaryDirectory()
        let before = model(windowID: windowID)
        let codeID = before.openCodeTab(directory: directory)
        let code = try XCTUnwrap(before.tabs.pane(codeID)?.payload.codeTab)
        // 一个一直在跑，一个在 App 不在时跑完。
        let long = try XCTUnwrap(code.startNewSession(tool: .claude, command: "sleep 600", directory: directory))
        let short = try XCTUnwrap(code.startNewSession(tool: .codex, command: "sleep 4", directory: directory))
        let longPane = try XCTUnwrap(before.pane(long.id)), shortPane = try XCTUnwrap(before.pane(short.id))
        for pane in [longPane, shortPane] {
            let running = await wait { await pane.session.foregroundActivity() == .running("sleep") }
            XCTAssertTrue(running, "命令没在 Code 标签页的 shell 里跑起来")
        }
        let written = await wait {
            for id in [long.id, short.id] {
                guard let layout = await self.stored(id)?.layout,
                      layout.tree.groups.first?.tabs == [codeID],
                      layout.codeTabs?.first?.runs.map(\.session) == [long.id, short.id],
                      layout.codeTabs?.first?.runs.allSatisfy({ $0.marker != nil }) == true else { return false }
            }
            return true
        }
        XCTAssertTrue(written, "布局（含 Code 标签页）没写进保持进程")

        // App 退出：只断开，shell 留着（同 `TerminalQuitPolicy`）；整个窗口模型丢掉。
        for pane in [longPane, shortPane] {
            await (pane.session.backend as? LocalShellBackend)?.detach()
            pane.session.detach()
        }
        // App 不在的这段时间里，短的那条命令跑完、回到提示符（shell 还在）。
        try await Task.sleep(for: .seconds(5))

        let restorer = LocalShellRestorer(client: client, namespace: Self.namespace, gateTimeout: .milliseconds(50),
                                          reopenDelay: .milliseconds(10))
        var openedTerminals: [UUID] = [], openedCode: [CodeWindowHost: UUID] = [:]
        restorer.install(openWindow: { id, _ in openedTerminals.append(id) },
                         openCodeWindow: { host, id in openedCode[host] = id })
        await restorer.restore()
        XCTAssertTrue(openedTerminals.isEmpty, "不开终端窗口")
        XCTAssertEqual(openedCode, [.local: windowID], "开这台 Mac 的 Code 窗口，沿用原来的窗口 id")
        let terminalSide = model(windowID: windowID)
        XCTAssertFalse(restorer.adoptPending(windowID: windowID, into: terminalSide), "终端窗口领不到")
        terminalSide.disposeAll()
        let window = TerminalWindowModel(local: model(windowID: windowID), role: .code(.local))
        let after = window.local
        XCTAssertTrue(restorer.adoptPendingCode(windowID: windowID, into: after))

        XCTAssertEqual(after.tabs.panes.map(\.id), [codeID], "Code 回来了，里面的会话没变成普通标签页")
        let back = try XCTUnwrap(after.tabs.pane(codeID)?.payload.codeTab)
        XCTAssertEqual(back.runs.map(\.id), [long.id, short.id], "会话回到 Code 里")
        XCTAssertEqual(back.runs.map(\.tool), [.claude, .codex])

        let ended = await wait { back.runs.first { $0.id == short.id }?.terminal.codeCommandHasEnded == true }
        XCTAssertTrue(ended, "App 不在时跑完的命令：接回后认出来")
        let longPaneAfter = try XCTUnwrap(after.pane(long.id))
        let stillRunning = await wait { await longPaneAfter.session.foregroundActivity() == .running("sleep") }
        XCTAssertTrue(stillRunning, "还在跑的那个接回的是同一个 shell")
        XCTAssertFalse(longPaneAfter.codeCommandHasEnded, "还在跑的不能被当成结束")
        back.checkRuns()
        // 这里没有列表（不知道有没有对话记录）：跑完的标成已结束、终端留着（见 `CodeTabRunExitTests`），还在跑的照跑。
        XCTAssertEqual(back.runs.map(\.id), [long.id, short.id])
        XCTAssertEqual(back.runs.map(\.isEnded), [false, true], "跑完的收尾，还在跑的留着")
        XCTAssertEqual(back.runningCount, 1)

        window.dispose(registry: nil, windowID: nil)
    }

    /// 假的编码工具：经 OSC 7501 报一次状态（同 Claude Code 报的样子），然后一直跑着。
    private static func reporting(_ state: String) -> String {
        "printf '\\033]7501;state=\(state):app=claude-code\\033\\\\'; sleep 600"
    }

    /// 侧栏那一行上的状态（「运行中」「空闲」……）跟着会话接回来：Claude Code 只在状态变化时报，接回之后不会为此再报一次，
    /// 重启前报过什么，接回后那一行上就还是什么。「空闲」（做完一轮、停在输入框等人）也要写出来：它不上终端标签的圆点，
    /// 但侧栏这一行没报过状态时什么都不写，不能和「空闲」混在一起。
    ///
    /// 这一条用 Code 窗口写的布局（`windowRole`）：接回到 Code 窗口。
    func test_reported_program_status_comes_back_with_the_run() async throws {
        let windowID = UUID()
        let directory = NSTemporaryDirectory()
        let before = model(windowID: windowID)
        before.setHeldWindowRole(HeldSessionLayout.codeWindowRole)
        let codeID = before.openCodeTab(directory: directory)
        let code = try XCTUnwrap(before.tabs.pane(codeID)?.payload.codeTab)
        let working = try XCTUnwrap(code.startNewSession(tool: .claude, command: Self.reporting("working"),
                                                         directory: directory))
        let idle = try XCTUnwrap(code.startNewSession(tool: .claude, command: Self.reporting("idle"),
                                                      directory: directory))
        let expected: [UUID: ProgramState] = [working.id: .working, idle.id: .idle]

        func states(_ code: CodeTabModel) -> [UUID: ProgramState] {
            var result: [UUID: ProgramState] = [:]
            for run in code.runs {
                if case .program(let record) = run.status { result[run.id] = record.state }
            }
            return result
        }
        let reported = await wait { states(code) == expected }
        XCTAssertTrue(reported, "重启前侧栏那一行上的状态不对：\(states(code))")

        let written = await wait {
            for id in [working.id, idle.id] {
                guard let layout = await self.stored(id)?.layout, layout.isCodeWindow,
                      layout.codeTabs?.first?.runs.map(\.session) == [working.id, idle.id] else { return false }
            }
            return true
        }
        XCTAssertTrue(written, "布局（含 Code 标签页）没写进保持进程")

        let panes = try [working.id, idle.id].map { try XCTUnwrap(before.pane($0)) }
        for pane in panes {
            await (pane.session.backend as? LocalShellBackend)?.detach()
            pane.session.detach()
        }

        let restorer = LocalShellRestorer(client: client, namespace: Self.namespace, gateTimeout: .milliseconds(50),
                                          reopenDelay: .milliseconds(10))
        var openedCode: [CodeWindowHost: UUID] = [:]
        restorer.install(openWindow: { _, _ in XCTFail("不开终端窗口") },
                         openCodeWindow: { host, id in openedCode[host] = id })
        await restorer.restore()
        XCTAssertEqual(openedCode, [.local: windowID])
        let window = TerminalWindowModel(local: model(windowID: windowID), role: .code(.local))
        XCTAssertTrue(restorer.adoptPendingCode(windowID: windowID, into: window.local))
        let back = try XCTUnwrap(window.local.tabs.pane(codeID)?.payload.codeTab)
        XCTAssertEqual(back.runs.map(\.id), [working.id, idle.id])

        let restored = await wait { states(back) == expected }
        XCTAssertTrue(restored, "接回后侧栏那一行上的状态丢了：\(states(back))")

        window.dispose(registry: nil, windowID: nil)
    }
}
