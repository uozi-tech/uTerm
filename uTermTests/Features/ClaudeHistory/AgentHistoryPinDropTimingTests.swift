import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 侧栏拖动置顶松手后，主线程上「改置顶 → 排版 → 画出来」要多久：松手后列表多快变成新样子。
/// 挂真的侧栏（用户本机有 1600 多份记录，取 1500）。2026-12-04 读数：置顶中位 27ms、取消 21ms。
/// （那次录屏里卡片停约 300ms 的原因不在这里，是 SwiftUI 的 `.onDrop`，见 `AgentHistoryPinDropLayerTests`。）
@MainActor
final class AgentHistoryPinDropTimingTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "pin-drop-timing-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeHistory(count: Int) async -> AgentHistoryModel {
        let now = Date()
        let projects = ["/srv/uterm", "/srv/nginx-ui", "/srv/worktool", "/srv/ios-app", "/srv/infra", "/srv/docs"]
        var sessions: [Session] = []
        for i in 0..<count {
            let project = projects[i % projects.count]
            sessions.append(Session(
                id: String(format: "%08x-1111-4222-8333-%012x", i + 1, i + 1),
                projectID: ClaudeProjectPath.encode(project),
                projectDirectory: project,
                resumeDirectory: project,
                title: "会话 #\(i) — 排查侧栏拖动置顶 (\(project))",
                modifiedAt: now.addingTimeInterval(-TimeInterval(i * 600)),
                size: UInt64(16 + (i % 90)) * 1024))
        }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        history.pins = AgentHistoryPins(host: .local, defaults: defaults)
        await history.start()
        for _ in 0..<400 {
            if !history.hasMore && !history.isListing && history.visibleFiles.count >= count { break }
            if history.hasMore { history.loadMore() }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return history
    }

    /// 改一次置顶，量到这一帧排完、画完。
    private func measure(_ host: NSView, _ window: NSWindow, _ change: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        withAnimation(.easeOut(duration: 0.15)) { change() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (CFAbsoluteTimeGetCurrent() - start) * 1000
    }

    func testPinChangeCostOnLargeList() async throws {
        let count = 1500
        let history = await makeHistory(count: count)
        XCTAssertGreaterThanOrEqual(history.visibleFiles.count, count)
        let pins = try XCTUnwrap(history.pins)
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 300, height: 700),
                                      key: true, placement: .transparentOnScreen)
        let host = NSHostingView(rootView: AgentHistorySessionList(history: history)
            .frame(width: 300, height: 700)
            .background(UD.card))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 700)
        window.contentView = host
        defer {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        let key = AgentHistoryPinKey(history.visibleFiles[3])
        var pinMs: [Double] = []
        var unpinMs: [Double] = []
        for _ in 0..<5 {
            pinMs.append(measure(host, window) { pins.place(key, at: 0, visible: []) })
            try await Task.sleep(for: .milliseconds(250))
            unpinMs.append(measure(host, window) { pins.unpin(key) })
            try await Task.sleep(for: .milliseconds(250))
        }
        func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }
        print("[pin-drop-timing] rows=\(count) pin=\(pinMs.map { String(format: "%.1f", $0) }) median=\(String(format: "%.1f", median(pinMs)))ms unpin=\(unpinMs.map { String(format: "%.1f", $0) }) median=\(String(format: "%.1f", median(unpinMs)))ms")
        XCTAssertLessThan(median(pinMs), 80, "置顶那一下主线程不能卡住：松手后拖动的卡片要等它")
        XCTAssertLessThan(median(unpinMs), 80, "取消置顶同理")
    }
}
