import CoreGraphics
import CoreVideo
import Darwin
import Foundation
@preconcurrency import Network
import os
import XCTest
@testable import uTerm

/// 跨屏拖拽窗口（几何投影、镜像同步防乒乓、角落锚定虚拟舞台、94/95 线协议、全双工 3-QP RDMA 复用、代理进程线协议）单元测试。
@MainActor
final class RemoteScreenBridgeTests: XCTestCase {

    // MARK: - 1. 四向跨缝几何投影与落位

    func test_four_way_projection_and_overhang_with_alignment_offset() {
        let local = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let peer = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let offset = -200.0

        // 右侧接缝：窗口向右越界 120 pt
        let rightWin = CGRect(x: 1512 - 480, y: 100, width: 600, height: 400)
        XCTAssertEqual(RemoteScreenBridgeGeometry.overhang(of: rightWin, beyond: local, edge: .right), 120, accuracy: 0.5)
        XCTAssertTrue(RemoteScreenBridgeGeometry.overlapsSeamSpan(
            windowFrame: rightWin, localScreen: local, peerSize: peer.size, edge: .right, alignmentOffset: offset))
        let projRight = RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: rightWin, localScreen: local, peerScreen: peer, edge: .right, alignmentOffset: offset)
        XCTAssertEqual(projRight.minX, -480, accuracy: 0.5)
        XCTAssertEqual(projRight.maxX, 120, accuracy: 0.5)
        XCTAssertEqual(projRight.minY, 300, accuracy: 0.5) // 100 - (-200) = 300

        // 左侧接缝：窗口向左越界 90 pt
        let leftWin = CGRect(x: -90, y: 120, width: 500, height: 360)
        XCTAssertEqual(RemoteScreenBridgeGeometry.overhang(of: leftWin, beyond: local, edge: .left), 90, accuracy: 0.5)
        let projLeft = RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: leftWin, localScreen: local, peerScreen: peer, edge: .left, alignmentOffset: 80)
        XCTAssertEqual(projLeft.minX, 2560 - 90, accuracy: 0.5)
        XCTAssertEqual(projLeft.minY, 40, accuracy: 0.5) // 120 - 80

        // 上方接缝：窗口向上越界 75 pt
        let topWin = CGRect(x: 300, y: -75, width: 640, height: 420)
        XCTAssertEqual(RemoteScreenBridgeGeometry.overhang(of: topWin, beyond: local, edge: .top), 75, accuracy: 0.5)
        let projTop = RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: topWin, localScreen: local, peerScreen: peer, edge: .top, alignmentOffset: 100)
        XCTAssertEqual(projTop.minX, 200, accuracy: 0.5) // 300 - 100
        XCTAssertEqual(projTop.minY, 1440 - 75, accuracy: 0.5)

        // 下方接缝：窗口向下越界 150 pt
        let bottomWin = CGRect(x: 400, y: 982 - 250, width: 640, height: 400)
        XCTAssertEqual(RemoteScreenBridgeGeometry.overhang(of: bottomWin, beyond: local, edge: .bottom), 150, accuracy: 0.5)
        let projBottom = RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: bottomWin, localScreen: local, peerScreen: peer, edge: .bottom, alignmentOffset: -50)
        XCTAssertEqual(projBottom.minX, 450, accuracy: 0.5) // 400 - (-50)
        XCTAssertEqual(projBottom.minY, -250, accuracy: 0.5)
        XCTAssertEqual(projBottom.maxY, 150, accuracy: 0.5)
    }

    func test_commit_threshold_landing_frame_glow_and_alignment_clamping() {
        // 35% 比例与 180pt 上限 + 光标顶边推穿 48pt 阈值
        XCTAssertFalse(RemoteScreenBridgeGeometry.shouldCommitHandoff(
            windowSize: CGSize(width: 800, height: 600), edge: .right, overhang: 120, edgePush: 0))
        XCTAssertTrue(RemoteScreenBridgeGeometry.shouldCommitHandoff(
            windowSize: CGSize(width: 800, height: 600), edge: .right, overhang: 185, edgePush: 0))
        XCTAssertTrue(RemoteScreenBridgeGeometry.shouldCommitHandoff(
            windowSize: CGSize(width: 400, height: 300), edge: .right, overhang: 145, edgePush: 0))
        XCTAssertTrue(RemoteScreenBridgeGeometry.shouldCommitHandoff(
            windowSize: CGSize(width: 800, height: 600), edge: .right, overhang: 30, edgePush: 52))

        // 松手后收进目标屏可用区（距离进入边 >= landingInset）
        let visible = CGRect(x: 0, y: 32, width: 1512, height: 950)
        let projectedFromLeft = CGRect(x: -420, y: 120, width: 600, height: 400)
        let settled = RemoteScreenBridgeGeometry.settledLandingFrame(
            projected: projectedFromLeft, enteringFrom: .left, targetVisible: visible)
        XCTAssertGreaterThanOrEqual(settled.minX, visible.minX + RemoteScreenBridgeGeometry.landingInset)
        XCTAssertTrue(visible.contains(settled))

        // 发光接缝条厚度与范围
        let glow = RemoteScreenBridgeGeometry.seamGlowRect(
            localScreen: CGRect(x: 0, y: 0, width: 1512, height: 982),
            peerSize: CGSize(width: 1440, height: 900),
            edge: .right, alignmentOffset: 100
        )
        XCTAssertNotNil(glow)
        XCTAssertEqual(glow?.width ?? 0, 3, accuracy: 0.1)
        XCTAssertEqual(glow?.minY ?? 0, 100, accuracy: 0.1)
        XCTAssertEqual(glow?.maxY ?? 0, 982, accuracy: 0.1)

        // 对齐偏移被夹在至少保留 80pt 重叠接缝的范围内
        let clampedHi = RemoteScreenBridgeGeometry.clampedAlignmentOffset(
            5000, localSize: CGSize(width: 1512, height: 982), peerSize: CGSize(width: 1440, height: 900), edge: .right)
        XCTAssertEqual(clampedHi, 982 - 80, accuracy: 1)
        let clampedLo = RemoteScreenBridgeGeometry.clampedAlignmentOffset(
            -5000, localSize: CGSize(width: 1512, height: 982), peerSize: CGSize(width: 1440, height: 900), edge: .right)
        XCTAssertEqual(clampedLo, -(900 - 80), accuracy: 1)
    }

    func test_seam_span_corner_guard_and_narrow_overlap() {
        let local = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let peerSize = CGSize(width: 1512, height: 982)

        // 四向接缝默认 20 pt 触发角死区
        for edge in [RemoteScreenEdge.left, .right] {
            let x: CGFloat = edge == .left ? 0.5 : 1511.5
            XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 19.5), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 20.0), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 500.0), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 962.0), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 962.5), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))

            // cornerGuard == 0 时按 tolerance = 2 放行全段含边角
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 0.0), localScreen: local, peerSize: peerSize,
                edge: edge, alignmentOffset: 0, cornerGuard: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: 982.0), localScreen: local, peerSize: peerSize,
                edge: edge, alignmentOffset: 0, cornerGuard: 0))
            XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: x, y: -3.0), localScreen: local, peerSize: peerSize,
                edge: edge, alignmentOffset: 0, cornerGuard: 0))
        }

        for edge in [RemoteScreenEdge.top, .bottom] {
            let y: CGFloat = edge == .top ? 0.5 : 981.5
            XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 19.5, y: y), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 20.0, y: y), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 1492.0, y: y), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))
            XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 1492.5, y: y), localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0))

            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 0.0, y: y), localScreen: local, peerSize: peerSize,
                edge: edge, alignmentOffset: 0, cornerGuard: 0))
            XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
                point: CGPoint(x: 1512.0, y: y), localScreen: local, peerSize: peerSize,
                edge: edge, alignmentOffset: 0, cornerGuard: 0))
        }

        // 80 pt 窄重叠段（[902, 982]）：保留 20 pt 死区，有效段 [922, 962]
        let offset80 = 902.0
        XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 921.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset80))
        XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 922.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset80))
        XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 962.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset80))
        XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 963.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset80))

        // 40 pt 极窄重叠段（[942, 982]）：死区缩至 0，整段 [942, 982] 可通行
        let offset40 = 942.0
        XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 941.5), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset40))
        XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 942.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset40))
        XCTAssertTrue(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 982.0), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset40))
        XCTAssertFalse(RemoteScreenBridgeGeometry.isWithinSeamSpan(
            point: CGPoint(x: 1511.5, y: 982.5), localScreen: local, peerSize: peerSize,
            edge: .right, alignmentOffset: offset40))
    }

    func test_magic_edge_gate_decisive_debounce_bounce_and_timeout() {
        let local = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let peerSize = CGSize(width: 1512, height: 982)
        let pinned = CGPoint(x: 1511.5, y: 500)
        var gate = RemoteScreenBridgeGeometry.MagicEdgeGate()
        let t0 = ContinuousClock.now

        // 1. 明确 6 pt 外推立即放行并回到 idle
        XCTAssertTrue(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 6, y: 0),
                                localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t0))
        XCTAssertEqual(gate.phase, .idle)

        // 2. 1.5 pt 轻蹭进入 entering，驻留 110 ms 后再轻推 1.0 pt 放行
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t0))
        XCTAssertEqual(gate.phase, .entering(edge: .right, since: t0, pushed: 1.5))

        XCTAssertTrue(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.0, y: 0),
                                localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                now: t0 + .milliseconds(110)))
        XCTAssertEqual(gate.phase, .idle)

        // 3. 短距反弹（退回 12 pt）后在 1000 ms 内以 1.5 pt 再撞接缝 → 放行
        let t1 = t0 + .seconds(2)
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t1))
        XCTAssertFalse(gate.step(mouseCG: CGPoint(x: 1500, y: 500), deltaCG: CGPoint(x: -12, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t1 + .milliseconds(40)))
        XCTAssertEqual(gate.phase, .bouncingOut(edge: .right, enteredAt: t1))
        XCTAssertTrue(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                now: t1 + .milliseconds(200)))
        XCTAssertEqual(gate.phase, .idle)

        // 4. 贴边超过 1000 ms 进入 timedOut，拒绝 1.5 pt 抖动直到离开 > 8 pt 或给出 >= 4 pt 明确外推
        let t2 = t0 + .seconds(5)
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t2))
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t2 + .milliseconds(1100)))
        XCTAssertEqual(gate.phase, .timedOut(edge: .right))

        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t2 + .milliseconds(1150)))
        XCTAssertEqual(gate.phase, .timedOut(edge: .right))

        // 退回 5 pt（<= 8 pt）不会解除 timedOut
        XCTAssertFalse(gate.step(mouseCG: CGPoint(x: 1507, y: 500), deltaCG: CGPoint(x: -5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t2 + .milliseconds(1200)))
        XCTAssertEqual(gate.phase, .timedOut(edge: .right))

        // 离开 > 8 pt 后恢复 idle
        XCTAssertFalse(gate.step(mouseCG: CGPoint(x: 1502, y: 500), deltaCG: CGPoint(x: -5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t2 + .milliseconds(1250)))
        XCTAssertEqual(gate.phase, .idle)

        // timedOut 状态下给出 >= 4 pt 明确外推可直接突破激活
        let t3 = t0 + .seconds(8)
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 1.5, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t3))
        XCTAssertFalse(gate.step(mouseCG: pinned, deltaCG: .zero,
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                 now: t3 + .milliseconds(1100)))
        XCTAssertEqual(gate.phase, .timedOut(edge: .right))
        XCTAssertTrue(gate.step(mouseCG: pinned, deltaCG: CGPoint(x: 4.0, y: 0),
                                localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0,
                                now: t3 + .milliseconds(1150)))
        XCTAssertEqual(gate.phase, .idle)

        // 5. 顶角与底角死区（y = 5 / y = 978）即使大力外推也绝不激活
        let t4 = t0 + .seconds(11)
        XCTAssertFalse(gate.step(mouseCG: CGPoint(x: 1511.5, y: 5), deltaCG: CGPoint(x: 20, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t4))
        XCTAssertFalse(gate.step(mouseCG: CGPoint(x: 1511.5, y: 978), deltaCG: CGPoint(x: 20, y: 0),
                                 localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0, now: t4))
        XCTAssertEqual(gate.phase, .idle)
    }

    // MARK: - 2. 镜像布局同步、时间戳防乒乓与同边互斥

    func test_store_defaults_enabled_mirrored_sync_and_monotonicity() throws {
        let suiteName = "com.uozi.uTerm.tests.screenBridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RemoteScreenBridgeStore(defaults: defaults)

        let peerA = UUID().uuidString
        let peerB = UUID().uuidString

        // 未配置的对端默认开启（右侧接缝）。旧存档里的 enabled 不当真（那一版写进去的 false 分不清是不是用户关的）。
        XCTAssertTrue(store.config(for: peerA).enabled)
        let legacyJSON = Data(#"{"enabled":false,"peerEdge":"left","alignmentOffset":40,"updatedAtMillis":100}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RemoteScreenBridgeConfig.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.enabled)
        XCTAssertEqual(decodedLegacy.peerEdge, .left)
        XCTAssertEqual(decodedLegacy.alignmentOffset, 40, accuracy: 0.1)

        // 对端 A 宣称我们在它的左侧、offset = +120 → 本机镜像为 A 在本机右侧、offset = -120
        let incoming1 = RemoteScreenBridgeSync(
            enabled: true, peerEdge: .left, alignmentOffset: 120,
            seamScreenWidth: 2560, seamScreenHeight: 1440,
            seamVisibleRect: CGRect(x: 0, y: 25, width: 2560, height: 1415),
            updatedAtMillis: 2000, isGeometryReply: false
        )
        let merged1 = store.applyIncomingSync(incoming1, from: peerA)
        XCTAssertTrue(merged1.enabled)
        XCTAssertEqual(merged1.peerEdge, .right)
        XCTAssertEqual(merged1.alignmentOffset, -120, accuracy: 0.1)
        XCTAssertEqual(merged1.peerScreenWidth, 2560)

        // 旧时间戳消息只能刷新屏幕尺寸和「对端开没开」，绝不能覆盖已更新的方位 / 偏移（防止双机配置乒乓）
        let stale = RemoteScreenBridgeSync(
            enabled: false, peerEdge: .top, alignmentOffset: 500,
            seamScreenWidth: 1920, seamScreenHeight: 1080,
            seamVisibleRect: CGRect(x: 0, y: 25, width: 1920, height: 1055),
            updatedAtMillis: 1500, isGeometryReply: true
        )
        let merged2 = store.applyIncomingSync(stale, from: peerA)
        XCTAssertTrue(merged2.enabled, "本机的开关不受对端影响")
        XCTAssertFalse(merged2.isActive, "对端关着就不跨屏")
        XCTAssertEqual(merged2.peerEdge, .right)
        XCTAssertEqual(merged2.alignmentOffset, -120, accuracy: 0.1)
        XCTAssertEqual(merged2.peerScreenWidth, 1920)

        // 调整对端 B 的方位不会静默停用对端 A（多台 Mac 并存时各自保留启用状态）
        let cfgB = RemoteScreenBridgeConfig(peerEdge: .right, alignmentOffset: 0, updatedAtMillis: 3000)
        store.setConfig(cfgB, for: peerB, broadcast: false)
        XCTAssertTrue(store.config(for: peerB).enabled)
        XCTAssertTrue(store.config(for: peerA).enabled)
    }

    // MARK: - 3. 角落锚定虚拟舞台（避让跨屏接缝边、防止光标误闯）

    func test_window_stage_corner_anchor_avoids_active_bridged_edges() {
        let physicalRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let others: [(CGDirectDisplayID, CGRect)] = [(1, physicalRect)]
        let stageSize = RemoteHeadlessDisplay.VirtualSize(width: 1920, height: 1080)
        let stagePointSize = CGSize(width: stageSize.width, height: stageSize.height)

        let cases: [Set<RemoteScreenEdge>] = [
            [], [.right], [.left], [.top], [.bottom],
            [.right, .bottom], [.left, .top], [.right, .top], [.left, .bottom],
            [.left, .right, .top, .bottom]
        ]

        for avoided in cases {
            let origin = RemoteWindowStage.stageOrigin(
                stageSize: stageSize, others: others, avoidedEdges: avoided
            )
            let stageRect = CGRect(origin: origin, size: stagePointSize)
            // 不得与任何物理屏内部重叠
            let inter = stageRect.intersection(physicalRect)
            XCTAssertTrue(inter.isNull || inter.width <= 0.5 || inter.height <= 0.5,
                          "虚拟舞台与物理屏重叠（avoided=\(avoided)）：\(stageRect)")
            // 若只接触，只能是角落 2pt 顶点，不能沿任一完整边平贴（防止通用控制光标误入虚拟屏）
            let verticalOverlap = min(stageRect.maxY, physicalRect.maxY) - max(stageRect.minY, physicalRect.minY)
            let horizontalOverlap = min(stageRect.maxX, physicalRect.maxX) - max(stageRect.minX, physicalRect.minX)
            XCTAssertLessThanOrEqual(min(max(0, verticalOverlap), max(0, horizontalOverlap)), 4.0,
                                     "虚拟舞台平贴了物理屏边（avoided=\(avoided)）：\(stageRect)")
        }

        // 右侧开启跨屏时，虚拟舞台应放到底部左侧象限（远离右侧接缝）
        let rightAvoidOrigin = RemoteWindowStage.stageOrigin(
            stageSize: stageSize, others: others, avoidedEdges: [.right])
        XCTAssertLessThan(rightAvoidOrigin.x, 0)
    }

    // MARK: - 4. 94 / 95 号协议端到端往返（RemoteHostServer ↔ RemoteMacClient）

    func test_screen_bridge_sync_and_drag_round_trip_over_remote_link() async throws {
        RemoteScreenBridgeStore.shared.remove(for: RemoteLocalDevice.id().uuidString)
        defer { RemoteScreenBridgeStore.shared.remove(for: RemoteLocalDevice.id().uuidString) }
        let desktop = FakeDesktopMac()
        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "测试 Mac Studio", localID: UUID(), advertises: false,
            desktopEnvironment: desktop.environment()
        )
        server.screenBridgeSystem = FakeBridgeSystem().system()
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(
            id: RemoteLocalDevice.id(), name: "测试 MacBook",
            publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
            pairedAt: Date()
        ))

        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            identity: clientIdentity
        )
        client.participatesInRDMA = false
        defer { client.disconnect() }

        var receivedReply: RemoteScreenBridgeSync?
        var receivedDrag: RemoteScreenBridgeDragEvent?
        client.onScreenBridgeSync = { sync in receivedReply = sync }
        client.onScreenBridgeDrag = { evt in receivedDrag = evt }

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(client.supportsScreenBridge)

        // 主控端发 94 号布局同步 -> 被控端镜像落入 `server.screenBridge.configs` 并回发 `isGeometryReply == true`
        let outgoing = RemoteScreenBridgeSync(
            enabled: true, peerEdge: .right, alignmentOffset: -80,
            seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: CGRect(x: 0, y: 32, width: 1512, height: 950),
            updatedAtMillis: 9_000_000, isGeometryReply: false
        )
        client.sendScreenBridgeSync(outgoing)

        let gotSync = await waitUntil {
            receivedReply?.peerEdge == .left
                && server.screenBridge.configs[RemoteLocalDevice.id().uuidString] != nil
        }
        XCTAssertTrue(gotSync, "被控端应镜像保存并回发几何回复")
        XCTAssertEqual(receivedReply?.isGeometryReply, true)
        XCTAssertEqual(receivedReply?.peerEdge, .left)
        XCTAssertEqual(receivedReply?.alignmentOffset ?? 0, 80, accuracy: 0.1)

        let storedOnHost = server.screenBridge.configs[RemoteLocalDevice.id().uuidString]
        XCTAssertEqual(storedOnHost?.enabled, true)
        XCTAssertEqual(storedOnHost?.peerEdge, .left)
        XCTAssertEqual(storedOnHost?.alignmentOffset ?? 0, 80, accuracy: 0.1)

        // 被控端向主控端发 95 号 `.recallAll` 拖拽/收回事件
        server.recallBridgedWindows(for: RemoteLocalDevice.id())
        let gotDrag = await waitUntil { receivedDrag != nil }
        XCTAssertTrue(gotDrag, "主控端应收到被控端发出的 95 号跨屏事件")
        XCTAssertEqual(receivedDrag?.phase, .recallAll)
    }

    // MARK: - 5. 全双工 3-QP RDMA 会话复用协商 + Proxy 跨缝线协议

    func test_full_duplex_rdma_reuses_existing_session_without_second_prepare() async throws {
        let sharedPrimaryID = UUID()
        let peerDeviceID = UUID()
        let sharedEndpoint = LocalRDMASessionEndpoint(
            deviceName: "rdma_en2", gidHex: "c86b86136aaa482ba37d414ab734eb46",
            controlQPN: 10, controlPSN: 100, pixelQPN: 11, pixelPSN: 101,
            stripBytes: RemoteRDMAGeometry.defaultStripBytes,
            maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe, linkGbps: 80
        )
        let hostBridge = DuplexStubBridge(existingPrimaryID: sharedPrimaryID, endpoint: sharedEndpoint)
        let controllerBridge = DuplexStubBridge(existingPrimaryID: sharedPrimaryID, endpoint: sharedEndpoint)

        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "测试主机", localID: UUID(), advertises: false
        )
        server.rdmaBridge = hostBridge
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(
            id: peerDeviceID, name: "测试副机",
            publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
            pairedAt: Date()
        ))

        let client = RemoteMacClient(
            macName: "测试主机",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            identity: clientIdentity
        )
        client.localDeviceOverride = (peerDeviceID, "测试副机")
        client.rdmaBridge = controllerBridge
        defer { client.disconnect() }

        await client.connect()
        XCTAssertEqual(client.state, .connected)

        let rdmaUp = await waitUntil { client.isRDMAActive }
        XCTAssertTrue(rdmaUp, "复用已有全双工 3-QP 会话应直接激活 RDMA")
        XCTAssertEqual(hostBridge.prepareCount, 0, "已有同 peer 全双工会话时发送端不应再调用 rdmaPrepareSession")
        XCTAssertEqual(controllerBridge.prepareCount, 0, "收到 reuseSessionID 时接收端不应再调用 rdmaPrepareSession")
        XCTAssertEqual(controllerBridge.connectCount, 0, "复用已有全双工会话时接收端不应再调用 rdmaConnectSession")
        XCTAssertEqual(hostBridge.attachCount, 1)
        XCTAssertEqual(controllerBridge.attachCount, 1)
        XCTAssertEqual(controllerBridge.lastReuseSessionID, sharedPrimaryID)
    }

    // MARK: - 独立窗口的拖动、连发与归还序号

    /// 开了跨屏协同时，自己打开的远程窗口从前也走手工挪窗：拖到屏边不分屏、拖不到别的桌面。
    func test_only_borrowed_windows_give_up_the_system_window_drag() {
        XCTAssertEqual(ProxyInteractionRules.windowDrag(isBorrowed: false, hasSeam: true), .system)
        XCTAssertEqual(ProxyInteractionRules.windowDrag(isBorrowed: false, hasSeam: false), .system)
        XCTAssertEqual(ProxyInteractionRules.windowDrag(isBorrowed: true, hasSeam: false), .system)
        XCTAssertEqual(ProxyInteractionRules.windowDrag(isBorrowed: true, hasSeam: true), .seam)
    }

    func test_borrowed_flag_is_optional_on_the_wire() throws {
        var open = WindowProxyWire.WindowOpenDTO(windowTitle: "w", displayWidth: 800, displayHeight: 600, activate: true)
        XCTAssertNil(open.borrowed)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(open), as: UTF8.self).contains("borrowed"), "普通窗口不带这个字段")
        open.borrowed = true
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.WindowOpenDTO.self, from: JSONEncoder().encode(open)).borrowed, true)

        let placement = WindowProxyWire.SeamPlacementDTO(cgFrame: CGRect(x: 1, y: 2, width: 3, height: 4),
                                                         unconstrained: false, hidden: false, animateSettle: true)
        let old = try JSONEncoder().encode(placement)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("borrowed"))
        XCTAssertNil(try JSONDecoder().decode(WindowProxyWire.SeamPlacementDTO.self, from: old).borrowed, "没带就是不变")
    }

    func test_held_keys_repeat_without_the_input_method_unless_composing() {
        XCTAssertTrue(ProxyInteractionRules.forwardsRepeatDirectly(isARepeat: true, hasMarkedText: false, sentRawOnPress: true))
        XCTAssertFalse(ProxyInteractionRules.forwardsRepeatDirectly(isARepeat: true, hasMarkedText: true, sentRawOnPress: true), "在组字：交给输入法")
        XCTAssertFalse(ProxyInteractionRules.forwardsRepeatDirectly(isARepeat: true, hasMarkedText: false, sentRawOnPress: false),
                       "第一下是按文字发的（ö、é）：重复的也得是文字")
        XCTAssertFalse(ProxyInteractionRules.forwardsRepeatDirectly(isARepeat: false, hasMarkedText: false, sentRawOnPress: false))
    }

    /// 只登记在注册域：不落盘，用户自己设过的值优先。
    func test_press_and_hold_is_disabled_only_in_the_registration_domain() throws {
        let suite = "ProxyPressAndHold-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ProxyInteractionRules.disablePressAndHold(in: defaults)
        XCTAssertEqual(defaults.volatileDomain(forName: UserDefaults.registrationDomain)["ApplePressAndHoldEnabled"] as? Bool, false)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?["ApplePressAndHoldEnabled"], "不写进偏好文件")
    }

    func test_return_drag_sequence_never_goes_back() {
        var sequence = ProxyInteractionRules.ReturnDragSequence()
        let first = sequence.next(now: 1_000)
        let second = sequence.next(now: 1_000)
        XCTAssertGreaterThan(second, first, "同一刻的两条也分先后")
        XCTAssertGreaterThan(sequence.next(now: 10), second, "时钟没走也不回退")
        // 代理进程重开：新的计数器接着时钟走，比旧进程发过的大。
        var restarted = ProxyInteractionRules.ReturnDragSequence()
        XCTAssertGreaterThan(restarted.next(now: 2_000_000), sequence.last)
    }

    func test_window_proxy_wire_seam_messages_round_trip() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        let placement = WindowProxyWire.SeamPlacementDTO(
            cgFrame: CGRect(x: -240, y: 120, width: 900, height: 640),
            unconstrained: true, hidden: false, animateSettle: true
        )
        let config = WindowProxyWire.SeamConfigDTO(
            bridgedEdge: "left",
            seamScreenCGFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            seamVisibleCGFrame: CGRect(x: 0, y: 32, width: 1512, height: 950),
            peerScreenSize: CGSize(width: 2560, height: 1440),
            alignmentOffset: -120
        )
        let returnDrag = WindowProxyWire.SeamReturnDragDTO(
            phase: "commit",
            projectedFrameOnHome: CGRect(x: 2100, y: 200, width: 900, height: 640),
            sequence: 42,
            cursorOnHome: CGPoint(x: 2240, y: 218)
        )

        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .seamPlacement, windowID: 77,
                                                 payload: try JSONEncoder().encode(placement)))
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .seamConfig, windowID: 0,
                                                 payload: try JSONEncoder().encode(config)))
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .seamReturnDrag, windowID: 77,
                                                 payload: try JSONEncoder().encode(returnDrag)))

        let f1 = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(f1.kind, .seamPlacement)
        XCTAssertEqual(f1.windowID, 77)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.SeamPlacementDTO.self, from: f1.payload), placement)

        let f2 = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(f2.kind, .seamConfig)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.SeamConfigDTO.self, from: f2.payload), config)

        let f3 = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(f3.kind, .seamReturnDrag)
        XCTAssertEqual(f3.windowID, 77)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.SeamReturnDragDTO.self, from: f3.payload), returnDrag)
    }

    // MARK: - 6. 零虚拟屏物理角落停泊、4 槽 RDMA 与独立键鼠虚拟光标映射

    func test_parked_off_edge_frame_keeps_single_point_on_screen_away_from_seam() throws {
        let screen = CGRect(x: 0, y: 0, width: 2304, height: 1296)
        let winSize = CGSize(width: 960, height: 640)

        // 右侧接缝 → 停到左下角外侧，留 1×20pt 竖直侧边在物理屏内（跨过 16pt 圆角保证 kCGWindowIsOnscreen=true 且肉眼不可见）
        let avoidRight = try XCTUnwrap(RemoteScreenBridgeGeometry.parkedFrame(windowSize: winSize, screens: [screen], avoiding: .right))
        XCTAssertEqual(avoidRight.size, winSize)
        XCTAssertEqual(avoidRight.maxX, screen.minX + 1, accuracy: 0.5)
        XCTAssertEqual(avoidRight.minY, screen.maxY - 20, accuracy: 0.5)
        XCTAssertEqual(avoidRight.intersection(screen).width, 1, accuracy: 0.5)
        XCTAssertEqual(avoidRight.intersection(screen).height, 20, accuracy: 0.5)

        // 左侧接缝 → 停到右下角外侧，留 1×20pt 竖直侧边在物理屏内
        let avoidLeft = try XCTUnwrap(RemoteScreenBridgeGeometry.parkedFrame(windowSize: winSize, screens: [screen], avoiding: .left))
        XCTAssertEqual(avoidLeft.minX, screen.maxX - 1, accuracy: 0.5)
        XCTAssertEqual(avoidLeft.minY, screen.maxY - 20, accuracy: 0.5)
        XCTAssertEqual(avoidLeft.intersection(screen).width, 1, accuracy: 0.5)
        XCTAssertEqual(avoidLeft.intersection(screen).height, 20, accuracy: 0.5)

        // 底部接缝 → 停到右上角外侧，避开底部接缝与顶部菜单栏
        let avoidBottom = try XCTUnwrap(RemoteScreenBridgeGeometry.parkedFrame(windowSize: winSize, screens: [screen], avoiding: .bottom))
        XCTAssertEqual(avoidBottom.minX, screen.maxX - 1, accuracy: 0.5)
        XCTAssertEqual(avoidBottom.minY, screen.minY + 36, accuracy: 0.5)
    }

    func test_virtual_cursor_role_mapping_and_four_slot_tracker() {
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXTextField", editable: false, orientation: nil), .iBeam)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXTextArea", editable: false, orientation: nil), .iBeam)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXStaticText", editable: true, orientation: nil), .iBeam)
        XCTAssertNil(RemoteVirtualWindowCursor.kind(forRole: "AXStaticText", editable: false, orientation: nil))
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXLink", editable: false, orientation: nil), .pointingHand)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXSplitter", editable: false, orientation: "AXVerticalOrientation"), .resizeLeftRight)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forRole: "AXSplitter", editable: false, orientation: "AXHorizontalOrientation"), .resizeUpDown)

        // 4 槽 RDMA 记账轮转 0..3，每槽累积前 3 帧的全部脏条带
        var tracker = RemoteRDMASlotTracker(slotCount: 4)
        let strip = 1024 * 1024
        let total = 4 * strip
        let s0 = tracker.nextSend(width: 1024, height: 1024, bytesPerRow: 4096, totalBytes: total, dirtyMask: 0b0001, stripBytes: strip)
        let s1 = tracker.nextSend(width: 1024, height: 1024, bytesPerRow: 4096, totalBytes: total, dirtyMask: 0b0010, stripBytes: strip)
        let s2 = tracker.nextSend(width: 1024, height: 1024, bytesPerRow: 4096, totalBytes: total, dirtyMask: 0b0100, stripBytes: strip)
        let s3 = tracker.nextSend(width: 1024, height: 1024, bytesPerRow: 4096, totalBytes: total, dirtyMask: 0b1000, stripBytes: strip)
        let s0Again = tracker.nextSend(width: 1024, height: 1024, bytesPerRow: 4096, totalBytes: total, dirtyMask: 0b0001, stripBytes: strip)
        XCTAssertEqual([s0.slot, s1.slot, s2.slot, s3.slot, s0Again.slot], [0, 1, 2, 3, 0])
        XCTAssertEqual(s0.mask, 0b1111)
        XCTAssertEqual(s0Again.mask, 0b1111)
    }

    func test_bridge_prefers_synced_coordinator_connection_over_quiet_probe() async throws {
        RemoteScreenBridgeStore.shared.remove(for: RemoteLocalDevice.id().uuidString)
        defer { RemoteScreenBridgeStore.shared.remove(for: RemoteLocalDevice.id().uuidString) }
        let desktop = FakeDesktopMac()
        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "测试 Mac Studio", localID: UUID(), advertises: false,
            desktopEnvironment: desktop.environment()
        )
        server.screenBridgeSystem = FakeBridgeSystem().system()
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        let port = try XCTUnwrap(server.port)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(
            id: RemoteLocalDevice.id(), name: "测试 MacBook",
            publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
            pairedAt: Date()
        ))

        // 连接 1：设备组快通道样式（静默、不发 94 号 screenBridgeSync）
        let quietClient = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            identity: clientIdentity
        )
        quietClient.participatesInRDMA = false
        defer { quietClient.disconnect() }
        var quietReceivedDrag = false
        quietClient.onScreenBridgeDrag = { _ in quietReceivedDrag = true }
        await quietClient.connect(quietly: true)
        XCTAssertEqual(quietClient.state, .connected)

        // 连接 2：跨屏协调器连接（发送 94 号 screenBridgeSync）
        let bridgeClient = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            identity: clientIdentity
        )
        bridgeClient.participatesInRDMA = false
        defer { bridgeClient.disconnect() }
        var bridgeReceivedDrag: RemoteScreenBridgeDragEvent?
        var bridgeGotReply = false
        bridgeClient.onScreenBridgeSync = { _ in bridgeGotReply = true }
        bridgeClient.onScreenBridgeDrag = { bridgeReceivedDrag = $0 }
        await bridgeClient.connect(quietly: true)
        XCTAssertEqual(bridgeClient.state, .connected)

        bridgeClient.sendScreenBridgeSync(RemoteScreenBridgeSync(
            enabled: true, peerEdge: .right, alignmentOffset: 0,
            seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: CGRect(x: 0, y: 32, width: 1512, height: 950),
            updatedAtMillis: 9_100_000, isGeometryReply: false
        ))
        let synced = await waitUntil {
            server.screenBridge.configs[RemoteLocalDevice.id().uuidString]?.updatedAtMillis == 9_100_000
        }
        XCTAssertTrue(synced)

        // 收回事件必须路由给已完成 94 号同步的协调器连接，而不是快通道探针连接
        server.recallBridgedWindows(for: RemoteLocalDevice.id())
        let routed = await waitUntil { bridgeReceivedDrag != nil }
        XCTAssertTrue(routed)
        XCTAssertEqual(bridgeReceivedDrag?.phase, .recallAll)
        XCTAssertFalse(quietReceivedDrag)
    }

    func test_window_proxy_bundle_detection_and_listable_exclusion() {
        XCTAssertTrue(RemoteDesktopWindows.isWindowProxyBundle(bundleID: "com.uozi.uTerm.window-proxy"))
        XCTAssertTrue(RemoteDesktopWindows.isWindowProxyBundle(bundleID: "com.uozi.uTerm.window-proxy.8f12ab34"))
        XCTAssertTrue(RemoteDesktopWindows.isWindowProxyBundle(bundleID: nil, executableName: "uTermWindowProxy"))
        XCTAssertTrue(RemoteDesktopWindows.isWindowProxyBundle(
            bundleID: nil,
            bundlePath: "/Users/test/Library/Caches/com.uozi.uTerm/ProxyShims/Claude.app"
        ))
        XCTAssertFalse(RemoteDesktopWindows.isWindowProxyBundle(bundleID: "com.anthropic.claudefordesktop"))

        let proxyEntry = RemoteDesktopWindows.Entry(
            id: 101, pid: 7001, app: "Claude", title: "Claude",
            bounds: CGRect(x: 100, y: 100, width: 900, height: 640), layer: 0, alpha: 1
        )
        let nativeEntry = RemoteDesktopWindows.Entry(
            id: 102, pid: 7002, app: "Claude", title: "Claude",
            bounds: CGRect(x: 200, y: 120, width: 900, height: 640), layer: 0, alpha: 1
        )
        let listed = RemoteDesktopWindows.listable(
            [proxyEntry, nativeEntry],
            screens: [CGRect(x: 0, y: 0, width: 2560, height: 1440)],
            isRegularApp: { _ in true },
            bundleIDForPID: { pid in
                pid == 7001 ? "com.uozi.uTerm.window-proxy.8f12ab34" : "com.anthropic.claudefordesktop"
            }
        )
        XCTAssertEqual(listed.map(\.id), [102])
        XCTAssertEqual(listed.first?.bundleID, "com.anthropic.claudefordesktop")
    }

    func test_virtual_seam_cursor_full_peer_reach_linear_retreat_and_hotzone_escape() throws {
        let local = CGRect(x: 0, y: 0, width: 2304, height: 1296)
        let peerSize = CGSize(width: 2304, height: 1296)

        // 右侧接缝：贴边继续右推进入对端屏、能跨越超过 1200pt、回拉 150pt 再前进 200pt 保持 1:1 线性、彻底拉回时给出 6pt 内退回落点
        var rightState = RemoteScreenBridgeGeometry.VirtualSeamCursorState()
        let noEntry = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2250, y: 300), deltaCG: CGPoint(x: 20, y: 0),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertFalse(rightState.isOnPeer)
        XCTAssertEqual(noEntry.edgePush, 0)

        let enterRight = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2303.5, y: 300), deltaCG: CGPoint(x: 30, y: 0),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertTrue(rightState.isOnPeer)
        XCTAssertEqual(enterRight.edgePush, 30, accuracy: 0.5)
        XCTAssertNil(enterRight.reenteredLocalAt)

        // 继续跨越 1400 pt 到对端屏中部（不再受 0.85 * windowWidth 截断）
        let deepRight = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2303.5, y: 300), deltaCG: CGPoint(x: 1400, y: 40),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertEqual(deepRight.edgePush, 1430, accuracy: 0.5)
        XCTAssertEqual(rightState.localVirtualCG.y, 340, accuracy: 0.5)

        // 本机光标即使已回缩离开边框（mouseCG.x = 2150），只要虚拟指针仍在对端屏，回拉 -150 再推进 +200 仍保持 1:1 精确累加
        let retreatRight = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2150, y: 340), deltaCG: CGPoint(x: -150, y: 0),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertTrue(rightState.isOnPeer)
        XCTAssertEqual(retreatRight.edgePush, 1280, accuracy: 0.5)

        let advanceAgain = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2200, y: 340), deltaCG: CGPoint(x: 200, y: 0),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertEqual(advanceAgain.edgePush, 1480, accuracy: 0.5)

        // 彻底拉回本机屏：退出 isOnPeer 并返回 6pt 屏内安全落点
        let backHome = RemoteScreenBridgeGeometry.stepVirtualCursor(
            state: &rightState, mouseCG: CGPoint(x: 2200, y: 340), deltaCG: CGPoint(x: -1500, y: 0),
            localScreen: local, peerSize: peerSize, edge: .right, alignmentOffset: 0
        )
        XCTAssertFalse(rightState.isOnPeer)
        XCTAssertEqual(backHome.edgePush, 0)
        XCTAssertEqual(backHome.reenteredLocalAt?.x ?? 0, local.maxX - 6, accuracy: 0.5)

        // 左侧、上方、下方接缝同样正常工作
        for (edge, pin, delta) in [
            (RemoteScreenEdge.left, CGPoint(x: 0.5, y: 400), CGPoint(x: -600, y: 15)),
            (RemoteScreenEdge.top, CGPoint(x: 800, y: 1), CGPoint(x: 10, y: -500)),
            (RemoteScreenEdge.bottom, CGPoint(x: 800, y: 1295), CGPoint(x: -10, y: 500)),
        ] {
            var st = RemoteScreenBridgeGeometry.VirtualSeamCursorState()
            let res = RemoteScreenBridgeGeometry.stepVirtualCursor(
                state: &st, mouseCG: pin, deltaCG: delta,
                localScreen: local, peerSize: peerSize, edge: edge, alignmentOffset: 0
            )
            XCTAssertTrue(st.isOnPeer, "edge=\(edge)")
            XCTAssertGreaterThanOrEqual(res.edgePush, 500, "edge=\(edge)")
        }

        // 通用控制 1pt 热区脱困点：贴边返回 8pt 屏内点，屏内返回 nil
        let escRight = try XCTUnwrap(RemoteScreenBridgeGeometry.hotZoneEscapePoint(
            mouseCG: CGPoint(x: 2303.9, y: 240), localScreen: local, edge: .right))
        XCTAssertEqual(escRight.x, 2296, accuracy: 0.5)
        let escLeft = try XCTUnwrap(RemoteScreenBridgeGeometry.hotZoneEscapePoint(
            mouseCG: CGPoint(x: 0.0, y: 240), localScreen: local, edge: .left))
        XCTAssertEqual(escLeft.x, 8, accuracy: 0.5)
        XCTAssertNil(RemoteScreenBridgeGeometry.hotZoneEscapePoint(
            mouseCG: CGPoint(x: 1200, y: 240), localScreen: local, edge: .left))

        // 95 号协议 cursorOnPeer 字段编解码往返
        let dragEvt = RemoteScreenBridgeDragEvent(
            windowID: 88, phase: .peek,
            projectedFrame: CGRect(x: 120, y: 80, width: 900, height: 640),
            sequence: 7, cursorOnPeer: CGPoint(x: 420, y: 104)
        )
        let decoded = try JSONDecoder().decode(RemoteScreenBridgeDragEvent.self, from: try JSONEncoder().encode(dragEvt))
        XCTAssertEqual(decoded, dragEvt)
    }

    func test_traffic_light_placement_expands_and_clamps_to_cover_sharing_capsule() {
        let buttons = [
            CGRect(x: 10, y: 8, width: 14, height: 14),
            CGRect(x: 30, y: 8, width: 14, height: 14),
            CGRect(x: 50, y: 8, width: 14, height: 14),
        ]
        let placement = WindowProxyCanvasLayout.trafficLightPlacement(
            pictureFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
            remoteWindowWidth: 1000,
            remoteButtons: buttons
        )
        XCTAssertGreaterThanOrEqual(placement.groupFrame.minX, 4)
        XCTAssertGreaterThanOrEqual(placement.groupFrame.minY, 4)
        XCTAssertGreaterThanOrEqual(placement.groupFrame.maxX, 64 + 8)
        XCTAssertGreaterThanOrEqual(placement.groupFrame.maxY, 22 + 6)
        XCTAssertEqual(placement.spots?.count, 3)
        // 三个按钮的相对坐标必须完整落在 groupFrame 内部
        for spot in placement.spots ?? [] {
            XCTAssertGreaterThanOrEqual(spot.minX, 0)
            XCTAssertGreaterThanOrEqual(spot.minY, 0)
            XCTAssertLessThanOrEqual(spot.maxX, placement.groupFrame.width)
            XCTAssertLessThanOrEqual(spot.maxY, placement.groupFrame.height)
        }
    }

    func test_uc_ready_park_point_and_clamped_away_from_seam_hot_zone() {
        let screen = CGRect(x: 0, y: 0, width: 2304, height: 1296)
        let sample = CGPoint(x: 1152, y: 648)

        let rightPark = RemoteScreenBridgeGeometry.ucReadyParkPoint(near: sample, localScreen: screen, edge: .right)
        XCTAssertEqual(rightPark.x, 2304 - 2.5, accuracy: 0.01)
        XCTAssertEqual(rightPark.y, 648, accuracy: 0.01)
        // 必须严格落在 1 pt 通用控制热区外侧且 <= 3 pt，保证触发 Hot Zone: Leaving 且下次向外移动立刻进入热区
        XCTAssertGreaterThan(screen.maxX - rightPark.x, 1.0)
        XCTAssertLessThanOrEqual(screen.maxX - rightPark.x, 3.0)

        let leftPark = RemoteScreenBridgeGeometry.ucReadyParkPoint(near: sample, localScreen: screen, edge: .left)
        XCTAssertEqual(leftPark.x, 2.5, accuracy: 0.01)
        XCTAssertGreaterThan(leftPark.x - screen.minX, 1.0)
        XCTAssertLessThanOrEqual(leftPark.x - screen.minX, 3.0)

        let topPark = RemoteScreenBridgeGeometry.ucReadyParkPoint(near: sample, localScreen: screen, edge: .top)
        XCTAssertEqual(topPark.y, 2.5, accuracy: 0.01)
        XCTAssertGreaterThan(topPark.y - screen.minY, 1.0)

        let bottomPark = RemoteScreenBridgeGeometry.ucReadyParkPoint(near: sample, localScreen: screen, edge: .bottom)
        XCTAssertEqual(bottomPark.y, 1296 - 2.5, accuracy: 0.01)
        XCTAssertGreaterThan(screen.maxY - bottomPark.y, 1.0)

        // clampedAwayFromSeamHotZone 在四条接缝边上均至少留出 6 pt 安全距离，避免 UC 刚到达时触边反弹
        let leftClamped = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(CGPoint(x: 0.2, y: 500), in: screen, seamEdge: .left)
        XCTAssertGreaterThanOrEqual(leftClamped.x - screen.minX, 6.0)
        let rightClamped = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(CGPoint(x: 2303.9, y: 500), in: screen, seamEdge: .right)
        XCTAssertGreaterThanOrEqual(screen.maxX - rightClamped.x, 6.0)
        let topClamped = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(CGPoint(x: 500, y: 0.1), in: screen, seamEdge: .top)
        XCTAssertGreaterThanOrEqual(topClamped.y - screen.minY, 6.0)
        let bottomClamped = RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(CGPoint(x: 500, y: 1295.9), in: screen, seamEdge: .bottom)
        XCTAssertGreaterThanOrEqual(screen.maxY - bottomClamped.y, 6.0)
    }

    func test_pointer_relay_drag_events_round_trip_and_old_payloads_still_decode() throws {
        let events = [
            RemoteScreenBridgeDragEvent(windowID: 0, phase: .pointerRelayStart, projectedFrame: .zero, sequence: 11,
                                        cursorOnPeer: CGPoint(x: 620, y: 340), relaySession: 7),
            RemoteScreenBridgeDragEvent(windowID: 0, phase: .pointerRelayStop, projectedFrame: .zero, sequence: 14,
                                        relaySession: 7, relayRefusal: RemoteScreenBridgeRelayRefusal.notAllowed.rawValue),
        ]
        for event in events {
            XCTAssertEqual(try JSONDecoder().decode(RemoteScreenBridgeDragEvent.self, from: try JSONEncoder().encode(event)), event)
        }
        // 没有后加字段的消息照样解得开。
        let legacyData = Data(#"{"windowID":42,"phase":"peek","projectedFrame":[[10,20],[300,200]],"sequence":5}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RemoteScreenBridgeDragEvent.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.windowID, 42)
        XCTAssertEqual(decodedLegacy.phase, .peek)
        XCTAssertNil(decodedLegacy.relaySession)
    }

    func test_force_activate_options_includes_ignoring_other_apps_bit() {
        let opts = RemoteDesktopWindows.forceActivateOptions
        XCTAssertTrue(opts.contains(.activateAllWindows))
        XCTAssertTrue(opts.contains(NSApplication.ActivationOptions(rawValue: 1 << 1)))
    }

    func test_virtual_cursor_chain_mapping_and_all_nine_cursor_images() {
        typealias Node = RemoteVirtualWindowCursor.AXNodeSnapshot

        // 1. 链接包裹静态文字（即使外层容器带 cursor-default）→ pointingHand
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXLink"),
            Node(role: "AXGroup", domClasses: ["cursor-default"]),
            Node(role: "AXWebArea", hasURL: true),
            Node(role: "AXWindow"),
        ]), .pointingHand)

        // AXTextLink subrole 与带 AXURL 的非容器元素 → pointingHand；AXWebArea 自身带 URL 但背景空白不误判成小手
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXGroup", subrole: "AXTextLink"),
            Node(role: "AXWebArea", hasURL: true),
        ]), .pointingHand)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXGroup", hasURL: true),
            Node(role: "AXWebArea", hasURL: true),
        ]), .pointingHand)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXGroup"),
            Node(role: "AXWebArea", hasURL: true),
        ]), .arrow)

        // 2. 按钮包裹静态文字 → 箭头（不误判为网页正文 I-beam）；若按钮显式声明 cursor-pointer → 小手
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXButton"),
            Node(role: "AXWebArea"),
        ]), .arrow)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXButton", domClasses: ["cursor-pointer"]),
            Node(role: "AXWebArea"),
        ]), .pointingHand)

        // 3. 网页 / Electron（Claude 等）可选中正文静态文字 → iBeam；原生 AppKit 对话框静态标签 → arrow
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXGroup"),
            Node(role: "AXWebArea"),
            Node(role: "AXWindow"),
        ]), .iBeam)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXGroup"),
            Node(role: "AXWindow"),
        ]), .arrow)

        // 4. ProseMirror / Monaco / xterm 编辑器内部 → iBeam；编辑器里的按钮优先就近收敛为 arrow
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXGroup"),
            Node(role: "AXGroup", domClasses: ["ProseMirror"]),
            Node(role: "AXWebArea"),
        ]), .iBeam)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXGroup", domClasses: ["view-lines"]),
            Node(role: "AXGroup", domClasses: ["monaco-editor"]),
            Node(role: "AXWebArea"),
        ]), .iBeam)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXStaticText"),
            Node(role: "AXButton"),
            Node(role: "AXGroup", domClasses: ["ProseMirror"]),
            Node(role: "AXWebArea"),
        ]), .arrow)

        // 5. Tailwind cursor-* 与 monaco-sash 类名映射
        let domCases: [([String], RemoteVirtualCursorKind)] = [
            (["cursor-not-allowed"], .operationNotAllowed),
            (["cursor-grabbing"], .closedHand),
            (["cursor-grab"], .openHand),
            (["cursor-col-resize"], .resizeLeftRight),
            (["cursor-ew-resize"], .resizeLeftRight),
            (["cursor-row-resize"], .resizeUpDown),
            (["cursor-ns-resize"], .resizeUpDown),
            (["cursor-crosshair"], .crosshair),
            (["cursor-pointer"], .pointingHand),
            (["cursor-text"], .iBeam),
            (["cursor-default"], .arrow),
            (["monaco-sash", "vertical"], .resizeLeftRight),
            (["monaco-sash", "horizontal"], .resizeUpDown),
        ]
        for (classes, expected) in domCases {
            XCTAssertEqual(
                RemoteVirtualWindowCursor.kind(forChain: [Node(role: "AXGroup", domClasses: classes)]),
                expected,
                "classes=\(classes)"
            )
        }

        // 6. 水平与垂直 AXSplitter
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXSplitter", orientation: "AXHorizontalOrientation"),
            Node(role: "AXSplitGroup"),
        ]), .resizeUpDown)
        XCTAssertEqual(RemoteVirtualWindowCursor.kind(forChain: [
            Node(role: "AXSplitter", orientation: "AXVerticalOrientation"),
            Node(role: "AXSplitGroup"),
        ]), .resizeLeftRight)

        // 7. 全部 9 种虚拟光标均可成功编码为非空 PNG 位图
        XCTAssertEqual(RemoteVirtualCursorKind.allCases.count, 9)
        for kind in RemoteVirtualCursorKind.allCases {
            let img = RemoteVirtualWindowCursor.image(for: kind)
            XCTAssertNotNil(img, "kind=\(kind)")
            XCTAssertFalse(img?.png.isEmpty ?? true, "kind=\(kind)")
            XCTAssertGreaterThan(img?.width ?? 0, 0, "kind=\(kind)")
            XCTAssertGreaterThan(img?.height ?? 0, 0, "kind=\(kind)")
        }
    }

    func test_proxy_text_input_wire_and_cursor_state_round_trips() throws {
        // 1. WindowProxyWire.InputEvent.text 编解码与 RemoteDesktopInput.text 映射
        let sampleText = "你好，世界 🚀"
        let inputEvent = WindowProxyWire.InputEvent.text(sampleText)
        XCTAssertFalse(inputEvent.isRelease)
        let encodedInput = try JSONEncoder().encode(inputEvent)
        let decodedInput = try JSONDecoder().decode(WindowProxyWire.InputEvent.self, from: encodedInput)
        XCTAssertEqual(decodedInput, inputEvent)
        XCTAssertEqual(RemoteWindowProxyHub.toDesktopInput(decodedInput), .text(sampleText))

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        XCTAssertTrue(WindowProxyWire.writeFrame(fd: fds[0], kind: .input, windowID: 99, payload: encodedInput))
        let frame = try XCTUnwrap(WindowProxyWire.readFrame(fd: fds[1]))
        XCTAssertEqual(frame.kind, .input)
        XCTAssertEqual(frame.windowID, 99)
        XCTAssertEqual(try JSONDecoder().decode(WindowProxyWire.InputEvent.self, from: frame.payload), inputEvent)

        // 2. App 与远控进程之间的指针状态
        let states: [RemoteScreenBridgeCursorStateUpdate] = [
            .init(action: .endRemoteDriven, peerID: UUID()),
            .init(action: .inboundPeekCursor, point: CGPoint(x: 120, y: 80)),
            .init(action: .localHandoffLanded, peerID: UUID(), point: CGPoint(x: 400, y: 200)),
        ]
        for st in states {
            let decoded = try JSONDecoder().decode(RemoteScreenBridgeCursorStateUpdate.self, from: try JSONEncoder().encode(st))
            XCTAssertEqual(decoded, st)
        }
    }

    func test_non_local_network_strips_screen_bridge_features_and_keeps_desktop_share() {
        let stripped = RemoteFeature.strippingNonLocalScreenBridgeFeatures(RemoteConstants.localFeatures)
        XCTAssertFalse(stripped.contains(RemoteFeature.screenBridge))
        XCTAssertFalse(stripped.contains(RemoteFeature.clipboardSync))
        XCTAssertFalse(stripped.contains(RemoteFeature.screenBridgeFiles))
        XCTAssertFalse(stripped.contains(RemoteFeature.screenBridgeGestures))
        // 公网/异地正常打开远程桌面窗口时的剪贴板与文件传输仍保留 `desktopShare`
        XCTAssertTrue(stripped.contains(RemoteFeature.desktopShare))
        XCTAssertTrue(stripped.contains(RemoteFeature.desktop))

        let custom = RemoteFeature.customAddressFeatures(RemoteConstants.localFeatures)
        XCTAssertTrue(custom.contains(RemoteFeature.customAddress))
        XCTAssertFalse(custom.contains(RemoteFeature.lanMediaDatagrams))
        XCTAssertFalse(custom.contains(RemoteFeature.screenBridge))
        XCTAssertFalse(custom.contains(RemoteFeature.clipboardSync))
        XCTAssertFalse(custom.contains(RemoteFeature.screenBridgeFiles))
        XCTAssertFalse(custom.contains(RemoteFeature.screenBridgeGestures))
        XCTAssertTrue(custom.contains(RemoteFeature.desktopShare))
    }

    func test_custom_address_handshake_disables_screen_bridge_while_lan_enables_it() async throws {
        let desktop = FakeDesktopMac()
        let hostID = UUID()
        let server = RemoteHostServer(
            registry: TerminalSessionRegistry(),
            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
            localName: "测试 Mac Studio", localID: hostID, advertises: false,
            desktopEnvironment: desktop.environment()
        )
        server.screenBridgeSystem = FakeBridgeSystem().system()
        server.start()
        defer { server.stop() }
        let lanReady = await waitUntil { server.port != nil }
        XCTAssertTrue(lanReady)
        let lanPort = try XCTUnwrap(server.port)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let peerID = UUID()
        let peerPub = try clientIdentity.localIdentity().publicKey.rawRepresentation
        try server.trust(RemotePeer(id: peerID, name: "测试 MacBook", publicKey: peerPub, pairedAt: Date()))
        let hostPeer = RemotePeer(
            id: hostID, name: "测试 Mac Studio",
            publicKey: try server.identity.localIdentity().publicKey.rawRepresentation,
            pairedAt: Date()
        )
        try clientIdentity.trust(hostPeer)

        server.stopCustomListener()
        server.refreshCustomListener(choosePort: true)
        let customReady = await waitUntil { server.customStatus == .listening && server.customPort != 0 }
        XCTAssertTrue(customReady)
        let customEndpoint = try XCTUnwrap(RemoteMacDirectory.customEndpoint("127.0.0.1:\(server.customPort)"))

        // 1. 自定义直连（非局域网直连）：两端均不协商跨屏，supportsScreenBridge / peerSupportsScreenBridge 均为 false
        let customClient = RemoteMacClient(
            macName: "测试 Mac Studio", endpoint: customEndpoint,
            identity: clientIdentity, expectedPeer: hostPeer
        )
        customClient.localDeviceOverride = (peerID, "测试 MacBook")
        customClient.participatesInRDMA = false
        customClient.updateRoutes(endpoint: nil, customEndpoint: customEndpoint, internetDialer: nil)
        defer { customClient.disconnect() }
        await customClient.connect(quietly: true)
        XCTAssertEqual(customClient.state, .connected)
        XCTAssertEqual(customClient.path, .customAddress)
        XCTAssertFalse(customClient.supportsScreenBridge)
        XCTAssertFalse(customClient.macFeatures.contains(RemoteFeature.screenBridge))
        XCTAssertFalse(customClient.macFeatures.contains(RemoteFeature.clipboardSync))
        XCTAssertTrue(customClient.macFeatures.contains(RemoteFeature.desktop))
        let customHostConn = server.connections.values.first { $0.origin.path == .customAddress && $0.peerID == peerID }
        XCTAssertEqual(customHostConn?.peerSupportsScreenBridge, false)

        // 2. 局域网 / 雷电直连：跨屏正常协商并启用
        let lanClient = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: lanPort)!),
            identity: clientIdentity, expectedPeer: hostPeer
        )
        lanClient.localDeviceOverride = (peerID, "测试 MacBook")
        lanClient.participatesInRDMA = false
        defer { lanClient.disconnect() }
        await lanClient.connect(quietly: true)
        XCTAssertEqual(lanClient.state, .connected)
        XCTAssertEqual(lanClient.path, .localNetwork)
        XCTAssertTrue(lanClient.supportsScreenBridge)
        XCTAssertTrue(lanClient.macFeatures.contains(RemoteFeature.screenBridge))
        let lanHostConn = server.connections.values.first { $0.origin.path == .localNetwork && $0.peerID == peerID }
        XCTAssertEqual(lanHostConn?.peerSupportsScreenBridge, true)
    }

    func test_channel_table_buffers_early_rdma_raw_frame_until_bind() throws {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(pixelBuffer)

        let table = RemoteChannelTable()
        let sessionID = UUID()
        let received = OSAllocatedUnfairLock<[UInt32]>(initialState: [])
        table.expect(sessionID: sessionID, sink: RemoteChannelSink(
            onOutput: { _ in },
            onClosed: { _, _ in },
            onRawFrame: { _, meta in
                received.withLock { $0.append(meta.sequence) }
            }
        ))

        let meta = RemoteRDMAFrameMetadata(
            channel: 7, slot: 0, sequence: 1, width: 64, height: 64,
            bytesPerRow: 256, pixelFormat: kCVPixelFormatType_32BGRA,
            totalBytes: 16384, transferredBytes: 4096, captureNanos: 1, rxMicros: 120
        )
        // RDMA QP1 帧先于 TCP `.desktopStarted` 到达
        table.deliverOrBufferRawFrame(channel: 7, image: frame, metadata: meta)
        XCTAssertEqual(received.withLock { $0 }, [], "未绑定前先缓存，不丢弃")

        // TCP `.desktopStarted` 到达后立即回放缓存首帧
        table.bind(sessionID: sessionID, channel: 7)
        XCTAssertEqual(received.withLock { $0 }, [1], "绑定通道后应立即投递早到的 RDMA 首帧")

        // 后续帧直接走已绑定 sink
        var meta2 = meta
        meta2.sequence = 2
        table.deliverOrBufferRawFrame(channel: 7, image: frame, metadata: meta2)
        XCTAssertEqual(received.withLock { $0 }, [1, 2])
    }

    func test_rdma_receiver_delivers_first_frame_even_when_paused() throws {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(pixelBuffer)

        let receiver = RemoteDesktopReceiver(outputPixelFormat: kCVPixelFormatType_32BGRA)
        receiver.reset(generation: 1)
        let delivered = OSAllocatedUnfairLock<Int>(initialState: 0)
        let firstFired = OSAllocatedUnfairLock<Int>(initialState: 0)
        receiver.setHandlers(onImage: { _, _ in delivered.withLock { $0 += 1 } }, onCursor: nil)
        receiver.expectFirstImage { firstFired.withLock { $0 += 1 } }
        // 模拟预热隐藏窗在首帧前收到 AppKit occlusion -> paused = true
        receiver.setPaused(true)

        let meta = RemoteRDMAFrameMetadata(
            channel: 3, slot: 0, sequence: 1, width: 64, height: 64,
            bytesPerRow: 256, pixelFormat: kCVPixelFormatType_32BGRA,
            totalBytes: 16384, transferredBytes: 4096, captureNanos: 1, rxMicros: 100
        )
        receiver.receiveRawRDMA(frame, metadata: meta, generation: 1)
        XCTAssertEqual(delivered.withLock { $0 }, 1, "首帧即使在 paused=true 时也必须送达画布，避免黑屏等待")
        XCTAssertEqual(firstFired.withLock { $0 }, 1, "必须触发 onFirstImage 清除加载占位")

        // 首帧已经送达后，暂停状态下的后续帧按常规跳过
        var meta2 = meta
        meta2.sequence = 2
        receiver.receiveRawRDMA(frame, metadata: meta2, generation: 1)
        XCTAssertEqual(delivered.withLock { $0 }, 1, "首帧送达后 paused=true 应继续跳过后续帧以省电")
    }

    private func waitUntil(_ timeout: TimeInterval = 4, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}

/// 模拟本机已存在一条全双工 3-QP 会话的 RDMA 假桥，用于验证发送端与接收端走 `reuseSessionID` 零额外建 QP 路径。
private final class DuplexStubBridge: LocalRDMABridgeClient, @unchecked Sendable {
    private let lock = NSLock()
    private let existingPrimaryID: UUID
    private let endpoint: LocalRDMASessionEndpoint
    private var _prepareCount = 0
    private var _connectCount = 0
    private var _attachCount = 0
    private var _lastReuseSessionID: UUID?

    init(existingPrimaryID: UUID, endpoint: LocalRDMASessionEndpoint) {
        self.existingPrimaryID = existingPrimaryID
        self.endpoint = endpoint
    }

    var prepareCount: Int { lock.withLock { _prepareCount } }
    var connectCount: Int { lock.withLock { _connectCount } }
    var attachCount: Int { lock.withLock { _attachCount } }
    var lastReuseSessionID: UUID? { lock.withLock { _lastReuseSessionID } }

    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        LocalRDMADiagnostics(supported: true, enabled: true,
                             ports: [LocalRDMAPortInfo(deviceName: "rdma_en2", isActive: true, linkGbps: 80)])
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        lock.withLock { _prepareCount += 1 }
        return endpoint
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint, probeTimeoutMillis: Int) async throws {
        lock.withLock { _connectCount += 1 }
    }

    func rdmaAttachDuplexSession(aliasID: UUID, peerDeviceID: String, reuseSessionID: UUID?) async -> LocalRDMADuplexAttachment? {
        lock.withLock {
            _attachCount += 1
            _lastReuseSessionID = reuseSessionID
        }
        if let reuseSessionID, reuseSessionID != existingPrimaryID { return nil }
        return LocalRDMADuplexAttachment(primarySessionID: existingPrimaryID, localEndpoint: endpoint)
    }

    func rdmaBindPeerDevice(id: UUID, peerDeviceID: String) async -> Bool { true }

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        LocalRDMASendResult(rxMicros: 50, transferredBytes: header.totalBytes)
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        try? await Task.sleep(for: .milliseconds(max(50, min(timeoutMillis, 150))))
        return nil
    }

    func rdmaWakeSession(id: UUID) {}

    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        try? await Task.sleep(for: .milliseconds(max(50, min(timeoutMillis, 150))))
        return nil
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        try? await Task.sleep(for: .milliseconds(50))
        return 12
    }

    func rdmaCloseSession(id: UUID) async {}
}
