import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import uTerm

/// 列表底下的「正在读取…」卡住不动（用户报的）：
/// 1) 滚到底读下一批的途中，后台重列了一次（慢的工具列完了、并进来），重列把「要读到多少行」压回当时的行数；
/// 2) 视图层 `AgentHistoryListFooter` 原先把 `.id(listedCount)` 写在 `.onAppear` 前面，冷启动前几批在视口里触发过一次
///    （未满 24 行被节流）后，涨到 24 行时外层 `.onAppear` 不再重触发，高窗口或滚到底永远卡在 24 行与「正在读取…」。
@MainActor
final class AgentHistoryLoadMoreRelistTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session

    override func setUp() async throws {
        try await super.setUp()
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        try await super.tearDown()
    }

    func testBackgroundRelistDuringLoadMoreKeepsReadingTheBatch() async throws {
        let now = Date()
        let sessions = (0..<80).map { n in
            Session(id: "s\(n)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "会话 \(n)", modifiedAt: now.addingTimeInterval(-TimeInterval(n * 60)))
        }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 where history.visibleFiles.count < 24 { try await Task.sleep(for: .milliseconds(5)) }
        let firstPage = history.visibleFiles.count
        XCTAssertGreaterThanOrEqual(firstPage, 24)

        // 滚到底读下一批；这一批读得慢，读的途中后台重列了一次。
        await source.holdMetadata(Set((firstPage..<80).map { "s\($0)" }))
        history.loadMore()
        await history.reload(showsLoading: false)
        await source.releaseMetadata()

        for _ in 0..<400 where history.visibleFiles.count < firstPage + 24 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThanOrEqual(history.visibleFiles.count, firstPage + 24,
                                    "这一批照样读完，不停在半路（否则底下一直转圈）")
    }

    /// 最后一份未读记录属于隐藏会话（`hiddenSessionIDs`）时，读完提交后 `hasMore` 必须通过 `@Observable`
    /// 通知视图变为 false，不能因可见行未变而把底部「正在读取…」留在屏上。
    func testHasMoreNotifiesObserversWhenTrailingHiddenSessionFinishes() async throws {
        let now = Date()
        let sessions = [
            Session(id: "visible-1", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "可见会话", modifiedAt: now),
            Session(id: "console-hidden", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "控制台会话", modifiedAt: now.addingTimeInterval(-60)),
        ]
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        await source.holdMetadata(["console-hidden"])
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        history.hiddenSessionIDs = ["console-hidden"]
        await history.start()
        for _ in 0..<200 where history.visibleFiles.count < 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(history.hasMore, "console-hidden 还没读完")

        @MainActor final class ObservationFlag { var hit = false }
        let flag = ObservationFlag()
        withObservationTracking {
            _ = history.hasMore
        } onChange: {
            Task { @MainActor in flag.hit = true }
        }

        await source.releaseMetadata()
        for _ in 0..<200 where history.hasMore || !flag.hit { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(history.hasMore)
        XCTAssertTrue(flag.hit, "hasMore 从 true 变 false 时必须触发 @Observable 通知")
    }

}
