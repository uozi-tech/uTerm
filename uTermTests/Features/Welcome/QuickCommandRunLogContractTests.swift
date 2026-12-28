import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// 快捷命令执行日志：展开收起、读屏、概览文案。
@MainActor
final class QuickCommandRunLogContractTests: XCTestCase {
    private func mount(_ runs: [QuickCommandRun]) -> (log: QuickCommandRunLog, window: NSWindow) {
        let log = QuickCommandRunLog(header: NSView())
        log.show(runs)
        return (log, WelcomeFixture.mount(log, size: NSSize(width: 360, height: 620), self))
    }

    /// 每条日志的那一行按钮，从上到下。
    private func headers(_ log: QuickCommandRunLog) -> [HoverRow] {
        WelcomeFixture.views(QuickCommandLogEntry.self, in: log).filter { $0.window != nil }
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
            .compactMap { WelcomeFixture.views(HoverRow.self, in: $0).first }
    }

    private func texts(_ log: QuickCommandRunLog) -> [String] { WelcomeFixture.views(NSTextField.self, in: log).map(\.stringValue) }

    func testEntryExpandsAndCollapses() throws {
        let runs = QuickCommandRunLogCostTests.makeRuns(8)
        let (log, window) = mount(runs)
        let header = try XCTUnwrap(headers(log).first)
        let entry = try XCTUnwrap(WelcomeFixture.views(QuickCommandLogEntry.self, in: log).first { header.isDescendant(of: $0) })
        let collapsed = entry.frame.height
        XCTAssertEqual(header.accessibilityValue() as? String, "已折叠")
        XCTAssertFalse(texts(log).contains("host-0-0"))

        XCTAssertTrue(header.accessibilityPerformPress())
        WelcomeFixture.settle(window)
        XCTAssertEqual(header.accessibilityValue() as? String, "已展开", "展开态要念得出来")
        XCTAssertTrue(texts(log).contains("host-0-0"), "逐台结果要出来")
        XCTAssertGreaterThan(entry.frame.height, collapsed + 60, "行跟着变高")

        XCTAssertTrue(header.accessibilityPerformPress())
        WelcomeFixture.settle(window)
        XCTAssertEqual(header.accessibilityValue() as? String, "已折叠")
        XCTAssertEqual(entry.frame.height, collapsed, accuracy: 1)
    }

    func testOverviewCountsHostsAndFailures() throws {
        let runs = QuickCommandRunLogCostTests.makeRuns(8)
        let (log, _) = mount(runs)
        for (run, header) in zip(runs, headers(log)).prefix(4) {
            let failed = run.results.filter { !$0.ok }.count
            var expected = ["\(run.results.count) 台", "成功 \(run.results.count - failed)"]
            if failed > 0 { expected.append("失败 \(failed)") }
            expected.append(UFormat.duration(milliseconds: Double(run.durationMs)))
            XCTAssertTrue(header.accessibilityLabel()?.contains(expected.joined(separator: " · ")) == true, header.accessibilityLabel() ?? "")
        }
    }

    func testEmptyLogSaysSo() {
        let (log, _) = mount([])
        XCTAssertTrue(texts(log).contains { $0.contains("暂无执行记录") })
        XCTAssertTrue(headers(log).isEmpty)
    }

    /// 模型侧的解码缓存不能被悄悄拆掉（它是 `@Transient`，不入库、不影响 CloudKit）。
    func testRunModelKeepsTheTransientDecodeCache() throws {
        let source = try String(contentsOf: testRepoRoot().appendingPathComponent(
            "uTerm/Core/Models/QuickCommand.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("@Transient private var decodedResults"))
        XCTAssertTrue(source.contains("@Transient private var decodedAIRecord"))
    }
}
