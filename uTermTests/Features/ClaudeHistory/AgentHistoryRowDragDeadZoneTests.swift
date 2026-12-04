import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import XCTest
@testable import uTerm

/// 侧栏的会话行（用户报的：点一下行、手一抖就冒出拖动的预览，同标签页那次）：SwiftUI 的 `.onDrag` 在 Mac 上没有死区，
/// 按下后动 0.5pt 就起拖动、把预览画出来，这次点击也被吞掉。
///
/// 早期逐行挂 uAppKit 的 `.dragSource`（每行一个 `DragSourceProbeView` + 一个 `NSEvent` 本地监视器），
/// 滚过几百行后攒出上百个平台视图拖慢滚动；现已收成整表**一个**容器级 `AgentHistoryRowDragLayerView`
/// （同 `RowClickLayerView` / `RowHoverTrackerView`），共用 `AgentHistoryRowLayout` 行几何。
///
/// 这里钉住四件事：
/// 1. 整份列表只有一个容器级拖拽层（`deadZone >= 12`、`isObserving == true`），零逐行 `DragSourceProbeView`；
/// 2. 列表同时挂着 `ScrollActivityObserverView`（滚动悬停闸门）与 `RowHoverTrackerView`（整表悬停跟踪器）；
/// 3. `AgentHistoryRowLayout` 与真实渲染的 `LazyVStack` 几何对齐（含无置顶时的 0 高 `pinDropAnchor`）；
/// 4. 真实 `NSEvent` 通过 `NSApp.sendEvent` 驱动：拖 8pt（< 12pt）不起拖，拖 16pt（>= 12pt）起拖且命中正确那一行，
///    按在组标题上不起拖。
@MainActor
final class AgentHistoryRowDragDeadZoneTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "row-drag-dead-zone-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func perRowProbes(in view: NSView) -> [DragSourceProbeView] {
        (view as? DragSourceProbeView).map { [$0] } ?? view.subviews.flatMap(perRowProbes)
    }

    private func dragLayers(in view: NSView) -> [AgentHistoryRowDragLayerView] {
        (view as? AgentHistoryRowDragLayerView).map { [$0] } ?? view.subviews.flatMap(dragLayers)
    }

    private func hoverTrackers(in view: NSView) -> [RowHoverTrackerView] {
        (view as? RowHoverTrackerView).map { [$0] } ?? view.subviews.flatMap(hoverTrackers)
    }

    private func sendMouse(_ type: NSEvent.EventType, window: NSWindow, at windowPoint: NSPoint) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: windowPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        NSApp.sendEvent(event)
    }

    func testContainerDragLayerEnforcesDeadZoneAndRowGeometry() async throws {
        let previousGrouping = UserDefaults.standard.string(forKey: DefaultsKey.agentHistoryGrouping)
        UserDefaults.standard.set(AgentHistoryGrouping.date.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        defer {
            if let previousGrouping {
                UserDefaults.standard.set(previousGrouping, forKey: DefaultsKey.agentHistoryGrouping)
            } else {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.agentHistoryGrouping)
            }
        }

        let now = Date()
        let sessions = (0..<4).map { n in
            Session(id: "s\(n)", projectID: ClaudeProjectPath.encode("/srv/shop"), resumeDirectory: "/srv/shop",
                    title: "会话 \(n)", modifiedAt: now.addingTimeInterval(-TimeInterval(n * 60)))
        }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: sessions)
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        history.pins = AgentHistoryPins(host: .local, defaults: defaults)
        await history.start()
        for _ in 0..<200 where history.hasMore || history.isListing { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(history.visibleFiles.count, 4)

        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                                      key: true, placement: .transparentOnScreen)
        let host = NSHostingView(rootView: AgentHistorySessionList(history: history).frame(width: 300, height: 600))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 600)
        window.contentView = host
        defer {
            window.contentView = NSView()
            window.orderOut(nil)
        }
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }

        func scrollGates(in view: NSView) -> Int {
            (view is ScrollActivityObserverView ? 1 : 0) + view.subviews.map(scrollGates).reduce(0, +)
        }
        XCTAssertEqual(scrollGates(in: host), 1,
                       "列表挂着滚动的悬停闸门：滚动时行的悬停（「⋯」）不跟着指针一行行亮")
        XCTAssertEqual(hoverTrackers(in: host).count, 1,
                       "列表挂着整表一个悬停跟踪器，不再每行注册 `.onHover`")

        XCTAssertTrue(perRowProbes(in: host).isEmpty,
                      "不能退回逐行 `.dragSource`（每行一个平台视图 + 本地监视器会拖慢滚动）")

        let layers = dragLayers(in: host)
        XCTAssertEqual(layers.count, 1, "整份列表只有一个容器级拖拽层")
        let layer = try XCTUnwrap(layers.first)
        XCTAssertGreaterThanOrEqual(layer.deadZone, 12, "死区够大：点一下时手抖不起拖")
        XCTAssertTrue(layer.isObserving)

        // 钩住真实拖拽会话，验证死区与命中行。
        // 列表行序：index 0 = pinDropAnchor (0pt) + spacing(2pt), index 1 = header(今天, y=2..32),
        // index 2 = s0 (y=34..64), index 3 = s1 (y=66..96), index 4 = s2 (y=98..128), index 5 = s3 (y=130..160)
        var started: [String] = []
        layer.startSession = { file, _, _ in started.append(file.sessionID) }

        // ① 组标题（y = 17）：拖过 20pt 也不起拖。
        let headerStart = layer.convert(NSPoint(x: 80, y: 17), to: nil)
        try sendMouse(.leftMouseDown, window: window, at: headerStart)
        try sendMouse(.leftMouseDragged, window: window, at: NSPoint(x: headerStart.x, y: headerStart.y - 20))
        try sendMouse(.leftMouseUp, window: window, at: NSPoint(x: headerStart.x, y: headerStart.y - 20))
        XCTAssertEqual(started, [], "按在组标题上不能起拖")
        XCTAssertNil(history.prefetchedPath)

        // ② 第 2 条会话 s1（y = 81，区间 66..96）：只动 8pt（< 12pt 死区）不起拖。
        let s1Start = layer.convert(NSPoint(x: 80, y: 81), to: nil)
        try sendMouse(.leftMouseDown, window: window, at: s1Start)
        try sendMouse(.leftMouseDragged, window: window, at: NSPoint(x: s1Start.x + 8, y: s1Start.y))
        try sendMouse(.leftMouseUp, window: window, at: NSPoint(x: s1Start.x + 8, y: s1Start.y))
        XCTAssertEqual(started, [], "移动 8pt 在 12pt 死区内，不能起拖")
        // 按下那一刻（还不知道是点还是拖）列表就先读这一行的记录；按在组标题上的那一下不读。
        XCTAssertEqual(history.prefetchedPath, history.visibleFiles.first { $0.sessionID == "s1" }?.path,
                       "按在一行会话上要先读着它的记录")

        // ③ 同位置拖 16pt（>= 12pt 死区）：必须起拖且命中 s1。
        try sendMouse(.leftMouseDown, window: window, at: s1Start)
        try sendMouse(.leftMouseDragged, window: window, at: NSPoint(x: s1Start.x, y: s1Start.y + 16))
        try sendMouse(.leftMouseUp, window: window, at: NSPoint(x: s1Start.x, y: s1Start.y + 16))
        XCTAssertEqual(started, ["s1"], "超过 12pt 死区后必须起拖并命中 s1")
    }

    /// 核对 `AgentHistoryRowLayout` 纯算术在有无 `pinDropAnchor` 两种形态下的边界。
    func testRowLayoutMathWithAndWithoutAnchor() {
        let project = AgentHistoryProject(id: "-p", path: "/p", modifiedAt: nil, directory: "/p", tool: .claude)
        let f0 = AgentHistorySessionFile(sessionID: "a", project: project, path: "/p/a.jsonl", size: 1, modifiedAt: Date())
        let f1 = AgentHistorySessionFile(sessionID: "b", project: project, path: "/p/b.jsonl", size: 1, modifiedAt: Date())
        let group = AgentHistoryGroup(id: "today", kind: .date(.today), files: [f0, f1])

        // 带 pinDropAnchor（index 0）：anchor 0..0，header 2..32，f0 34..64，f1 66..96
        let withAnchor = AgentHistoryRowLayout(rows: [
            .pinDropAnchor,
            .header(group, collapsed: false),
            .file(f0, inPinned: false, showsTool: false),
            .file(f1, inPinned: false, showsTool: false),
        ])
        XCTAssertNil(withAnchor.index(atY: 0))
        XCTAssertNil(withAnchor.index(atY: 1))
        XCTAssertEqual(withAnchor.index(atY: 2), 1)
        XCTAssertEqual(withAnchor.index(atY: 31), 1)
        XCTAssertNil(withAnchor.index(atY: 33))
        XCTAssertEqual(withAnchor.index(atY: 34), 2)
        XCTAssertEqual(withAnchor.draggableFile(atY: 45)?.file.sessionID, "a")
        XCTAssertEqual(withAnchor.draggableFile(atY: 80)?.file.sessionID, "b")
        XCTAssertNil(withAnchor.draggableFile(atY: 15), "组标题不可拖")
        XCTAssertNil(withAnchor.hoverGeometry.rowID(15, 200), "组标题不触发行悬停")
        XCTAssertEqual(withAnchor.hoverGeometry.rowID(45, 200), AnyHashable(f0.path))

        // 不带 pinDropAnchor（已有置顶行）：header 0..30，f0 32..62，f1 64..94
        let noAnchor = AgentHistoryRowLayout(rows: [
            .header(group, collapsed: false),
            .file(f0, inPinned: true, showsTool: false),
            .file(f1, inPinned: true, showsTool: false),
        ])
        XCTAssertEqual(noAnchor.index(atY: 0), 0)
        XCTAssertNil(noAnchor.index(atY: 31))
        XCTAssertEqual(noAnchor.index(atY: 32), 1)
        XCTAssertEqual(noAnchor.draggableFile(atY: 45)?.file.sessionID, "a")
        XCTAssertEqual(noAnchor.draggableFile(atY: 75)?.file.sessionID, "b")
    }
}
