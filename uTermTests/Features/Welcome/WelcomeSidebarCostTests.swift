import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 欢迎页左侧栏（`WelcomeSidebar`）的渲染成本探针。
///
/// 侧栏与主列表不是同一种形态，尺子也不一样：它**不是滚动屏**
/// （10 组时压根滚不动，硬套滚动探针会撞 playbook §二·3 的「压根没滚动」）。
/// 真正的账在**每次 body 重跑要付多少**，而 body 重跑得很勤 ——
/// **搜索框每一次击键**要重跑一次，**主机列表里按一次 ↑/↓** 也要重跑一次
/// （`selectedProfileID` 是 `WelcomeView` 的 `@State`，变了整棵
/// `WelcomeView.body` 连同侧栏一起重算）。
///
/// ## 这一处的主项不在「行挂几个控件」上
///
/// 与 uTable ⑨ 权限屏角色 rail 同一类（playbook §五·八·⑨：
/// **先看 body 里有没有循环，再数元件**）。侧栏 body 的第一行是
/// `ServerFilter.counts(for:query:)`，改前它「每个 section 各扫一遍 profiles」，
/// 其中分组那一段是 `for g in allGroups { profiles.filter { $0.group == g } }`
/// —— 2000 台 × 60 组 = **12 万次 `ServerProfile.group` 取值**，
/// 而 SwiftData 的属性读要走一遍持久化 / 观察机制。
///
/// ## 规模来源
///
/// 分组数 = 用户建的 `ServerGroup` 行数；主机数 = 保存的 `ServerProfile` 行数。
/// 真实档 100 台 / 10 组，极端档 2000 台 / 60 组（与
/// `WelcomeServerListCostTests` 取同两档，读数才可比）。中间再插一档
/// 2000 台 / 10 组，用来分开「主机数」与「分组数」各自的贡献。
@MainActor
final class WelcomeSidebarCostTests: XCTestCase {

    private static let size = NSSize(width: 224, height: 620)

    // MARK: - 尺 ①：`ServerFilter.counts` 单独称，改前 / 改后同轮对照

    /// **改前那一版 `ServerFilter.counts` 的逐字拷贝**（只改了函数名）。
    ///
    /// 抄自 `uTerm/Core/Models/ServerFilter.swift`（本 commit 的父提交）。
    /// 每个 section 各扫一遍 profiles，分组那一段是 O(主机数 × 分组数)。
    static func legacyCounts(for profiles: [ServerProfile], query: String) -> [NavSection: Int] {
        let queryHits: (ServerProfile) -> Bool = { p in
            query.isEmpty || legacyMatchesQuery(query, p)
        }
        var result: [NavSection: Int] = [:]
        result[.allHosts] = profiles.lazy.filter(queryHits).count
        result[.pinned]   = profiles.lazy.filter { $0.isPinned && queryHits($0) }.count
        result[.recent]   = profiles.lazy.filter { $0.lastConnectedAt != nil && queryHits($0) }.count
        let allGroups = Set(profiles.compactMap { name in
            let g = name.group ?? ""
            return g.isEmpty ? nil : g
        })
        for g in allGroups {
            result[.group(g)] = profiles.lazy.filter { ($0.group ?? "") == g && queryHits($0) }.count
        }
        result[.ungrouped] = profiles.lazy.filter { ($0.group ?? "").isEmpty && queryHits($0) }.count
        return result
    }

    /// `ServerFilter.matchesQuery` 是 `fileprivate` 的；改前臂照抄一份。
    private static func legacyMatchesQuery(_ q: String, _ p: ServerProfile) -> Bool {
        p.name.localizedCaseInsensitiveContains(q)
            || p.displayEndpoint.localizedCaseInsensitiveContains(q)
            || (p.group ?? "").localizedCaseInsensitiveContains(q)
    }

    private func timeCounts(_ body: ([ServerProfile], String) -> [NavSection: Int],
                            profiles: [ServerProfile], query: String, reps: Int) -> Double {
        _ = body(profiles, query)   // 预热：把 locale / ICU 首调初始化排除在外
        var samples: [Double] = []
        for _ in 0..<reps {
            let start = CFAbsoluteTimeGetCurrent()
            _ = body(profiles, query)
            samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        return ProbeMetrics.percentile(samples, 0.5)
    }

    /// 空 query（列表里按 ↑↓ 就是这一档）与非空 query（正在打字）分开量。
    /// 两臂 ABBA 交替，只信同轮相对差。
    func testCountsCostByScaleAndQuery() throws {
        var table: [(String, Double, Double)] = []
        for (hosts, groups) in [(100, 10), (2000, 10), (2000, 60)] {
            let profiles = WelcomeServerListCostTests.makeProfiles(count: hosts, groups: groups)
            let reps = hosts > 500 ? 20 : 200

            // ABBA：legacy → tuned → tuned → legacy
            let l1e = timeCounts(Self.legacyCounts, profiles: profiles, query: "", reps: reps)
            let t1e = timeCounts(ServerFilter.counts, profiles: profiles, query: "", reps: reps)
            let t2e = timeCounts(ServerFilter.counts, profiles: profiles, query: "", reps: reps)
            let l2e = timeCounts(Self.legacyCounts, profiles: profiles, query: "", reps: reps)

            let l1q = timeCounts(Self.legacyCounts, profiles: profiles, query: "web", reps: reps)
            let t1q = timeCounts(ServerFilter.counts, profiles: profiles, query: "web", reps: reps)
            let t2q = timeCounts(ServerFilter.counts, profiles: profiles, query: "web", reps: reps)
            let l2q = timeCounts(Self.legacyCounts, profiles: profiles, query: "web", reps: reps)

            let legacyEmpty = (l1e + l2e) / 2, tunedEmpty = (t1e + t2e) / 2
            let legacyTyping = (l1q + l2q) / 2, tunedTyping = (t1q + t2q) / 2
            print(String(format: """
                [sidebar-counts] hosts=%d groups=%d \
                empty legacy=%.3fms tuned=%.3fms | typing legacy=%.3fms tuned=%.3fms
                """, hosts, groups, legacyEmpty, tunedEmpty, legacyTyping, tunedTyping))
            table.append(("\(hosts)-\(groups)", legacyEmpty, tunedEmpty))

            // ② 等价性：两臂必须逐键相等（这是「改法没改语义」的硬闸门）。
            for query in ["", "web", "host-1", "group-3", "沒有這個"] {
                XCTAssertEqual(ServerFilter.counts(for: profiles, query: query),
                               Self.legacyCounts(for: profiles, query: query),
                               "counts 的语义必须与改前逐键相等（hosts=\(hosts) groups=\(groups) query=\(query)）")
            }
        }

        // ③ 结构判据（**这才是这一处的判据**）：改后 counts 的成本不随**分组数**涨。
        //    改前 2000/60 比 2000/10 贵好几倍（分组那一段是 O(主机 × 分组)）；
        //    改后两档必须在同一量级 —— 门槛放到 2 倍，只挡形态回退。
        let tuned2000x10 = table.first { $0.0 == "2000-10" }!.2
        let tuned2000x60 = table.first { $0.0 == "2000-60" }!.2
        XCTAssertLessThan(tuned2000x60, tuned2000x10 * 2 + 1.0,
                          "counts 必须一趟过：2000 台下 60 组 \(tuned2000x60)ms "
                          + "不能比 10 组 \(tuned2000x10)ms 贵一个量级")

        // ④ 同轮相对差：极端档改后必须显著快于改前。
        let legacy2000x60 = table.first { $0.0 == "2000-60" }!.1
        XCTAssertLessThan(tuned2000x60, legacy2000x60,
                          "2000 台 / 60 组：改后 \(tuned2000x60)ms 必须快于改前 \(legacy2000x60)ms")
    }

    /// `WelcomeView.body` 里另外两个「每次 body 都重算」的派生量，单独称一次。
    ///
    /// 它们不在侧栏里，但**和侧栏的 `counts` 是同一类账**：随 `WelcomeView.body`
    /// 重跑（每次击键、每按一次 ↑/↓），而且 `existingGroups` 要扫一遍全部
    /// profiles 取 `group`（SwiftData 属性读）。本轮没有改它们 ——
    /// 这条只是把「还欠多少」量出来钉在案上（见 `docs/scroll-perf-findings.md`）。
    func testWelcomeViewPerBodyDerivationsCost() {
        for (hosts, groups) in [(100, 10), (2000, 60)] {
            let profiles = WelcomeServerListCostTests.makeProfiles(count: hosts, groups: groups)
            // `WelcomeView.existingGroups` 的逐字等价。
            func existingGroups() -> [String] {
                Set(profiles.compactMap { p -> String? in
                    let g = p.group ?? ""
                    return g.isEmpty ? nil : g
                }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
            _ = existingGroups()
            var samples: [Double] = []
            for _ in 0..<50 {
                let start = CFAbsoluteTimeGetCurrent()
                _ = existingGroups()
                samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            let p50 = ProbeMetrics.percentile(samples, 0.5)
            print(String(format: "[welcome-body-derive] hosts=%d groups=%d existingGroups-p50=%.3fms",
                         hosts, groups, p50))
            XCTAssertGreaterThan(p50, 0)
        }
    }

    // MARK: - 尺 ②：挂载、一次击键、视图数

    private func measure(hosts: Int, groups: Int) throws -> (views: Int, keystroke: Double) {
        let model = try WelcomeFixture.model(hosts: hosts, groups: groups)
        let sidebar = WelcomeSidebar(model: model, providers: nil)
        let window = WelcomeFixture.mount(sidebar, size: Self.size, self)
        let word = Array("web-01")
        var samples: [Double] = []
        for round in 0..<6 {
            for i in 0...word.count {
                let start = CFAbsoluteTimeGetCurrent()
                model.filter.query = String(word.prefix(round % 2 == 0 ? i : word.count - i))
                RunLoop.current.run(mode: .default, before: Date())
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
        }
        let p95 = ProbeMetrics.percentile(samples, 0.95), views = WelcomeServerListCostTests.viewCount(in: sidebar)
        print(String(format: "[sidebar] hosts=%d groups=%d keystroke-p50=%.3fms p95=%.3fms views=%d", hosts, groups, ProbeMetrics.percentile(samples, 0.5), p95, views))
        return (views, p95)
    }

    /// 视图数只跟分组数走，跟主机数无关。
    func testSidebarScale() throws {
        let small = try measure(hosts: 100, groups: 10), manyHosts = try measure(hosts: 2000, groups: 10), manyGroups = try measure(hosts: 2000, groups: 60)
        XCTAssertEqual(small.views, manyHosts.views)
        XCTAssertGreaterThan(manyGroups.views, manyHosts.views)
        XCTAssertLessThan(manyGroups.keystroke, 200, "2000 台 / 60 组敲一个字符不该到 200ms")
    }
}
