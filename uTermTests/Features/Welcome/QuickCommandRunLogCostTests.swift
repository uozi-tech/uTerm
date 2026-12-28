import AppKit
import XCTest
@testable import uTerm

/// 执行日志的渲染成本：条数没有上限（每 10 分钟一次的巡检 30 天就是 4320 条），只能建看得见的几条。
@MainActor
final class QuickCommandRunLogCostTests: XCTestCase {
    static func makeRuns(_ count: Int) -> [QuickCommandRun] {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<count).map { i in
            let results = (0..<6).map { j in
                QuickCommandServerResult(serverID: UUID(uuidString:
                    "00000000-0000-0000-0000-\(String(format: "%012d", i * 10 + j))") ?? UUID(),
                    serverName: "host-\(i)-\(j)",
                    endpoint: "deploy@10.0.\(i % 256).\(j)",
                    exitCode: (i + j) % 7 == 0 ? 1 : 0,
                    durationMs: 120 + j * 31,
                    ok: (i + j) % 7 != 0)
            }
            let ai: QuickCommandAIRecord? = i % 4 == 0
                ? QuickCommandAIRecord(summary: "第 \(i) 次运行：两台 healthz 非 200，已重启并复检通过。",
                                       steps: ["读取 nginx 错误日志", "重启 nginx", "复检 /healthz"])
                : nil
            return QuickCommandRun(commandID: UUID(uuidString:
                "00000000-0000-0000-0000-000000000001")!,
                startedAt: anchor.addingTimeInterval(-Double(i) * 600),
                durationMs: 800 + i % 500,
                results: results,
                aiRecord: ai,
                id: UUID(uuidString: "00000000-0000-0000-1111-\(String(format: "%012d", i))") ?? UUID())
        }
    }

    private func measure(_ count: Int) throws -> (entries: Int, views: Int) {
        let log = QuickCommandRunLog(header: NSView())
        let runs = Self.makeRuns(count)
        let start = CFAbsoluteTimeGetCurrent()
        log.show(runs)
        let window = WelcomeFixture.mount(log, size: NSSize(width: 360, height: 620), self)
        let mounted = (CFAbsoluteTimeGetCurrent() - start) * 1000
        for step in 0..<60 {
            log.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 40))
            log.reflectScrolledClipView(log.contentView)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let entries = WelcomeFixture.views(QuickCommandLogEntry.self, in: log).count, views = WelcomeServerListCostTests.viewCount(in: log)
        print(String(format: "[run-log] runs=%d mount=%.1fms entries=%d views=%d", count, mounted, entries, views))
        return (entries, views)
    }

    func testOnlyVisibleEntriesAreBuilt() throws {
        let real = try measure(100), huge = try measure(4320)
        XCTAssertLessThan(huge.entries, 80)
        XCTAssertLessThanOrEqual(Double(huge.views), Double(real.views) * 1.3 + 40, "视图数不随条数涨")
    }
}
