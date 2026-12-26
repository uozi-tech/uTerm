import SwiftData
import XCTest
@testable import uTermMobile

/// App 被系统结束后重新打开：Code 页上的主机照原样放回来（`MobileTerminalTabArchive.codeTabs`），看着的还是那份记录；
/// 旧版存的表里 Code 跑在终端里的会话开成普通终端标签页；旧版读到新版的表不丢会话。
/// 终端接假传输，记录是手写的假数据源，不连任何真主机。
@MainActor
final class CodeTabArchiveTests: XCTestCase {

    /// 会话接回后问前台进程时答 `activity`；记下每次造后端时交来的会话 id。
    actor ProbeBackend: TerminalBackend {
        nonisolated let outputItems = AsyncStream<TerminalOutputItem> { _ in }
        nonisolated let exitStream = AsyncStream<Void> { _ in }
        private let activity: TerminalActivity
        init(activity: TerminalActivity) { self.activity = activity }
        func connect() async throws {}
        func write(_ data: Data) async {}
        func resize(cols: UInt16, rows: UInt16) async {}
        func close() async {}
        func foregroundActivity() async -> TerminalActivity { activity }
    }

    @MainActor
    final class ProbeFactory {
        var activity: TerminalActivity
        private(set) var requests: [(sessionID: UUID, resumes: Bool)] = []
        init(_ activity: TerminalActivity) { self.activity = activity }
        var transportFactory: MobileTerminalTransportFactory {
            MobileTerminalTransportFactory { [self] request in
                requests.append((request.sessionID, request.resumesSession))
                return ProbeBackend(activity: activity)
            }
        }
    }

    private static let prompt = MobileFakeTerminalScript.transcript("% \u{1B}[?2004h")
    private static var shop: String { MobileAgentHistoryFixture.shop }

    private var container: ModelContainer!
    private var host: ServerProfile!

    override func setUp() async throws {
        try await super.setUp()
        container = try MobileFixtures.modelContainer(seed: .smoke)
        host = try XCTUnwrap(MobileFixtures.firstServer(in: container))
    }

    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "CodeTabArchiveTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func start(_ term: TermTab) {
        term.controller.start(profile: term.host, container: container, relay: HostKeyChallengeRelay())
    }

    private func makeCodeTab(_ host: ServerProfile, _ record: CodeTabRecord) -> ClaudeHistoryTab {
        MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source(), directory: record.directory)
    }

    // MARK: 记下来

    func testArchiveRecordsTheHostAndTheRecordInFront() async throws {
        let ws = MobileWorkspace()
        let (shell, _) = MobileFakeTerminal.tab(host: host, Self.prompt)
        start(shell)
        ws.open(.terminal(shell))
        let tab = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        ws.openHistory(tab)
        let settled = await MobileFakeClaudeHistory.settle(tab)
        XCTAssertTrue(settled)
        tab.select(try XCTUnwrap(tab.connection.history?.visibleFiles.first { $0.sessionID == "c-nginx" }))
        let archive = ws.terminalTabArchive(showsWorkspace: true)
        XCTAssertEqual(archive.tabs.map(\.sessionID), [shell.controller.hostSessionID])
        let code = try XCTUnwrap(archive.codeTabs?.first)
        XCTAssertEqual(code.record.host, host.id)
        XCTAssertEqual(code.record.directory, Self.shop)
        XCTAssertEqual(code.record.selectedRecord, "claude:c-nginx")
        XCTAssertTrue(code.record.runs.isEmpty)
        XCTAssertEqual(archive.activeCodeTab, tab.id, "Code 页的当前主机")
        XCTAssertEqual(archive.activeIndex, 0, "工作区前台的终端")
        let json = String(decoding: try JSONEncoder().encode(archive), as: UTF8.self)
        XCTAssertFalse(json.contains("订单服务") || json.contains(".jsonl"), "不存标题、记录文件的路径")
        shell.controller.close()
        tab.close()

        let ws2 = MobileWorkspace()
        archive.restore(into: ws2, hosts: [host], transportFactory: ProbeFactory(.unknown).transportFactory, makeCodeTab: makeCodeTab, start: start)
        let back = try XCTUnwrap(ws2.codes.first)
        XCTAssertEqual(ws2.terminalTabArchive(showsWorkspace: true).codeTabs?.first?.record.selectedRecord, "claude:c-nginx", "还没读出来也不丢")
        back.start()
        let selected = await MobileFakeTerminal.waitUntil(timeout: .seconds(5)) { back.connection.history?.selectedFile?.sessionID == "c-nginx" }
        XCTAssertTrue(selected, "看着的还是那份记录")
        ws2.terminalTabs.forEach { $0.controller.close() }
        back.close()
    }

    func testEmptyCodeTabIsArchivedAndSaved() throws {
        let ws = MobileWorkspace()
        let tab = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        ws.openHistory(tab)
        let archive = ws.terminalTabArchive(showsWorkspace: true)
        XCTAssertTrue(archive.tabs.isEmpty)
        XCTAssertEqual(archive.codeTabs?.map(\.record.id), [tab.id])
        XCTAssertTrue(archive.showsWorkspace)
        let defaults = try makeDefaults()
        archive.save(to: defaults)
        XCTAssertEqual(MobileTerminalTabArchive.load(from: defaults), archive, "里面没有会话在跑的也存")
        tab.close()
    }

    // MARK: 开回来

    /// 旧版存的表：Code 里跑在终端里的会话开成普通终端标签页，凭原来的会话 id 接回；没退出之前占着那份记录，再存一次也还记得。
    func testOldCodeSessionsComeBackAsTerminalTabs() async throws {
        let shell = UUID(), resumed = UUID(), fresh = UUID(), codeID = UUID(), id = UUID().uuidString.lowercased()
        var archive = MobileTerminalTabArchive()
        archive.tabs = [.init(hostID: host.id, sessionID: shell),
                        .init(hostID: host.id, sessionID: resumed, codeTab: codeID),
                        .init(hostID: host.id, sessionID: fresh, codeTab: codeID)]
        archive.codeTabs = [.init(position: 1, record: CodeTabRecord(id: codeID, host: host.id, directory: Self.shop, runs: [
            CodeRunRecord(session: resumed, tool: .codex, sessionID: id, directory: Self.shop, startedAt: Date()),
            CodeRunRecord(session: fresh, tool: .claude, sessionID: nil, directory: Self.shop, startedAt: Date()),
        ], selectedRun: resumed))]
        archive.activeIndex = 1
        archive.activeCodeTab = codeID
        let writers = AgentSessionWriters.server(host.id), key = AgentSessionWriters.Key(tool: .codex, sessionID: id)

        let ws = MobileWorkspace(), factory = ProbeFactory(.running("codex"))
        let opened = archive.restore(into: ws, hosts: [host], transportFactory: factory.transportFactory, makeCodeTab: makeCodeTab, start: start)
        XCTAssertEqual(ws.terminalTabs.map(\.controller.hostSessionID), [shell, resumed, fresh], "一个不少，都在工作区里")
        XCTAssertEqual(ws.activeTab?.terminal?.controller.hostSessionID, resumed)
        XCTAssertEqual(ws.codes.count, 1, "Code 页上那台主机照旧在")
        for term in opened {
            let connected = await MobileFakeTerminal.waitUntilConnected(term.controller)
            XCTAssertTrue(connected)
        }
        XCTAssertTrue(factory.requests.allSatisfy(\.resumes), "走保持进程的接回路径")
        XCTAssertTrue(writers.isTerminalWriting(key), "它还在写")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(writers.isTerminalWriting(key), "前台还有程序：当它还在跑")

        let again = ws.terminalTabArchive(showsWorkspace: false)
        XCTAssertEqual(again.tabs.map(\.agentRun?.sessionID), [nil, id, nil])
        XCTAssertEqual(again.tabs.map(\.agentRun?.session), [nil, resumed, fresh])
        opened.forEach { $0.controller.close() }
        ws.codes.forEach { $0.close() }
        let released = await MobileFakeTerminal.waitUntil { !writers.isTerminalWriting(key) }
        XCTAssertTrue(released, "关了就不占着")

        // App 不在时会话已经结束了：接回来停在提示符上，不占着。
        let ws2 = MobileWorkspace()
        again.restore(into: ws2, hosts: [host], transportFactory: ProbeFactory(.idle).transportFactory, start: start)
        let free = await MobileFakeTerminal.waitUntil(timeout: .seconds(5)) {
            ws2.terminalTabs.count == 3 && ws2.terminalTabs.allSatisfy { $0.agentRun == nil } && !writers.isTerminalWriting(key)
        }
        XCTAssertTrue(free)
        ws2.terminalTabs.forEach { $0.controller.close() }
    }

    /// 里面没有会话在跑的 Code 也放回 Code 页（哪台主机即可）；旧表里它夹在两个终端标签页中间，工作区里只剩那两个。
    func testEmptyCodeTabComesBackOnTheCodePage() throws {
        let before = UUID(), after = UUID(), codeID = UUID()
        var archive = MobileTerminalTabArchive()
        archive.tabs = [.init(hostID: host.id, sessionID: before), .init(hostID: host.id, sessionID: after)]
        archive.codeTabs = [.init(position: 1, record: CodeTabRecord(id: codeID, host: host.id, directory: Self.shop))]
        let ws = MobileWorkspace()
        let opened = archive.restore(into: ws, hosts: [host], transportFactory: ProbeFactory(.unknown).transportFactory,
                                     makeCodeTab: makeCodeTab, start: start)
        XCTAssertEqual(ws.tabs.compactMap(\.terminal?.controller.hostSessionID), [before, after])
        let code = try XCTUnwrap(ws.codes.first)
        XCTAssertEqual(ws.codes.count, 1)
        XCTAssertTrue(ws.activeCode === code, "Code 页上只有它")
        opened.forEach { $0.controller.close() }
        code.close()

        // 主机已经不在：不开。
        let gone = MobileWorkspace()
        var missing = MobileTerminalTabArchive()
        missing.codeTabs = [.init(position: 0, record: CodeTabRecord(id: UUID(), host: UUID()))]
        missing.restore(into: gone, hosts: [host], makeCodeTab: makeCodeTab, start: start)
        XCTAssertTrue(gone.tabs.isEmpty)
        XCTAssertTrue(gone.codes.isEmpty)
    }

    /// Code 还是工作区标签页时存的表：几台主机的 Code 标签页按原来的先后放进 Code 页；`activeCodeTab` 那台做 Code 页的当前主机。
    func testCodeTabEraArchiveOrdersHostsAndPicksTheFrontOne() async throws {
        let other = ServerProfile()
        other.name = "db-01"
        container.mainContext.insert(other)
        let shell = UUID(), run = UUID(), first = UUID(), second = UUID()
        var archive = MobileTerminalTabArchive()
        archive.tabs = [.init(hostID: host.id, sessionID: shell),
                        .init(hostID: other.id, sessionID: run, codeTab: second)]
        archive.codeTabs = [
            .init(position: 1, record: CodeTabRecord(id: second, host: other.id, runs: [
                CodeRunRecord(session: run, tool: .claude, sessionID: nil, directory: Self.shop, startedAt: Date()),
            ], selectedRun: run)),
            .init(position: 0, record: CodeTabRecord(id: first, host: host.id)),
        ]
        archive.activeCodeTab = second
        let ws = MobileWorkspace()
        let opened = archive.restore(into: ws, hosts: [host, other],
                                     transportFactory: ProbeFactory(.running("claude")).transportFactory,
                                     makeCodeTab: makeCodeTab, start: start)
        XCTAssertEqual(ws.codes.map(\.host.id), [host.id, other.id], "照原来标签页的先后")
        XCTAssertEqual(ws.activeCode?.host.id, other.id, "前台的那个 Code 标签页做当前主机")
        XCTAssertEqual(ws.terminalTabs.map(\.controller.hostSessionID), [shell, run], "会话一个不少")
        XCTAssertEqual(Set(opened.map(\.controller.hostSessionID)), [shell, run])
        opened.forEach { $0.controller.close() }
        ws.codes.forEach { $0.close() }
    }

    // MARK: 新读旧、旧读新

    /// 旧版存的表（没有 Code 标签页那两项）：照旧开成终端标签页。
    func testOldArchiveRestoresAsTerminalTabs() throws {
        let a = UUID(), b = UUID()
        let json = #"""
        {"tabs":[{"hostID":"\#(host.id.uuidString)","sessionID":"\#(a.uuidString)"},{"hostID":"\#(host.id.uuidString)","sessionID":"\#(b.uuidString)"}],"activeIndex":1,"showsWorkspace":true}
        """#
        let archive = try JSONDecoder().decode(MobileTerminalTabArchive.self, from: Data(json.utf8))
        XCTAssertNil(archive.codeTabs)
        XCTAssertTrue(archive.tabs.allSatisfy { $0.codeTab == nil })
        let ws = MobileWorkspace()
        let opened = archive.restore(into: ws, hosts: [host], transportFactory: ProbeFactory(.unknown).transportFactory,
                                     makeCodeTab: makeCodeTab, start: start)
        XCTAssertEqual(opened.map(\.controller.hostSessionID), [a, b])
        XCTAssertEqual(ws.activeTab?.id, opened.last?.id)
        XCTAssertTrue(ws.codes.isEmpty)
        opened.forEach { $0.controller.close() }
    }

    /// 旧版读到新版存的表（用户装回旧版）：用旧结构体的副本解，解得开，Code 标签页里的会话照普通终端标签页开，一个不丢。
    /// 新版自己不给 `makeCodeTab` 时也是这样（同旧版的开法）。
    func testOldVersionReadingNewArchiveKeepsEverySession() throws {
        struct OldTab: Codable { var hostID: UUID; var sessionID: UUID }
        struct OldArchive: Codable { var tabs: [OldTab]; var activeIndex: Int?; var showsWorkspace: Bool }

        let shell = UUID(), run = UUID(), codeID = UUID()
        var archive = MobileTerminalTabArchive()
        archive.tabs = [.init(hostID: host.id, sessionID: shell), .init(hostID: host.id, sessionID: run, codeTab: codeID)]
        archive.codeTabs = [.init(position: 1, record: CodeTabRecord(id: codeID, host: host.id, runs: [
            CodeRunRecord(session: run, tool: .claude, sessionID: "c-login", directory: Self.shop, startedAt: Date()),
        ], selectedRun: run))]
        archive.activeIndex = 1
        archive.activeCodeTab = codeID
        archive.showsWorkspace = true
        let old = try JSONDecoder().decode(OldArchive.self, from: JSONEncoder().encode(archive))
        XCTAssertEqual(old.tabs.map(\.sessionID), [shell, run], "旧版看到的是两个终端标签页")
        XCTAssertEqual(old.activeIndex, 1)

        let ws = MobileWorkspace()
        let opened = archive.restore(into: ws, hosts: [host], transportFactory: ProbeFactory(.unknown).transportFactory,
                                     start: start)
        XCTAssertEqual(opened.map(\.controller.hostSessionID), [shell, run])
        XCTAssertTrue(ws.codes.isEmpty)
        XCTAssertEqual(ws.activeTab?.id, opened.last?.id)
        opened.forEach { $0.controller.close() }
    }

    /// Code 标签页那一段是别的版本写的、解不开：终端标签照样开回来。
    func testUnreadableCodeTabsKeepTheTerminalTabs() throws {
        let a = UUID()
        let json = #"""
        {"tabs":[{"hostID":"\#(host.id.uuidString)","sessionID":"\#(a.uuidString)","codeTab":"\#(UUID().uuidString)"}],"showsWorkspace":false,"codeTabs":7}
        """#
        let archive = try JSONDecoder().decode(MobileTerminalTabArchive.self, from: Data(json.utf8))
        XCTAssertNil(archive.codeTabs)
        let ws = MobileWorkspace()
        let opened = archive.restore(into: ws, hosts: [host], transportFactory: ProbeFactory(.unknown).transportFactory,
                                     makeCodeTab: makeCodeTab, start: start)
        XCTAssertEqual(opened.map(\.controller.hostSessionID), [a], "那个会话退回普通终端标签页")
        opened.forEach { $0.controller.close() }
    }
}
