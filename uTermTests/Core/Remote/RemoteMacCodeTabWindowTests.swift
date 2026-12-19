import XCTest
@testable import uTerm

/// Mac 控制 Mac：那台 Mac 的 Code（63 号消息）在这台 Mac 上是那台 Mac 的 Code 窗口（`isCodeWindow`）：连上就开出 Code，
/// 会话进出、标题、结束跟着那台 Mac，不接管它的终端。终端窗口里那台 Mac 的标签不开 Code、Code 里的会话也不各开终端标签；
/// 「移到终端窗口」的会话在终端窗口里成了终端标签、放到前台；推回 Mac 的顺序里只有会话；老 Mac（不报 Code、不认文件请求）
/// 照旧散标签，Code 窗口里没有 Code。
/// 不连真 Mac：列表与 Code 标签页直接交给 `RemoteMacClient`（`receiveSessions` / `receiveCodeTabs`），握手能力与 64 / 8 号
/// 消息由 `RemoteMacCodeTabHooks` 换成记下来的。
@MainActor
final class RemoteMacCodeTabWindowTests: XCTestCase {
    private var started: [UUID] = []
    private var performed: [RemoteCodeTabAction] = []
    private var ended: [UUID] = []
    private var reply: UUID?
    private var supportsActions = true

    private func macClient() -> RemoteMacClient {
        RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }

    /// `codeWindow`：那台 Mac 的 Code 窗口（缺省）；false = 终端窗口里那台 Mac 的标签。
    private func makeModel(_ client: RemoteMacClient, supported: Bool = true, codeWindow: Bool = true) -> RemoteMacWindowModel {
        let hooks = RemoteMacCodeTabHooks(
            isSupported: { _ in supported },
            supportsActions: { [unowned self] _ in supportsActions },
            perform: { [unowned self] _, action in
                performed.append(action)
                guard let reply else { throw RemoteAttachError.rejected("做不成") }
                return reply
            },
            end: { [unowned self] _, session in ended.append(session) })
        let model = RemoteMacWindowModel(client: client, isCodeWindow: codeWindow, codeHooks: hooks) { [unowned self] in
            started.append($0.id)
        }
        addTeardownBlock { @MainActor in model.disposeAll() }
        return model
    }

    private func session(_ id: UUID, order: Int) -> RemoteSessionInfo {
        RemoteSessionInfo(id: id, serverID: RemoteConstants.localShellServerID, serverName: "本机", title: "zsh",
                          windowKind: "terminal", order: order)
    }

    private func run(_ id: UUID, title: String? = nil, ended: Date? = nil) -> RemoteCodeTabInfo.Run {
        RemoteCodeTabInfo.Run(session: id, tool: AgentHistoryTool.claude.rawValue, directory: "/Users/me/app",
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), sessionID: nil, path: nil,
                              title: title, endedAt: ended)
    }

    private func codeTab(_ id: UUID, runs: [RemoteCodeTabInfo.Run], slot: Int?, selected: UUID? = nil) -> RemoteCodeTabInfo {
        RemoteCodeTabInfo(id: id, serverID: RemoteConstants.localShellServerID, serverName: "本机", directory: "/Users/me/app",
                          slot: slot, runs: runs, selectedRun: selected, selectedRecord: nil)
    }

    /// 那台 Mac 推来一轮：先 Code、再会话列表（同真 Mac 的先后）。
    private func mac(_ client: RemoteMacClient, sessions: [UUID], codeTabs: [RemoteCodeTabInfo]?) {
        if let codeTabs { client.receiveCodeTabs(RemoteCodeTabsUpdate(tabs: codeTabs)) }
        client.receiveSessions(sessions.enumerated().map { session($1, order: $0) })
    }

    private func follow(_ model: RemoteMacWindowModel, _ client: RemoteMacClient) {
        model.follow(client.listedSessionIDs, order: client.sessions.macTabOrder)
    }

    /// 终端标签接着的会话（不含 Code）。
    private func loose(_ model: RemoteMacWindowModel) -> [UUID] {
        model.panes.filter { $0.codeTab == nil }.map(\.id)
    }

    private func code(_ model: RemoteMacWindowModel) throws -> CodeTabModel {
        try XCTUnwrap(model.codePane?.codeTab)
    }

    // MARK: - 接管

    func testCodeWindowMirrorsTheCodeTabAndTakesNoTerminals() throws {
        let client = macClient()
        let (shell, inCode, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [shell, inCode], codeTabs: [codeTab(macTab, runs: [run(inCode, title: "修登录页")], slot: 1)])
        let model = makeModel(client)
        model.takeOver()

        XCTAssertEqual(loose(model), [], "Code 窗口不接管终端")
        let code = try code(model)
        XCTAssertEqual(code.remote?.macTabID, macTab)
        XCTAssertEqual(code.runs.map(\.id), [inCode])
        XCTAssertEqual(code.runs.first?.isMirrored, true)
        XCTAssertEqual(code.title(of: try XCTUnwrap(code.runs.first)), "修登录页", "标题用那台 Mac 侧栏上的")
        XCTAssertEqual(started, [inCode], "只接入 Code 里的那个")
        XCTAssertEqual(model.active?.id, model.codePane?.id, "Code 在前台")
        XCTAssertEqual(model.layout, [[]], "Code 不在那台 Mac 的标签顺序里")

        // 同一份再推一次：什么都不动。
        started = []
        follow(model, client)
        XCTAssertTrue(started.isEmpty)
        XCTAssertEqual(code.runs.map(\.id), [inCode])
    }

    /// 终端窗口里那台 Mac 的标签：接管终端，不开 Code（不自动弹出 Code 窗口），Code 里的会话也不另开终端标签；
    /// 标题栏的「Code」入口带着在跑的个数。
    func testTerminalWindowLeavesCodeRunsOutAndOpensNoCode() throws {
        let client = macClient()
        let (shell, inCode, ended, macTab) = (UUID(), UUID(), UUID(), UUID())
        mac(client, sessions: [shell, inCode],
            codeTabs: [codeTab(macTab, runs: [run(inCode), run(ended, ended: Date())], slot: 0)])
        let model = makeModel(client, codeWindow: false)
        model.takeOver()
        XCTAssertEqual(loose(model), [shell], "Code 里的会话不另开终端标签")
        XCTAssertNil(model.codePane, "不开 Code")
        XCTAssertEqual(started, [shell])
        XCTAssertEqual(model.layout, [[shell]])
        XCTAssertEqual(model.runningCodeSessions, 1, "入口上的个数只算在跑的")

        // slot 怎么报都一样：终端窗口里没有 Code。
        mac(client, sessions: [shell, inCode], codeTabs: [codeTab(macTab, runs: [run(inCode)], slot: 1)])
        follow(model, client)
        XCTAssertNil(model.codePane)
        XCTAssertEqual(loose(model), [shell])
    }

    /// Code 窗口里只有 Code 一格，那台 Mac 报的位置（`slot`，老 Mac 还会报）不管。
    func testCodeWindowIgnoresTheSlot() throws {
        let client = macClient()
        let (a, b, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [a, b], codeTabs: [codeTab(macTab, runs: [], slot: 0)])
        let model = makeModel(client)
        model.takeOver()
        let codeID = try XCTUnwrap(model.codePane?.id)
        XCTAssertEqual(model.tabs.panes.map(\.id), [codeID])

        mac(client, sessions: [a, b], codeTabs: [codeTab(macTab, runs: [], slot: 1)])
        follow(model, client)
        XCTAssertEqual(model.tabs.panes.map(\.id), [codeID])
    }

    func testFollowAddsUpdatesAndRemovesRuns() throws {
        let client = macClient()
        let (shell, a, b, macTab) = (UUID(), UUID(), UUID(), UUID())
        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [run(a)], slot: 1)])
        let model = makeModel(client)
        model.takeOver()
        let code = try code(model)

        // 新会话：Code 里先报了、列表还没到——等列表到了再加。
        client.receiveCodeTabs(RemoteCodeTabsUpdate(tabs: [codeTab(macTab, runs: [run(a), run(b)], slot: 1)]))
        follow(model, client)
        XCTAssertEqual(code.runs.map(\.id), [a])
        mac(client, sessions: [shell, a, b], codeTabs: nil)
        follow(model, client)
        XCTAssertEqual(code.runs.map(\.id), [a, b])
        XCTAssertEqual(loose(model), [])

        // 改名、结束：照 Mac 改。
        let endedAt = Date(timeIntervalSince1970: 1_800_000_500)
        mac(client, sessions: [shell, a, b],
            codeTabs: [codeTab(macTab, runs: [run(a, title: "新名字", ended: endedAt), run(b)], slot: 1)])
        follow(model, client)
        let first = try XCTUnwrap(code.runs.first { $0.id == a })
        XCTAssertEqual(code.title(of: first), "新名字")
        XCTAssertEqual(first.endedAt, endedAt)
        XCTAssertEqual(code.runningCount, 1)

        // Mac 上关掉 b：拿掉。
        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [run(a, ended: endedAt)], slot: 1)])
        follow(model, client)
        XCTAssertEqual(code.runs.map(\.id), [a])
        XCTAssertEqual(loose(model), [])

        // Mac 上的 Code 没了：Code 窗口里的 Code 留着、只停镜像（Mac 上再开 Code 时又接上）。
        mac(client, sessions: [shell], codeTabs: [])
        follow(model, client)
        XCTAssertNotNil(model.codePane)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertNil(code.remote?.macTabID)
        XCTAssertEqual(loose(model), [])
        mac(client, sessions: [shell], codeTabs: [codeTab(macTab, runs: [], slot: 0)])
        follow(model, client)
        XCTAssertEqual(code.remote?.macTabID, macTab, "又接上")
    }

    /// 「移到终端窗口」（或者 Mac 上自己挪）：请那台 Mac 挪；会话离开 Code，在终端窗口里那台 Mac 的标签里开成终端标签、
    /// 开出来时放到前台（Code 窗口经 `CodeWindowRouter.revealRemoteSession` 叫终端窗口的那一个 `bringToFront`）。
    func testRunMovedToATabBecomesATerminalTabInFront() async throws {
        let client = macClient()
        let (shell, a, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [run(a)], slot: 1)])
        let model = makeModel(client)
        let terminals = makeModel(client, codeWindow: false)
        model.takeOver()
        terminals.takeOver()
        let code = try code(model)
        XCTAssertEqual(loose(terminals), [shell])

        reply = a
        model.moveCodeRunToTab(a)
        await code.remote?.lastAction?.value
        XCTAssertEqual(performed.map(\.knownAction), [.moveToTab])
        XCTAssertEqual(performed.first?.session, a)
        XCTAssertEqual(performed.first?.tab, macTab)
        XCTAssertEqual(code.runs.map(\.id), [a], "Mac 推来新的 Code 之前不动")
        terminals.bringToFront(a)

        started = []
        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [], slot: 1)])
        follow(model, client)
        follow(terminals, client)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(loose(model), [], "Code 窗口里不开")
        XCTAssertEqual(loose(terminals), [shell, a])
        XCTAssertEqual(started, [a], "在终端窗口里开成终端标签、重新接入")
        XCTAssertEqual(terminals.active?.id, a, "放到前台")
    }

    /// Code 窗格关掉（Code 窗口没有标签条，只有关窗口时会这样）：只断开，不请 Mac 结束会话、不挪会话。
    func testClosingTheCodePaneOnlyStopsMirroring() throws {
        let client = macClient()
        let (shell, a, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [run(a)], slot: 1)])
        let model = makeModel(client)
        model.takeOver()
        XCTAssertTrue(model.close(try XCTUnwrap(model.codePane?.id)))
        XCTAssertTrue(ended.isEmpty, "Mac 上的会话照常跑")
        XCTAssertTrue(performed.isEmpty)
        XCTAssertEqual(loose(model), [], "里面的会话也不开成终端标签")

        // 再打开：又开出来。
        model.disposeAll()
        model.takeOver()
        XCTAssertNotNil(model.codePane)
        XCTAssertEqual(try code(model).runs.map(\.id), [a])
    }

    /// 那台 Mac 上还没有 Code：Code 窗口照样开出 Code；那台 Mac 有了 Code 就接上它，Mac 上那个没了，这个留着、只停镜像。
    func testCodeWindowBindsToTheMacsCodeAndStaysWhenItGoes() throws {
        let client = macClient()
        let (shell, a, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [shell], codeTabs: [])
        let model = makeModel(client)
        model.takeOver()
        XCTAssertTrue(model.offersCodeTab)
        let id = try XCTUnwrap(model.codePane?.id, "连上就开出 Code")
        XCTAssertEqual(model.active?.id, id)
        XCTAssertNil(try code(model).remote?.macTabID, "那台 Mac 上还没有 Code")
        XCTAssertEqual(model.openCodeTab(), id, "已经开着就切过去")

        mac(client, sessions: [shell, a], codeTabs: [codeTab(macTab, runs: [run(a)], slot: 0)])
        follow(model, client)
        let code = try code(model)
        XCTAssertEqual(model.codePane?.id, id, "接上这个，不另开")
        XCTAssertEqual(code.remote?.macTabID, macTab)
        XCTAssertEqual(code.runs.map(\.id), [a])
        XCTAssertEqual(loose(model), [])
        XCTAssertEqual(model.tabs.panes.map(\.id), [id])

        mac(client, sessions: [shell], codeTabs: [])
        follow(model, client)
        XCTAssertEqual(model.codePane?.id, id, "留着")
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertNil(code.remote?.macTabID)
    }

    /// 终端窗口里用户拖过标签：请那台 Mac 照着排的顺序里只有会话（Code 不在这里）。
    func testOrderPushedToTheMacLeavesOutTheCodeTab() throws {
        let client = macClient()
        let (a, b, inCode, macTab) = (UUID(), UUID(), UUID(), UUID())
        mac(client, sessions: [a, inCode, b], codeTabs: [codeTab(macTab, runs: [run(inCode)], slot: 1)])
        let model = makeModel(client, codeWindow: false)
        model.takeOver()
        let before = model.layout
        XCTAssertEqual(before, [[a, b]])

        let tab = { (pane: UUID) in try XCTUnwrap(model.tabs.tabID(ofPane: pane)) }
        model.tabs.moveTab(try tab(b), to: .before(try tab(a)))
        XCTAssertEqual(model.layout, [[b, a]])
        XCTAssertEqual(model.macOrderPushes(from: before), [[b, a]])
    }

    /// 那台 Mac 不报 Code、或者不认文件请求：终端窗口里照旧每个会话一个终端标签；Code 窗口里没有 Code 可开（窗口里写
    /// 「不支持 Code」，认得文件请求的给「查看历史会话」）。
    func testMacWithoutCodeTabSupportKeepsLooseTabs() {
        let client = macClient()
        let (shell, inCode, macTab) = (UUID(), UUID(), UUID())
        mac(client, sessions: [shell, inCode], codeTabs: [codeTab(macTab, runs: [run(inCode)], slot: 1)])
        let model = makeModel(client, supported: false, codeWindow: false)
        model.takeOver()
        XCTAssertNil(model.codePane)
        XCTAssertEqual(loose(model), [shell, inCode])
        XCTAssertFalse(model.offersCodeTab)
        XCTAssertEqual(model.layout, [[shell, inCode]])
        XCTAssertEqual(model.runningCodeSessions, 0)

        let codeWindow = makeModel(client, supported: false)
        codeWindow.takeOver()
        XCTAssertNil(codeWindow.codePane)
        XCTAssertEqual(loose(codeWindow), [])
    }

    /// 「结束会话」请那台 Mac 结束（8 号消息），Mac 推来新的 Code 之后才拿掉。
    func testEndingARunAsksTheMacToCloseIt() throws {
        let client = macClient()
        let (a, macTab) = (UUID(), UUID())
        mac(client, sessions: [a], codeTabs: [codeTab(macTab, runs: [run(a)], slot: 0)])
        let model = makeModel(client)
        model.takeOver()
        let code = try code(model)
        code.endSession(a)
        XCTAssertEqual(ended, [a])
        XCTAssertEqual(code.runs.map(\.id), [a])
        mac(client, sessions: [], codeTabs: [codeTab(macTab, runs: [], slot: 0)])
        follow(model, client)
        XCTAssertTrue(code.runs.isEmpty)
        XCTAssertEqual(loose(model), [], "结束了的不开成终端标签")
    }
}
