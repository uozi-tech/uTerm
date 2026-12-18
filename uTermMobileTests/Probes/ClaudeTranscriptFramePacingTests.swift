import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 会话记录（Metal 文档）滚动时的帧节奏（2026-12-14 用户报：滚动没有 120Hz，卡、抖、掉帧、发糊）。
///
/// 按显示器的节拍匀速改 `contentOffset`（同滚动视图自己的惯性：每一拍在显示链接的回调里挪一步），记下每个 Metal 画面
/// 上屏的时刻和它画的位置，跟那一拍 UIKit 提交的滚动位置比：
/// - 落后几拍（lag）：画面上的位置比「目标时刻离上屏最近的那一拍」晚几步。从链接的目标时刻到真的上屏隔着渲染服务的
///   流水线（Duo 上 2 拍，UIKit 自己的层也一样晚），所以不要求 0，要求每一帧一样：不一样就是抖。
///   改之前（显示链接的线程上画、不跟事务）量到 1 拍和 2 拍混着、240 拍只上屏 158 帧。
/// - 掉帧：相邻两次上屏隔了不止一拍。
/// 真机（Duo，120Hz）看；模拟器 60Hz，只看节奏是不是一致。
@MainActor
final class ClaudeTranscriptFramePacingTests: XCTestCase {
    private final class Driver: NSObject {
        var ticks: [(target: CFTimeInterval, y: CGFloat)] = []
        let scroll: UIScrollView
        let step: CGFloat
        let count: Int
        var done: (() -> Void)?
        private var link: CADisplayLink?

        init(scroll: UIScrollView, step: CGFloat, count: Int) {
            self.scroll = scroll
            self.step = step
            self.count = count
        }

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick(_ link: CADisplayLink) {
            let y = scroll.contentOffset.y + step
            scroll.contentOffset.y = y
            ticks.append((link.targetTimestamp, y))
            if ticks.count >= count {
                link.invalidate()
                self.link = nil
                done?()
            }
        }
    }

    func testScrollingPresentsEveryFrameInStep() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("模拟器上没有 Metal 画面的上屏回调，帧节奏要在真机上量")
        #endif
        MarkdownDocumentMetalLayer.readableForTests = true
        addTeardownBlock { @MainActor in MarkdownDocumentMetalLayer.readableForTests = false }
        let size = CGSize(width: 390, height: 760)
        let (window, host) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, rootView: Color.clear)
        addTeardownBlock { @MainActor in window.isHidden = true }
        let view = AgentTranscriptMetalView(frame: CGRect(origin: .zero, size: size))
        host.view.addSubview(view)
        host.view.layoutIfNeeded()
        var markdown = ""
        for turn in 0 ..< 200 {
            markdown += "## 第 \(turn) 轮\n\n" + String(repeating: "检查服务账号的权限、目录的属主和挂载选项，再看审计日志。", count: 4)
            markdown += "\n\n- 看 `journalctl -u deploy`\n- 对一下 `id deploy`\n\n"
            if turn % 2 == 0 { markdown += "```bash\nsudo -u deploy ls -la /srv/app/releases/\(turn)\n```\n\n" }
        }
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: false)
        var deadline = ContinuousClock.now + .seconds(3)
        while view.firstFrameTime == nil || !view.frameIsCurrent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(300))

        let fps = window.screen.maximumFramesPerSecond
        let period = 1.0 / Double(fps)
        let step: CGFloat = 6
        let log = view.logFrames()
        let driver = Driver(scroll: view.scrollViewForTesting, step: step, count: fps * 2)
        var finished = false
        driver.done = { finished = true }
        driver.start()
        deadline = ContinuousClock.now + .seconds(5)
        while !finished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(finished, "驱动没跑完")

        let ticks = driver.ticks
        guard let first = ticks.first, let last = ticks.last else { return XCTFail("没有拍") }
        let frames = log.presented.filter { $0.time >= first.target - period / 2 && $0.time <= last.target + period / 2 }
        var lags: [Int: Int] = [:]
        var drops = 0
        var gaps: [Double] = []
        for (index, frame) in frames.enumerated() {
            // 这一刻 UIKit 上屏的滚动位置：目标时刻离它最近的那一拍。
            let nearest = ticks.min { abs($0.target - frame.time) < abs($1.target - frame.time) }!
            let lag = Int(((Double(nearest.y) - frame.y) / Double(step)).rounded())
            lags[lag, default: 0] += 1
            if index > 0 {
                let gap = frame.time - frames[index - 1].time
                gaps.append(gap * 1000)
                if gap > period * 1.5 { drops += 1 }
            }
        }
        let mode = lags.max { $0.value < $1.value }
        let steady = Double(mode?.value ?? 0) / Double(max(frames.count, 1))
        let sortedGaps = gaps.sorted()
        let median = sortedGaps.isEmpty ? 0 : sortedGaps[sortedGaps.count / 2]
        let durations = view.drawDurationsForTesting
        let drawSorted = durations.sorted()
        let drawP95 = drawSorted.isEmpty ? 0 : drawSorted[min(drawSorted.count - 1, drawSorted.count * 95 / 100)]
        print(String(format: "[transcript-pacing] %dHz · %d 拍 · 上屏 %d 帧 · 间隔中位 %.2fms · 掉帧 %d · 落后拍数分布 %@ · 同一落后 %.0f%% · 画帧 p95 %.2fms",
                     fps, ticks.count, frames.count, median, drops,
                     lags.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "),
                     steady * 100, drawP95))

        // 每一拍都有一帧（容 2%），画面和滚动的步调一直一样。
        XCTAssertGreaterThanOrEqual(Double(frames.count), Double(ticks.count) * 0.98, "掉帧：\(ticks.count) 拍只上屏 \(frames.count) 帧")
        XCTAssertLessThanOrEqual(drops, ticks.count / 50, "相邻两帧隔了不止一拍 \(drops) 次")
        XCTAssertLessThanOrEqual(mode?.key ?? 99, 2, "画面落后滚动 \(mode?.key ?? -1) 拍")
        XCTAssertGreaterThanOrEqual(steady, 0.97, "画面和滚动的步调不一致（抖）")
    }
}
