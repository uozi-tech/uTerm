import Foundation
import XCTest
@testable import uTerm

/// 侧栏重构核心回归测试：
/// - SQLite 本地索引（按 `effective_activity DESC` 持久化、单调 `liveActivity`、坏库重建）；
/// - 消除 `files[0]` 队头阻塞与空列表；
/// - 单调 `liveActivity` 跨后台重列不回跳、4 秒轮询顺序未变时不触发快照变更；
/// - `hiddenSessionIDs` / `continuedIn` 缩减行数后 `loadMore()` 不死锁；
/// - 暖缓存后台重列单波合并（`waitsForAll`）。
@MainActor
final class AgentHistoryIndexStoreTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session

    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("index-store-\(UUID().uuidString)")
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func waitUntil(iterations: Int = 400, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<iterations where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// 跨重启恢复直接按 `effective_activity DESC` 排序：被簿记行摸过 `mtime` 的旧会话排在真正近期活跃会话后面。
    func testIndexStoreOrdersByEffectiveActivityNotFileMtime() throws {
        let store = AgentHistoryIndexStore(directory: directory)
        let now = Date(timeIntervalSince1970: 2_000_000)
        let project = AgentHistoryProject(id: "-p", path: "/h/.claude/projects/-p", modifiedAt: now, directory: "/p", tool: .claude)

        let bookkeepingOld = AgentHistorySessionFile(
            sessionID: "old-bookkeeping", project: project, path: "/h/.claude/projects/-p/old-bookkeeping.jsonl",
            size: 100, modifiedAt: now)
        let trulyRecent = AgentHistorySessionFile(
            sessionID: "recent", project: project, path: "/h/.claude/projects/-p/recent.jsonl",
            size: 100, modifiedAt: now.addingTimeInterval(-3600))
        let workingEarlier = AgentHistorySessionFile(
            sessionID: "working", project: project, path: "/h/.claude/projects/-p/working.jsonl",
            size: 100, modifiedAt: now.addingTimeInterval(-7200))

        let metadata: [String: AgentHistorySessionMetadata] = [
            bookkeepingOld.path: .init(title: "旧会话", isListed: true, lastDirectory: "/p", resumeDirectory: "/p",
                                       gitBranch: nil, lastActivity: now.addingTimeInterval(-86_400 * 10)),
            trulyRecent.path: .init(title: "一小时前", isListed: true, lastDirectory: "/p", resumeDirectory: "/p",
                                    gitBranch: nil, lastActivity: now.addingTimeInterval(-3600)),
            workingEarlier.path: .init(title: "正在干活", isListed: true, lastDirectory: "/p", resumeDirectory: "/p",
                                       gitBranch: nil, lastActivity: now.addingTimeInterval(-7200)),
        ]
        let snapshot = AgentHistoryIndexStore.Snapshot(
            projects: [project],
            availableTools: [.claude],
            listedFiles: [bookkeepingOld, trulyRecent, workingEarlier],
            metadata: metadata,
            metadataKeys: Dictionary(uniqueKeysWithValues: [bookkeepingOld, trulyRecent, workingEarlier].map { ($0.path, $0.cacheKey) }),
            liveActivity: [workingEarlier.path: now.addingTimeInterval(30)],
            shownRows: 3)
        store.save(writes: ["host-1": snapshot], keepingKeys: ["host-1"])

        let reloaded = try XCTUnwrap(AgentHistoryIndexStore(directory: directory).load(key: "host-1"))
        XCTAssertEqual(reloaded.listedFiles.map(\.sessionID), ["working", "recent", "old-bookkeeping"],
                       "按 effective_activity（liveActivity 与 lastMessageAt 取大者）降序返回，不被簿记 mtime 干扰")
        XCTAssertEqual(reloaded.liveActivity[workingEarlier.path], now.addingTimeInterval(30))
    }

    /// 损坏的 SQLite 文件（含 WAL/SHM 残余）不会导致崩溃，能自动清空并在下次写入时重建。
    func testCorruptDatabaseRebuildsCleanly() throws {
        let store = AgentHistoryIndexStore(directory: directory)
        let project = AgentHistoryProject(id: "-p", path: "/p", modifiedAt: nil, directory: "/p", tool: .claude)
        let file = AgentHistorySessionFile(sessionID: "s1", project: project, path: "/p/s1.jsonl", size: 10, modifiedAt: Date())
        let snapshot = AgentHistoryIndexStore.Snapshot(
            projects: [project], availableTools: [.claude], listedFiles: [file], metadata: [:],
            metadataKeys: [:], liveActivity: [:], shownRows: 1)
        store.save(writes: ["k": snapshot], keepingKeys: ["k"])
        store.closeAll()

        let dbURL = try XCTUnwrap(store.fileURL(for: "k"))
        try Data("not-a-sqlite-db".utf8).write(to: dbURL)

        let reader = AgentHistoryIndexStore(directory: directory)
        XCTAssertNil(reader.load(key: "k"), "坏库当作缓存未命中")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path), "坏库文件被清理")

        reader.save(writes: ["k": snapshot], keepingKeys: ["k"])
        XCTAssertEqual(reader.load(key: "k")?.listedFiles.map(\.sessionID), ["s1"], "重新写入后恢复正常")
    }

    /// 消除队头阻塞：冷启动时即使 `files[0]` 卡住迟迟读不完，后面的会话照常批次提交并立刻显示，不再整片空白。
    func testSlowFirstFileDoesNotBlockVisibleFilesOnColdStart() async throws {
        let now = Date()
        let sessions = (0..<10).map { index in
            Session(id: "s\(index)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "会话 \(index)", modifiedAt: now.addingTimeInterval(-TimeInterval(index * 60)))
        }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        await source.holdMetadata(["s0"])

        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == 9 }

        XCTAssertEqual(model.visibleFiles.map(\.sessionID), (1..<10).map { "s\($0)" },
                       "files[0] 卡住不能阻塞 s1...s9 显示")
        XCTAssertTrue(model.hasMore, "s0 还没读完，仍处于加载更多状态")

        await source.releaseMetadata()
        await waitUntil { model.visibleFiles.count == 10 && !model.hasMore }
        XCTAssertEqual(model.visibleFiles.first?.sessionID, "s0", "s0 读完后插回顶部正确位置")
    }

    /// 单调 `liveActivity`：后台 `reload(showsLoading: false)` 不会清空刚活跃过的会话时间；
    /// 且每 4 秒轮询看到同一会话仍在顶部干活时，不触发 `listSnapshot` 变更（消除 4 秒侧栏重绘风暴）。
    func testLiveActivitySurvivesBackgroundReloadAndDoesNotChurnSnapshot() async throws {
        let now = Date()
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [
            Session(id: "a", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "a", modifiedAt: now.addingTimeInterval(-60)),
            Session(id: "b", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "b", modifiedAt: now.addingTimeInterval(-120)),
            Session(id: "c", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "c", modifiedAt: now.addingTimeInterval(-180)),
        ])
        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        await waitUntil { !model.hasMore && model.visibleFiles.count == 3 }
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["a", "b", "c"])

        // c 开始干活 → 升到最顶部。
        await source.setLiveSessions([source.liveSession("c", .working)])
        await model.refreshLiveSessions(now: now.addingTimeInterval(10))
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["c", "a", "b"])
        let snapshotAtT10 = model.listSnapshot

        // 4 秒后 c 仍在顶部干活：listSnapshot 完全相等，不引发无谓视图树刷新。
        await model.refreshLiveSessions(now: now.addingTimeInterval(14))
        XCTAssertEqual(model.listSnapshot, snapshotAtT10, "顺序与主机运行状态均未变，快照保持等值")

        // c 跑完进入 idle，随后触发后台重列（记录元数据时间戳尚未追上）：c 仍停在顶部不回跳。
        await source.setLiveSessions([source.liveSession("c", .idle)])
        await model.refreshLiveSessions(now: now.addingTimeInterval(18))
        await model.reload(showsLoading: false)
        await waitUntil { !model.isListing }
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["c", "a", "b"], "后台重列不能清空单调 liveActivity 导致行掉回去")
    }

    /// 隐藏控制台会话（`hiddenSessionIDs`）把第一页缩少到不足 24 行后，列表自动补满且 `loadMore()` 不死锁。
    func testHiddenSessionIDsDoNotDeadlockLoadMore() async throws {
        let now = Date()
        let sessions = (0..<60).map { index in
            Session(id: "s\(index)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "会话 \(index)", modifiedAt: now.addingTimeInterval(-TimeInterval(index * 60)))
        }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == 24 }

        // 藏掉前 6 个会话：模型应自动补齐到 24 行，并且继续 `loadMore()` 能正常翻到 48 行。
        model.hiddenSessionIDs = Set((0..<6).map { "s\($0)" })
        await waitUntil { model.visibleFiles.count == 24 && !model.visibleFiles.contains { $0.sessionID == "s0" } }
        XCTAssertEqual(model.visibleFiles.count, 24)
        XCTAssertFalse(model.visibleFiles.contains { $0.sessionID == "s0" })

        model.loadMore()
        await waitUntil { model.visibleFiles.count == 48 }
        XCTAssertEqual(model.visibleFiles.count, 48, "hiddenSessionIDs 缩减行数后翻页不会卡死")
    }

    /// 暖缓存后台重列（已有可见行）：等待慢工具齐了再一次性合并，不出现先刷快工具、再二次跳动。
    func testWarmBackgroundReloadWaitsForAllToolsInSingleWave() async throws {
        let now = Date()
        let fast = AgentHistoryFakeSource(tool: .claude, sessions: [
            Session(id: "c1", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "Claude", modifiedAt: now.addingTimeInterval(-60)),
        ])
        let slow = AgentHistoryFakeSource(tool: .codex, sessions: [
            Session(id: "x1", projectID: "p-codex", projectDirectory: "/srv/shop", resumeDirectory: "/srv/shop",
                    title: "Codex", modifiedAt: now.addingTimeInterval(-30)),
        ])
        let composite = AgentHistoryCompositeSource([fast, slow], patience: .milliseconds(30))
        let model = AgentHistoryModel(source: composite, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == 2 && !model.hasMore }

        // 后台重列时让 Codex 变慢并新增一条记录：因为侧栏已经有可见行，后台静默等待 Codex 一起返回，不留 pendingTools。
        await slow.setProjectsDelay(.milliseconds(120))
        await slow.add(Session(id: "x2", projectID: "p-codex", projectDirectory: "/srv/shop", resumeDirectory: "/srv/shop",
                               title: "Codex 新", modifiedAt: now))
        await model.reload(showsLoading: false)
        await waitUntil { model.visibleFiles.count == 3 }
        let pending = await composite.pendingTools
        XCTAssertTrue(pending.isEmpty, "暖缓存后台重列单波等齐全部工具")
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["x2", "x1", "c1"])
    }

    /// 排在当前分页窗口（24 行）之后的运行中会话：通过 `activeRunPaths` 优先读元数据并按真实活跃时间保底留在 `visibleFiles`，
    /// 不落进 `AgentHistoryRunPlacement.leading` 强行提到「今天」第 1 位或把旧项目组顶到最前面；翻页时也不重复、不闪跳。
    func testActiveRunBeyondDisplayLimitStaysInChronologicalOrderNotLeading() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 20, minute: 30)))

        var sessions = (0..<40).map { index in
            Session(id: "s\(index)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "近期会话 \(index)", modifiedAt: now.addingTimeInterval(-TimeInterval(index * 60)))
        }
        sessions.append(Session(id: "morning-run", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                                title: "早上停住的会话", modifiedAt: now.addingTimeInterval(-8 * 3600)))
        sessions.append(Session(id: "yesterday-run", projectID: ClaudeProjectPath.encode("/srv/other"), resumeDirectory: "/srv/other",
                                title: "昨天的旧会话", modifiedAt: now.addingTimeInterval(-30 * 3600)))

        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == 24 }

        let newestPath = try XCTUnwrap(model.files.first { $0.sessionID == "s0" }?.path)
        let morningPath = try XCTUnwrap(model.files.first { $0.sessionID == "morning-run" }?.path)
        let yesterdayPath = try XCTUnwrap(model.files.first { $0.sessionID == "yesterday-run" }?.path)

        // 模拟 Code 标签页里同时开着刚刚活跃的 s0，以及早上和昨天已空闲的旧会话。
        model.activeRunPaths = [newestPath, morningPath, yesterdayPath]
        await waitUntil {
            model.visibleFiles.contains { $0.path == morningPath }
                && model.visibleFiles.contains { $0.path == yesterdayPath }
        }

        XCTAssertEqual(model.visibleFiles.count, 26, "第一页 24 条 + 2 条窗口外的运行中会话")
        XCTAssertEqual(model.visibleFiles.first?.sessionID, "s0", "最新活跃的会话保持在第 1 位")
        XCTAssertEqual(model.visibleFiles.suffix(2).map(\.sessionID), ["morning-run", "yesterday-run"],
                       "窗口外的运行中会话按真实活跃时间排在后面")

        struct Run: Identifiable {
            let id = UUID()
            let path: String
            let directory: String
            let tool: AgentHistoryTool = .claude
        }
        let runs = [
            Run(path: morningPath, directory: "/srv/shop"),
            Run(path: yesterdayPath, directory: "/srv/other"),
            Run(path: newestPath, directory: "/srv/shop"),
        ]

        // 按日期分组：morning-run 在「今天」末尾、yesterday-run 留在「昨天」，都不落进 leading 抢第一行。
        let dateGroups = model.groups(by: .date, now: now, calendar: calendar)
        let datePlacement = AgentHistoryRunPlacement(runs: runs, path: \.path, directory: \.directory,
                                                     tool: \.tool, groups: dateGroups)
        XCTAssertTrue(datePlacement.top.isEmpty)
        XCTAssertTrue(datePlacement.leading.isEmpty)
        XCTAssertEqual(Set(datePlacement.inList.keys), [newestPath, morningPath, yesterdayPath])
        let todayGroup = try XCTUnwrap(dateGroups.first { $0.kind == .date(.today) })
        let yesterdayGroup = try XCTUnwrap(dateGroups.first { $0.kind == .date(.yesterday) })
        XCTAssertEqual(todayGroup.files.first?.sessionID, "s0")
        XCTAssertEqual(todayGroup.files.last?.sessionID, "morning-run")
        XCTAssertEqual(yesterdayGroup.files.map(\.sessionID), ["yesterday-run"])
        let rows = AgentHistoryListing.rows(groups: dateGroups, placement: datePlacement, tool: \.tool,
                                            collapsed: [], isMultiTool: false)
        let todayFileIDs = rows.compactMap { row -> String? in
            if case .file(let file, _, _) = row { return file.sessionID }
            return nil
        }
        XCTAssertEqual(todayFileIDs.first, "s0", "拍平渲染时 s0 排在第一行，不被早上的旧会话压到第二")

        // 按项目分组：yesterday-run 所在的旧项目 /srv/other 不会被 liftingNewRuns 抬到 /srv/shop 前面。
        let projectGroups = model.groups(by: .project, now: now, calendar: calendar)
        let projectPlacement = AgentHistoryRunPlacement(runs: runs, path: \.path, directory: \.directory,
                                                        tool: \.tool, groups: projectGroups)
        let lifted = AgentHistoryListing.liftingNewRuns(projectGroups, placement: projectPlacement, status: { _ in .unreported })
        XCTAssertEqual(lifted.map(\.id), ["project:/srv/shop", "project:/srv/other"])

        // 翻页加载剩余会话：中间会话插入到 morning-run 上面，总数 42 且不重复、最终 hasMore 归 false。
        model.loadMore()
        await waitUntil { model.visibleFiles.count == 42 && !model.hasMore }
        XCTAssertEqual(model.visibleFiles.count, 42)
        XCTAssertEqual(Set(model.visibleFiles.map(\.path)).count, 42, "翻页跨过保底行时不重复")
        XCTAssertEqual(model.visibleFiles.suffix(2).map(\.sessionID), ["morning-run", "yesterday-run"])
        XCTAssertFalse(model.hasMore)

        // 恰好 25 条且第 25 条已通过 activeRunPaths 纳入可见列表时，hasMore 应为 false（避免卡在「正在读取…」）。
        let exactSessions = (0..<25).map { index in
            Session(id: "e\(index)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "精确 \(index)", modifiedAt: now.addingTimeInterval(-TimeInterval(index * 60)))
        }
        let exactSource = AgentHistoryFakeSource(tool: .claude, sessions: exactSessions)
        let exactModel = AgentHistoryModel(source: exactSource, preferredDirectory: nil, followsCurrentProject: false)
        await exactModel.start()
        await waitUntil { exactModel.visibleFiles.count == 24 }
        let lastPath = try XCTUnwrap(exactModel.files.first { $0.sessionID == "e24" }?.path)
        exactModel.activeRunPaths = [lastPath]
        await waitUntil { exactModel.visibleFiles.count == 25 && !exactModel.hasMore }
        XCTAssertEqual(exactModel.visibleFiles.count, 25)
        XCTAssertFalse(exactModel.hasMore, "全部 25 条都已可见，不应再显示加载更多")
    }
}
