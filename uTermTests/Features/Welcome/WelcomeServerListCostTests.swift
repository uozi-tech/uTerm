import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 主机列表的渲染成本。行数 = 用户保存的主机数，从 `~/.ssh/config` 导入整个内网时上千台是真实的。
///
/// 判据只用结构：看得见几行就建几行，不随主机数涨；毫秒只打印。
@MainActor
final class WelcomeServerListCostTests: XCTestCase {
    /// 探针数据源：不经 `MockServerFactory`（它把上限钳在 50）。
    /// id / 名称 / 分组 / 时间戳全部按序号确定性生成，两臂拿到同一份。
    static func makeProfiles(count: Int, groups: Int) -> [ServerProfile] {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<count).map { i in
            let p = ServerProfile()
            p.id = UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", i))") ?? UUID()
            p.name = "host-\(i)-\(["web", "db", "cache", "edge", "worker"][i % 5])"
            p.host = "10.\(i / 65536 % 256).\(i / 256 % 256).\(i % 256)"
            p.username = "deploy"
            p.port = (i % 5 == 0) ? 2222 : 22
            p.sortOrder = i
            p.group = groups == 0 ? nil : "group-\(i % groups)"
            p.isPinned = i % 17 == 0
            p.lastConnectedAt = i % 3 == 0 ? anchor.addingTimeInterval(-Double(i) * 3600) : nil
            p.sftpOnly = i % 6 == 5
            return p
        }
    }

    static func groupNames(_ groups: Int) -> [String] {
        (0..<groups).map { "group-\($0)" }
    }

    static func groupColors(_ groups: Int) -> [String: Color] {
        var result: [String: Color] = [:]
        let palette = ["#4F8EF7", "#F7A24F", "#4FF7A2", "#F74F8E", "#A24FF7", "#F7F04F"]
        for i in 0..<groups { result["group-\(i)"] = ServerGroupTint.color(hex: palette[i % palette.count]) }
        return result
    }

    static func viewCount(in root: NSView) -> Int {
        var n = 0
        func walk(_ view: NSView) { n += 1; for sub in view.subviews { walk(sub) } }
        walk(root)
        return n
    }

    static func classHistogram(in root: NSView) -> String {
        var counts: [String: Int] = [:]
        func walk(_ view: NSView) {
            counts[String(describing: type(of: view)), default: 0] += 1
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return counts.sorted { $0.value > $1.value }.prefix(6)
            .map { "\($0.key)×\($0.value)" }.joined(separator: "  ")
    }

    private func measure(hosts: Int, groups: Int) throws -> (views: Int, rows: Int, documentHeight: CGFloat) {
        let model = try WelcomeFixture.model(hosts: hosts, groups: groups)
        let start = CFAbsoluteTimeGetCurrent()
        let list = ServerList(model: model)
        let window = WelcomeFixture.mount(list, size: NSSize(width: 900, height: 620), self)
        let mounted = CFAbsoluteTimeGetCurrent()
        let clip = list.table.contentView
        let height = try XCTUnwrap(list.table.documentView).frame.height
        var frames: [Double] = []
        for step in 0..<120 {
            let begin = CFAbsoluteTimeGetCurrent()
            clip.scroll(to: NSPoint(x: 0, y: min(CGFloat(step) * 40, height - clip.bounds.height)))
            list.table.reflectScrolledClipView(clip)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            frames.append((CFAbsoluteTimeGetCurrent() - begin) * 1000)
        }
        let views = Self.viewCount(in: list), rows = WelcomeFixture.views(ServerRow.self, in: list).count
        print(String(format: "[welcome-list] hosts=%d mount=%.1fms scroll-p50=%.2fms p95=%.2fms views=%d rows=%d", hosts, (mounted - start) * 1000,
                     ProbeMetrics.percentile(frames, 0.5), ProbeMetrics.percentile(frames, 0.95), views, rows))
        return (views, rows, height)
    }

    func testOnlyVisibleRowsAreBuilt() throws {
        let real = try measure(hosts: 100, groups: 10), huge = try measure(hosts: 2000, groups: 60)
        XCTAssertEqual(real.documentHeight, ServerRowLayout.height * 100, accuracy: 1, "每行一样高")
        XCTAssertEqual(huge.documentHeight, ServerRowLayout.height * 2000, accuracy: 1)
        XCTAssertLessThan(huge.rows, 60, "滚过一遍之后常驻的行只有几屏")
        XCTAssertLessThanOrEqual(Double(huge.views), Double(real.views) * 1.3 + 20, "视图数不随主机数涨")
    }
}
