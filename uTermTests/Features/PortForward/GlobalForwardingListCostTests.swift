import AppKit
import SwiftData
import XCTest
@testable import uTerm

/// 全局转发窗口的成本：汇总只扫一遍规则，列表只建看得见的行。
@MainActor
final class GlobalForwardingListCostTests: XCTestCase {
    private func seed(hosts: Int, rulesPerHost: Int) throws -> (container: ModelContainer, coordinator: ForwardingCoordinator, profiles: [ServerProfile], rules: [ForwardingRule], traffic: [UUID: TunnelBytes]) {
        try ForwardingProbeFixture.seed(hosts: hosts, rulesPerHost: rulesPerHost)
    }

    func testViewCountDoesNotGrowWithHosts() throws {
        func views(_ hosts: Int) throws -> Int {
            let seed = try seed(hosts: hosts, rulesPerHost: 20)
            // 上一次挂的页面要到用例结束才拆，它读的库得一直在。
            addTeardownBlock { @MainActor in withExtendedLifetime(seed.container) {} }
            let page = GlobalForwardingPage(context: seed.container.mainContext, coordinator: seed.coordinator, relay: HostKeyChallengeRelay(), model: GlobalForwardingModel())
            _ = WelcomeFixture.mount(page, size: NSSize(width: 900, height: 700), self)
            return WelcomeServerListCostTests.viewCount(in: page)
        }
        let small = try views(3), large = try views(50)
        print("[global-forward] views 3 hosts=\(small) 50 hosts=\(large)")
        XCTAssertLessThanOrEqual(Double(large), Double(small) * 1.3 + 30)
    }

    /// 派生数据的纯逻辑账：`groups` + `summary` + `launchItems` + 组头的「在线 / 活跃数」。
    /// 每秒一次的 `pollTraffic` 会把它们**全部**重算一遍，所以这一条直接决定静止时的开销。
    ///
    /// 两臂同轮交替，判据是**结构性的**：改前 `isHostOnline` 对每个分组线性扫全部规则、
    /// 组头再 filter 一遍算活跃数，总成本 O(主机 × 规则)；改后一遍聚合，O(规则)。
    /// 所以「1000 条档 / 50 条档」的比值（规则数正好 20×）改前会远超 20，改后应贴着 20。
    func testDerivedDataCostDoesNotGrowQuadratically() throws {
        /// 改前的形状：`groups` 算三遍（body 里 `groups.count`、`listBody`、`launchItems` 各一次）、
        /// 每组一次 `isHostOnline` 全表扫、每组一次 activeN filter、`summary` 再扫一遍。
        func legacyCost(_ profiles: [ServerProfile], _ rules: [ForwardingRule],
                        _ coordinator: ForwardingCoordinator) -> Double {
            func groups() -> [GFGroup<ServerProfile, ForwardingRule>] {
                gfGroupByHost(hosts: profiles, rules: rules,
                              hostID: { $0.id }, ruleServerID: { $0.serverID })
            }
            func isHostOnline(_ hostID: UUID) -> Bool {
                for r in rules where r.serverID == hostID {
                    switch coordinator.status(r.id) {
                    case .active, .starting: return true
                    default: continue
                    }
                }
                return false
            }
            let rounds = 10
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<rounds {
                let hostCount = groups().count                       // 标题栏
                let summary = gfSummary(statuses: rules.map { coordinator.status($0.id) },
                                        launchFlags: rules.map(\.launchAtAppStart))
                let items = groups().flatMap { group in              // launchItems
                    group.rules.filter(\.launchAtAppStart).map {
                        GlobalForwardingModel.LaunchItem(rule: $0.snapshot, server: group.host)
                    }
                }
                var online = 0, activeSum = 0
                for group in groups() {                              // listBody + 每组组头
                    if isHostOnline(group.host.id) { online += 1 }
                    activeSum += group.rules.filter { coordinator.status($0.id) == .active }.count
                }
                XCTAssertEqual(hostCount, profiles.count)
                XCTAssertEqual(summary.ruleTotal, rules.count)
                XCTAssertGreaterThanOrEqual(items.count, 0)
                XCTAssertGreaterThanOrEqual(online + activeSum, 0)
            }
            return (CFAbsoluteTimeGetCurrent() - start) * 1000 / Double(rounds)
        }

        func currentCost(_ profiles: [ServerProfile], _ rules: [ForwardingRule],
                         _ coordinator: ForwardingCoordinator) -> Double {
            let rounds = 10
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<rounds {
                let d = GlobalForwardingDerived(profiles: profiles, rules: rules,
                                                coordinator: coordinator)
                XCTAssertEqual(d.summary.ruleTotal, rules.count)
                XCTAssertEqual(d.sections.count, profiles.count)
                var online = 0, activeSum = 0
                for group in d.sections {
                    if d.isOnline(group.host.id) { online += 1 }
                    activeSum += d.activeCount(group.host.id)
                }
                XCTAssertGreaterThanOrEqual(online + activeSum, 0)
            }
            return (CFAbsoluteTimeGetCurrent() - start) * 1000 / Double(rounds)
        }

        let small = try ForwardingProbeFixture.seed(hosts: 10, rulesPerHost: 5)   // 50 条
        let big = try ForwardingProbeFixture.seed(hosts: 50, rulesPerHost: 20)    // 1000 条
        // 预热两臂两档，再交替量（轮内顺序反转一次）。
        for _ in 0..<2 {
            _ = legacyCost(small.profiles, small.rules, small.coordinator)
            _ = currentCost(big.profiles, big.rules, big.coordinator)
        }
        let legacySmall = legacyCost(small.profiles, small.rules, small.coordinator)
        let currentSmall = currentCost(small.profiles, small.rules, small.coordinator)
        let currentBig = currentCost(big.profiles, big.rules, big.coordinator)
        let legacyBig = legacyCost(big.profiles, big.rules, big.coordinator)

        let legacyRatio = legacyBig / max(legacySmall, 1e-9)
        let currentRatio = currentBig / max(currentSmall, 1e-9)
        print(String(format: """
            [gfwd-derived] legacy small=%.4fms big=%.4fms ratio=%.1f× | \
            current small=%.4fms big=%.4fms ratio=%.1f×（规则数正好 20×）
            """, legacySmall, legacyBig, legacyRatio,
            currentSmall, currentBig, currentRatio))

        // 结构判据：规则数 20 倍，线性实现的比值应贴着 20；O(主机 × 规则) 会飙到几百。
        XCTAssertLessThan(currentRatio, 45,
                          "派生数据一次求值应随规则数线性涨（20×），实测 "
                          + String(format: "%.1f", currentRatio)
                          + "× —— 说明还有 O(主机 × 规则) 的扫描"
                          + "（同轮改前臂 \(String(format: "%.1f", legacyRatio))×）")
        // 同轮相对比：极端档里改后必须明显便宜。
        XCTAssertLessThan(currentBig, legacyBig * 0.5,
                          "极端档（50 主机 × 20 规则）一次派生求值："
                          + String(format: "改前 %.4fms → 改后 %.4fms", legacyBig, currentBig))
    }
}
