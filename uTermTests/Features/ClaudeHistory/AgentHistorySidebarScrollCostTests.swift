import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit
import XCTest
@testable import uTerm

/// 侧栏会话列表（`AgentHistorySessionList`）的滚动性能探针与结构闸门。
///
/// 按 `docs/scroll-perf-findings.md` 探针纪律：
/// - 挂载真实生产视图 `AgentHistorySessionList`（多工具 + 置顶 + 运行中会话 + 完整元数据）；
/// - 同轮测「光标在外」与「光标在内」（P12：用户真滚的时候光标压在侧栏上）；
/// - 钉住结构判据（零逐行 `DragSourceProbeView`、整表 1 个容器级 `AgentHistoryRowDragLayerView`、
///   滚动期间 `hover-suppressed == 0`、NSView 波动收平、200→500 行视图数不随行数涨）以及
///   `RowHoverTracker` 四臂对照。
@MainActor
final class AgentHistorySidebarScrollCostTests: XCTestCase {
    private typealias Session = AgentHistoryFakeSource.Session

    private let rig = ScrollHoverProbeRig()
    private static let size = NSSize(width: 300, height: 700)
    private static let cursor = NSPoint(x: size.width * 0.45, y: size.height * 0.5)

    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "sidebar-scroll-probe-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        AgentHistoryListCache.shared.removeAll()
    }

    override func tearDown() async throws {
        AgentHistoryListCache.shared.removeAll()
        defaults?.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    /// 构造贴近用户真实侧栏（多工具混排、含置顶与运行中会话）的模型。
    private func makeHistory(count: Int, withPins: Bool) async -> AgentHistoryModel {
        let now = Date()
        let projects = ["/srv/uterm", "/srv/nginx-ui", "/srv/worktool", "/srv/ios-app", "/srv/infra", "/srv/docs"]
        var claude: [Session] = []
        var codex: [Session] = []
        var antigravity: [Session] = []
        for i in 0..<count {
            let project = projects[i % projects.count]
            let projID = ClaudeProjectPath.encode(project)
            let ageSeconds: TimeInterval = i < Int(Double(count) * 0.7)
                ? TimeInterval(i * 180)
                : TimeInterval(86_400 * (1 + (i % 10)) + i * 60)
            let session = Session(
                id: String(format: "%08x-1111-4222-8333-%012x", i + 1, i + 1),
                projectID: projID,
                projectDirectory: project,
                resumeDirectory: project,
                title: "会话 #\(i) — 排查侧栏滚动与状态同步问题 (\(project))",
                modifiedAt: now.addingTimeInterval(-ageSeconds),
                size: UInt64(16 + (i % 90)) * 1024,
                branch: i % 3 == 0 ? "main" : "feat/perf-\(i % 7)")
            switch i % 3 {
            case 0: claude.append(session)
            case 1: antigravity.append(session)
            default: codex.append(session)
            }
        }
        let source = AgentHistoryCompositeSource([
            AgentHistoryFakeSource(tool: .claude, sessions: claude),
            AgentHistoryFakeSource(tool: .codex, sessions: codex),
            AgentHistoryFakeSource(tool: .antigravity, sessions: antigravity),
        ], patience: nil)
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, followsCurrentProject: false)
        if withPins {
            let pins = AgentHistoryPins(host: .local, defaults: defaults)
            for i in 0..<min(4, claude.count) {
                pins.pin(AgentHistoryPinKey(tool: .claude, sessionID: claude[i].id))
            }
            history.pins = pins
        }
        await history.start()
        for _ in 0..<200 {
            if !history.hasMore && !history.isListing && history.visibleFiles.count >= count { break }
            if history.hasMore { history.loadMore() }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return history
    }

    private func makeRunning(for history: AgentHistoryModel) -> AgentHistoryRunning {
        let targets = Array(history.visibleFiles.prefix(2))
        let rows: [AgentHistoryRunRow] = targets.enumerated().map { idx, file in
            AgentHistoryRunRow(
                id: UUID(),
                title: history.metadata[file.path]?.title ?? file.sessionID,
                tool: file.tool,
                directory: history.metadata[file.path]?.resumeDirectory ?? "/srv/uterm",
                isSelected: idx == 0,
                path: file.path,
                status: AgentHistoryRunStatus {
                    .program(ProgramStatusRecord(state: idx == 0 ? .working : .blocked, app: "claude-code"))
                },
                showsRecord: false,
                canShowRecord: true)
        }
        let actions = AgentHistoryRunActions(end: { _ in }, showRecord: { _ in }, showTerminal: { _ in }, moveToTab: { _ in })
        return AgentHistoryRunning(rows: { rows }, onSelect: { _ in }, actions: actions)
    }

    private static func viewHistogram(in root: NSView) -> String {
        var counts: [String: Int] = [:]
        func walk(_ view: NSView) {
            let name = String(describing: type(of: view))
            counts[name, default: 0] += 1
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return counts
            .sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            .prefix(12)
            .map { "\($0.key)×\($0.value)" }
            .joined(separator: " ")
    }

    private static func dragProbeCount(in root: NSView) -> Int {
        var count = 0
        func walk(_ view: NSView) {
            if view is DragSourceProbeView { count += 1 }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return count
    }

    private static func containerDragLayerCount(in root: NSView) -> Int {
        var count = 0
        func walk(_ view: NSView) {
            if view is AgentHistoryRowDragLayerView { count += 1 }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return count
    }

    /// 真实档：200 行 × {pins-on, pins-off} × {cursor-out, cursor-in}，ABBA 两轮均值。
    func testScrollCostRealistic200() async throws {
        try await runAttribution(count: 200)
    }

    /// 极端档：500 行 × {pins-on, pins-off} × {cursor-out, cursor-in}，确认 NSView 不随行数涨。
    func testScrollCostExtreme500() async throws {
        try await runAttribution(count: 500)
    }

    /// 整表悬停跟踪器（`RowHoverTracker`）在侧栏的同轮四臂对照（逐行 `.hoverGated` vs 容器级跟踪器）。
    func testRowHoverTrackerContractOnSidebar200() async throws {
        defer {
            ScrollHoverGate.isEnabledByDefault = true
            RowHoverState.isEnabledByDefault = true
            rig.closeAllWindows()
        }
        let previousGrouping = UserDefaults.standard.string(forKey: DefaultsKey.agentHistoryGrouping)
        UserDefaults.standard.set(AgentHistoryGrouping.date.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        defer {
            if let previousGrouping {
                UserDefaults.standard.set(previousGrouping, forKey: DefaultsKey.agentHistoryGrouping)
            } else {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.agentHistoryGrouping)
            }
        }
        let count = 200
        var results: [String: [HoverGateReading]] = [:]
        for arm in RowHoverArm.plan {
            RowHoverState.isEnabledByDefault = arm.tracked
            let history = await makeHistory(count: count, withPins: true)
            let running = makeRunning(for: history)
            let fixture = try rig.mount(
                AgentHistorySessionList(history: history, running: running, onResume: { _ in }).background(UD.card),
                size: Self.size,
                cursor: arm.cursorInside ? Self.cursor : nil)
            let reading = try await rig.measure(
                fixture,
                label: "sidebar-hover-\(count)/\(arm.key)",
                rows: count,
                cursorInside: arm.cursorInside,
                gated: arm.tracked)
            results[arm.key, default: []].append(reading)
            await rig.closeWindowsAndSettle()
        }
        try assertRowHoverTrackerContract(results.mapValues(ScrollHoverProbeRig.average),
                                          view: "Code 侧栏会话列表 \(count) 条")
    }

    private struct Arm {
        let withPins: Bool
        let cursorInside: Bool
        var key: String { "\(withPins ? "pins-on" : "pins-off")-\(cursorInside ? "in" : "out")" }
    }

    private func runAttribution(count: Int) async throws {
        defer {
            ScrollHoverGate.isEnabledByDefault = true
            RowHoverState.isEnabledByDefault = true
            rig.closeAllWindows()
        }
        let previousGrouping = UserDefaults.standard.string(forKey: DefaultsKey.agentHistoryGrouping)
        UserDefaults.standard.set(AgentHistoryGrouping.date.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        defer {
            if let previousGrouping {
                UserDefaults.standard.set(previousGrouping, forKey: DefaultsKey.agentHistoryGrouping)
            } else {
                UserDefaults.standard.removeObject(forKey: DefaultsKey.agentHistoryGrouping)
            }
        }

        let forward = [
            Arm(withPins: true, cursorInside: false),
            Arm(withPins: true, cursorInside: true),
            Arm(withPins: false, cursorInside: true),
            Arm(withPins: false, cursorInside: false),
        ]
        let plan = forward + forward.reversed()
        var readingsByKey: [String: [HoverGateReading]] = [:]
        var histogramByKey: [String: String] = [:]
        var dragProbesByKey: [String: Int] = [:]
        var dragLayersByKey: [String: Int] = [:]

        for arm in plan {
            let history = await makeHistory(count: count, withPins: arm.withPins)
            XCTAssertEqual(history.visibleFiles.count, count, "全部 \(count) 条会话都应已进入可见列表")
            let running = makeRunning(for: history)
            let view = AgentHistorySessionList(
                history: history,
                running: running,
                onResume: { _ in })
                .background(UD.card)
            let fixture = try rig.mount(view, size: Self.size, cursor: arm.cursorInside ? Self.cursor : nil)
            let reading = try await rig.measure(
                fixture,
                label: "sidebar-\(count)/\(arm.key)",
                rows: count,
                cursorInside: arm.cursorInside,
                gated: true)
            readingsByKey[arm.key, default: []].append(reading)
            histogramByKey[arm.key] = Self.viewHistogram(in: fixture.host)
            dragProbesByKey[arm.key] = Self.dragProbeCount(in: fixture.host)
            dragLayersByKey[arm.key] = Self.containerDragLayerCount(in: fixture.host)
            await rig.closeWindowsAndSettle()
        }

        for key in ["pins-on-out", "pins-on-in", "pins-off-out", "pins-off-in"] {
            guard let list = readingsByKey[key] else { continue }
            let avg = ScrollHoverProbeRig.average(list)
            print("[sidebar-avg] \(count) \(key): \(avg.oneLine) drag-probes=\(dragProbesByKey[key] ?? -1) drag-layers=\(dragLayersByKey[key] ?? -1)")
            print("[sidebar-views] \(count) \(key): \(histogramByKey[key] ?? "")")
        }

        // 结构闸门：零逐行 DragSourceProbeView，整表最多 1 个容器级拖拽层，滚动期间零逐行 hover-suppressed。
        XCTAssertEqual(dragProbesByKey["pins-on-in"], 0, "不能退回逐行 DragSourceProbeView")
        XCTAssertEqual(dragLayersByKey["pins-on-in"], 1, "启用置顶时整表应恰好 1 个容器级拖拽层")
        XCTAssertEqual(dragLayersByKey["pins-off-in"], 0, "禁用置顶时不应挂拖拽层")
        let pinsOnIn = ScrollHoverProbeRig.average(try XCTUnwrap(readingsByKey["pins-on-in"]))
        XCTAssertEqual(pinsOnIn.hoverSuppressed, 0, "整表悬停跟踪器接管后，逐行 hoverGated 流量必须为 0")
        XCTAssertLessThanOrEqual(pinsOnIn.viewsMax - pinsOnIn.viewsMin, 12,
                                 "滚动期间 NSView 数量波动必须收平，实测 \(pinsOnIn.viewsMin)..\(pinsOnIn.viewsMax)")
        XCTAssertLessThanOrEqual(pinsOnIn.viewsEnd, 45,
                                 "常驻 NSView 数不得随行数涨，实测 \(pinsOnIn.viewsEnd)")
    }
}
