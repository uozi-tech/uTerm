import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 文件预览的 Markdown（`MarkdownDocument` → `MarkdownDocumentView`，markdown-core 整篇画成一个 Metal 文档）的
/// 打开 / 改字 / 滚动成本探针。
///
/// 规模来源：预览对 Markdown 文件只有 50MB 的字节上限（`FilePreviewModel.maxPreviewBytes`），块数没有上限。
/// 真实档取一份 2000 行 README（≈600 块），极端档取 2MB（≈5 万块，含一张 200×6 的表）。
///
/// 预算不比改前松（改前是 swift-markdown + SwiftUI 的 `MarkdownRenderer`，读数见 git 历史里这份文件）：
/// - 改前真实档：分段挂载 330.3ms（解析 9.0ms），滚动帧 p50 6.294 / p95 7.323ms、超 8.33ms 0%；不分段挂载 596.6ms。
/// - 改前极端档：分段解析 566.8ms + 挂载 887.8ms，只挂了前 800 块（后面要点「继续渲染」），滚动帧 p95 9.079ms、超预算 12%；
///   不分段挂载 23943ms、内存 11.3GB。
/// 改后打开就是整篇（核心只排看得见的那一屏，其余估高），没有「继续渲染」。2026-12-18 本机读数：
/// - 真实档：打开 23.0ms、改一个字 1.0ms，滚轮事件 p95 0.170ms，画帧 p50 0.155 / p95 1.079ms，超 8.33ms 0%。
/// - 极端档：打开 46.1ms、改一个字 3.2ms，滚轮事件 p95 0.168ms，画帧 p50 0.171 / p95 1.270ms，超 8.33ms 0.2%。
@MainActor
final class MarkdownPreviewCostTests: XCTestCase {

    private var windows: [NSWindow] = []

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    private static let size = NSSize(width: 900, height: 700)

    // MARK: - 造数据

    /// 一份 README 形状的 Markdown：标题 / 段落 / 列表 / 代码块 / 引用循环铺开，
    /// 末尾挂一张 `rows × 6` 的表（旧渲染器里表格逐格建视图、单独计价；Metal 文档里同别的块一样排）。
    static func document(blocks: Int, tableRows: Int = 0) -> String {
        var parts: [String] = []
        var produced = 0
        var section = 0
        while produced < blocks {
            section += 1
            parts.append("## \(section). 配置项 config-\(section)")
            produced += 1
            if produced >= blocks { break }
            parts.append("这一节说明 `config-\(section)` 的默认值、覆盖顺序与常见坑。"
                         + "写长一点让段落真的换行，**排版**成本才进得了账。"
                         + "参考 [文档](https://example.com/\(section))。")
            produced += 1
            if produced >= blocks { break }
            parts.append("- `--flag-\(section)` 打开特性\n"
                         + "- `--timeout-\(section)` 超时秒数\n"
                         + "- `--retry-\(section)` 重试次数")
            produced += 1
            if produced >= blocks { break }
            parts.append("```yaml\nconfig_\(section):\n  enabled: true\n  timeout: \(section)\n```")
            produced += 1
            if produced >= blocks { break }
            parts.append("> 注意：\(section) 号配置在旧版本里叫 legacy_\(section)。")
            produced += 1
        }
        if tableRows > 0 {
            var table = "| 选项 | 类型 | 默认 | 环境变量 | 说明 | 版本 |\n"
                + "| --- | --- | --- | --- | --- | --- |\n"
            for row in 0..<tableRows {
                table += "| opt_\(row) | string | none | OPT_\(row) | 第 \(row) 个选项 | 1.\(row % 10) |\n"
            }
            parts.append(table)
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - 量

    struct Reading {
        let arm: String
        let chars: Int
        /// 从挂上 SwiftUI 视图到第一屏画完（主线程，同步）。
        let openMS: Double
        /// 改中间一个字：交给核心 + 主线程上画的那一帧。
        let updateMS: Double
        /// 一次滚轮事件在主线程上的耗时，与画帧循环（另一条线程）每帧的耗时。
        let eventP95: Double
        let drawP50: Double
        let drawP95: Double
        let overBudget: Double
        let pageHeight: CGFloat
    }

    private func wheel(_ delta: Int) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        return NSEvent(cgEvent: cg)!
    }

    private func measure(arm: String, source: String) async throws -> Reading {
        let size = Self.size
        let control = MarkdownDocumentControl()
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                                      key: true, placement: .transparentOnScreen)
        windows.append(window)
        ProbeWindow.isolateHostWindows(keeping: windows)
        window.appearance = NSAppearance(named: .aqua)

        let start = CACurrentMediaTime()
        let host = NSHostingView(rootView: MarkdownDocument(source: source, documentID: arm, style: .preview, control: control)
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let openMS = (CACurrentMediaTime() - start) * 1000
        let view = try XCTUnwrap(control.view, "MarkdownDocument 里要有宿主视图")
        XCTAssertNotNil(view.firstFrameTime, "挂上就画了第一屏")
        try await Task.sleep(for: .milliseconds(300))

        // 改中间一个字（「编辑」那一面打了一个字）：核心只重排变了的那一块。
        let middle = source.index(source.startIndex, offsetBy: source.count / 2)
        let edited = source.replacingCharacters(in: middle..<middle, with: "字")
        let editStart = CACurrentMediaTime()
        view.setMarkdown(edited, isNewDocument: false, scrollsToEnd: false)
        let updateMS = (CACurrentMediaTime() - editStart) * 1000
        try await Task.sleep(for: .milliseconds(200))

        // 滚：往下 150 个事件、再往上 150 个，真用户 8ms 一个（120Hz）。
        let scroll = try XCTUnwrap(host.firstScrollView())
        _ = view.takeDrawDurations()
        var events: [Double] = []
        for step in 0..<300 {
            let eventStart = CACurrentMediaTime()
            scroll.scrollWheel(with: wheel(step < 150 ? -40 : 40))
            events.append((CACurrentMediaTime() - eventStart) * 1000)
            try await Task.sleep(for: .milliseconds(8))
        }
        try await Task.sleep(for: .milliseconds(100))
        let draws = view.takeDrawDurations()
        let reading = Reading(arm: arm, chars: source.count, openMS: openMS, updateMS: updateMS,
                              eventP95: ProbeMetrics.percentile(events, 0.95),
                              drawP50: ProbeMetrics.percentile(draws, 0.5), drawP95: ProbeMetrics.percentile(draws, 0.95),
                              overBudget: Double((events + draws).filter { $0 > 8.33 }.count) / Double(max(events.count + draws.count, 1)) * 100,
                              pageHeight: view.pageFrame.height)
        print(String(format: """
            [md-preview] arm=%@ chars=%d open=%.1fms update=%.1fms event-p95=%.3fms draws=%d draw-p50=%.3fms \
            draw-p95=%.3fms over-8.33=%.1f%% page-h=%.0f rss=%.1fMB
            """,
            reading.arm, reading.chars, reading.openMS, reading.updateMS, reading.eventP95, draws.count,
            reading.drawP50, reading.drawP95, reading.overBudget, reading.pageHeight, ProbeMetrics.footprintMB()))
        closeAllWindows()
        try await Task.sleep(for: .milliseconds(200))
        return reading
    }

    // MARK: - 用例

    /// 真实档：2000 行 README。
    func testRealisticReadmeCost() async throws {
        defer { closeAllWindows() }
        let source = Self.document(blocks: 600)
        let reading = try await measure(arm: "metal-600", source: source)
        XCTAssertGreaterThan(reading.pageHeight, Self.size.height, "600 块必须超过一屏")
        XCTAssertLessThan(reading.openMS, 330, "打开不能比改前（分段挂载 330ms）慢")
        XCTAssertLessThan(reading.updateMS, 100, "改一个字不能比改前的重解析节流（100ms）慢")
        XCTAssertEqual(reading.overBudget, 0, accuracy: 1, "滚动不能比改前（超 8.33ms 0%）差")
    }

    /// 极端档：2MB / ≈5 万块，末尾一张 200×6 的表。改前只挂得动前 800 块。
    func testExtremeDocumentCost() async throws {
        defer { closeAllWindows() }
        let source = Self.extremeSource()
        let reading = try await measure(arm: "metal-extreme", source: source)
        XCTAssertLessThan(reading.openMS, 888, "打开整篇不能比改前挂前 800 块（887.8ms）慢")
        XCTAssertLessThan(reading.updateMS, 888, "改一个字不能比改前重新挂载慢")
        XCTAssertLessThanOrEqual(reading.overBudget, 12, "滚动不能比改前（超预算 12%）差")
    }

    static func extremeSource() -> String {
        var source = document(blocks: 50_000, tableRows: 200)
        // 补到 2MB —— 上限是 50MB 字节数，块数没有上限，两者都要撑到位。
        while source.utf8.count < 2_000_000 {
            source += "\n\n" + document(blocks: 200)
        }
        return source
    }
}
