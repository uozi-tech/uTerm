import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// Code 标签页侧栏里**从一个会话点到另一个会话**要多久，在这台 Mac 的真实记录上量（同 `ClaudeHistoryLocalLiveTests`：
/// 经包内的辅助程序读，只读，日志里只有条数、字节数和耗时）。
///
/// 一次切换拆成三段：
/// - 同步：`select` 返回、侧栏换高亮、右边换成读取中那一行，到这一轮布局画完；
/// - 读：到第一页的条目进了模型（另量一次不经界面、直接问分页器的，是纯读文件的钱）；
/// - 挂：第一页排版、画完。
/// 每份记录点三轮：第一轮带进程里第一次用到的东西，后两轮是平时切来切去的样子（第二轮起是「切回看过的那份」）。
///
/// 默认跳过，开关 `UTERM_CLAUDE_HISTORY_LOCAL=1`（xcodebuild 加 `TEST_RUNNER_` 前缀）。只打印，不设门槛：
/// 机器忙时读数没意义。
@MainActor
final class AgentHistorySwitchTimingLocalLiveTests: XCTestCase {
    private var client: LocalShellAgentClient!
    private var provider: RemoteMacFileProvider!

    override func setUp() async throws {
        try await super.setUp()
        guard ProcessInfo.processInfo.environment["UTERM_CLAUDE_HISTORY_LOCAL"] == "1" else {
            throw XCTSkip("没设 UTERM_CLAUDE_HISTORY_LOCAL=1，跳过读本机真实记录的测试")
        }
        client = LocalShellAgentClient()
        provider = RemoteMacFileProvider.localShellAgent(client: client)
    }

    override func tearDown() async throws {
        client?.invalidate()
        try await super.tearDown()
    }

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func settle(_ host: NSView, _ window: NSWindow) {
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func testSwitchingBetweenRecentSessions() async throws {
        let source = ClaudeHistorySource(provider: provider)
        guard !(try await source.projects()).isEmpty else { throw XCTSkip("这台机器上没有 Claude Code 的记录") }
        let model = AgentHistoryModel(source: source, preferredDirectory: nil)
        await model.start()
        XCTAssertEqual(model.phase, .ready)

        let rect = NSRect(x: 0, y: 0, width: 1100, height: 720)
        let host = NSHostingView(rootView: AgentHistoryBrowser(history: model, onResume: { _ in }))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }

        // 列表停稳（第一批信息读完）再开始点。
        var count = -1
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now - stableSince < .seconds(1), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if model.visibleFiles.count != count {
                count = model.visibleFiles.count
                stableSince = ContinuousClock.now
            }
        }
        // 最近的几份（平时点的就是它们），外加列出来的里面最大的一份。
        var targets = Array(model.visibleFiles.prefix(5))
        if let largest = model.visibleFiles.max(by: { $0.size < $1.size }), !targets.contains(where: { $0.path == largest.path }) {
            targets.append(largest)
        }
        try XCTSkipIf(targets.count < 2, "列出来的会话不够两份")
        print("[switch-timing] 列表 \(model.visibleFiles.count)/\(model.files.count) 行，点 \(targets.count) 份，三轮")

        let clock = ContinuousClock()
        for round in 1...4 {
            if round == 4 {
                // 最后一轮：列表往下多读几批（同用户往下滚过之后），看侧栏行数多了同步那一段涨不涨。
                for _ in 0..<12 where model.hasMore {
                    let before = model.visibleFiles.count
                    model.loadMore()
                    let until = clock.now + .seconds(10)
                    while model.visibleFiles.count == before, model.hasMore, clock.now < until {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
                try await Task.sleep(for: .seconds(1))
                settle(host, window)
                print("[switch-timing] 列表读到 \(model.visibleFiles.count) 行")
            }
            for target in targets {
                // 纯读文件：不经界面，直接问分页器要第一页。
                let direct = clock.now
                _ = try await source.transcript(for: target).loadPrevious()
                let directRead = clock.now - direct

                let cpu = ProbeMetrics.threadCPUSeconds()
                let start = clock.now
                model.select(target)
                settle(host, window)
                let sync = clock.now - start
                let syncCPU = ProbeMetrics.threadCPUSeconds() - cpu

                let transcript = try XCTUnwrap(model.transcript)
                while transcript.items.isEmpty, transcript.errorMessage == nil, !transcript.reachedStart,
                      clock.now - start < .seconds(10) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                let loaded = clock.now - start
                XCTAssertNil(transcript.errorMessage)

                let mountStart = clock.now
                settle(host, window)
                let mount = clock.now - mountStart
                let total = clock.now - start
                // 之后还有没有主线程的活（延后的布局、跟随末尾的滚动）。
                try await Task.sleep(for: .milliseconds(400))
                settle(host, window)
                let totalCPU = ProbeMetrics.threadCPUSeconds() - cpu

                let rows = AgentTranscriptLayout(items: transcript.items).rows.count
                print(String(format: "[switch-timing] 第 %d 轮 bytes=%lld items=%d rows=%d：同步 %.1fms（CPU %.1f）· 到条目进模型 %.1fms"
                             + "（纯读 %.1f）· 挂载 %.1fms · 合计 %.1fms · 到停稳主线程 CPU %.1fms",
                             round, Int64(target.size), transcript.items.count, rows, Self.ms(sync), syncCPU * 1000,
                             Self.ms(loaded), Self.ms(directRead), Self.ms(mount), Self.ms(total), totalCPU * 1000))
            }
        }

        // 没看过的会话，像真的点一下那样：按下（`prefetch`）之后隔 100 ms 才松手选中。和上面第 1 轮（没有按下这一步）比。
        let pressed = model.visibleFiles.filter { file in !targets.contains { $0.path == file.path } }.prefix(6)
        for target in pressed {
            model.prefetch(target)
            try await Task.sleep(for: .milliseconds(100))
            let start = clock.now
            model.select(target)
            settle(host, window)
            let transcript = try XCTUnwrap(model.transcript)
            while !transcript.hasFirstPage, transcript.errorMessage == nil, clock.now - start < .seconds(10) {
                try await Task.sleep(for: .milliseconds(1))
            }
            settle(host, window)
            let total = clock.now - start
            print(String(format: "[switch-timing] 按下 100ms 后选中 bytes=%lld items=%d：合计 %.1fms",
                         Int64(target.size), transcript.items.count, Self.ms(total)))
            try await Task.sleep(for: .milliseconds(300))
        }
    }
}
