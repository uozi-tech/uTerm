import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 迁移前后的性能对比：几个主要窗口的打开、拉伸、滚动和内存。只打印不断言。
///
/// 设 `UTERM_WINDOW_PERF=1`（xcodebuild 下写成 `TEST_RUNNER_UTERM_WINDOW_PERF`）才跑。界面取自画廊目录，新旧两版跑同一份；
/// 机器要空闲。启动时间和终端本身的吞吐另测（`GhosttyMeasureTests`，引擎没动）。
@MainActor
final class WindowPerfProbeTests: XCTestCase {
    private static let entries = ["欢迎页/主机", "欢迎页/快捷命令", "SFTP 窗口", "工作区/终端", "终端窗口/分屏", "Code 窗口/本机_活终端"]

    func testWindows() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless((env["UTERM_WINDOW_PERF"] ?? env["TEST_RUNNER_UTERM_WINDOW_PERF"]) != nil, "设 UTERM_WINDOW_PERF=1 才跑")
        let settings = UICatalog.all.filter { $0.id.hasPrefix("设置/") }.prefix(3).map(\.id)
        for id in Self.entries + settings {
            guard let entry = UICatalog.all.first(where: { $0.id == id }) else { print("[window-perf] 没有 \(id)"); continue }
            // 第一遍带着字体、图片的首次加载，不算。
            for round in 0..<4 { try await measure(entry, round: round) }
        }
    }

    private func measure(_ entry: UICatalogEntry, round: Int) async throws {
        let render = try await entry.build(UICatalogStage())
        let before = ProbeMetrics.footprintMB()
        let start = CFAbsoluteTimeGetCurrent()
        let host = NSHostingView(rootView: render.view)
        let rect = NSRect(origin: .zero, size: entry.size)
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, styleMask: [.titled, .resizable, .fullSizeContentView], contentView: host, key: true, placement: .transparentOnScreen)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let open = (CFAbsoluteTimeGetCurrent() - start) * 1000
        try await Task.sleep(for: .milliseconds(600))
        await render.after?(host)
        try await Task.sleep(for: .milliseconds(400))
        let memory = ProbeMetrics.footprintMB() - before

        var resize: [Double] = []
        for step in 0..<120 {
            let wave = 0.5 * (1 - cos(Double(step % 60) / 60 * 2 * .pi))
            let begin = CFAbsoluteTimeGetCurrent()
            window.setContentSize(NSSize(width: entry.size.width + 300 * wave, height: entry.size.height + 120 * wave))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            CATransaction.flush()
            resize.append((CFAbsoluteTimeGetCurrent() - begin) * 1000)
            try await Task.sleep(for: .milliseconds(4))
        }

        var scroll: [Double] = []
        if let view = Self.tallestScrollView(in: host), let document = view.documentView {
            let distance = document.frame.height - view.contentView.bounds.height
            for step in 0..<120 {
                let begin = CFAbsoluteTimeGetCurrent()
                view.contentView.scroll(to: NSPoint(x: 0, y: distance * 0.5 * (1 - cos(Double(step % 60) / 60 * 2 * .pi))))
                view.reflectScrolledClipView(view.contentView)
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                scroll.append((CFAbsoluteTimeGetCurrent() - begin) * 1000)
                try await Task.sleep(for: .milliseconds(4))
            }
        }

        let idleStart = ProbeMetrics.threadCPUSeconds()
        try await Task.sleep(for: .seconds(1))
        let idle = (ProbeMetrics.threadCPUSeconds() - idleStart) * 1000
        func text(_ samples: [Double]) -> String {
            samples.isEmpty ? "-" : String(format: "%.2f/%.2f", ProbeMetrics.percentile(samples, 0.5), ProbeMetrics.percentile(samples, 0.95))
        }
        print("[window-perf] \(entry.id)|\(round)|open \(String(format: "%.1f", open))|resize \(text(resize))|scroll \(text(scroll))"
              + "|idle-cpu \(String(format: "%.1f", idle))|mem \(String(format: "%.1f", memory))|footprint \(String(format: "%.0f", ProbeMetrics.footprintMB()))")
        await render.cleanup?()
        window.contentView = NSView()
        window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(200))
    }

    /// 能滚得最远的那个；都不用滚时没有。
    private static func tallestScrollView(in root: NSView) -> NSScrollView? {
        var best: (view: NSScrollView, distance: CGFloat)?
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView {
                let distance = document.frame.height - scroll.contentView.bounds.height
                if distance > max(best?.distance ?? 0, 40) { best = (scroll, distance) }
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return best?.view
    }
}
