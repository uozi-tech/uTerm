import AppKit
import MarkdownCore
import SwiftUI
import XCTest
@testable import uTerm

/// 测量门探针，默认跳过（`TEST_RUNNER_UTERM_MEASURE_MARKDOWN=1` 才跑）：只量、不设闸门。每条单独起一个进程跑
/// （`-only-testing` 到这一条）：内存的最高值、「进程里第一次」都按进程算。
///
/// - 大文档：10 / 50 / 100 MB 的 Markdown（和 `MarkdownPreviewCostTests` 同一个造数函数；预览的上限是 50 MiB，100 MB 那份
///   直接喂宿主）。打开、改一个字、甩、拖滚动条跳，画帧的 CPU 时间，空白帧，内存。
/// - 第一次挂载：建核心、给样式、解析、第一帧各占多少；聊天整个界面第一次挂载里核心占多少。
///
/// 画帧的时间是画帧线程上 `mdcore_draw` 的耗时，不是上屏的间隔：屏幕锁着、窗口透明时上屏的节奏不作准。
@MainActor
final class MarkdownLargeDocumentProbeTests: XCTestCase {
    private static let size = NSSize(width: 900, height: 700)
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UTERM_MEASURE_MARKDOWN"] == "1",
                          "测量门探针：设 TEST_RUNNER_UTERM_MEASURE_MARKDOWN=1 才跑")
    }

    private func closeAllWindows() {
        for window in windows {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        windows.removeAll()
    }

    // MARK: - 大文档

    func testDocument10MB() async throws { try await measureDocument(megabytes: 10) }
    func testDocument50MB() async throws { try await measureDocument(megabytes: 50) }
    func testDocument100MB() async throws { try await measureDocument(megabytes: 100) }

    private static func source(megabytes: Int) -> String {
        let sample = 5_000
        let perBlock = Double(MarkdownPreviewCostTests.document(blocks: sample).utf8.count) / Double(sample)
        var text = MarkdownPreviewCostTests.document(blocks: Int(Double(megabytes) * 1_000_000 / perBlock), tableRows: 200)
        text.makeContiguousUTF8()
        return text
    }

    /// 内存足迹到过的最高值（MB，内核记的，整个进程）。
    private static func peakFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.ledger_phys_footprint_peak) / 1024 / 1024 : 0
    }

    /// 等到画的就是现在这个位置。
    private func waitForFrame(_ view: MarkdownDocumentView, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !view.frameIsCurrent {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    /// 有墨的像素占多少（透明底上有颜色的，隔 2 个取一个）。
    private static func ink(_ view: MarkdownDocumentView) -> Double? {
        guard let image = UICatalogRenderer.metalImage(view), let data = image.dataProvider?.data as Data? else { return nil }
        return data.withUnsafeBytes { bytes in
            var inked = 0, total = 0
            for y in stride(from: 0, to: image.height, by: 2) {
                for x in stride(from: 0, to: image.width, by: 2) {
                    total += 1
                    if bytes[y * image.bytesPerRow + x * 4 + 3] > 24 { inked += 1 }
                }
            }
            return Double(inked) / Double(max(total, 1))
        }
    }

    private static func drawSummary(_ draws: [Double]) -> String {
        let over = Double(draws.filter { $0 > 8.33 }.count) / Double(max(draws.count, 1)) * 100
        return String(format: "画 %d 帧 p50 %.3f p95 %.3f p99 %.3f 最长 %.2fms，超 8.33ms %.1f%%", draws.count,
                      ProbeMetrics.percentile(draws, 0.5), ProbeMetrics.percentile(draws, 0.95),
                      ProbeMetrics.percentile(draws, 0.99), draws.max() ?? 0, over)
    }

    private func measureDocument(megabytes: Int) async throws {
        defer { closeAllWindows() }
        let readable = MarkdownDocumentMetalLayer.readableForTests
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = readable }
        // 先在同一个进程里开一份小的：下面量的是文档大小的代价，不是进程里的第一次。
        _ = try await open(MarkdownPreviewCostTests.document(blocks: 50))
        closeAllWindows()
        try await Task.sleep(for: .milliseconds(300))

        let source = Self.source(megabytes: megabytes)
        let tag = "[md-large] \(megabytes)MB"
        let baseline = ProbeMetrics.footprintMB()
        let opened = try await open(source)
        let view = opened.view
        // 打开之后的 1 秒里主线程还卡不卡（排版、图、读屏这些后做的活）。
        var stall = 0.0
        let until = CACurrentMediaTime() + 1
        while CACurrentMediaTime() < until {
            let start = CACurrentMediaTime()
            try await Task.sleep(for: .milliseconds(2))
            stall = max(stall, (CACurrentMediaTime() - start) * 1000)
        }
        print(String(format: "%@ 打开：%d 字节，主线程 %.1fms，第一帧 %.1fms，之后 1 秒里最长一次停顿 %.1fms；内存 %.0f → %.0fMB",
                     tag, source.utf8.count, opened.blockedMS, opened.firstFrameMS, stall, baseline, ProbeMetrics.footprintMB()))

        let middle = source.utf8.index(source.startIndex, offsetBy: source.utf8.count / 2)
        let at = source[middle...].firstIndex(of: "\n") ?? middle
        var edited = source.replacingCharacters(in: at..<at, with: "字")
        edited.makeContiguousUTF8()
        let editStart = CACurrentMediaTime()
        view.setMarkdown(edited, isNewDocument: false, scrollsToEnd: false)
        let editMS = (CACurrentMediaTime() - editStart) * 1000
        _ = await waitForFrame(view)
        print(String(format: "%@ 改中间一个字：主线程 %.1fms", tag, editMS))

        let scroll = try XCTUnwrap(view.firstScrollView())
        func jump(_ fraction: CGFloat) {
            let page = view.pageFrame
            let y = page.minY + (page.height - scroll.contentView.bounds.height) * fraction
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        // 甩，只量时间（不读画面：读一次要等 GPU，会打乱节奏）。每步 130pt 减到 70pt，8ms 一步。
        func fling(_ body: (Int) async throws -> Void) async throws -> [Double] {
            var events: [Double] = []
            for step in 0..<240 {
                let delta = 130 - Int(Double(step) / 239 * 60)
                let start = CACurrentMediaTime()
                // 直接挪：合成的滚轮事件在屏幕锁着的机器上滚不动。
                scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.origin.y + CGFloat(delta)))
                scroll.reflectScrolledClipView(scroll.contentView)
                events.append((CACurrentMediaTime() - start) * 1000)
                try await body(step)
            }
            return events
        }
        jump(0)
        _ = await waitForFrame(view)
        _ = view.takeDrawDurations()
        let from = view.scrollOffsetForTesting
        let events = try await fling { _ in try await Task.sleep(for: .milliseconds(8)) }
        _ = await waitForFrame(view)
        print(String(format: "%@ 甩：主线程每步 p50 %.3f p95 %.3f 最长 %.2fms；%@", tag, ProbeMetrics.percentile(events, 0.5),
                     ProbeMetrics.percentile(events, 0.95), events.max() ?? 0, Self.drawSummary(view.takeDrawDurations())))

        XCTAssertGreaterThan(view.scrollOffsetForTesting - from, 20_000, "没滚起来，画帧的数不作准")
        // 再换一段没滚过的甩一遍，每一步读回画面：没有墨的记下位置，最后回到那里停稳了再读一次，那时有墨才算空白帧。
        jump(0.1)
        _ = await waitForFrame(view)
        var read = 0, missed = 0
        var suspects: [CGFloat] = []
        _ = try await fling { _ in
            guard await waitForFrame(view, timeout: .milliseconds(500)), let ink = Self.ink(view) else { missed += 1; return }
            read += 1
            if ink < 0.002 { suspects.append(view.scrollOffsetForTesting) }
        }
        var blank = 0
        for y in suspects {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(200))
            _ = await waitForFrame(view)
            if (Self.ink(view) ?? 0) >= 0.002 { blank += 1 }
        }
        print("\(tag) 甩时读到 \(read) 帧（没读到 \(missed)），没有墨的 \(suspects.count)，其中停稳后有墨 = 空白帧 \(blank)")
        XCTAssertGreaterThan(read, 200, "大半没读到画面，空白帧的数不作准")

        // 拖滚动条直接跳过去：主线程那一步、跳完画出来的第一帧有没有墨、那几帧画多久。
        for fraction in [0.25, 0.5, 0.75, 1.0] as [CGFloat] {
            _ = view.takeDrawDurations()
            let start = CACurrentMediaTime()
            jump(fraction)
            let blockedMS = (CACurrentMediaTime() - start) * 1000
            let drawn = await waitForFrame(view)
            let shownMS = (CACurrentMediaTime() - start) * 1000
            let first = drawn ? Self.ink(view) : nil
            try await Task.sleep(for: .milliseconds(400))
            _ = await waitForFrame(view)
            let settled = Self.ink(view) ?? 0
            let isBlank = first.map { $0 < 0.002 && settled >= 0.002 }
            print(String(format: "%@ 跳到 %.0f%%：主线程 %.2fms，到画完 %.1fms，第一帧的墨 %@、停稳 %.4f（空白帧：%@）；%@", tag,
                         Double(fraction) * 100, blockedMS, shownMS, first.map { String(format: "%.4f", $0) } ?? "没读到", settled,
                         isBlank.map { $0 ? "是" : "否" } ?? "不知道", Self.drawSummary(view.takeDrawDurations())))
        }

        let last = ProbeMetrics.footprintMB()
        try await Task.sleep(for: .seconds(6))
        print(String(format: "%@ 内存：开之前 %.0f，整个过程最高 %.0f（造数据也在里面），最后一帧时 %.0f，6 秒后 %.0fMB", tag,
                     baseline, Self.peakFootprintMB(), last, ProbeMetrics.footprintMB()))
        withExtendedLifetime(edited) {}
    }

    private func open(_ source: String) async throws -> (view: MarkdownDocumentView, blockedMS: Double, firstFrameMS: Double) {
        let control = MarkdownDocumentControl()
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.titled],
                                      key: true, placement: .transparentOnScreen)
        windows.append(window)
        ProbeWindow.isolateHostWindows(keeping: windows)
        window.appearance = NSAppearance(named: .aqua)
        let start = CACurrentMediaTime()
        let host = NSHostingView(rootView: MarkdownDocument(source: source, documentID: "large", style: .preview, control: control)
            .frame(width: Self.size.width, height: Self.size.height))
        host.frame = NSRect(origin: .zero, size: Self.size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let blockedMS = (CACurrentMediaTime() - start) * 1000
        let view = try XCTUnwrap(control.view, "MarkdownDocument 里要有宿主视图")
        let first = try XCTUnwrap(view.firstFrameTime, "挂上没画出第一屏")
        return (view, blockedMS, (first - start) * 1000)
    }

    // MARK: - 进程里第一次

    /// 直接调核心，一步一步量，连着三遍：第一遍是这个进程里的第一次（建 Metal 设备、载着色器、建管线、第一次取字体）。
    func testFirstCoreSteps() throws {
        let source = MarkdownPreviewCostTests.document(blocks: 60)
        for round in 1...3 {
            var marks: [(String, Double)] = []
            func timed<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
                let start = CACurrentMediaTime()
                defer { marks.append((name, (CACurrentMediaTime() - start) * 1000)) }
                return try body()
            }
            let layer = CAMetalLayer()
            layer.isOpaque = false
            let ctx = try XCTUnwrap(timed("建核心（Metal 设备、着色器、管线）") {
                mdcore_create(Unmanaged.passUnretained(layer).toOpaque())
            })
            defer { mdcore_destroy(ctx) }
            let fonts = timed("取样式、字体") {
                MarkdownDocumentStyle.preview.apply(to: ctx, appearance: NSAppearance(named: .aqua)!)
            }
            timed("解析") { MarkdownCoreHandle(ctx: ctx).setMarkdown(source) }
            timed("给尺寸") { mdcore_resize(ctx, 900, 700, 2) }
            timed("第一帧（排版、画字形、提交）") { autoreleasepool { mdcore_draw(ctx, 0) } }
            timed("第二帧") { autoreleasepool { mdcore_draw(ctx, 40) } }
            withExtendedLifetime(fonts) {}
            let total = marks.dropLast().map(\.1).reduce(0, +)
            print("[md-first] 核心第 \(round) 遍：" + marks.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: "，")
                + String(format: "；到第一帧合计 %.2fms", total))
        }
    }

    /// 聊天整个界面（控制台，20 条）连着挂三遍。`UTERM_MEASURE_WARM=core` 时先把核心走过一遍，`=document` 时先挂过一份
    /// 文档预览：和都不先走的那一次比，差的就是核心、宿主视图那一份，剩下的是 SwiftUI / AppKit 与界面自己的第一次。
    func testFirstChatMount() async throws {
        defer { closeAllWindows() }
        let warm = ProcessInfo.processInfo.environment["UTERM_MEASURE_WARM"] ?? "none"
        if warm == "core" { try testFirstCoreSteps() }
        if warm == "document" {
            let opened = try await open(MarkdownPreviewCostTests.document(blocks: 60))
            print(String(format: "[md-first] 文档预览第一次挂载：主线程 %.1fms，第一帧 %.1fms", opened.blockedMS, opened.firstFrameMS))
            closeAllWindows()
        }
        for round in 1...3 {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appending(path: "md-first-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let hub = ConsoleChatHub(consoleID: UUID(), storage: ConsoleChatStorage(directory: directory))
            for index in 0..<10 {
                try hub.send(text: "看一下第 \(index) 项", files: [])
                try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "## 第 \(index) 项\n\n结论：只改 `go.mod`。\n\n- 证据一\n- 证据二"),
                             files: [])
            }
            let start = CACurrentMediaTime()
            let host = NSHostingView(rootView: ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}))
            host.frame = NSRect(origin: .zero, size: NSSize(width: 760, height: 620))
            let window = ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen)
            windows.append(window)
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let mountMS = (CACurrentMediaTime() - start) * 1000
            let view = try XCTUnwrap(host.firstScrollView()?.superview as? MarkdownDocumentView)
            let deadline = ContinuousClock.now + .seconds(10)
            while view.firstFrameTime == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            let firstFrame = try XCTUnwrap(view.firstFrameTime)
            print(String(format: "[md-first] 聊天界面（先热过：%@）第 %d 遍：主线程 %.1fms，第一帧 %.1fms", warm, round, mountMS,
                         (firstFrame - start) * 1000))
            closeAllWindows()
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
