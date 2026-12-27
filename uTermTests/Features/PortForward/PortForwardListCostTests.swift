import AppKit
import XCTest
@testable import uTerm

/// 单台主机的转发列表：几条和几百条建的视图一样多。
@MainActor
final class PortForwardListCostTests: XCTestCase {
    func testViewCountDoesNotGrowWithRules() throws {
        func views(_ count: Int) throws -> Int {
            let seed = try ForwardingProbeFixture.seed(hosts: 1, rulesPerHost: count)
            // 上一次挂的页面要到用例结束才拆，它读的库得一直在。
            addTeardownBlock { @MainActor in withExtendedLifetime(seed.container) {} }
            let page = PortForwardPage(server: seed.profiles[0], context: seed.container.mainContext, coordinator: seed.coordinator, relay: HostKeyChallengeRelay())
            let start = CFAbsoluteTimeGetCurrent()
            _ = WelcomeFixture.mount(page, size: NSSize(width: 820, height: 640), self)
            let views = WelcomeServerListCostTests.viewCount(in: page)
            print(String(format: "[port-forward] rules=%d mount=%.1fms views=%d", count, (CFAbsoluteTimeGetCurrent() - start) * 1000, views))
            return views
        }
        let small = try views(30), large = try views(400)
        XCTAssertLessThanOrEqual(Double(large), Double(small) * 1.3 + 30)
    }
}
