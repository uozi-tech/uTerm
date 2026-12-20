import XCTest
@testable import uTerm

/// 置顶：存储（顺序、按主机分开、持久化读回、上限、找不到的不删）、列表（「置顶」一组在最上、原组里去重、筛选、四种分组）、
/// 拖动的纯函数、行上工具名的规则。数据全是手写的假数据；偏好用一次性的 `UserDefaults(suiteName:)`，不碰标准偏好。
@MainActor
final class AgentHistoryPinsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AgentHistoryPinsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func key(_ id: String, _ tool: AgentHistoryTool = .claude) -> AgentHistoryPinKey {
        AgentHistoryPinKey(tool: tool, sessionID: id)
    }

    private func project(_ id: String, tool: AgentHistoryTool, directory: String? = nil) -> AgentHistoryProject {
        AgentHistoryProject(id: id, path: "/fake/\(tool.rawValue)/\(id)", modifiedAt: nil, directory: directory, tool: tool)
    }

    private func file(_ id: String, _ project: AgentHistoryProject, age: TimeInterval = 0) -> AgentHistorySessionFile {
        AgentHistorySessionFile(sessionID: id, project: project, path: project.path + "/\(id).jsonl", size: 100,
                                modifiedAt: now.addingTimeInterval(-age))
    }

    private func meta(_ directory: String?, listed: Bool = true) -> AgentHistorySessionMetadata {
        AgentHistorySessionMetadata(title: nil, isListed: listed, lastDirectory: directory, resumeDirectory: directory,
                                    gitBranch: "main", lastActivity: nil)
    }

    // MARK: 存储

    func testKeyAndHostEncoding() {
        XCTAssertEqual(key("0b7e-a1").stored, "claude:0b7e-a1")
        XCTAssertEqual(AgentHistoryPinKey(stored: "codex:x:1"), key("x:1", .codex), "会话 ID 里的冒号照留")
        XCTAssertNil(AgentHistoryPinKey(stored: "vim:1"), "认不出的工具")
        XCTAssertNil(AgentHistoryPinKey(stored: "claude:"))
        let id = UUID(uuidString: "6F1C2B0E-2D7A-4B5C-9E8F-0A1B2C3D4E5F")!
        XCTAssertEqual(AgentHistoryPinHost.server(id).stored, "server:6F1C2B0E-2D7A-4B5C-9E8F-0A1B2C3D4E5F")
        XCTAssertEqual(AgentHistoryPinHost.pairedMac(id).stored, "mac:6F1C2B0E-2D7A-4B5C-9E8F-0A1B2C3D4E5F")
        XCTAssertEqual(AgentHistoryPinHost.local.stored, "local")
        for host in [AgentHistoryPinHost.server(id), .pairedMac(id), .local] {
            XCTAssertEqual(AgentHistoryPinHost(stored: host.stored), host, "读得回来")
        }
        for bad in ["", "server:", "mac:x", "vm:6F1C2B0E-2D7A-4B5C-9E8F-0A1B2C3D4E5F", "6F1C2B0E-2D7A-4B5C-9E8F-0A1B2C3D4E5F"] {
            XCTAssertNil(AgentHistoryPinHost(stored: bad), "认不出的：\(bad)")
        }
    }

    func testPinsKeepOrderPerHostAndPersist() throws {
        let server = UUID()
        let pins = AgentHistoryPins(host: .server(server), defaults: defaults, now: { self.now })
        pins.pin(key("a"))
        pins.pin(key("b", .codex))
        pins.pin(key("a"))
        XCTAssertEqual(pins.keys, [key("a"), key("b", .codex)], "新置顶的排最后；已经置顶的不动")

        let local = AgentHistoryPins(host: .local, defaults: defaults)
        XCTAssertTrue(local.keys.isEmpty, "按主机分开")
        local.pin(key("a"))

        let reread = AgentHistoryPins(host: .server(server), defaults: defaults)
        XCTAssertEqual(reread.keys, [key("a"), key("b", .codex)], "读回来顺序不变")
        pins.unpin(key("a"))
        XCTAssertEqual(reread.keys, [key("b", .codex)], "同一台主机的另一个列表跟着变")
        XCTAssertEqual(AgentHistoryPins(host: .local, defaults: defaults).keys, [key("a")])

        // 只存「工具 + 会话 ID」和置顶时间，没有标题、路径。
        let data = try XCTUnwrap(defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessions))
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("codex:b"))
        XCTAssertFalse(text.contains("/fake"))

        pins.unpin(key("b", .codex))
        local.unpin(key("a"))
        XCTAssertNil(defaults.object(forKey: DefaultsKey.agentHistoryPinnedSessions), "都取消了：键也删掉")
    }

    func testBrokenStorageCountsAsEmptyAndUnknownEntriesAreSkipped() {
        defaults.set(Data("not json".utf8), forKey: DefaultsKey.agentHistoryPinnedSessions)
        XCTAssertTrue(AgentHistoryPins(host: .local, defaults: defaults).keys.isEmpty)
        let json = #"{"local":[{"key":"vim:1","pinnedAt":0},{"key":"claude:a","pinnedAt":0}]}"#
        defaults.set(Data(json.utf8), forKey: DefaultsKey.agentHistoryPinnedSessions)
        XCTAssertEqual(AgentHistoryPins(host: .local, defaults: defaults).keys, [key("a")], "认不出的那一条跳过")
    }

    func testLimitDropsTheEarliestPinned() {
        var entries: [AgentHistoryPinEntry] = []
        for index in 0..<3 {
            entries = AgentHistoryPinning.appending(key("\(index)"), to: entries,
                                                    now: now.addingTimeInterval(Double(index)), limit: 3)
        }
        // 第 1 个拖到最前面：它不是最早置顶的。
        entries = AgentHistoryPinning.placing(key("1"), at: 0, visible: entries.map(\.key), in: entries, now: now, limit: 3)
        entries = AgentHistoryPinning.appending(key("3"), to: entries, now: now.addingTimeInterval(9), limit: 3)
        XCTAssertEqual(entries.map(\.key), [key("1"), key("2"), key("3")], "丢最早置顶的（0），不是排在最前的")
        XCTAssertEqual(AgentHistoryPinning.limit, 200)
    }

    // MARK: 列表

    func testResolvedSkipsMissingButDoesNotDelete() {
        let p = project("p", tool: .claude)
        let a = file("a", p), b = file("b", p, age: 5), hidden = file("h", p, age: 9)
        let metadata = [a.path: meta(nil), hidden.path: meta(nil, listed: false)]
        let pins = AgentHistoryPins(host: .local, defaults: defaults)
        for id in ["gone", "b", "a", "h"] { pins.pin(key(id)) }

        let shown = AgentHistoryPinning.resolved(pins.keys, in: [a, b, hidden], metadata: metadata)
        XCTAssertEqual(shown.map(\.sessionID), ["a"], "删掉的、还没读到信息的、不列出来的都不显示")
        XCTAssertEqual(pins.keys.count, 4, "但不从存储里删")
        XCTAssertEqual(AgentHistoryPins(host: .local, defaults: defaults).keys.count, 4)
    }

    func testPinnedGroupComesFirstAndLeavesItsOldGroup() {
        let shop = "/srv/shop", infra = "/srv/infra"
        let claude = project(ClaudeProjectPath.encode(shop), tool: .claude)
        let codex = project("r", tool: .codex, directory: infra)
        let files = [file("c1", claude, age: 1), file("x1", codex, age: 2), file("c2", claude, age: 3)]
        let metadata = Dictionary(uniqueKeysWithValues: files.map { ($0.path, meta($0.tool == .claude ? shop : infra)) })
        let pinned = AgentHistoryPinning.resolved([key("x1", .codex), key("c2")], in: files, metadata: metadata)

        for grouping in AgentHistoryGrouping.allCases {
            let groups = AgentHistoryListing.groups(files, by: grouping, metadata: metadata, pinned: pinned, now: now)
            XCTAssertEqual(groups.first?.kind, .pinned, "\(grouping)：「置顶」一组在最上")
            XCTAssertEqual(groups.first?.files.map(\.sessionID), ["x1", "c2"], "\(grouping)：按用户排的顺序")
            let rest = groups.dropFirst().flatMap(\.files).map(\.sessionID)
            XCTAssertEqual(rest, ["c1"], "\(grouping)：置顶的只在「置顶」里出现一次")
            XCTAssertTrue(groups.dropFirst().allSatisfy { !$0.files.isEmpty }, "\(grouping)：减到 0 的组不出")
            XCTAssertTrue(groups.allSatisfy { AgentHistoryListing.showsHeader($0, in: groups) },
                          "\(grouping)：有「置顶」时，不分组的那一组也画标题")
        }
        let project = AgentHistoryListing.groups(files, by: .project, metadata: metadata, pinned: pinned)
        XCTAssertEqual(project.map(\.id), [AgentHistoryGroup.pinnedID, "project:" + shop], "infra 那组只有置顶的那个：不出")
        XCTAssertEqual(AgentHistoryText.groupTitle(project[0]), AgentHistoryText.pinnedTitle)

        let none = AgentHistoryListing.groups(files, by: .none, metadata: metadata)
        XCTAssertEqual(none.map(\.kind), [.all], "没有置顶：没有这一组")
        XCTAssertFalse(AgentHistoryListing.showsHeader(none[0], in: none), "只有一组「不分组」：不画标题")
    }

    /// 被「显示」筛掉的工具，它的置顶会话也不显示；读到信息之前先把置顶的读出来。
    func testFilteredToolHidesItsPinsAndPinsAreReadFirst() async throws {
        let old = Date().addingTimeInterval(-86_400 * 90)
        var sessions = (0..<40).map { index in
            AgentHistoryFakeSource.Session(id: "c\(index)", projectID: "-srv-shop", resumeDirectory: "/srv/shop",
                                           title: "第 \(index) 个", modifiedAt: Date().addingTimeInterval(-Double(index) * 60))
        }
        sessions.append(.init(id: "c-old", projectID: "-srv-shop", resumeDirectory: "/srv/shop", title: "很早的那个",
                              modifiedAt: old))
        let claude = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let codex = AgentHistoryFakeSource(tool: .codex, sessions: [
            .init(id: "x1", projectID: "2026-11-20", projectDirectory: "/srv/shop", resumeDirectory: "/srv/shop",
                  title: "Codex 的", modifiedAt: Date()),
        ])
        let history = AgentHistoryModel(source: AgentHistoryCompositeSource([claude, codex]), preferredDirectory: nil,
                                        followsCurrentProject: false)
        let pins = AgentHistoryPins(host: .local, defaults: defaults)
        pins.pin(key("c-old"))
        pins.pin(key("x1", .codex))
        history.pins = pins
        await history.start()
        for _ in 0..<200 where history.pinnedFiles.count < 2 { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(history.pinnedFiles.map(\.sessionID), ["c-old", "x1"],
                       "排在很后面的置顶会话不等翻页，先读出来")
        XCTAssertFalse(history.visibleFiles.contains { $0.sessionID == "c-old" }, "列表本身还没翻到它")

        history.setShownTools([.claude])
        XCTAssertEqual(history.pinnedFiles.map(\.sessionID), ["c-old"], "筛掉 Codex：它的置顶会话也不显示")
        XCTAssertEqual(pins.keys.count, 2, "存储不动")
    }

    // MARK: 拖动

    func testPlacingByVisiblePosition() {
        let entries = ["a", "hidden", "b", "c"].enumerated().map {
            AgentHistoryPinEntry(key: key($0.element), pinnedAt: now.addingTimeInterval(Double($0.offset)))
        }
        let visible = [key("a"), key("b"), key("c")]
        func order(_ moved: String, _ index: Int) -> [String] {
            AgentHistoryPinning.placing(key(moved), at: index, visible: visible, in: entries, now: now).map(\.key.sessionID)
        }
        XCTAssertEqual(order("c", 0), ["c", "a", "hidden", "b"], "组内拖到第一个")
        XCTAssertEqual(order("a", 2), ["hidden", "b", "c", "a"], "拖到最后：排在最后一个看得见的后面")
        XCTAssertEqual(order("a", 1), ["hidden", "b", "a", "c"], "看不见的那条相对顺序不变")
        XCTAssertEqual(order("new", 1), ["a", "hidden", "new", "b", "c"], "从下面拖进来：落在哪就排在哪")
        XCTAssertEqual(AgentHistoryPinning.placing(key("new"), at: 0, visible: [], in: [], now: now).map(\.key), [key("new")])

        let kept = AgentHistoryPinning.placing(key("b"), at: 0, visible: visible, in: entries, now: now.addingTimeInterval(99))
        XCTAssertEqual(kept.first { $0.key == key("b") }?.pinnedAt, entries[2].pinnedAt, "组内重排保留原来的置顶时间")
    }

    func testDropTargetByPosition() {
        // 置顶组的下沿在 100；别的两行中线在 40、70。
        XCTAssertEqual(AgentHistoryPinning.drop(at: 20, pinnedBottom: 100, otherRowMidYs: [40, 70], draggedIsPinned: false),
                       .pin(index: 0))
        XCTAssertEqual(AgentHistoryPinning.drop(at: 55, pinnedBottom: 100, otherRowMidYs: [40, 70], draggedIsPinned: true),
                       .pin(index: 1))
        XCTAssertEqual(AgentHistoryPinning.drop(at: 95, pinnedBottom: 100, otherRowMidYs: [40, 70], draggedIsPinned: true),
                       .pin(index: 2))
        XCTAssertEqual(AgentHistoryPinning.drop(at: 140, pinnedBottom: 100, otherRowMidYs: [40, 70], draggedIsPinned: true),
                       .unpin, "拖出「置顶」：取消")
        XCTAssertEqual(AgentHistoryPinning.drop(at: 140, pinnedBottom: 100, otherRowMidYs: [40, 70], draggedIsPinned: false),
                       .none, "没置顶的在下面拖来拖去：不动")
        XCTAssertEqual(AgentHistoryPinning.drop(at: 140, pinnedBottom: nil, otherRowMidYs: [], draggedIsPinned: false), .none)
    }

    func testDragModelOnlyAcceptsItsOwnDrag() {
        let p = project("p", tool: .claude)
        let pinned = [file("a", p), file("b", p)]
        let mine = AgentHistoryPinDragModel(), other = AgentHistoryPinDragModel()
        XCTAssertFalse(mine.ownsCurrentDrag)
        mine.begin(key("c"))
        XCTAssertTrue(mine.ownsCurrentDrag)
        other.begin(key("a"))
        XCTAssertFalse(mine.ownsCurrentDrag, "别的列表起的拖动不接（上一次没落下的也不算）")
        XCTAssertTrue(other.ownsCurrentDrag)

        other.frames = [.pinnedHeader: CGRect(x: 0, y: 0, width: 200, height: 26),
                        .pinnedRow(key("a")): CGRect(x: 0, y: 28, width: 200, height: 40),
                        .pinnedRow(key("b")): CGRect(x: 0, y: 70, width: 200, height: 40)]
        XCTAssertEqual(other.drop(at: CGPoint(x: 10, y: 100), pinned: pinned, pinnedCollapsed: false), .pin(index: 1),
                       "a 在组里往下拖到 b 的下半：排到 b 后面")
        other.setTarget(.pin(index: 1))
        XCTAssertTrue(other.isOver)
        XCTAssertTrue(other.isLifted(key("a")), "悬在列表上时被拖的那一行变淡")
        XCTAssertEqual(other.drop(at: CGPoint(x: 10, y: 300), pinned: pinned, pinnedCollapsed: false), .unpin)
        XCTAssertEqual(other.drop(at: CGPoint(x: 10, y: 20), pinned: pinned, pinnedCollapsed: true), .pin(index: 1),
                       "组折起来了：落在组标题上排到最后")
        other.end()
        XCTAssertFalse(other.ownsCurrentDrag)
        XCTAssertFalse(other.isOver)
    }

    /// 用户报：拖进「置顶」时看不出会排在哪（插入线去掉之后没有任何落点预览）。落点那里要让出一行空档，
    /// 落回原处不让；让出空档挤动了后面的行也不改落点（按让出之前的位置算，空档不跟着光标来回跳）。
    func testDropPreviewOpensAGapAtTheLandingSpot() {
        let keys = [key("a"), key("b"), key("c")]
        let pinned = keys.map { file($0.sessionID, project("p", tool: .claude)) }
        let drag = AgentHistoryPinDragModel()
        let frames: [AgentHistoryPinDragModel.Slot: CGRect] = [
            .pinnedHeader: CGRect(x: 0, y: 0, width: 200, height: 26),
            .pinnedRow(key("a")): CGRect(x: 0, y: 28, width: 200, height: 30),
            .pinnedRow(key("b")): CGRect(x: 0, y: 60, width: 200, height: 30),
            .pinnedRow(key("c")): CGRect(x: 0, y: 92, width: 200, height: 30)]
        for (slot, frame) in frames { drag.record(frame, for: slot) }

        // 从下面拖一个没置顶的进来。
        drag.begin(key("x"))
        XCTAssertNil(drag.previewIndex(pinned: keys), "还没悬到列表上：没有空档")
        drag.setTarget(drag.drop(at: CGPoint(x: 10, y: 70), pinned: pinned, pinnedCollapsed: false))
        XCTAssertEqual(drag.target, .pin(index: 1))
        XCTAssertEqual(drag.previewIndex(pinned: keys), 1)

        // 空档把 b、c 往下挤了一行：挤过的位置不记，落点不变。
        drag.record(CGRect(x: 0, y: 92, width: 200, height: 30), for: .pinnedRow(key("b")))
        drag.record(CGRect(x: 0, y: 124, width: 200, height: 30), for: .pinnedRow(key("c")))
        XCTAssertEqual(drag.frames[.pinnedRow(key("b"))]?.minY, 60)
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 70), pinned: pinned, pinnedCollapsed: false), .pin(index: 1))

        // 拖到最后：空档在 c 下面；光标再往下落到空档里（越过 c 原来的下沿）仍算在组里，空档不收回。
        drag.setTarget(drag.drop(at: CGPoint(x: 10, y: 115), pinned: pinned, pinnedCollapsed: false))
        XCTAssertEqual(drag.target, .pin(index: 3))
        XCTAssertEqual(drag.previewIndex(pinned: keys), 3)
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 140), pinned: pinned, pinnedCollapsed: false), .pin(index: 3))
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 200), pinned: pinned, pinnedCollapsed: false), .none,
                       "拖过空档再往下：没置顶的不动")

        // 组里自己换位置：被拖的那一行收起来（`isLifted`），空档跟着光标走，落回原处也让（就在它原来那一格）。
        // 三行还是占三格：落在第几格就排第几个。
        drag.setTarget(nil)
        drag.begin(key("b"))
        drag.setTarget(drag.drop(at: CGPoint(x: 10, y: 70), pinned: pinned, pinnedCollapsed: false))
        XCTAssertEqual(drag.target, .pin(index: 1))
        XCTAssertTrue(drag.isLifted(key("b")))
        XCTAssertEqual(drag.previewIndex(pinned: keys), 1, "b 落回原处：空档就在它原来那一格")
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 30), pinned: pinned, pinnedCollapsed: false), .pin(index: 0),
                       "第一格")
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 110), pinned: pinned, pinnedCollapsed: false), .pin(index: 2),
                       "第三格：排到最后")
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 124), pinned: pinned, pinnedCollapsed: false), .pin(index: 2),
                       "组的下沿不变（多一格空档、少被拖的一行）：还在组里")
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 140), pinned: pinned, pinnedCollapsed: false), .unpin,
                       "拖出组：取消置顶")
        drag.setTarget(.unpin)
        XCTAssertNil(drag.previewIndex(pinned: keys), "拖出组：不让空档")
        // 组里的行拖出去要越过组的下沿半行（`leaveMargin`，2026-12-11：以前 3pt，想拖到最后一格、手多带了一点就取消了置顶）。
        // 拖出去之后被拖的收起来了、没有空档，组矮了一行（下沿在 90）：往回到下沿下面半行以内才又进来，不来回跳。
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 110), pinned: pinned, pinnedCollapsed: false), .unpin,
                       "组矮了一行：c 原来的下半已经在组外")
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 100), pinned: pinned, pinnedCollapsed: false), .pin(index: 2),
                       "回到收起后的组的下沿往下半行以内：又进来了")
        drag.setTarget(.pin(index: 2))
        XCTAssertEqual(drag.drop(at: CGPoint(x: 10, y: 130), pinned: pinned, pinnedCollapsed: false), .pin(index: 2),
                       "在组里时比下沿（122）低小半行：卡片大半还在组里，仍是最后一格")

        // 离开列表：位置重新照常记。
        drag.end()
        drag.record(CGRect(x: 0, y: 60, width: 200, height: 30), for: .pinnedRow(key("b")))
        XCTAssertEqual(drag.frames[.pinnedRow(key("b"))]?.minY, 60)
    }

    /// 用户录屏逐帧看到：在懒栈里插空档、收起被拖的行，下面的行是旧位置淡出、新位置淡入的重影，不是滑过去。
    /// 改成只挪画出来的位置：每一行挪几行、空档画在哪一行上，按拍平列表的下标算。
    func testShiftLayoutMovesRowsInsteadOfResizingThem() {
        // 0 置顶标题，1 a，2 b，3 c，4 今天标题，5、6 今天的两行。
        let keys = [key("a"), key("b"), key("c")]
        let layout = AgentHistoryPinShiftLayout(pinnedKeys: keys, pinnedRows: [1, 2, 3], rowCount: 7)
        func shifts(_ plan: AgentHistoryPinShiftLayout.Plan) -> [Int] {
            (0..<7).map { AgentHistoryPinShiftLayout.shift($0, in: plan) }
        }

        XCTAssertEqual(layout.plan(target: nil, dragging: key("x")), .none, "没悬在列表上：不让")

        // 从外面拖进来，落在 b 前面：空档画在 b 上面一格，b 和它下面的都往下挪一行。
        var plan = layout.plan(target: .pin(index: 1), dragging: key("x"))
        XCTAssertEqual(plan.gapRow, 2)
        XCTAssertTrue(plan.above)
        XCTAssertNil(plan.liftedRow)
        XCTAssertEqual(shifts(plan), [0, 0, 1, 1, 1, 1, 1])

        // 落在组的最后：空档画在下一组标题上面一格。
        plan = layout.plan(target: .pin(index: 3), dragging: key("x"))
        XCTAssertEqual(plan.gapRow, 4)
        XCTAssertEqual(shifts(plan), [0, 0, 0, 0, 1, 1, 1])

        // 组里拖 b：b 藏起来，落回原处时空档就在它那一格，别的行都不动。
        plan = layout.plan(target: .pin(index: 1), dragging: key("b"))
        XCTAssertEqual(plan.liftedRow, 2)
        XCTAssertEqual(plan.gapRow, 3)
        XCTAssertEqual(shifts(plan), [0, 0, 0, 0, 0, 0, 0])

        // b 拖到最前：a 往下挪一行补上 b 的位置。
        plan = layout.plan(target: .pin(index: 0), dragging: key("b"))
        XCTAssertEqual(plan.gapRow, 1)
        XCTAssertEqual(shifts(plan), [0, 1, 1, 0, 0, 0, 0])

        // b 拖到最后：c 往上挪一行，空档在 c 原来那一格，下面不动。
        plan = layout.plan(target: .pin(index: 2), dragging: key("b"))
        XCTAssertEqual(plan.gapRow, 4)
        XCTAssertEqual(shifts(plan), [0, 0, 0, -1, 0, 0, 0])

        // b 拖出组：没有空档，b 后面的都往上挪一行，组矮了一行。
        plan = layout.plan(target: .unpin, dragging: key("b"))
        XCTAssertNil(plan.gapRow)
        XCTAssertEqual(shifts(plan), [0, 0, 0, -1, -1, -1, -1])

        // 组是列表的最后一样：空档画在最后一行下面一格。
        let short = AgentHistoryPinShiftLayout(pinnedKeys: keys, pinnedRows: [1, 2, 3], rowCount: 4)
        plan = short.plan(target: .pin(index: 3), dragging: key("x"))
        XCTAssertEqual(plan.gapRow, 3)
        XCTAssertFalse(plan.above)
        XCTAssertEqual((0..<4).map { AgentHistoryPinShiftLayout.shift($0, in: plan) }, [0, 0, 0, 0])

        // 组收着（没有行）：不让。
        let collapsed = AgentHistoryPinShiftLayout(pinnedKeys: [], pinnedRows: [], rowCount: 3)
        XCTAssertEqual(collapsed.plan(target: .pin(index: 2), dragging: key("x")), .none)
    }

    /// 用户报（2026-12-11）：从下面往「置顶」拖，松手时还有残影。插进「置顶」、从原来那一组拿走会真的改懒栈的布局，
    /// 带着动画改，中间那些行就是旧位置淡出、新位置淡入。改成两拍：先不带动画改布局、每一行按松手前画在的地方挪回去，
    /// 再把偏移动画归零。这里核：第一拍每一行都画在松手前的地方；第二拍只有原位置拿走后下面要补上来的行挪，
    /// 中间那些行（让开时已经挪到新位置的）不挪；落进来的那一行正好落在空档上。
    func testDroppingFromBelowSettlesEveryRowWhereItWasDrawn() {
        let p = project("p", tool: .claude)
        let files = (0..<7).map { file("f\($0)", p, age: TimeInterval($0)) }
        let metadata = Dictionary(uniqueKeysWithValues: files.map { ($0.path, meta(nil)) })
        let placement = AgentHistoryRunPlacement<AgentHistoryRunRow>(runs: [], path: { _ in nil }, listed: [])
        func rows(pinned: [String]) -> [AgentHistoryListRow<AgentHistoryRunRow>] {
            let pinnedFiles = pinned.compactMap { id in files.first { $0.sessionID == id } }
            let groups = AgentHistoryListing.groups(files, by: .none, metadata: metadata, pinned: pinnedFiles, now: now)
            return AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool, collapsed: [],
                                            isMultiTool: false)
        }
        // 0 置顶标题，1 f0，2 全部标题，3 f1 … 8 f6。把 f5 从下面拖进「置顶」，排在 f0 后面。
        let before = AgentHistoryPinShiftLayout(rows: rows(pinned: ["f0"]))
        let dragged = AgentHistoryPinKey(files[5])
        let plan = before.plan(target: .pin(index: 1), dragging: dragged)
        XCTAssertEqual(plan.gapRow, 2, "空档在「全部」标题上面一格")
        let drawn = before.drawnY(plan: plan)

        let after = AgentHistoryPinShiftLayout(rows: rows(pinned: ["f0", "f5"]))
        let stride = AgentHistoryRowLayout.rowHeight + AgentHistoryRowLayout.spacing
        var settle: [String: CGFloat] = [:]
        for (index, id) in after.rowIDs.enumerated() {
            if let shown = drawn[id] { settle[id] = shown - after.rowTops[index] }
        }
        let landed = AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(files[5].path)
        XCTAssertNil(settle[landed], "落进来的那一行是新的一行，照新位置画")
        XCTAssertEqual(after.rowTops[after.rowIDs.firstIndex(of: landed)!], before.rowTops[2],
                       "落进来的那一行正好落在空档上")
        for id in [files[0].path, AgentHistoryGroup.pinnedID] + files[1...4].map(\.path) {
            let match = after.rowIDs.contains(id) ? settle[id] : 0
            XCTAssertEqual(match ?? 0, 0, accuracy: 0.01, "\(id)：让开时已经挪到新位置，松手不再动")
        }
        XCTAssertEqual(settle[files[6].path] ?? 0, stride, accuracy: 0.01, "f6：f5 拿走后要往上补一行，从原处滑上去")
        XCTAssertNil(after.rowIDs.firstIndex(of: files[5].path), "f5 不再出现在原来那一组")

        // 模型：第一拍记下、第二拍清掉；新的一次拖动也清掉。
        let drag = AgentHistoryPinDragModel()
        drag.begin(dragged)
        drag.land(dragged, settling: drawn)
        XCTAssertEqual(drag.settling, drawn)
        drag.finishSettling()
        XCTAssertNil(drag.settling)
        drag.land(dragged, settling: drawn)
        drag.begin(dragged)
        XCTAssertNil(drag.settling)
    }

    /// 用户录屏（2026-12-11）：在「置顶」组里拖动，松手后被拖的那一行先在原来的位置冒出来、压着别的行一路滑到新位置，
    /// 空档还空着。松手那一拍每一行按「松手前画在哪」摆回去：被拖的那一行松手前是藏着的，屏幕上代替它的是空档，
    /// 所以记的是空档的位置——正好是它的新位置，一格都不用滑；别的行让开时已经在新位置上，也不动。
    /// 拖出组（取消置顶）时没有空档：不记它（松手后「置顶」里没有这一行了）。
    func testReorderSettlesTheDraggedRowIntoTheGap() {
        let p = project("p", tool: .claude)
        let files = (0..<6).map { file("f\($0)", p, age: TimeInterval($0)) }
        let metadata = Dictionary(uniqueKeysWithValues: files.map { ($0.path, meta(nil)) })
        let placement = AgentHistoryRunPlacement<AgentHistoryRunRow>(runs: [], path: { _ in nil }, listed: [])
        func layout(pinned: [String]) -> AgentHistoryPinShiftLayout {
            let pinnedFiles = pinned.compactMap { id in files.first { $0.sessionID == id } }
            let groups = AgentHistoryListing.groups(files, by: .none, metadata: metadata, pinned: pinnedFiles, now: now)
            return AgentHistoryPinShiftLayout(rows: AgentHistoryListing.rows(
                groups: groups, placement: placement, tool: \.tool, collapsed: [], isMultiTool: false))
        }
        func pinnedID(_ index: Int) -> String { AgentHistoryListRow<AgentHistoryRunRow>.pinnedRecordID(files[index].path) }
        // 0 置顶标题，1 f0，2 f1，3 f2，4 f3，5 全部标题，6 f4，7 f5。
        let before = layout(pinned: ["f0", "f1", "f2", "f3"])
        let dragged = AgentHistoryPinKey(files[1])
        for (target, order) in [(3, ["f0", "f2", "f3", "f1"]), (0, ["f1", "f0", "f2", "f3"]), (1, ["f0", "f1", "f2", "f3"])] {
            let drawn = before.drawnY(plan: before.plan(target: .pin(index: target), dragging: dragged))
            let after = layout(pinned: order)
            for (index, id) in after.rowIDs.enumerated() {
                XCTAssertEqual(drawn[id] ?? -1, after.rowTops[index], accuracy: 0.01,
                               "拖到第 \(target) 个：\(id) 松手前就画在新位置上，松手不动")
            }
        }
        // 拖到最后那一次：被拖的那一行记的是最后一格（空档），不是它原来那一格。
        let toEnd = before.drawnY(plan: before.plan(target: .pin(index: 3), dragging: dragged))
        XCTAssertEqual(toEnd[pinnedID(1)] ?? -1, before.rowTops[4], accuracy: 0.01)
        // 拖出组：不记被拖的那一行；别的行照画着的位置记（它后面的都往上挪了一格）。
        let out = before.drawnY(plan: before.plan(target: .unpin, dragging: dragged))
        XCTAssertNil(out[pinnedID(1)])
        XCTAssertEqual(out[pinnedID(2)] ?? -1, before.rowTops[2], accuracy: 0.01)
        XCTAssertEqual(out[files[5].path] ?? -1, before.rowTops[6], accuracy: 0.01)
    }

    // MARK: 行上的工具名

    func testToolNameOnlyWhenTheGroupMixesTools() {
        let claude = project("p", tool: .claude), codex = project("q", tool: .codex, directory: "/srv/a")
        let a = file("a", claude), x = file("x", codex)
        XCTAssertTrue(AgentHistoryListing.mixesTools([a, x]))
        XCTAssertFalse(AgentHistoryListing.mixesTools([a, file("b", claude)]))
        XCTAssertFalse(AgentHistoryListing.mixesTools([]))

        let info = AgentHistorySessionMetadata(title: nil, isListed: true, lastDirectory: nil, resumeDirectory: nil,
                                               gitBranch: "main", lastActivity: nil)
        let plain = AgentHistoryText.sessionSubtitle(x, metadata: info, showsProject: false)
        let named = AgentHistoryText.sessionSubtitle(x, metadata: info, showsProject: false, showsTool: true)
        XCTAssertEqual(named, "Codex · " + plain, "工具名排最前，后面照旧（放不下时截掉的是尾巴上的分支）")
        XCTAssertFalse(plain.contains("Codex"))
        XCTAssertTrue(plain.hasSuffix("main"))
    }
}
