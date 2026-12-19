import SwiftData
import SwiftUI
import XCTest
@testable import uTermMobile

/// Code 标签页里「继续聊天」：状态机（`CodeRunBoard`，不沾界面）与它接到真终端、工作区之后的样子——继续、切走再切回、
/// 程序退出回到记录、新会话的占位与认领、关标签页的确认与结束、键盘归属、归档、深链接、长按入口、窄屏详情在记录与终端之间换。
/// 终端接假传输（`MobileFakeTerminalTransport`），记录是手写的假数据源，不连任何真主机。
@MainActor
final class CodeTabRunsTests: XCTestCase {

    private final class FakeTerminal {}

    /// 连上之后像 zsh 那样出提示符、打开括号粘贴：行编辑器起来了，命令马上会打进去。
    private static let prompt = MobileFakeTerminalScript.transcript("% \u{1B}[?2004h")

    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    // MARK: - 状态机

    func testResumingTheSameSessionReturnsToItsRun() {
        let board = CodeRunBoard<FakeTerminal>()
        var made = 0
        let first = board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude, directory: "/w") {
            made += 1
            return FakeTerminal()
        }
        XCTAssertNotNil(first)
        XCTAssertEqual(board.focusedID, first?.id)
        XCTAssertNotNil(board.shownTerminal)

        let other = board.resume(sessionPath: "/p/b.jsonl", sessionID: "b", tool: .codex, directory: "/w") {
            made += 1
            return FakeTerminal()
        }
        XCTAssertEqual(board.runningCount, 2, "点别的会话不打断正在跑的")
        XCTAssertEqual(board.focusedID, other?.id)

        board.setShowsTerminal(try! XCTUnwrap(first).id, false)
        let again = board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude, directory: "/w") {
            made += 1
            return FakeTerminal()
        }
        XCTAssertNil(again, "同一份记录不另起")
        XCTAssertEqual(made, 2)
        XCTAssertEqual(board.focusedID, first?.id, "回到它的终端")
        XCTAssertEqual(board.focused?.showsTerminal, true)
    }

    func testQuickExitIsKeptAndLongRunReturnsToTheRecord() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 1_000)
        let quick = board.startNew(tool: .claude, directory: "/w", now: start, terminal: FakeTerminal())
        XCTAssertEqual(board.ended(quick.id, hasListedRecord: true, now: start.addingTimeInterval(2)), .kept,
                       "很快就退出：留着给人看报错")
        XCTAssertEqual(board.run(id: quick.id)?.isRunning, false)
        XCTAssertEqual(board.runningCount, 0)
        XCTAssertEqual(board.remove(quick.id), .removed(sessionPath: nil, wasFocused: true))

        let long = board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude, directory: "/w", now: start) {
            FakeTerminal()
        }!
        let other = board.startNew(tool: .codex, directory: "/w", now: start, terminal: FakeTerminal())
        XCTAssertEqual(board.focusedID, other.id)
        XCTAssertEqual(board.ended(long.id, hasListedRecord: true, now: start.addingTimeInterval(60)),
                       .removed(sessionPath: "/p/a.jsonl", wasFocused: false))
        XCTAssertEqual(board.runs.map(\.id), [other.id])
        XCTAssertEqual(board.ended(long.id, hasListedRecord: true), .unknown)
    }

    /// 没有对话记录可看的（新会话没说话就退出，或者对上的记录是空的）：跑多久都留着终端、标成已结束（同 Mac）。
    /// 「重新开始」换成一个新起的，放在原来的位置。
    func testEndedWithoutRecordIsKeptAndRestartReplacesItInPlace() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 5_000)
        let fresh = board.startNew(tool: .claude, directory: "/w", now: start, terminal: FakeTerminal())
        let other = board.startNew(tool: .codex, directory: "/w", now: start, terminal: FakeTerminal())
        board.focus(fresh.id)
        XCTAssertEqual(board.ended(fresh.id, hasListedRecord: false, now: start.addingTimeInterval(600)), .kept,
                       "没有记录：留着，不跳走")
        XCTAssertEqual(board.focusedID, fresh.id)
        XCTAssertEqual(board.runningCount, 1)

        let oldTerminal = fresh.terminal
        let again = board.makeRun(tool: .claude, directory: "/w", sessionPath: nil, sessionID: nil, terminal: FakeTerminal())
        XCTAssertTrue(board.replace(fresh.id, with: again) === oldTerminal, "旧的终端交出去关掉")
        XCTAssertEqual(board.runs.map(\.id), [again.id, other.id], "放在原来的位置")
        XCTAssertEqual(board.focusedID, again.id, "看着旧的就看新的")
        XCTAssertTrue(board.run(id: again.id)?.isRunning == true)

        board.setSessionForTesting(again.id, path: "/p/empty.jsonl")
        XCTAssertEqual(board.ended(again.id, hasListedRecord: false, now: start.addingTimeInterval(900)), .kept,
                       "对上的是一份空记录：也留着")
    }

    func testNewSessionsClaimTheirRecordsOnceAndInOrder() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 10_000)
        let first = board.startNew(tool: .codex, directory: "/w/shop", now: start, terminal: FakeTerminal())
        let second = board.startNew(tool: .codex, directory: "/w/shop", now: start.addingTimeInterval(30),
                                    terminal: FakeTerminal())
        let claude = board.startNew(tool: .claude, directory: "/w/blog", now: start, terminal: FakeTerminal())
        board.setShowsTerminal(first.id, false)
        XCTAssertEqual(board.run(id: first.id)?.showsTerminal, true, "还没有记录的新会话只能看终端")

        typealias C = CodeRunBoard<FakeTerminal>.Candidate
        let noise = [
            C(path: "/old", sessionID: "old", tool: .codex, directory: "/w/shop", modifiedAt: start.addingTimeInterval(-600)),
            C(path: "/elsewhere", sessionID: "e", tool: .codex, directory: "/w/infra", modifiedAt: start.addingTimeInterval(40)),
            C(path: "/claude", sessionID: "c", tool: .claude, directory: "/w/shop", modifiedAt: start.addingTimeInterval(40)),
            C(path: "/nodir", sessionID: "n", tool: .codex, directory: nil, modifiedAt: start.addingTimeInterval(40)),
        ]
        XCTAssertEqual(board.reconcile(noise), [], "旧的、别的目录、别的工具、不知道目录的都不认")
        XCTAssertTrue(board.hasUnmatchedNewSessions)

        let real = noise + [
            C(path: "/x1", sessionID: "x1", tool: .codex, directory: "/w/shop/", modifiedAt: start.addingTimeInterval(50)),
        ]
        XCTAssertEqual(board.reconcile(real), [first.id], "一份记录只给一个新会话")
        XCTAssertEqual(board.run(id: first.id)?.sessionPath, "/x1")
        XCTAssertNil(board.run(id: second.id)?.sessionPath, "对不上的留着占位，不丢")
        XCTAssertNil(board.run(id: claude.id)?.sessionPath)

        let later = real + [
            C(path: "/x2", sessionID: "x2", tool: .codex, directory: "/w/shop", modifiedAt: start.addingTimeInterval(80)),
        ]
        XCTAssertEqual(board.reconcile(later), [second.id])
        XCTAssertEqual(board.run(id: second.id)?.sessionPath, "/x2")
        XCTAssertEqual(board.run(id: first.id)?.sessionPath, "/x1", "认下来的不再换")
        XCTAssertEqual(Set(board.runs.compactMap(\.sessionPath)).count, 2, "不重复")
        XCTAssertEqual(board.run(forSession: "/x2")?.id, second.id, "认下来之后再「继续」那份记录回到它")
    }

    /// 同一个目录里别的终端也在跑同一种工具（2026-11-25 实测：同一个项目里三个 Claude Code 会话一直在写）：
    /// 起的时候就有的记录修改时间比新会话起来还晚，也不能认；新会话的记录写出来后认它。
    func testNewSessionIgnoresRecordsThatExistedWhenItStarted() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 30_000)
        let run = board.startNew(tool: .claude, directory: "/w/shop", now: start,
                                 knownPaths: ["/p/busy-1.jsonl", "/p/busy-2.jsonl"], terminal: FakeTerminal())
        typealias C = CodeRunBoard<FakeTerminal>.Candidate
        let busy = [
            C(path: "/p/busy-1.jsonl", sessionID: "busy-1", tool: .claude, directory: "/w/shop",
              modifiedAt: start.addingTimeInterval(120)),
            C(path: "/p/busy-2.jsonl", sessionID: "busy-2", tool: .claude, directory: "/w/shop",
              modifiedAt: start.addingTimeInterval(90)),
        ]
        XCTAssertEqual(board.reconcile(busy), [], "别的终端里一直在写的会话不认")
        XCTAssertNil(board.run(id: run.id)?.sessionPath)

        let mine = C(path: "/p/mine.jsonl", sessionID: "mine", tool: .claude, directory: "/w/shop",
                     modifiedAt: start.addingTimeInterval(40))
        XCTAssertEqual(board.reconcile(busy + [mine]), [run.id], "自己的记录比别的会话改得早也认它")
        XCTAssertEqual(board.run(id: run.id)?.sessionPath, "/p/mine.jsonl")
    }

    /// 起的时候定好了会话 ID 的新会话（Claude 的 `--session-id`）：按 ID 认，同一个目录同时等着两个也各认各的，
    /// 后开的那个先写出记录也不会被先开的抢走；没定 ID 的不去认定了 ID 的那份。
    func testPresetSessionIDsClaimOnlyTheirOwnRecords() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 40_000)
        let first = board.startNew(tool: .claude, directory: "/w/shop", now: start, presetSessionID: "aaaa",
                                   terminal: FakeTerminal())
        let second = board.startNew(tool: .claude, directory: "/w/shop", now: start.addingTimeInterval(10),
                                    presetSessionID: "BBBB", terminal: FakeTerminal())
        let guessing = board.startNew(tool: .claude, directory: "/w/shop", now: start.addingTimeInterval(20),
                                      terminal: FakeTerminal())
        XCTAssertTrue(board.run(id: first.id)?.isNewSession == true, "定了 ID 也还是没对上记录的新会话")
        typealias C = CodeRunBoard<FakeTerminal>.Candidate
        let secondRecord = C(path: "/p/bbbb.jsonl", sessionID: "bbbb", tool: .claude, directory: "/w/shop",
                             modifiedAt: start.addingTimeInterval(60))
        XCTAssertEqual(board.reconcile([secondRecord]), [second.id], "后开的先写出记录：只归它（ID 不分大小写）")
        XCTAssertNil(board.run(id: first.id)?.sessionPath)
        XCTAssertNil(board.run(id: guessing.id)?.sessionPath)

        let firstRecord = C(path: "/p/aaaa.jsonl", sessionID: "aaaa", tool: .claude, directory: "/w/shop",
                            modifiedAt: start.addingTimeInterval(90))
        XCTAssertEqual(board.reconcile([secondRecord, firstRecord]), [first.id],
                       "最近改过的那份是定了 ID 的：没定 ID 的不抢")
        XCTAssertEqual(board.run(id: first.id)?.sessionPath, "/p/aaaa.jsonl")
        XCTAssertNil(board.run(id: guessing.id)?.sessionPath)

        let other = C(path: "/p/other.jsonl", sessionID: "other", tool: .claude, directory: "/w/shop",
                      modifiedAt: start.addingTimeInterval(100))
        XCTAssertEqual(board.reconcile([secondRecord, firstRecord, other]), [guessing.id], "没定 ID 的照旧去猜")
    }

    /// 列表里没有行的 run 放在列表最顶上：没对上记录的新会话、对上了但列表里还没那一行的；列表里有行的不再出（不重复）。
    func testUnlistedRunsStayOnTopUntilTheirRecordIsListed() {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 20_000)
        let fresh = board.startNew(tool: .codex, directory: "/w/shop", now: start, terminal: FakeTerminal())
        let resumed = board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude, directory: "/w",
                                   now: start) { FakeTerminal() }!
        XCTAssertEqual(board.unlistedRuns(shown: ["/p/a.jsonl"]).map(\.id), [fresh.id], "新会话在顶上；继续的在它自己那一行")

        typealias C = CodeRunBoard<FakeTerminal>.Candidate
        board.reconcile([C(path: "/x1", sessionID: "x1", tool: .codex, directory: "/w/shop",
                           modifiedAt: start.addingTimeInterval(10))])
        XCTAssertEqual(board.unlistedRuns(shown: ["/p/a.jsonl"]).map(\.id), [fresh.id],
                       "对上了、但列表还没列出那份记录：留在顶上，不丢")
        XCTAssertTrue(board.unlistedRuns(shown: ["/p/a.jsonl", "/x1"]).isEmpty, "列出来了：回到那份记录平常的那一行")
        XCTAssertEqual(board.unlistedRuns(shown: []).map(\.id), [fresh.id, resumed.id])
    }

    /// 跑着的会话不另起一块（同 Mac，两端共用 `AgentHistoryRunPlacement`）：有记录的在它那一组里自己那一行上，
    /// 置顶了在「置顶」里（只在那里），取消置顶回去；只有没记录的新会话在最顶上。程序退出（已结束、留着画面）不挪。
    func testRunsStayInTheirGroupOrPinnedNotOnTop() throws {
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 20_000)
        let fresh = board.startNew(tool: .claude, directory: "/w", now: start, terminal: FakeTerminal())
        let resumed = try XCTUnwrap(board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude,
                                                 directory: "/w", now: start) { FakeTerminal() })
        func file(_ id: String, _ directory: String, ago: TimeInterval) -> AgentHistorySessionFile {
            var project = AgentHistoryProject(id: ClaudeProjectPath.encode(directory), path: "/p", modifiedAt: nil)
            project.directory = directory
            return AgentHistorySessionFile(sessionID: id, project: project, path: "/p/\(id).jsonl", size: 1,
                                           modifiedAt: start.addingTimeInterval(-ago))
        }
        let files = [file("b", "/x", ago: 10), file("a", "/w", ago: 20), file("c", "/w", ago: 30)]
        func placement(pinned: [AgentHistorySessionFile] = []) -> (AgentHistoryRunPlacement<CodeRunBoard<FakeTerminal>.Run>,
                                                                  [AgentHistoryGroup]) {
            let groups = AgentHistoryListing.groups(files, by: .project, metadata: [:], pinned: pinned)
            return (AgentHistoryRunPlacement(runs: board.runs, path: \.sessionPath, directory: \.directory, tool: \.tool, groups: groups), groups)
        }

        let (plain, groups) = placement()
        XCTAssertTrue(plain.top.isEmpty, "没记录的新会话不在列表最顶上")
        let w = try XCTUnwrap(groups.first { $0.id == "project:/w" })
        XCTAssertEqual(plain.leading(in: w).map(\.id), [fresh.id], "在它目录那一组的最上面")
        XCTAssertEqual(plain.inList["/p/a.jsonl"]?.id, resumed.id, "继续的在它自己那一行上")
        XCTAssertEqual(AgentHistoryListing.groupID(ofRecord: "/p/a.jsonl", in: groups), "project:/w", "在它那一组里")

        let (pinned, pinnedGroups) = placement(pinned: [files[1]])
        XCTAssertEqual(pinned.groupID(ofLeading: { $0.id == fresh.id }), "project:/w", "不进「置顶」")
        XCTAssertEqual(AgentHistoryListing.groupID(ofRecord: "/p/a.jsonl", in: pinnedGroups), AgentHistoryGroup.pinnedID,
                       "置顶了在「置顶」里")
        XCTAssertEqual(pinnedGroups.flatMap(\.files).filter { $0.path == "/p/a.jsonl" }.count, 1, "只在那里")

        XCTAssertEqual(board.ended(resumed.id, hasListedRecord: false, now: start.addingTimeInterval(1)), .kept)
        let (ended, _) = placement()
        XCTAssertEqual(ended.leading(in: w).map(\.id), [fresh.id], "已结束不挪")
        XCTAssertEqual(ended.inList["/p/a.jsonl"]?.id, resumed.id)
    }

    func testCollapsedGroupMarksItsRunningSessions() throws {
        // 收起的组标题上那个点：这一组里跑着的会话（组里最上面没记录的新会话、那几行上的，不含别的组的），已结束的不算。
        let board = CodeRunBoard<FakeTerminal>()
        let start = Date(timeIntervalSince1970: 30_000)
        _ = board.startNew(tool: .claude, directory: "/w", now: start, terminal: FakeTerminal())
        _ = board.startNew(tool: .claude, directory: "/elsewhere", now: start, terminal: FakeTerminal())
        let resumed = try XCTUnwrap(board.resume(sessionPath: "/p/a.jsonl", sessionID: "a", tool: .claude,
                                                 directory: "/w", now: start) { FakeTerminal() })
        var project = AgentHistoryProject(id: ClaudeProjectPath.encode("/w"), path: "/p", modifiedAt: nil)
        project.directory = "/w"
        let files = ["a", "c"].map {
            AgentHistorySessionFile(sessionID: $0, project: project, path: "/p/\($0).jsonl", size: 1, modifiedAt: start)
        }
        let groups = AgentHistoryListing.groups(files, by: .project, metadata: [:], pinned: [])
        let group = try XCTUnwrap(groups.first)
        func mark() -> CodeRunGroupMark? {
            let placement = AgentHistoryRunPlacement(runs: board.runs, path: \.sessionPath, directory: \.directory, tool: \.tool, groups: groups)
            return CodeRunGroupMark(placement.runs(in: group).map { CodeRunStatus.of(isEnded: !$0.isRunning, report: nil) })
        }
        XCTAssertEqual(mark()?.running, 2, "这一组的新会话与那一行上的；别的目录里的（在最顶上）不算")
        XCTAssertEqual(mark()?.status, .unreported)
        XCTAssertEqual(board.ended(resumed.id, hasListedRecord: false, now: start.addingTimeInterval(1)), .kept)
        XCTAssertEqual(mark()?.running, 1, "结束了、留着画面的不算在跑")
    }

    func testLongPressMenuEndsRunningSessions() {
        // 长按菜单（同 Mac 行上的右键菜单）：在跑的只有「置顶」「结束会话」，不能删；没在跑的有继续、置顶、拷贝 ID、删除。
        typealias Item = ClaudeHistoryRowMenu.Item
        XCTAssertEqual(Item.items(hasRecord: true, canResume: true, canPin: true, isPinned: false, isRunning: true,
                                  canDelete: true), [.pin(isPinned: false), .copyTitle, .endSession])
        XCTAssertEqual(Item.items(hasRecord: true, canResume: true, canPin: true, isPinned: true, isRunning: false,
                                  canDelete: true), [.resume, .pin(isPinned: true), .copyTitle, .copySessionID, .delete])
        XCTAssertEqual(Item.items(hasRecord: false, canResume: true, canPin: false, isPinned: false, isRunning: true,
                                  canDelete: true), [.endSession], "顶上没记录的新会话不能置顶，但能结束")
        XCTAssertEqual(Item.items(hasRecord: false, canResume: false, canPin: false, isPinned: false, isRunning: false,
                                  canDelete: false), [], "什么都没有就不出菜单")
    }

    // MARK: - 接到真终端

    private func container() throws -> (ModelContainer, ServerProfile) {
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        return (container, try XCTUnwrap(MobileFixtures.firstServer(in: container)))
    }

    /// 一个接着假记录的 Code 标签页，run 的终端接假传输；返回每个 run 的假传输句柄（按起的先后）。
    private func codeTab(host: ServerProfile, source: any AgentHistorySource = MobileAgentHistoryFixture.source(),
                         script: MobileFakeTerminalScript = prompt) async throws
        -> (ClaudeHistoryTab, AgentHistoryModel, () -> [MobileFakeTerminalHandles]) {
        let tab = MobileAgentHistoryFixture.tab(host: host, source: source)
        var handles: [MobileFakeTerminalHandles] = []
        tab.runTerminalFactory = { host in
            let (term, h) = MobileFakeTerminal.tab(host: host, script)
            handles.append(h)
            return term
        }
        tab.start()
        let settled = await MobileFakeClaudeHistory.settle(tab)
        XCTAssertTrue(settled)
        return (tab, try XCTUnwrap(tab.connection.history), { handles })
    }

    private func resume(_ tab: ClaudeHistoryTab, _ model: AgentHistoryModel, tool: AgentHistoryTool,
                        container: ModelContainer) throws -> AgentHistorySessionFile {
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == tool })
        tab.select(file)
        let plan = try XCTUnwrap(model.resumeCommand(for: file))
        tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container,
                          relay: HostKeyChallengeRelay())
        return file
    }

    /// 继续：就在标签页里起终端，连上之后打进命令（后面接 `; exit`）；没有连接中页，键盘当场归它。
    /// 点别的会话不打断，点回去回到它；「记录」切换不另开一层。
    func testResumeRunsInTheTabAndSwitchingKeepsItRunning() async throws {
        let (container, host) = try container()
        let (tab, model, handles) = try await codeTab(host: host)
        let file = try resume(tab, model, tool: .codex, container: container)
        let run = try XCTUnwrap(tab.runs.focused)
        XCTAssertEqual(run.sessionPath, file.path)
        XCTAssertTrue(tab.keyboardTerminal === run.terminal, "详情露着它的终端：键盘归它")

        let connected = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        XCTAssertTrue(connected)
        let command = "cd -- '\(MobileAgentHistoryFixture.shop)' && codex resume x-tests; exit\r"
        // 假传输的账本在 actor 里：轮询着取。
        var written = ""
        for _ in 0..<100 {
            written = await handles().first?.latest?.writtenText ?? ""
            if written.contains(command) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(written.hasSuffix(command), "打进命令：\(written.debugDescription)")
        XCTAssertTrue(tab.keyboardTerminal === run.terminal)

        let other = try XCTUnwrap(model.visibleFiles.first { $0.tool == .claude })
        tab.select(other)
        XCTAssertNil(tab.runs.focused)
        XCTAssertEqual(model.selectedFile?.path, other.path)
        XCTAssertEqual(tab.runs.runningCount, 1, "点别的会话不打断")
        XCTAssertEqual(run.terminal.controller.state, .connected)
        XCTAssertNil(tab.keyboardTerminal)

        tab.select(file)
        XCTAssertEqual(tab.runs.focusedID, run.id, "点回去回到它的终端")
        XCTAssertTrue(tab.keyboardTerminal === run.terminal)
        tab.setShowsTerminal(run.id, false)
        XCTAssertEqual(model.selectedFile?.path, file.path, "「记录」看的是它自己的记录")
        XCTAssertNil(tab.keyboardTerminal, "看记录时键盘不归终端")
        XCTAssertEqual(tab.runs.focusedID, run.id, "还是这个会话，只是换了一面")
        tab.close()
    }

    /// 对上了记录、列表还没列到它（还没重列、被「显示」筛掉）：「更多」里不出「查看记录」，切也切不过去，详情留在终端，
    /// 记录那边的选中不动。回归：原来点了「查看记录」终端藏起来，露出的是别的记录（或空白）。
    func testRunWhoseRecordIsNotListedCannotShowIt() async throws {
        let (container, host) = try container()
        let (tab, model, _) = try await codeTab(host: host)
        let file = try resume(tab, model, tool: .codex, container: container)
        let run = try XCTUnwrap(tab.runs.focused)
        XCTAssertTrue(tab.canShowRecord(run), "列表里有它的记录")

        tab.runs.updateRecord(run.id, path: "/nope/unlisted.jsonl", sessionID: "unlisted")
        let moved = try XCTUnwrap(tab.runs.run(id: run.id))
        XCTAssertFalse(tab.canShowRecord(moved))
        tab.setShowsTerminal(run.id, false)
        XCTAssertEqual(tab.runs.run(id: run.id)?.showsTerminal, true, "切不过去：留在终端")
        XCTAssertEqual(model.selectedFile?.path, file.path, "记录那边的选中不动")
        tab.close()
    }

    /// 程序退出（shell 跟着结束）：跑得够久的回到只读记录，记录重新从末尾读；很快就退出的留着终端，标成已退出。
    func testProgramExitReturnsToTheFreshRecord() async throws {
        let (container, host) = try container()
        let (tab, model, handles) = try await codeTab(host: host)
        tab.runs.quickExit = 0
        let file = try resume(tab, model, tool: .claude, container: container)
        let run = try XCTUnwrap(tab.runs.focused)
        let connected = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        XCTAssertTrue(connected)
        let before = model.transcript

        await handles()[0].latest?.simulateDrop()
        let back = await MobileFakeTerminal.waitUntil { tab.runs.runs.isEmpty }
        XCTAssertTrue(back, "程序退出，会话回到记录")
        let reopened = await MobileFakeTerminal.waitUntil {
            model.selectedFile?.path == file.path && model.transcript != nil && model.transcript !== before
        }
        XCTAssertTrue(reopened, "记录重新读到最新")
        XCTAssertNil(tab.runs.focused)

        // 没有对话记录的新会话：跑多久都留着（同 Mac），「重新开始」同一条命令再起一个，「关闭」结束它。
        let command = try XCTUnwrap(model.newSessionCommand(tool: .claude, directory: MobileAgentHistoryFixture.shop))
        tab.startNewInPlace(tool: .claude, command: command, directory: MobileAgentHistoryFixture.shop,
                            container: container, relay: HostKeyChallengeRelay())
        let fresh = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(fresh.terminal.controller)
        await handles()[1].latest?.simulateDrop()
        let ended = await MobileFakeTerminal.waitUntil { tab.runs.run(id: fresh.id)?.isRunning == false }
        XCTAssertTrue(ended, "没有记录：留着终端、标成已结束")
        XCTAssertEqual(tab.runs.focusedID, fresh.id, "不跳回列表")
        tab.restartRun(fresh.id)
        let restarted = try XCTUnwrap(tab.runs.focused)
        XCTAssertNotEqual(restarted.id, fresh.id)
        XCTAssertTrue(restarted.isRunning)
        XCTAssertNil(tab.runs.run(id: fresh.id))
        XCTAssertEqual(tab.runs.runs.count, 1)
        _ = await MobileFakeTerminal.waitUntilConnected(restarted.terminal.controller)
        var written = ""
        for _ in 0..<100 {
            written = await handles()[2].latest?.writtenText ?? ""
            if written.contains(command + "; exit") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(written.contains(command + "; exit"), "同一条命令再起一次")
        tab.endRun(restarted.id)
        XCTAssertTrue(tab.runs.runs.isEmpty)

        tab.runs.quickExit = 60
        _ = try resume(tab, model, tool: .codex, container: container)
        let quick = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(quick.terminal.controller)
        await handles()[3].latest?.simulateDrop()
        let kept = await MobileFakeTerminal.waitUntil { tab.runs.run(id: quick.id)?.isRunning == false }
        XCTAssertTrue(kept, "很快就退出的留着给人看")
        XCTAssertNil(tab.keyboardTerminal, "已退出的不拿键盘")
        tab.endRun(quick.id)
        XCTAssertTrue(tab.runs.runs.isEmpty)
        tab.close()
    }

    /// 同一个目录先后开两个 Claude 新会话（Mac 上实测两行「新会话」一直不变，iOS 同一套）：起的时候用 `--session-id`
    /// 定好 ID，记录写出来后各认各的；已结束的「重新开始」换一个新 ID。
    func testTwoClaudeSessionsInOneDirectoryEachClaimTheirOwnRecord() async throws {
        let (container, host) = try container()
        let shop = MobileAgentHistoryFixture.shop
        let source = MobileFakeAgentSource(tool: .claude, sessions: [])
        let (tab, model, handles) = try await codeTab(host: host, source: AgentHistoryCompositeSource([
            source, MobileFakeAgentSource(tool: .codex, sessions: []),
        ]))
        var ids: [String] = []
        for _ in 0..<2 {
            let launch = try XCTUnwrap(model.newSessionLaunch(tool: .claude, directory: shop))
            let id = try XCTUnwrap(launch.sessionID)
            XCTAssertEqual(launch.command, "cd -- '\(shop)' && claude --session-id \(id)")
            tab.startNewInPlace(tool: .claude, command: launch.command, directory: shop, presetSessionID: id,
                                container: container, relay: HostKeyChallengeRelay())
            ids.append(id)
        }
        let runs = tab.runs.runs
        XCTAssertEqual(runs.map(\.presetSessionID), ids)

        let start = Date()
        await source.add(.init(id: ids[1], projectID: "p", projectDirectory: shop, resumeDirectory: shop,
                               title: "第二个", modifiedAt: start.addingTimeInterval(5)))
        await source.add(.init(id: ids[0], projectID: "p", projectDirectory: shop, resumeDirectory: shop,
                               title: "第一个", modifiedAt: start.addingTimeInterval(2)))
        await tab.matchNewSessions()
        XCTAssertEqual(tab.runs.run(id: runs[0].id)?.sessionID, ids[0])
        XCTAssertEqual(tab.runs.run(id: runs[1].id)?.sessionID, ids[1])
        XCTAssertEqual(tab.title(of: try XCTUnwrap(tab.runs.run(id: runs[0].id))), "第一个")
        XCTAssertEqual(tab.title(of: try XCTUnwrap(tab.runs.run(id: runs[1].id))), "第二个")

        // 第三个没说话就退出：留着，「重新开始」换一个新 ID 再起（原样再打会撞上用过的那个）。
        let launch = try XCTUnwrap(model.newSessionLaunch(tool: .claude, directory: shop))
        tab.startNewInPlace(tool: .claude, command: launch.command, directory: shop, presetSessionID: launch.sessionID,
                            container: container, relay: HostKeyChallengeRelay())
        let third = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(third.terminal.controller)
        await handles()[2].latest?.simulateDrop()
        let ended = await MobileFakeTerminal.waitUntil { tab.runs.run(id: third.id)?.isRunning == false }
        XCTAssertTrue(ended)
        tab.restartRun(third.id)
        let restarted = try XCTUnwrap(tab.runs.focused)
        XCTAssertNotEqual(restarted.id, third.id)
        let fresh = try XCTUnwrap(restarted.presetSessionID)
        XCTAssertFalse((ids + [launch.sessionID ?? ""]).contains(fresh))
        _ = await MobileFakeTerminal.waitUntilConnected(restarted.terminal.controller)
        var written = ""
        for _ in 0..<100 {
            written = await handles()[3].latest?.writtenText ?? ""
            if written.contains("--session-id \(fresh)") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(written.contains("cd -- '\(shop)' && claude --session-id \(fresh); exit"), written)
        tab.close()
    }

    /// 「＋」新会话：先占「新会话」的位置，主机上写出记录之后认下来、读到标题。
    func testNewSessionPlaceholderIsMatchedToItsRecord() async throws {
        let (container, host) = try container()
        let start = Date()
        let source = MobileFakeAgentSource(tool: .codex, sessions: [
            .init(id: "x-old", projectID: "2026-11-01", projectDirectory: MobileAgentHistoryFixture.shop,
                  resumeDirectory: MobileAgentHistoryFixture.shop, title: "很早以前的", modifiedAt: start.addingTimeInterval(-86_400)),
        ])
        let (tab, model, _) = try await codeTab(host: host, source: AgentHistoryCompositeSource([
            source, MobileFakeAgentSource(tool: .claude, sessions: []),
        ]))
        let command = try XCTUnwrap(model.newSessionCommand(tool: .codex, directory: MobileAgentHistoryFixture.shop))
        tab.startNewInPlace(tool: .codex, command: command, directory: MobileAgentHistoryFixture.shop,
                            container: container, relay: HostKeyChallengeRelay())
        let run = try XCTUnwrap(tab.runs.focused)
        XCTAssertTrue(run.isNewSession)
        XCTAssertEqual(tab.title(of: run), AgentHistoryText.newSession)
        XCTAssertNil(model.selectedFile)

        // 新会话起来之后主机上才写出它的记录（起的时候列表里已有的记录不认，见 `CodeRunBoard.Run.knownPaths`）。
        await source.add(.init(id: "x-new", projectID: "2026-11-23", projectDirectory: MobileAgentHistoryFixture.shop,
                               resumeDirectory: MobileAgentHistoryFixture.shop, title: "刚开的这个",
                               modifiedAt: start.addingTimeInterval(30)))
        await tab.matchNewSessions()
        let matched = try XCTUnwrap(tab.runs.run(id: run.id))
        XCTAssertEqual(matched.sessionID, "x-new")
        XCTAssertEqual(tab.title(of: matched), "刚开的这个")
        XCTAssertFalse(tab.runs.hasUnmatchedNewSessions)
        XCTAssertTrue(model.visibleFiles.contains { $0.sessionID == "x-new" },
                      "认领成功后立即写回 history，侧栏不再卡在未入列占位行")
        tab.close()
    }

    /// 回归：在超过 4 个最新项目之外的旧项目目录里新开 Claude 会话，也能定向认领并立刻进入侧栏列表，
    /// 不再受旧实现 `projects.prefix(4)` 截断导致永久认领失败。
    func testNewClaudeSessionMatchesBeyondFourNewestProjectsAndUpsertsIntoHistory() async throws {
        let (container, host) = try container()
        let start = Date()
        let oldDir = "/w/older-project"
        var initial: [MobileFakeAgentSource.Session] = [
            .init(id: "old-existing", projectID: ClaudeProjectPath.encode(oldDir), projectDirectory: oldDir,
                  resumeDirectory: oldDir, title: "旧项目老记录", modifiedAt: start.addingTimeInterval(-10_000)),
        ]
        // 制造 6 个更新时间更近的其它项目，把 oldDir 挤到第 7 位（远超旧逻辑 prefix(4)）。
        for idx in 1...6 {
            let dir = "/w/newer-\(idx)"
            initial.append(.init(id: "newer-\(idx)", projectID: ClaudeProjectPath.encode(dir), projectDirectory: dir,
                                 resumeDirectory: dir, title: "较新项目 \(idx)",
                                 modifiedAt: start.addingTimeInterval(-TimeInterval(idx * 60))))
        }
        let source = MobileFakeAgentSource(tool: .claude, sessions: initial)
        let (tab, model, _) = try await codeTab(host: host, source: source)

        let launch = try XCTUnwrap(model.newSessionLaunch(tool: .claude, directory: oldDir))
        let presetID = try XCTUnwrap(launch.sessionID)
        tab.startNewInPlace(tool: .claude, command: launch.command, directory: oldDir, presetSessionID: presetID,
                            container: container, relay: HostKeyChallengeRelay())
        let run = try XCTUnwrap(tab.runs.focused)

        await source.add(.init(id: presetID, projectID: ClaudeProjectPath.encode(oldDir), projectDirectory: oldDir,
                               resumeDirectory: oldDir, title: "旧项目里的新会话", modifiedAt: start.addingTimeInterval(15)))
        await tab.matchNewSessions()

        let matched = try XCTUnwrap(tab.runs.run(id: run.id))
        XCTAssertEqual(matched.sessionID, presetID, "即使不在最近 4 个项目内，也能按目标目录精确认领")
        XCTAssertEqual(tab.title(of: matched), "旧项目里的新会话")
        XCTAssertTrue(model.visibleFiles.contains { $0.sessionID == presetID },
                      "认领后的记录立即进入 history.visibleFiles")
        tab.close()
    }

    /// 长按菜单的「置顶」/「取消置顶」：置顶的会话进最上面一组「置顶」，原来那一组里不再出现；取消后回去。按主机记、存本机偏好。
    func testLongPressMenuPinsAndUnpins() async throws {
        // 容器要活到用例结束：主机是它里面的模型。
        let (container, host) = try container()
        defer { withExtendedLifetime(container) {} }
        let suite = "CodeTabRunsTests.pins.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tab = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source(), pinDefaults: defaults)
        tab.start()
        let settled = await MobileFakeClaudeHistory.settle(tab)
        XCTAssertTrue(settled)
        let model = try XCTUnwrap(tab.connection.history)
        let pins = try XCTUnwrap(model.pins, "直连的主机能置顶")
        XCTAssertEqual(pins.host, .server(host.id))
        XCTAssertNil(MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source()).connection.history?.pins)

        let codex = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        let claude = try XCTUnwrap(model.visibleFiles.first { $0.tool == .claude })
        XCTAssertEqual(AgentHistoryText.pinAction(isPinned: pins.isPinned(codex)), AgentHistoryText.pinAction(isPinned: false))
        pins.toggle(codex)
        pins.toggle(claude)
        XCTAssertEqual(model.pinnedFiles.map(\.path), [codex.path, claude.path], "置顶的先后：新置顶的排最后（同 Mac 的菜单）")
        let groups = AgentHistoryListing.groups(model.visibleFiles, by: .project, metadata: model.metadata,
                                                pinned: model.pinnedFiles)
        XCTAssertEqual(groups.first?.kind, .pinned)
        XCTAssertTrue(groups.first?.mixesTools == true, "「置顶」里混着两种工具：行上写工具名")
        XCTAssertFalse(groups.dropFirst().flatMap(\.files).contains { $0.path == codex.path }, "原来那一组里不再出现")
        XCTAssertEqual(AgentHistoryText.pinAction(isPinned: pins.isPinned(codex)), AgentHistoryText.pinAction(isPinned: true))

        pins.toggle(codex)
        XCTAssertEqual(model.pinnedFiles.map(\.path), [claude.path], "取消置顶")
        XCTAssertNotNil(defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessions), "存在本机偏好（这里是一次性的）")
        tab.close()
    }

    // MARK: - 工作区

    /// Code 页上「关闭这台主机」：里面有程序在跑就照终端标签页问；确认后里面的会话一起结束。
    func testClosingAsksWhileSessionsRunAndEndsThem() async throws {
        let (container, host) = try container()
        let (tab, model, handles) = try await codeTab(host: host)
        let ws = MobileWorkspace()
        ws.openHistory(tab)
        _ = try resume(tab, model, tool: .codex, container: container)
        let run = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        await handles()[0].latest?.setForegroundActivity(.running("codex"))

        let flow = MTabCloseFlow()
        var closed: [UUID] = []
        flow.request(code: tab) { closed.append($0) }
        let asked = await MobileFakeTerminal.waitUntil { flow.pending != nil }
        XCTAssertTrue(asked, "有程序在跑：先问")
        XCTAssertEqual(flow.pending?.tabID, tab.id)
        XCTAssertEqual(closed, [])

        ws.closeCodeByUser(tab.id)
        XCTAssertTrue(ws.codes.isEmpty)
        XCTAssertTrue(tab.runs.runs.isEmpty, "里面的会话一起结束")
        XCTAssertEqual(run.terminal.controller.state, .disconnected)
        // 传输是丢给任务去关的：等一下。
        var closedCount = 0
        for _ in 0..<50 where closedCount == 0 {
            closedCount = await handles()[0].latest?.closeCount ?? 0
            if closedCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertGreaterThan(closedCount, 0, "连接关掉")

        // 没有会话在跑的直接关。
        let idle = MobileAgentHistoryFixture.tab(host: host, source: MobileAgentHistoryFixture.source())
        ws.openHistory(idle)
        flow.request(code: idle) { closed.append($0) }
        XCTAssertEqual(closed, [idle.id])
    }

    /// 键盘归属、实时活动、深链接、归档：Code 页里跑着的会话照终端标签页那样算。
    func testRunsCountAsTerminalsForKeyboardArchiveAndLinks() async throws {
        let (container, host) = try container()
        let (tab, model, _) = try await codeTab(host: host)
        let ws = MobileWorkspace()
        let (shell, _) = MobileFakeTerminal.tab(host: host, Self.prompt)
        shell.controller.start(profile: host, container: container, relay: HostKeyChallengeRelay())
        ws.open(.terminal(shell))
        ws.openHistory(tab)
        _ = try resume(tab, model, tool: .codex, container: container)
        let run = try XCTUnwrap(tab.runs.focused)
        _ = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        _ = await MobileFakeTerminal.waitUntilConnected(shell.controller)

        XCTAssertEqual(ws.allTerminals.map(\.term.id), [shell.id, run.terminal.id])
        XCTAssertEqual(ws.allTerminals.map(\.paneID), [ws.panes[0].id, MobileWorkspace.codePageID], "Code 页算单独一格")
        ws.handKeyboard(to: tab.keyboardTerminal)
        XCTAssertTrue(run.terminal.controller.ownsKeyboard, "Code 页在前、详情是终端：键盘归它")
        XCTAssertFalse(shell.controller.ownsKeyboard)
        XCTAssertTrue(run.terminal.controller.keyboardIntent === ws.keyboardIntent(forPane: MobileWorkspace.codePageID))
        ws.collapseKeyboardsOnLeave()
        XCTAssertFalse(ws.keyboardIntent(forPane: MobileWorkspace.codePageID).collapsed, "收起工作区不替 Code 页收键盘")

        let archive = ws.terminalTabArchive(showsWorkspace: true)
        XCTAssertEqual(archive.tabs.map(\.sessionID), [shell.controller.hostSessionID, run.terminal.controller.hostSessionID],
                       "仍按终端标签页记下会话 id（旧版读得懂），新版另记它属于哪台主机的 Code（`CodeTabArchiveTests`）")
        XCTAssertEqual(archive.activeIndex, 0, "工作区前台的终端")

        let other = ws.openHistory(MobileAgentHistoryFixture.tab(host: ServerProfile(), source: MobileAgentHistoryFixture.source()))
        XCTAssertTrue(ws.activeCode === other)
        tab.select(try XCTUnwrap(model.visibleFiles.first { $0.tool == .claude }))
        XCTAssertEqual(ws.revealTerminal(run.terminal.id), .code, "灵动岛 / 通知的深链接找得到 Code 页里的会话")
        XCTAssertTrue(ws.activeCode === tab, "那台主机做 Code 页的当前主机")
        XCTAssertEqual(tab.runs.focusedID, run.id)
        XCTAssertEqual(ws.revealTerminal(shell.id), .workspace)
        XCTAssertNil(ws.revealTerminal(UUID()))
        other.close()

        // 挪成普通终端标签页：同一个终端，开在工作区的聚焦格、到前台。
        let moved = try XCTUnwrap(tab.moveRunToTab(run.id, in: ws))
        XCTAssertTrue(moved === run.terminal)
        XCTAssertTrue(tab.runs.runs.isEmpty)
        XCTAssertEqual(ws.activeTab?.id, moved.id)
        XCTAssertEqual(ws.tabs.map(\.id), [shell.id, moved.id])
        XCTAssertEqual(moved.controller.state, .connected, "挪过去不断开")
        ws.close(moved.id)?.shutdown()
        shell.controller.close()
        tab.close()
    }

    /// 终端标签长按「历史会话」：在 Code 页上开这台主机，定位到终端当前目录；已经开着的选回它、再定位一次。工作区不动。
    func testLongPressOpensTheCodeTabAtTheTerminalDirectory() async throws {
        let (container, host) = try container()
        let ws = MobileWorkspace()
        let osc7 = "\u{1B}]7;file://box\(MobileAgentHistoryFixture.shop)\u{07}% "
        let (shell, _) = MobileFakeTerminal.tab(host: host, .transcript(osc7))
        shell.controller.start(profile: host, container: container, relay: HostKeyChallengeRelay())
        ws.open(.terminal(shell))
        let reported = await MobileFakeTerminal.waitUntil { shell.claudeHistoryDirectory != nil }
        XCTAssertTrue(reported)

        let code = try XCTUnwrap(ws.showCode(for: shell, container: container))
        XCTAssertTrue(ws.activeCode === code)
        XCTAssertEqual(ws.activeTab?.id, shell.id, "工作区不动")
        XCTAssertEqual(ws.tabs.count, 1)
        XCTAssertEqual(code.pendingReveal?.directory, MobileAgentHistoryFixture.shop)
        XCTAssertEqual(code.connection.tools, AgentHistoryTool.allCases)
        code.pendingReveal = nil

        let other = ws.openHistory(MobileAgentHistoryFixture.tab(host: ServerProfile(), source: MobileAgentHistoryFixture.source()))
        let again = try XCTUnwrap(ws.showCode(for: shell, container: container))
        XCTAssertTrue(again === code, "一台主机一个")
        XCTAssertTrue(ws.activeCode === code, "选回它")
        XCTAssertEqual(code.pendingReveal?.directory, MobileAgentHistoryFixture.shop, "再定位一次")
        other.close()

        let (demo, _) = MobileFakeTerminal.tab(host: DemoHostProfile.shared, .idle)
        XCTAssertNil(ws.showCode(for: demo, container: container), "体验主机没有")
        code.close()
        shell.controller.close()
    }

    /// 窄屏：详情这一层在「终端」与「记录」之间换（不另开一层）；露着终端时终端算前台，看记录时不算。
    func testNarrowDetailSwitchesBetweenTerminalAndRecord() async throws {
        let (container, host) = try container()
        let (tab, model, _) = try await codeTab(host: host)
        let store = MobileStore()
        store.showWorkspace = true
        let relay = HostKeyChallengeRelay()
        let ws = MobileWorkspace()
        ws.openHistory(tab)
        _ = MobileProbeWindow.make(size: CGSize(width: 390, height: 760), rootView:
            ClaudeHistorySessionBody(tab: tab) { _, _ in }
                .environment(store).environment(relay).environment(ws)
                .modelContainer(container)
                .defaultAppStorage(UserDefaults(suiteName: "CodeTabRunsTests.narrow")!))
        defer { UserDefaults().removePersistentDomain(forName: "CodeTabRunsTests.narrow") }

        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        tab.select(file)
        let plan = try XCTUnwrap(model.resumeCommand(for: file))
        tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container, relay: relay)
        let run = try XCTUnwrap(tab.runs.focused)
        let connected = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
        XCTAssertTrue(connected)
        let foreground = await MobileFakeTerminal.waitUntil { run.terminal.controller.isForeground }
        XCTAssertTrue(foreground, "详情露着终端：终端算前台")
        XCTAssertNotNil(run.terminal.controller.terminal.view.window, "终端挂在窗口里")

        tab.setShowsTerminal(run.id, false)
        let background = await MobileFakeTerminal.waitUntil { !run.terminal.controller.isForeground }
        XCTAssertTrue(background, "看记录时终端不算前台（移到屏外，不是透明）")
        XCTAssertNotNil(model.transcript, "同一层里换成记录")
        XCTAssertEqual(tab.runs.runs.count, 1)

        tab.setShowsTerminal(run.id, true)
        let back = await MobileFakeTerminal.waitUntil { run.terminal.controller.isForeground }
        XCTAssertTrue(back)
        tab.backToList()
        let listed = await MobileFakeTerminal.waitUntil { !run.terminal.controller.isForeground }
        XCTAssertTrue(listed, "返回列表：终端退到后面，会话照跑")
        XCTAssertEqual(run.terminal.controller.state, .connected)
        tab.close()
    }
}
