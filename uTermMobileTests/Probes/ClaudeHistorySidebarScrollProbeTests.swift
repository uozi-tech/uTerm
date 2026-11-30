import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS / iPadOS Code 标签页侧栏（`ClaudeHistoryBrowser` / `ClaudeHistoryList`）的滚动成本探针与结构闸门。
///
/// 挂载真实生产视图（300×700 与 iPad 侧栏宽度一致，多工具 + 200/500 行），
/// 收集单帧 p50/p95、超 8.33ms 比例、UIView 数与 hitTest p50，并钉住 UIView 不随行数涨。
@MainActor
final class ClaudeHistorySidebarScrollProbeTests: XCTestCase {
    private typealias Session = MobileFakeAgentSource.Session

    private func makeHistory(count: Int) async -> AgentHistoryModel {
        let now = Date()
        let projects = ["/srv/uterm", "/srv/nginx-ui", "/srv/worktool", "/srv/ios-app", "/srv/infra", "/srv/docs"]
        var claude: [Session] = []
        var codex: [Session] = []
        var antigravity: [Session] = []
        for i in 0..<count {
            let project = projects[i % projects.count]
            let projID = ClaudeProjectPath.encode(project)
            let ageSeconds: TimeInterval = i < Int(Double(count) * 0.7)
                ? TimeInterval(i * 180)
                : TimeInterval(86_400 * (1 + (i % 10)) + i * 60)
            let session = Session(
                id: String(format: "%08x-1111-4222-8333-%012x", i + 1, i + 1),
                projectID: projID,
                projectDirectory: project,
                resumeDirectory: project,
                title: "会话 #\(i) — 排查侧栏滚动与状态同步问题 (\(project))",
                modifiedAt: now.addingTimeInterval(-ageSeconds),
                size: UInt64(16 + (i % 90)) * 1024,
                branch: i % 3 == 0 ? "main" : "feat/perf-\(i % 7)")
            switch i % 3 {
            case 0: claude.append(session)
            case 1: antigravity.append(session)
            default: codex.append(session)
            }
        }
        let source = AgentHistoryCompositeSource([
            MobileFakeAgentSource(tool: .claude, sessions: claude),
            MobileFakeAgentSource(tool: .codex, sessions: codex),
            MobileFakeAgentSource(tool: .antigravity, sessions: antigravity),
        ], patience: nil)
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await history.start()
        for _ in 0..<200 {
            if !history.hasMore && !history.isListing && history.visibleFiles.count >= count { break }
            if history.hasMore { history.loadMore() }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return history
    }

    func testSidebarScrollCost200And500() async throws {
        defer { MobileProbeWindow.closeAll() }
        let previousGrouping = UserDefaults.standard.string(forKey: DefaultsKey.agentHistoryGrouping)
        UserDefaults.standard.set(AgentHistoryGrouping.date.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        defer {
            if let previousGrouping {
                UserDefaults.standard.set(previousGrouping, forKey: DefaultsKey.agentHistoryGrouping)
            } else {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.agentHistoryGrouping)
            }
        }

        var viewsByCount: [Int: Int] = [:]
        for count in [200, 500] {
            let history = await makeHistory(count: count)
            XCTAssertEqual(history.visibleFiles.count, count)
            let rig = MobileProbeRig(label: "ios-code-sidebar-\(count)", size: CGSize(width: 300, height: 700))
            rig.mount(ClaudeHistoryBrowser(history: history, canResume: true, isActive: true, onResume: { _ in }))
            let scroll = try await rig.measureScroll()
            let shot = await rig.snapshot()
            rig.report(scroll, shot)
            viewsByCount[count] = shot.views
            XCTAssertGreaterThan(scroll.scrollable, 0)
            XCTAssertGreaterThan(shot.ink, 0.005, "截图不能是空白")
            MobileProbeWindow.closeAll()
            try? await Task.sleep(for: .milliseconds(150))
        }

        let v200 = try XCTUnwrap(viewsByCount[200])
        let v500 = try XCTUnwrap(viewsByCount[500])
        XCTAssertLessThanOrEqual(abs(v500 - v200), 4,
                                 "UIView 数量不随行数涨（200 行 \(v200)，500 行 \(v500)）")
    }
}
