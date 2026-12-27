import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// 并行执行窗口：各台一起刷输出时不卡，窗格各宽度下排得下，AI 汇报跟着底部走、翻上去就不动。
@MainActor
final class ParallelRunScrollCostTests: XCTestCase {
    /// 驱动 `states` 增量追加的持有者。`ParallelServerState` 是 `@MainActor` 结构体，
    /// 所以持有者也必须是 `@MainActor`。
    @MainActor
    @Observable
    final class Feed {
        var states: [ParallelServerState] = []

        static func make(hosts: Int, seedLines: Int) -> Feed {
            let feed = Feed()
            feed.states = (0..<hosts).map { i in
                var s = ParallelServerState(id: UUID(),
                                            name: "web-\(String(format: "%02d", i + 1))",
                                            endpoint: "ops@10.0.\(i / 254).\(i % 254 + 1):22",
                                            endpointDisplay: "ops@10.0.\(i / 254).\(i % 254 + 1)")
                s.status = .running
                s.tone = .running
                s.lines = [ParallelTermLine(kind: .cmd, text: "systemctl status nginx")]
                s.lines.append(contentsOf: Self.outputLines(count: max(0, seedLines - 1), from: 0))
                s.summary = "正在检查 nginx 服务状态并汇总。"
                s.steps = ["连接主机", "执行 systemctl status nginx"]
                return s
            }
            return feed
        }

        static func outputLines(count: Int, from offset: Int) -> [ParallelTermLine] {
            (0..<count).map { j in
                let n = offset + j
                let kind: ParallelTermLine.Kind = n % 37 == 36 ? .err : (n % 23 == 22 ? .ok : .out)
                return ParallelTermLine(
                    kind: kind,
                    text: "Sep 07 12:\(String(format: "%02d", n % 60)):\(String(format: "%02d", (n * 7) % 60)) "
                        + "web nginx[\(1000 + n % 900)]: worker process \(n) handled request /api/v1/items?page=\(n)")
            }
        }

        /// 给每台（或指定一台）追加 `count` 行（模拟命令输出增量到达）。
        func append(count: Int, tick: Int, only: Int? = nil) {
            guard count > 0 else { return }
            let targets = only.map { [$0] } ?? Array(states.indices)
            for i in targets where states.indices.contains(i) {
                states[i].lines.append(contentsOf: Self.outputLines(count: count,
                                                                    from: tick * count + i * 10_000))
            }
        }
    }

    private func grid(_ feed: Feed, size: NSSize) -> (grid: ParallelShellGrid, window: NSWindow) {
        let grid = ParallelShellGrid(states: { feed.states }, onTrust: { _ in })
        return (grid, WelcomeFixture.mount(grid, size: size, self))
    }

    func testStreamingToManyHostsKeepsTheMainThreadFree() {
        let feed = Feed.make(hosts: 24, seedLines: 400)
        let (grid, window) = grid(feed, size: NSSize(width: 1180, height: 760))
        let views = WelcomeServerListCostTests.viewCount(in: grid)
        var beats: [Double] = []
        for tick in 0..<60 {
            let start = CFAbsoluteTimeGetCurrent()
            feed.append(count: 8, tick: tick)
            RunLoop.current.run(until: Date().addingTimeInterval(0.016))
            window.contentView?.layoutSubtreeIfNeeded()
            beats.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        print(String(format: "[parallel] hosts=24 beat-p50=%.1fms p95=%.1fms views=%d", ProbeMetrics.percentile(beats, 0.5), ProbeMetrics.percentile(beats, 0.95), views))
        XCTAssertLessThan(ProbeMetrics.percentile(beats, 0.95), 120)
        XCTAssertEqual(WelcomeServerListCostTests.viewCount(in: grid), views, "输出再多也不多建视图")
    }

    /// 三台以内并排，再多两列；铺满、不重叠，名字太长时先截名字，不顶出去。
    func testPanesTileTheWindow() {
        for (hosts, columns, rows) in [(1, 1, 1), (2, 2, 1), (3, 3, 1), (4, 2, 2), (7, 2, 4)] {
            let (grid, _) = grid(Feed.make(hosts: hosts, seedLines: 3), size: NSSize(width: 760, height: 480))
            let frames = WelcomeFixture.views(ParallelShellPane.self, in: grid).map(\.frame)
            XCTAssertEqual(frames.count, hosts)
            XCTAssertEqual(Set(frames.map(\.minX)).count, columns)
            XCTAssertEqual(Set(frames.map(\.minY)).count, rows)
            for (index, frame) in frames.enumerated() {
                XCTAssertTrue(grid.bounds.contains(frame))
                XCTAssertTrue(frames.dropFirst(index + 1).allSatisfy { !$0.intersects(frame) })
            }
        }
    }

    func testTailScrollFollowsUntilTheUserScrollsUp() throws {
        let content = NSView()
        let height = content.heightAnchor.constraint(equalToConstant: 1000)
        height.isActive = true
        let tail = TailScrollView(content, insets: NSEdgeInsetsZero)
        let window = WelcomeFixture.mount(tail, size: NSSize(width: 400, height: 300), self)
        let scroll = try XCTUnwrap(WelcomeFixture.views(NSScrollView.self, in: tail).first)
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1000, accuracy: 1, "一打开就在底部")
        height.constant = 1500
        WelcomeFixture.settle(window)
        XCTAssertEqual(scroll.contentView.bounds.maxY, 1500, accuracy: 1, "内容变高跟着到底")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        height.constant = 2000
        WelcomeFixture.settle(window)
        XCTAssertEqual(scroll.contentView.bounds.minY, 200, accuracy: 1, "翻上去看的时候不动")
    }
}
