import XCTest
@testable import uTerm

/// 侧栏拍平成一个数组（`AgentHistoryListing.rows`，两端共用）：顺序和原来按组嵌套画出来的一样，收起的组只有组标题，
/// 每一行的 ID 唯一（组标题是组 ID、记录是路径，`scrollTo` 按它们滚）。
final class AgentHistoryListRowsTests: XCTestCase {
    private struct Run: Identifiable, Equatable {
        let id: UUID
        let path: String?
        var directory = "/srv/elsewhere"
        var tool: AgentHistoryTool = .claude
    }

    private static let now = Date()

    private func file(_ id: String, in directory: String, ago seconds: TimeInterval) -> AgentHistorySessionFile {
        var project = AgentHistoryProject(id: ClaudeProjectPath.encode(directory), path: "/p" + directory,
                                          modifiedAt: nil)
        project.directory = directory
        return AgentHistorySessionFile(sessionID: id, project: project, path: "/p\(directory)/\(id).jsonl", size: 1,
                                       modifiedAt: Self.now.addingTimeInterval(-seconds))
    }

    private lazy var files = [
        file("s0", in: "/srv/shop", ago: 10), file("s1", in: "/srv/shop", ago: 20),
        file("i0", in: "/srv/infra", ago: 30),
    ]

    private func describe(_ rows: [AgentHistoryListRow<Run>]) -> [String] {
        rows.map { row in
            switch row {
            case .run(let run, _): "run:" + (run.path ?? run.directory)
            case .pinDropAnchor: "anchor"
            case .header(let group, let collapsed): "header:" + group.id + (collapsed ? "(收)" : "")
            case .file(let file, let inPinned, _): "file:" + file.sessionID + (inPinned ? "(顶)" : "")
            }
        }
    }

    func testRowsFollowGroupsInOrder() {
        let pinned = [files[2]]
        let groups = AgentHistoryListing.groups(files, by: .project, metadata: [:], pinned: pinned)
        let fresh = Run(id: UUID(), path: nil, directory: "/srv/shop")
        let lost = Run(id: UUID(), path: nil)
        let placement = AgentHistoryRunPlacement(runs: [fresh, lost], path: \.path, directory: \.directory,
                                                 tool: \.tool, groups: groups)
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool, collapsed: [],
                                            isMultiTool: false)
        XCTAssertEqual(describe(rows), [
            "run:/srv/elsewhere",
            "header:pinned", "file:i0(顶)",
            "header:project:/srv/shop", "run:/srv/shop", "file:s0", "file:s1",
        ])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "ID 不重复")
        XCTAssertTrue(rows.contains { $0.id == files[0].path }, "记录行的 ID 是路径")
        XCTAssertTrue(rows.contains { $0.id == "project:/srv/shop" }, "组标题的 ID 是组 ID")
        XCTAssertTrue(rows.contains { $0.id == "pinned:" + files[2].path },
                      "置顶组里那一行另有 ID：拖进拖出置顶时懒栈不会把它当成同一行跨组挪动（会画成重影）")
        XCTAssertFalse(rows.contains { $0.id == files[2].path })
    }

    func testCollapsedGroupKeepsOnlyItsHeader() {
        let groups = AgentHistoryListing.groups(files, by: .project, metadata: [:])
        let fresh = Run(id: UUID(), path: nil, directory: "/srv/shop")
        let placement = AgentHistoryRunPlacement(runs: [fresh], path: \.path, directory: \.directory,
                                                 tool: \.tool, groups: groups)
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool,
                                            collapsed: ["project:/srv/shop"], isMultiTool: false, pinDropAnchor: true)
        XCTAssertEqual(describe(rows), [
            "anchor",
            "header:project:/srv/shop(收)",
            "header:project:/srv/infra", "file:i0",
        ])
    }

    /// 只有「不分组」那一组时不画组标题。
    func testSingleUngroupedGroupHasNoHeader() {
        let groups = AgentHistoryListing.groups(files, by: .none, metadata: [:])
        let placement = AgentHistoryRunPlacement<Run>(runs: [], path: \.path, directory: \.directory, tool: \.tool,
                                                      groups: groups)
        let rows = AgentHistoryListing.rows(groups: groups, placement: placement, tool: \.tool, collapsed: [],
                                            isMultiTool: false)
        XCTAssertEqual(describe(rows), ["file:s0", "file:s1", "file:i0"])
    }
}

/// 模型按输入缓存侧栏的筛选、排序、分组：输入没变时拿到同一份，输入变了跟着变。
@MainActor
final class AgentHistoryListedGroupsCacheTests: XCTestCase {
    func testGroupsFollowInputsAndHiddenSessions() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [
            .init(id: "a", projectID: "-p", resumeDirectory: "/p", title: "A", modifiedAt: now),
            .init(id: "b", projectID: "-p", resumeDirectory: "/p", title: "B", modifiedAt: now.addingTimeInterval(-60)),
        ])
        let model = AgentHistoryModel(source: source, preferredDirectory: nil)
        await model.start()
        for _ in 0..<200 where model.visibleFiles.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["a", "b"])
        let first = model.groups(by: .none, now: now)
        XCTAssertEqual(first.flatMap(\.files).map(\.sessionID), ["a", "b"])
        XCTAssertEqual(model.groups(by: .none, now: now), first, "输入没变：同一份")

        model.hiddenSessionIDs = ["a"]
        XCTAssertEqual(model.visibleFiles.map(\.sessionID), ["b"], "藏起来的会话：筛选跟着重算")
        XCTAssertEqual(model.groups(by: .none, now: now).flatMap(\.files).map(\.sessionID), ["b"])
        XCTAssertEqual(model.groups(by: .tool, now: now).map(\.id), ["tool:claude"], "换分组方式重算")
    }
}
