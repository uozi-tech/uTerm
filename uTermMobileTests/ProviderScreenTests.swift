import XCTest
@testable import uTermMobile

/// iOS 的 Provider 页里自己定的几件事：按流量计费时怎么降画面、卡片上写什么、添加链接把人带到哪里。
/// 输入的换算（键、触摸、滚动）两端共用，测在 `uTermTests/Features/Provider/ProviderDesktopInputTests`。
@MainActor
final class ProviderScreenTests: XCTestCase {
    private func target(privilege: String = "control", group: String? = nil, detail: String? = nil) -> ProviderTarget {
        ProviderTarget(id: "t1", kind: "ios-vm", name: "VM", group: group, detail: detail, privilege: privilege,
                       features: ["screen", "touch"], availability: .ready)
    }

    private func row(_ target: ProviderTarget, status: String = "status", canOpen: Bool = true) -> ProviderDirectory.Row {
        let account = ProviderAccount(id: UUID(), baseURL: "https://example.com", name: "Lab", deviceID: "d",
                                      tokenID: "t", addedAt: Date())
        return ProviderDirectory.Row(account: account, entry: .init(target: target), status: status, canOpen: canOpen)
    }

    func testExpensiveNetworkCapsFrameRateAndBitrate() {
        var options = ProviderStreamOptions()
        options.maxFps = 120
        let capped = ProviderViewerStream.adjusted(options, expensive: true)
        XCTAssertEqual(capped.maxFps, ProviderViewerStream.expensiveMaxFps)
        XCTAssertEqual(capped.bitrateBps, ProviderViewerStream.expensiveBitrate, "0 是 Provider 的默认码率，也要压住")

        options.maxFps = 24
        options.bitrateBps = 1_000_000
        let lower = ProviderViewerStream.adjusted(options, expensive: true)
        XCTAssertEqual(lower.maxFps, 24, "本来就低的不抬高")
        XCTAssertEqual(lower.bitrateBps, 1_000_000)

        XCTAssertEqual(ProviderViewerStream.adjusted(options, expensive: false), options)
    }

    func testViewOnlyCardLeavesTheMarkToTheChip() {
        let watchOnly = target(privilege: "view")
        XCTAssertEqual(ProviderTargetCard.statusLine(row(watchOnly)), ProviderCopy.availability(.ready))
        XCTAssertEqual(ProviderTargetCard.statusLine(row(watchOnly, status: "offline", canOpen: false)), "offline",
                       "打不开时照旧写原因")
        XCTAssertEqual(ProviderTargetCard.statusLine(row(target())), "status")
    }

    func testCaptionJoinsGroupAndDetailWhenPresent() {
        XCTAssertNil(ProviderTargetCard.caption(target()))
        XCTAssertNil(ProviderTargetCard.caption(target(group: " ", detail: "")))
        XCTAssertEqual(ProviderTargetCard.caption(target(group: "Lab")), "Lab")
        XCTAssertEqual(ProviderTargetCard.caption(target(group: "Lab", detail: "iOS 27")), "Lab · iOS 27")
    }

    func testProviderLinkSwitchesToTheProviderTab() throws {
        let store = MobileStore()
        store.showWorkspace = true
        let endpoint = try XCTUnwrap(ProviderEndpoint("https://example.com"))
        store.openProviderLink(endpoint)
        XCTAssertEqual(store.tab, .provider)
        XCTAssertFalse(store.showWorkspace, "工作区盖着标签页时先收起，不然看不到管理页")
        XCTAssertEqual(store.providerLink?.endpoint, endpoint)
    }
}
