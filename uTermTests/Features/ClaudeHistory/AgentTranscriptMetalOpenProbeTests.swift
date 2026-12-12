import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 探针（默认跳过）：打开 Code 标签页的会话记录要多久，两种渲染（现在的 SwiftUI + TextKit，和 Metal 原型
/// `AgentTranscriptMetalView`）比一比。读这台 Mac 的真实记录（只读），开关：
///
/// - `TEST_RUNNER_UTERM_CLAUDE_HISTORY_LOCAL=1` 才跑。
/// - `TEST_RUNNER_UTERM_PROBE_RENDERER=metal` 用 Metal 原型，不给就是现在的渲染。开关经 `.defaultAppStorage` 交给一份
///   一次性的设置，不动正式版的设置。
///
/// 两个用例：
/// - `testClickTimeline`：真的 `CodeTabView`，合成的鼠标点侧栏的行，量「松手 → 新记录的字出现」（字出现 = 记录的文字视图 /
///   Metal 文档的第一帧画完、那一轮主线程跑完）。`UTERM_PROBE_ROWS` 点几行（默认 14）。
/// - `testSurvey`：逐份打开（`model.select`），量打开后 300 ms 内主线程的 CPU、最长的一段，和「选中 → 出字」。
///   `UTERM_PROBE_TOOL`（`antigravity`…）只开某一种，`UTERM_PROBE_ROWS` 开几份（默认 40），`UTERM_PROBE_SIZE`（逗号分隔的
///   文件大小）只开这几份，`UTERM_PROBE_BREAKDOWN=1` 再把 Metal 这条路的主线程开销拆开（排行、拼文档、解析、排版加第一帧）。
@MainActor
final class AgentTranscriptMetalOpenProbeTests: XCTestCase {
    private final class LoopRecorder {
        struct Span {
            var start: Double
            var end: Double
            var cpu: Double
        }

        var spans: [Span] = []
        /// 每一段忙完时调（还在这一轮里）。
        var spanEnded: () -> Void = {}
        private var observer: CFRunLoopObserver?
        private var spanStart: Double?
        private var cpuStart = 0.0

        init() {
            let activities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeWaiting, .exit]
            observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, CFIndex.max) { [unowned self] _, activity in
                let now = CACurrentMediaTime()
                if activity == .afterWaiting || activity == .entry {
                    if spanStart == nil {
                        spanStart = now
                        cpuStart = ProbeMetrics.threadCPUSeconds()
                    }
                } else if let start = spanStart {
                    spanStart = nil
                    let cpu = ProbeMetrics.threadCPUSeconds() - cpuStart
                    if now - start > 0.002 { spans.append(Span(start: start, end: now, cpu: cpu)) }
                    spanEnded()
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        func stop() {
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
        }
    }

    private var usesMetal: Bool { ProcessInfo.processInfo.environment["UTERM_PROBE_RENDERER"] == "metal" }
    private var rendererName: String { usesMetal ? "metal" : "swiftui" }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    /// 一次性的设置：开关按 `UTERM_PROBE_RENDERER` 设。
    private func probeDefaults() throws -> (UserDefaults, String) {
        let suite = "transcript-metal-probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(usesMetal, forKey: DefaultsKey.transcriptMetalRenderer)
        return (defaults, suite)
    }

    /// 记录的字出现了没有：现在的渲染看有没有新建、有高度的文字视图；Metal 看文档的第一帧画了没有。
    private struct TextWatch {
        let old: Set<ObjectIdentifier>
        let since: CFTimeInterval

        @MainActor
        init(host: NSView, since: CFTimeInterval, finder: (NSView) -> [NSView]) {
            old = Set(finder(host).map(ObjectIdentifier.init))
            self.since = since
        }
    }

    private func textViews(in host: NSView) -> [NSView] {
        usesMetal ? views(AgentTranscriptMetalView.self, in: host) : views(MarkdownTextView.self, in: host)
    }

    private func textShown(in host: NSView, watch: TextWatch) -> Bool {
        if usesMetal {
            return views(AgentTranscriptMetalView.self, in: host).contains { ($0.firstFrameTime ?? 0) > watch.since && $0.window != nil }
        }
        return views(MarkdownTextView.self, in: host).contains { !watch.old.contains(ObjectIdentifier($0)) && $0.frame.height > 0 }
    }

    private func sendMouse(_ type: NSEvent.EventType, window: NSWindow, at point: NSPoint) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1))
        NSApp.sendEvent(event)
    }

    private struct Target {
        let file: AgentHistorySessionFile
        let point: NSPoint
    }

    private func targets(in host: NSView, limit: Int) -> [Target] {
        guard let layer = views(AgentHistoryRowDragLayerView.self, in: host).first else { return [] }
        var found: [Target] = []
        var y: CGFloat = 4
        let visible = layer.visibleRect
        while y < layer.bounds.height, found.count < limit {
            if let hit = layer.hitTestRow?(y, layer.bounds.width), !found.contains(where: { $0.file.path == hit.file.path }) {
                let local = NSPoint(x: min(90, layer.bounds.width / 2), y: hit.rowRect.midY)
                if visible.contains(local) {
                    found.append(Target(file: hit.file, point: layer.convert(local, to: nil)))
                }
            }
            y += 8
        }
        return found
    }

    private func textStats(_ transcript: AgentTranscriptModel) -> String {
        var longest = 0, total = 0
        for item in transcript.items {
            switch item.kind {
            case .assistantText(let text), .userText(let text):
                longest = max(longest, text.count)
                total += text.count
            default:
                break
            }
        }
        return "chars=\(total) longest=\(longest)"
    }

    private func waitForStableList(_ model: AgentHistoryModel) async throws {
        var count = -1
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(40)
        while ContinuousClock.now - stableSince < .seconds(2), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if model.visibleFiles.count != count {
                count = model.visibleFiles.count
                stableSince = ContinuousClock.now
            }
        }
    }

    func testClickTimeline() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_CLAUDE_HISTORY_LOCAL"] == "1" else {
            throw XCTSkip("没设 UTERM_CLAUDE_HISTORY_LOCAL=1")
        }
        let env = ProcessInfo.processInfo.environment
        let limit = Int(env["UTERM_PROBE_ROWS"] ?? "") ?? 14
        let client = LocalShellAgentClient()
        defer { client.invalidate() }
        let source = AgentHistorySources.make(tools: AgentHistoryTool.allCases,
                                              provider: RemoteMacFileProvider.localShellAgent(client: client))
        let (defaults, suite) = try probeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        model.pins = AgentHistoryPins(host: .local, defaults: defaults)
        await model.start()
        XCTAssertEqual(model.phase, .ready)

        let code = CodeTabModel(hostName: "probe", directory: nil, makeTerminal: { _ in nil })
        code.install(AgentHistoryConnection(history: model))
        let rect = NSRect(x: 0, y: 0, width: 1400, height: 900)
        let host = NSHostingView(rootView: CodeTabView(code: code, makeConnection: { AgentHistoryConnection(history: model) },
                                                       terminal: { _, _ in EmptyView() })
            .defaultAppStorage(defaults)
            .frame(width: rect.width, height: rect.height))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, key: true, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try await waitForStableList(model)
        let found = targets(in: host, limit: limit)
        print("[click-probe:\(rendererName)] 列表 \(model.visibleFiles.count) 行，点 \(found.count) 份")
        try XCTSkipIf(found.count < 2, "侧栏里找不到两行会话")
        try await Task.sleep(for: .seconds(1))

        let recorder = LoopRecorder()
        defer { recorder.stop() }
        var results: [(label: String, ms: Double?)] = []

        func click(_ target: Target, label: String) async throws {
            let now = targets(in: host, limit: 60).first { $0.file.path == target.file.path } ?? target
            var firstVisible: Double?
            let down = CACurrentMediaTime()
            let watch = TextWatch(host: host, since: down, finder: textViews)
            recorder.spans.removeAll()
            recorder.spanEnded = { [unowned self] in
                guard firstVisible == nil, model.selectedFile?.path == now.file.path, model.transcript?.hasFirstPage == true,
                      self.textShown(in: host, watch: watch) else { return }
                firstVisible = CACurrentMediaTime()
            }
            try sendMouse(.leftMouseDown, window: window, at: now.point)
            try await Task.sleep(for: .milliseconds(80))
            let up = CACurrentMediaTime()
            let cpu0 = ProbeMetrics.threadCPUSeconds()
            try sendMouse(.leftMouseUp, window: window, at: now.point)
            try await Task.sleep(for: .milliseconds(900))
            let cpu = ProbeMetrics.threadCPUSeconds() - cpu0
            let longest = recorder.spans.filter { $0.end > up }.map { ($0.end - $0.start) * 1000 }.max() ?? 0
            let visible = firstVisible.map { ($0 - up) * 1000 }
            results.append((label, visible))
            print(String(format: "[click-probe:%@] %@ %@ size=%lld items=%d · 松手→出字 %@ms · 900ms 内主线程 CPU %.0fms · 最长一段 %.0fms · %@",
                         rendererName, label, now.file.tool.rawValue, Int64(now.file.size), model.transcript?.items.count ?? -1,
                         visible.map { String(format: "%.0f", $0) } ?? "—", cpu * 1000, longest,
                         model.transcript.map(textStats) ?? ""))
            recorder.spanEnded = {}
        }

        for (index, target) in found.enumerated() {
            try await click(target, label: "冷 #\(index)")
        }
        for (index, target) in found.enumerated().reversed() {
            try await click(target, label: "再 #\(index)")
        }
        let times = results.compactMap(\.ms).sorted()
        print(String(format: "[click-probe:%@] n=%d p50=%.0f p90=%.0f max=%.0f ms（没出字的 %d 次）", rendererName, times.count,
                     ProbeMetrics.percentile(times, 0.5), ProbeMetrics.percentile(times, 0.9), times.last ?? 0,
                     results.count - times.count))
    }

    func testSurvey() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_CLAUDE_HISTORY_LOCAL"] == "1" else {
            throw XCTSkip("没设 UTERM_CLAUDE_HISTORY_LOCAL=1")
        }
        let env = ProcessInfo.processInfo.environment
        let tool = env["UTERM_PROBE_TOOL"].flatMap(AgentHistoryTool.init(rawValue:))
        let limit = Int(env["UTERM_PROBE_ROWS"] ?? "") ?? 40
        let client = LocalShellAgentClient()
        defer { client.invalidate() }
        let source = AgentHistorySources.make(tools: AgentHistoryTool.allCases,
                                              provider: RemoteMacFileProvider.localShellAgent(client: client))
        let (defaults, suite) = try probeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        await model.start()
        var waited = 0
        while model.files.isEmpty, waited < 200 { try await Task.sleep(for: .milliseconds(50)); waited += 1 }
        let rect = NSRect(x: 0, y: 0, width: 1100, height: 860)
        let host = NSHostingView(rootView: AgentHistoryTranscriptStack(history: model, onResume: { _ in })
            .defaultAppStorage(defaults)
            .frame(width: rect.width, height: rect.height))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try await waitForStableList(model)
        var files = Array(model.files.filter { tool == nil || $0.tool == tool }.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(limit))
        if let sizes = env["UTERM_PROBE_SIZE"] {
            let wanted = sizes.split(separator: ",").compactMap { UInt64($0) }
            files = wanted.compactMap { size in model.files.first { $0.size == size } }
        }
        var results: [(cpu: Double, longest: Double, visible: Double?, line: String)] = []
        let recorder = LoopRecorder()
        defer { recorder.stop() }
        for file in files {
            try await Task.sleep(for: .milliseconds(60))
            recorder.spans.removeAll()
            var firstVisible: Double?
            let selectedAt = CACurrentMediaTime()
            let watch = TextWatch(host: host, since: selectedAt, finder: textViews)
            recorder.spanEnded = { [unowned self] in
                guard firstVisible == nil, model.transcript?.hasFirstPage == true, self.textShown(in: host, watch: watch) else { return }
                firstVisible = CACurrentMediaTime()
            }
            let cpu = ProbeMetrics.threadCPUSeconds()
            model.select(file)
            let transcript = try XCTUnwrap(model.transcript)
            let until = ContinuousClock.now + .seconds(10)
            while !transcript.hasFirstPage, transcript.errorMessage == nil, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(300))
            recorder.spanEnded = {}
            let total = (ProbeMetrics.threadCPUSeconds() - cpu) * 1000
            let longest = recorder.spans.map { ($0.end - $0.start) * 1000 }.max() ?? 0
            let visible = firstVisible.map { ($0 - selectedAt) * 1000 }
            let line = String(format: "%@ size=%lld items=%d %@", file.tool.rawValue, Int64(file.size), transcript.items.count,
                              textStats(transcript))
            results.append((total, longest, visible, line + (env["UTERM_PROBE_BREAKDOWN"] == "1" ? " · " + breakdown(transcript) : "")))
        }
        for result in results.sorted(by: { $0.cpu > $1.cpu }) {
            print(String(format: "[survey:%@] 主线程 CPU %.0f ms（最长一段 %.0f）· 选中→出字 %@ms · %@", rendererName, result.cpu,
                         result.longest, result.visible.map { String(format: "%.0f", $0) } ?? "—", result.line))
        }
        let cpus = results.map(\.cpu).sorted()
        let longests = results.map(\.longest).sorted()
        let visibles = results.compactMap(\.visible).sorted()
        print(String(format: "[survey:%@] n=%d CPU p50=%.0f p90=%.0f max=%.0f · 最长一段 p50=%.0f max=%.0f · 出字 p50=%.0f max=%.0f ms",
                     rendererName, cpus.count, ProbeMetrics.percentile(cpus, 0.5), ProbeMetrics.percentile(cpus, 0.9),
                     cpus.last ?? 0, ProbeMetrics.percentile(longests, 0.5), longests.last ?? 0,
                     ProbeMetrics.percentile(visibles, 0.5), visibles.last ?? 0))
    }

    /// Metal 这条路的主线程开销拆开：排行、拼文档、交给核心解析、第一次排版加画第一帧（另起一个视图、离屏窗口）。
    private func breakdown(_ transcript: AgentTranscriptModel) -> String {
        let t0 = CACurrentMediaTime()
        let layout = AgentTranscriptLayout(items: transcript.items) { transcript.subagentLink(for: $0) == nil }
        let t1 = CACurrentMediaTime()
        let document = AgentTranscriptDocument(rows: layout.rows, labels: .current)
        let markdown = document.markdown
        let t2 = CACurrentMediaTime()
        let view = AgentTranscriptMetalView(frame: NSRect(x: 0, y: 0, width: 900, height: 820))
        let t3 = CACurrentMediaTime()
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: true)
        let t4 = CACurrentMediaTime()
        let window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .offScreen)
        let t5 = CACurrentMediaTime()
        window.orderOut(nil)
        return String(format: "拆开：排行 %.1f · 拼文档 %.1f（%d 字节）· 建渲染器 %.1f · 解析 %.1f · 排版加第一帧 %.1f ms",
                      (t1 - t0) * 1000, (t2 - t1) * 1000, markdown.utf8.count, (t3 - t2) * 1000, (t4 - t3) * 1000, (t5 - t4) * 1000)
    }
}
