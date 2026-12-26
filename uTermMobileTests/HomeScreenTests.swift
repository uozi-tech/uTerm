import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 首页自己定的几件事：有哪些筛选、每种筛选列出哪些主机、「继续」里有什么、什么时候压成矮屏的样子、iPad 什么时候摆侧栏、
/// 标签栏图标多大。
@MainActor
final class HomeScreenTests: XCTestCase {
    private func profile(_ name: String, group: String? = nil, pinned: Bool = false, connected: TimeInterval? = nil) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = name
        profile.host = "10.0.0.1"
        profile.group = group
        profile.isPinned = pinned
        profile.lastConnectedAt = connected.map { Date(timeIntervalSinceNow: -$0) }
        return profile
    }

    // MARK: - 筛选

    func testOptionsLeaveOutWhatWouldShowNothingNew() {
        func filters(pinned: Int = 0, recent: Int = 0, macs: Int = 0, hosts: Int = 0,
                     providers: [(id: UUID, name: String, count: Int)] = [],
                     groups: [(name: String, count: Int)] = []) -> [HomeFilter] {
            HomeFilterOption.options(pinned: pinned, recent: recent, macs: macs, hosts: hosts,
                                     providers: providers, groups: groups).map(\.filter)
        }
        XCTAssertEqual(filters(), [.all])
        XCTAssertEqual(filters(hosts: 3, groups: [("vps", 3)]), [.all], "只有一类设备、一个分组：和「全部」一样，不列")
        XCTAssertEqual(filters(pinned: 1, recent: 2, hosts: 3, groups: [("vps", 3)]), [.all, .pinned, .recent])
        let lab = UUID()
        XCTAssertEqual(filters(macs: 1, hosts: 3, providers: [(lab, "Lab", 2)], groups: [("vps", 2), ("内网", 1)]),
                       [.all, .macs, .hosts, .provider(lab), .group("vps"), .group("内网")])
        XCTAssertEqual(filters(macs: 2), [.all], "只有 Mac")
    }

    func testHostSectionsFollowTheFilter() {
        let hosts = [profile("a", group: "vps", connected: 500), profile("b", group: "内网", pinned: true),
                     profile("c", group: "vps", connected: 100), profile("d")]
        func names(_ filter: HomeFilter) -> [[String]] {
            HomeHostSection.sections(hosts, filter: filter).map { $0.hosts.map(\.name) }
        }
        XCTAssertEqual(names(.all), [["a", "c"], ["b"], ["d"]])
        XCTAssertEqual(names(.hosts), names(.all))
        XCTAssertEqual(names(.group("vps")), [["a", "c"]])
        XCTAssertEqual(names(.group(ServerGrouping.ungroupedLabel)), [["d"]], "没有分组的也能单独看")
        XCTAssertEqual(names(.pinned), [["b"]])
        XCTAssertEqual(names(.recent), [["c", "a"]], "最近连的在前，没连过的不列")
        XCTAssertEqual(names(.macs), [])
        XCTAssertEqual(names(.provider(UUID())), [])
    }

    /// 选着的那一项没有了（分组改名、移除了 Provider）就回到「全部」，不停在一张空页上。
    func testVanishedFilterFallsBackToAll() async throws {
        defer { MobileProbeWindow.closeAll() }
        let store = MobileStore()
        store.homeFilter = .group("已经没有的分组")
        _ = MobileProbeWindow.make(placement: .visibleOnScreen, rootView: HomeScreen().environment(store)
            .modelContainer(try MobileFixtures.modelContainer(seed: .smoke)))
        for _ in 0..<30 where store.homeFilter != .all { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(store.homeFilter, .all)
    }

    // MARK: - 继续

    /// 看过一次 Mac 的屏幕就记下来，首页「继续」里点一下再开。
    func testOpeningADesktopIsRemembered() {
        let store = MobileStore()
        XCTAssertNil(store.recentDesktop)
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        store.openRemoteDesktop(MRemoteDesktopRequest(client: client))
        XCTAssertTrue(store.recentDesktop?.client === client)
    }

    /// Code 里等人处理的事：控制台没答的卡片加起来。
    func testWaitingCountAddsUpConsoles() {
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.adoptFeaturesForTesting([RemoteFeature.consoles, RemoteFeature.localShell])
        client.receiveConsoles(.init(consoles: [2, 0, 1].map {
            RemoteConsoleInfo(id: UUID(), name: "c", directory: "/", state: "running", connected: true, revision: 1,
                              waiting: $0, lastActivity: nil, attention: nil)
        }))
        let code = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false,
            makeSource: { _, _ in MobileAgentHistoryFixture.source() },
            connect: { _ in MobileFakeClaudeTree(home: MobileClaudeFixture.home, files: []) }), remoteMac: client)
        defer { code.close() }
        XCTAssertEqual(HomeContinueSection.waitingCount(code), 3)
    }

    // MARK: - 版式

    func testShortScreens() {
        func short(_ size: CGSize) -> Bool {
            var chrome = MChromeGeometry()
            chrome.root = CGRect(origin: .zero, size: size)
            return HomeScreen.isShort(chrome)
        }
        XCTAssertTrue(short(CGSize(width: 678, height: 466)), "Duo 合上横握")
        XCTAssertTrue(short(CGSize(width: 874, height: 402)), "iPhone 横屏")
        XCTAssertFalse(short(CGSize(width: 466, height: 678)), "Duo 合上竖握")
        XCTAssertFalse(short(CGSize(width: 951, height: 669)), "Duo 展开横握")
        XCTAssertFalse(HomeScreen.isShort(MChromeGeometry()), "还没量到")
    }

    /// 各形态排几列（可用宽度 = 屏宽 − 侧列 / 侧栏 − 左右各 16）。
    func testDeviceColumns() {
        func columns(_ width: CGFloat) -> Int { mCardColumns(for: width - 32, minColumnWidth: HomeScreen.minColumnWidth) }
        XCTAssertEqual(columns(402), 1, "iPhone 竖屏")
        XCTAssertEqual(columns(466 - 84), 1, "Duo 合上竖握")
        XCTAssertEqual(columns(678 - 84), 2, "Duo 合上横握")
        XCTAssertEqual(columns(669), 2, "Duo 展开竖握")
        XCTAssertEqual(columns(951 - 84), 2, "Duo 展开横握")
        XCTAssertEqual(columns(820), 2, "iPad 11 寸竖屏")
        XCTAssertEqual(columns(1180 - MobileSidebar.width), 3, "iPad 11 寸横屏")
    }

    func testSidebarOnlyOnWideIPadWindows() {
        XCTAssertTrue(MobileSidebar.fits(windowWidth: 1180, idiom: .pad), "11 寸横屏")
        XCTAssertTrue(MobileSidebar.fits(windowWidth: 1133, idiom: .pad), "mini 横屏")
        XCTAssertFalse(MobileSidebar.fits(windowWidth: 820, idiom: .pad), "11 寸竖屏")
        XCTAssertFalse(MobileSidebar.fits(windowWidth: 951, idiom: .phone), "Duo 展开横握")
        XCTAssertFalse(MobileSidebar.fits(windowWidth: 1200, idiom: .phone))
    }

    /// 标签栏图标太大（2026-12-22 用户报：Code 约 32pt 宽，是旁边的一倍半）：四个同一块画布，墨迹都在 22pt 以内、宽窄相近。
    func testTabGlyphsAreSmallAndEven() throws {
        var widths: [CGFloat] = []
        for tab in MTab.allCases {
            let image = MTabGlyph.image(for: tab)
            XCTAssertEqual(image.size, MTabGlyph.canvas)
            XCTAssertEqual(image.renderingMode, .alwaysTemplate, "颜色由标签栏定")
            let ink = try XCTUnwrap(Self.inkBounds(image), "\(tab) 是空的")
            XCTAssertLessThanOrEqual(ink.width, 22, "\(tab)")
            XCTAssertLessThanOrEqual(ink.height, 22, "\(tab)")
            XCTAssertGreaterThanOrEqual(max(ink.width, ink.height), 15, "\(tab)")
            // 没有贴到画布边上被裁掉。
            XCTAssertTrue(CGRect(origin: .zero, size: image.size).insetBy(dx: 0.5, dy: 0.3).contains(ink), "\(tab) \(ink)")
            if tab != .commands { widths.append(ink.width) }   // 闪电本来就瘦
        }
        XCTAssertLessThan(try XCTUnwrap(widths.max()) / XCTUnwrap(widths.min()), 1.3)
    }

    /// 底部标签栏：首页、命令、设置实心，Code 仍是线条的 `>_`（2026-12-26 用户定）。看墨迹占外框的比例，线条款都到不了。
    func testTabGlyphsAreFilledExceptCode() throws {
        for tab in MTab.allCases where tab != .code {
            try assertFilled(MTabGlyph.image(for: tab), tab)
        }
        let prompt = MTabGlyph.image(for: .code)
        let ink = try XCTUnwrap(Self.inkBounds(prompt))
        XCTAssertLessThan(try Self.coverage(prompt) / (ink.width * ink.height), 0.45)
    }

    private func assertFilled(_ image: UIImage, _ tab: MTab) throws {
        let ink = try XCTUnwrap(Self.inkBounds(image), "\(tab) 是空的")
        // 闪电是斜的，实心也空出两个角。
        let least: CGFloat = tab == .commands ? 0.32 : 0.5
        XCTAssertGreaterThan(try Self.coverage(image) / (ink.width * ink.height), least, "\(tab)")
    }

    /// 侧栏图标全用实心款（2026-12-24 用户定），Code 也是。
    func testSidebarGlyphsAreFilled() throws {
        for tab in MTab.allCases {
            let image = MSidebarGlyph.image(for: tab)
            XCTAssertEqual(image.renderingMode, .alwaysTemplate, "颜色由侧栏定")
            try assertFilled(image, tab)
        }
        for filter in [HomeFilter.pinned, .recent, .macs, .hosts, .provider(UUID())] {
            let image = try XCTUnwrap(MSidebarGlyph.image(for: filter), "\(filter)")
            XCTAssertEqual(image.renderingMode, .alwaysTemplate)
            let ink = try XCTUnwrap(Self.inkBounds(image), "\(filter) 是空的")
            XCTAssertTrue(CGRect(origin: .zero, size: image.size).insetBy(dx: 0.3, dy: 0.3).contains(ink), "\(filter) 被裁了 \(ink)")
            // 五角星最空，也占外框的四成；线条款的笔记本、服务器、显示器都不到。
            XCTAssertGreaterThan(try Self.coverage(image) / (ink.width * ink.height), 0.4, "\(filter)")
        }
        XCTAssertNil(MSidebarGlyph.image(for: .all))
        XCTAssertNil(MSidebarGlyph.image(for: .group("vps")), "分组是色点")
    }

    /// 不透明部分的面积（平方点，半透明按比例算）。
    private static func coverage(_ image: UIImage) throws -> CGFloat {
        let cg = try XCTUnwrap(image.cgImage)
        var alpha = [UInt8](repeating: 0, count: cg.width * cg.height)
        let context = try XCTUnwrap(CGContext(data: &alpha, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return alpha.reduce(0) { $0 + CGFloat($1) } / 255 / (image.scale * image.scale)
    }

    private static func inkBounds(_ image: UIImage) -> CGRect? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var alpha = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(data: &alpha, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var box: CGRect?
        for y in 0..<height { for x in 0..<width where alpha[y * width + x] > 40 {
            let pixel = CGRect(x: x, y: y, width: 1, height: 1)
            box = box?.union(pixel) ?? pixel
        } }
        let scale = image.scale
        return box.map { CGRect(x: $0.minX / scale, y: $0.minY / scale, width: $0.width / scale, height: $0.height / scale) }
    }
}
