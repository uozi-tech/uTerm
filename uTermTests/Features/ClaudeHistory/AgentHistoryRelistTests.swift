import XCTest
@testable import uTerm

/// 别的设备删了会话 / 新起了会话：这一端开着的列表要跟上（用户报的：Mac 上删了一个会话，iOS 上开着的 Code 标签页里
/// 它一直还在，要下拉刷新才没）。列表重新露出来（切回标签、App 回前台、窄屏从详情回到列表）时，离上一次列表超过
/// `staleAfter` 就悄悄重列一次；露着的时候隔 `interval` 再看一次。正在搜索时不重列（重列会把搜索整个重跑一遍）。
@MainActor
final class AgentHistoryRelistTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session

    override func setUp() async throws {
        try await super.setUp()
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        try await super.tearDown()
    }

    private func session(_ id: String, ago seconds: TimeInterval) -> Session {
        Session(id: id, projectID: "shop", resumeDirectory: "/srv/shop", title: "会话 \(id)",
                modifiedAt: Date().addingTimeInterval(-seconds))
    }

    private func settle(_ history: AgentHistoryModel) async {
        for _ in 0..<300 where history.hasMore || history.isListing {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func model(_ source: AgentHistoryFakeSource, allowsSearch: Bool = true,
                       relist: AgentHistoryRelistTiming) async -> AgentHistoryModel {
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, allowsSearch: allowsSearch,
                                        followsCurrentProject: false)
        history.relistTiming = relist
        // 主机上在跑的会话不在这里测：读得慢一点，别和重列抢。
        history.liveTiming = AgentHistoryLiveTiming(interval: .seconds(3600), maxBackoff: .seconds(3600),
                                                    sleep: { try await Task.sleep(for: $0) })
        await history.start()
        await settle(history)
        return history
    }

    private func ids(_ history: AgentHistoryModel) -> [String] { history.visibleFiles.map(\.sessionID) }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 where !(await condition()) { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// 两个列表共用一台主机（一个当 Mac、一个当手机）：Mac 上删了，手机的列表切走再回来就没有那一行了。
    func testSessionDeletedOnAnotherDeviceGoesAwayWhenTheListShowsAgain() async throws {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [session("a", ago: 60), session("b", ago: 120)])
        let mac = await model(source, relist: .init(staleAfter: .zero, interval: .seconds(3600)))
        let phone = await model(source, relist: .init(staleAfter: .zero, interval: .seconds(3600)))
        XCTAssertEqual(ids(phone), ["a", "b"])
        phone.setListVisible(true)

        let doomed = try XCTUnwrap(mac.files.first { $0.sessionID == "a" })
        try await mac.delete(doomed)
        XCTAssertEqual(ids(mac), ["b"])

        phone.setListVisible(false)
        phone.setListVisible(true)
        try await waitUntil { ids(phone) == ["b"] }
        XCTAssertEqual(ids(phone), ["b"], "别的设备删掉的会话，列表再露出来时重列、拿掉")
        phone.setListVisible(false)
    }

    /// 露着不动（Mac 的侧栏一直摆着、手机平放着看）：隔一会儿也重列，另一端新起的会话会出来。
    func testVisibleListRelistsNowAndThen() async throws {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [session("a", ago: 60)])
        let phone = await model(source, relist: .init(staleAfter: .zero, interval: .milliseconds(20)))
        phone.setListVisible(true)

        await source.add(session("fresh", ago: -1))
        await source.removeElsewhere("a")
        try await waitUntil { ids(phone) == ["fresh"] }
        XCTAssertEqual(ids(phone), ["fresh"], "露着的列表隔一会儿跟上主机")

        phone.setListVisible(false)
        XCTAssertFalse(phone.isPollingRelist)
        let calls = await source.projectsCalls
        try await Task.sleep(for: .milliseconds(80))
        let after = await source.projectsCalls
        XCTAssertEqual(after, calls, "不露（后台、切走了）就不重列")
    }

    /// 刚列过（刚打开、刚下拉刷新）又露出来：不再重列一次（省电，远控 / SSH 上一趟要列很多目录）。
    func testListShownAgainSoonAfterAListingDoesNotRelist() async throws {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [session("a", ago: 60)])
        let phone = await model(source, relist: .init(staleAfter: .seconds(3600), interval: .milliseconds(10)))
        let before = await source.projectsCalls

        phone.setListVisible(true)
        try await Task.sleep(for: .milliseconds(60))
        phone.setListVisible(false)
        phone.setListVisible(true)
        try await Task.sleep(for: .milliseconds(30))
        let after = await source.projectsCalls
        XCTAssertEqual(after, before, "离上一次列表还没多久，不重列")
        phone.setListVisible(false)
    }

    /// 只许 SFTP 的主机（跑不了命令，不读在跑的会话）也要跟上：列目录不用跑命令。
    func testHostsThatCannotRunCommandsStillRelist() async throws {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [session("a", ago: 60), session("b", ago: 120)])
        let phone = await model(source, allowsSearch: false, relist: .init(staleAfter: .zero, interval: .seconds(3600)))
        await source.removeElsewhere("a")

        phone.setListVisible(true)
        try await waitUntil { ids(phone) == ["b"] }
        XCTAssertEqual(ids(phone), ["b"])
        XCTAssertFalse(phone.isPollingLiveSessions, "在跑的会话照旧不读")
        phone.setListVisible(false)
    }

    /// 搜着的时候不重列：重列会把搜索在主机上整个重跑一遍。
    func testDoesNotRelistWhileSearching() async throws {
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [session("a", ago: 60), session("b", ago: 120)])
        let phone = await model(source, relist: .init(staleAfter: .zero, interval: .milliseconds(10)))
        phone.searchText = "部署"
        phone.submitSearch()
        try await waitUntil { phone.search?.phase == .finished }
        let calls = await source.projectsCalls
        let searches = await source.searchedPaths.count

        phone.setListVisible(true)
        try await Task.sleep(for: .milliseconds(60))
        let afterCalls = await source.projectsCalls
        let afterSearches = await source.searchedPaths.count
        XCTAssertEqual(afterCalls, calls, "搜着的时候不重列")
        XCTAssertEqual(afterSearches, searches, "搜索不重跑")
        phone.setListVisible(false)
    }
}
