import SwiftUI
import XCTest
@testable import uTerm

/// 普通窗口的开关（`AppWindows`）：同一个身份只开一扇、内容的生灭跟着窗口关闭走、最小尺寸变了窗口跟着撑大，
/// 以及「有界面之后才做的事」只触发一次。
///
/// 后一条的来由：命令行接口、恢复会话等原本只挂在欢迎窗的 `.task` 里，而欢迎窗**不一定出现**（启动行为
/// 「上次会话 / 上次主机」会关掉它，系统恢复窗口时也可能只恢复工作区窗口），那时它们从没装上，也不报错。
@MainActor
final class AppServicesGateTests: XCTestCase {
    private struct ProbeID: Codable, Hashable { var value: Int }

    @MainActor @Observable
    fileprivate final class Probe {
        var appeared = 0
        var disappeared = 0
        var minWidth: CGFloat = 300
    }

    private struct ProbeView: View {
        let probe: Probe
        var body: some View {
            Color.clear.frame(minWidth: probe.minWidth, minHeight: 200)
                .onAppear { probe.appeared += 1 }
                .onDisappear { probe.disappeared += 1 }
        }
    }

    private let windows = AppWindows()
    private let probe = Probe()
    private var opened: [NSWindow] = []

    override func setUp() async throws {
        windows.register(AppWindowKind(id: "probe", title: "单实例", size: CGSize(width: 400, height: 300),
                                       isRestorable: false)) { [probe] _ in ProbeView(probe: probe) }
        windows.register(ProbeID.self, AppWindowKind(id: "ProbeID", title: "多实例", size: CGSize(width: 400, height: 300),
                                                     isRestorable: false)) { [probe] _, _ in ProbeView(probe: probe) }
    }

    override func tearDown() async throws { opened.forEach { $0.close() } }

    private func open(_ value: Int) throws -> NSWindow {
        windows.open(ProbeID(value: value))
        let window = try XCTUnwrap(windows.window(for: ProbeID(value: value)))
        opened.append(window)
        return window
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    /// 第一扇是谁都行，之后不再触发。
    func testFirstWindowHookRunsOnceWhicheverWindowComesFirst() throws {
        var runs = 0
        windows.onFirstWindow = { runs += 1 }
        XCTAssertEqual(runs, 0)
        _ = try open(1)
        windows.open(id: "probe")
        opened.append(try XCTUnwrap(windows.window(id: "probe")))
        _ = try open(2)
        XCTAssertEqual(runs, 1)
    }

    func testSameIdentityReusesItsWindowUntilClosed() throws {
        let first = try open(1)
        XCTAssertTrue(try open(1) === first)
        XCTAssertFalse(try open(2) === first)
        first.close()
        XCTAssertNil(windows.window(for: ProbeID(value: 1)))
        XCTAssertFalse(try open(1) === first)
    }

    /// 终端窗口在 `onDisappear` 里收会话：转入后台、最小化只是藏起来，绝不能触发；关窗必须触发。
    func testContentOutlivesHidingAndEndsWithClose() async throws {
        let window = try open(1)
        try await waitUntil("内容没出现") { self.probe.appeared == 1 }
        window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(200))
        window.orderFront(nil)
        window.miniaturize(nil)
        try await waitUntil("没最小化") { window.isMiniaturized }
        window.deminiaturize(nil)
        try await waitUntil("没还原") { !window.isMiniaturized }
        XCTAssertEqual(probe.disappeared, 0, "窗口只是藏起来，内容不能收掉")
        window.close()
        try await waitUntil("关窗后内容没收掉") { self.probe.disappeared == 1 }
    }

    /// 解锁后换上正式内容，最小尺寸变大：窗口跟着撑大，左上角不动，也拖不到更窄。
    func testWindowGrowsWhenContentMinimumGrows() async throws {
        let window = try open(1)
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        XCTAssertEqual(window.frame.width, 400)
        probe.minWidth = 600
        try await waitUntil("窗口没撑大到 600，现在 \(window.frame.width)") { window.frame.width == 600 }
        XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), topLeft)
        XCTAssertEqual(window.contentMinSize.width, 600)
        // 用户自己拖宽的不动。
        window.setContentSize(NSSize(width: 700, height: 300))
        probe.minWidth = 500
        try await waitUntil("最小宽度没更新") { window.contentMinSize.width == 500 }
        XCTAssertEqual(window.frame.width, 700)
    }

    /// 授权引导：锁着时是遮罩，解锁后窗口贴合内容，顶边和水平中心不动。
    func testContentSizedWindowFollowsContentAfterUnlock() async throws {
        probe.minWidth = 0
        windows.register(AppWindowKind(id: "fitted", title: "贴合", size: CGSize(width: 500, height: 400), isRestorable: false,
                                       fitsContent: true)) { [probe] _ in FittedView(probe: probe) }
        windows.open(id: "fitted")
        let window = try XCTUnwrap(windows.window(id: "fitted"))
        opened.append(window)
        XCTAssertEqual(window.frame.size, NSSize(width: 500, height: 400))
        let top = window.frame.maxY, center = window.frame.midX
        probe.minWidth = 320
        try await waitUntil("没贴合内容，现在 \(window.frame.size)") { window.frame.width == 320 }
        XCTAssertEqual(window.frame.maxY, top)
        XCTAssertEqual(window.frame.midX, center)
        XCTAssertFalse(window.styleMask.contains(.resizable))
    }

    private struct FittedView: View {
        let probe: Probe
        var body: some View {
            if probe.minWidth > 0 {
                Color.clear.frame(width: probe.minWidth, height: 200)
            } else {
                Color.clear.frame(minWidth: 100, idealWidth: 120, maxWidth: .infinity, minHeight: 50, idealHeight: 80, maxHeight: .infinity)
            }
        }
    }

    // MARK: - 旧版记住的位置

    func testLegacyFrameKeyPrefersNewestBuildOfTheSameWindow() {
        let old = "NSWindow Frame SwiftUI.PresentedWindowContent<uTerm.SFTPWindowID, X<uTerm.(unknown context at $1).A>>-2-AppWindow-1"
        let newer = "NSWindow Frame SwiftUI.PresentedWindowContent<uTerm.SFTPWindowID, X<uTerm.A>>-2-AppWindow-1"
        let newest = "NSWindow Frame SwiftUI.WindowGroup<SwiftUI.PresentedWindowContent<uTerm.SFTPWindowID, X<Y<uTerm.A>>>>-3-AppWindow-1"
        let other = "NSWindow Frame SwiftUI.WindowGroup<SwiftUI.PresentedWindowContent<uTerm.WorkspaceWindowID, X>>-3-AppWindow-1"
        XCTAssertEqual(LegacyWindowFrames.latest(kind: "SFTPWindowID", in: [newest, other, old, newer]), newest)
        XCTAssertEqual(LegacyWindowFrames.latest(kind: "SFTPWindowID", in: [old, newer]), newer)
        XCTAssertNil(LegacyWindowFrames.latest(kind: "PortForwardWindowID", in: [newest, other, "NSWindow Frame settings"]))
    }

    // MARK: - 主菜单

    /// 同一层里没有两项抢同一个快捷键，每一项都有标题。
    func testMainMenuHasNoDuplicateShortcuts() {
        let menu = MainMenu(updater: AppUpdater()).menu
        var seen: [String: String] = [:]
        for item in menu.items.flatMap({ $0.submenu?.items ?? [] }) where !item.isSeparatorItem {
            XCTAssertFalse(item.title.isEmpty)
            guard !item.keyEquivalent.isEmpty else { continue }
            let key = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
            XCTAssertNil(seen[key], "\(item.title) 和 \(seen[key] ?? "") 抢同一个快捷键")
            seen[key] = item.title
        }
        XCTAssertGreaterThan(seen.count, 15)
    }
}
