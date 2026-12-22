import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 并行执行的命令输出（`ParallelOutputHost`）：接着写、贴底、松开跟随、拷贝。
@MainActor
final class ParallelOutputViewTests: XCTestCase {
    private func lines(_ range: Range<Int>) -> [ParallelTermLine] {
        range.map { ParallelTermLine(kind: .out, text: "line \($0) of the output") }
    }

    private func makeHost(scrolls: Bool = true, height: CGFloat = 200) -> ParallelOutputHost {
        let host = ParallelOutputHost(scrolls: scrolls)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: height)
        windows.append(ProbeWindow.make(contentRect: host.frame, styleMask: [.titled], contentView: host,
                                        key: false, placement: .transparentOnScreen))
        settle(host)
        return host
    }

    private func settle(_ host: ParallelOutputHost) {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        // 等攒着的行写进去、没排的补完。
        RunLoop.main.run(until: Date().addingTimeInterval(ParallelOutputPump.writeInterval * 5))
        host.layoutSubtreeIfNeeded()
    }

    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private func gap(_ host: ParallelOutputHost) throws -> CGFloat {
        let scroll = try XCTUnwrap(host.scrollView)
        return host.textView.frame.height - scroll.documentVisibleRect.maxY
    }

    func testAppendedLinesFollowTheTailUntilTheUserScrollsUp() throws {
        defer { closeAllWindows() }
        let host = makeHost()
        var all = lines(0..<200)
        host.apply(lines: all, showsCaret: true, inset: .zero)
        settle(host)
        XCTAssertEqual(try gap(host), 0, accuracy: 1, "进来就停在最后一行")
        all += lines(200..<260)
        host.apply(lines: all, showsCaret: true, inset: .zero)
        settle(host)
        XCTAssertEqual(try gap(host), 0, accuracy: 1, "新行来了跟到底")

        let scroll = try XCTUnwrap(host.scrollView)
        // 按露出来的第一个字认位置：上面没排过的行高度是估的，量准之后偏移会跟着改，字不动。
        func topCharacter() -> Int {
            host.textView.characterIndexForInsertion(at: NSPoint(x: 0, y: scroll.documentVisibleRect.minY + 4))
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        settle(host)
        let reading = topCharacter()
        all += lines(260..<300)
        host.apply(lines: all, showsCaret: true, inset: .zero)
        settle(host)
        XCTAssertEqual(topCharacter(), reading, "往上翻着看时不被拽走")
        XCTAssertGreaterThan(try gap(host), 1_000)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: host.textView.frame.height - scroll.contentSize.height))
        settle(host)
        all += lines(300..<340)
        host.apply(lines: all, showsCaret: false, inset: .zero)
        settle(host)
        XCTAssertEqual(try gap(host), 0, accuracy: 1, "翻回底部又接上")
    }

    func testIncrementalAppendsEndUpIdenticalToARewrite() {
        defer { closeAllWindows() }
        let all: [ParallelTermLine] = [.init(kind: .cmd, text: "uptime\nwhoami"), .init(kind: .out, text: "up 3 days"),
                                       .init(kind: .ok, text: "done"), .init(kind: .err, text: "boom")]
        let incremental = makeHost()
        for count in 1...all.count {
            incremental.apply(lines: Array(all.prefix(count)), showsCaret: true, inset: .zero)
            settle(incremental)
        }
        incremental.apply(lines: all, showsCaret: false, inset: .zero)
        settle(incremental)
        let rewritten = makeHost()
        rewritten.apply(lines: all, showsCaret: false, inset: .zero)
        settle(rewritten)
        XCTAssertEqual(incremental.textView.string, rewritten.textView.string)
        XCTAssertEqual(incremental.textView.textStorage, rewritten.textView.textStorage)
    }

    /// 重新运行：同一格换成另一批行，不能接在上一次后面。
    func testANewRunReplacesTheOldOutput() {
        defer { closeAllWindows() }
        let host = makeHost()
        host.apply(lines: lines(0..<10), showsCaret: false, inset: .zero)
        host.apply(lines: [.init(kind: .out, text: "fresh")], showsCaret: false, inset: .zero)
        settle(host)
        XCTAssertFalse(host.textView.string.contains("line 3"))
        XCTAssertTrue(host.textView.string.contains("fresh"))
        host.apply(lines: [], showsCaret: false, inset: .zero)
        settle(host)
        XCTAssertEqual(host.textView.string, "")
    }

    func testCopyGivesTheOutputWithoutMarks() {
        defer { closeAllWindows() }
        let host = makeHost()
        host.apply(lines: [.init(kind: .cmd, text: "echo a\necho b"), .init(kind: .out, text: "a")],
                   showsCaret: true, inset: .zero)
        settle(host)
        host.textView.selectAll(nil)
        let board = NSPasteboard(name: .init("uterm-parallel-output-test"))
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        XCTAssertTrue(host.textView.writeSelection(to: board, type: .string))
        XCTAssertEqual(board.string(forType: .string)?.trimmingCharacters(in: .newlines), "echo a\necho b\na")
    }

    func testFitsContentGrowsWithTheLines() {
        defer { closeAllWindows() }
        let host = makeHost(scrolls: false)
        host.apply(lines: lines(0..<10), showsCaret: false, inset: .zero)
        settle(host)
        let ten = host.contentHeight(width: 420)
        host.apply(lines: lines(0..<10) + lines(10..<20), showsCaret: false, inset: .zero)
        settle(host)
        let twenty = host.contentHeight(width: 420)
        XCTAssertEqual(twenty, ten * 2, accuracy: 2)
    }

    /// 并行执行跑完之后，进度条旁边的计时不再每秒刷 10 次。
    func testFinishedParallelRunLeavesTheMainThreadIdle() {
        func idleCPU(finished: Bool) -> Double {
            let start = Date().addingTimeInterval(-90)
            let bar = ParallelBroadcastBar(text: "uptime", isIntent: false, mode: .shell, total: 6, doneCount: 6,
                                           okCount: 6, failedCount: 0, startedAt: start,
                                           finishedAt: finished ? start.addingTimeInterval(80) : nil)
            let host = NSHostingView(rootView: bar)
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 90)
            let window = ProbeWindow.make(contentRect: host.frame, styleMask: [.titled], contentView: host,
                                          key: false, placement: .transparentOnScreen)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let before = ProbeMetrics.threadCPUSeconds()
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            let used = (ProbeMetrics.threadCPUSeconds() - before) / 3 * 1000
            window.contentView = NSView()
            window.orderOut(nil)
            return used
        }
        let running = idleCPU(finished: false)
        let finished = idleCPU(finished: true)
        print(String(format: "[parallel-idle] main-thread ms per second: running=%.2f finished=%.2f", running, finished))
        XCTAssertLessThan(finished, running / 2)
    }
}
