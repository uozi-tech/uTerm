import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 命令面板一打开搜索栏就聚焦（弹键盘），而且面板不会因为首帧的激活状态被系统改回去而自己关掉。
/// 照根视图的呈现方式（`store.showPalette` 驱动的全屏覆盖）在真窗口里打开，读 `UISearchTextField` 是不是第一响应者。
@MainActor
final class CommandPaletteFocusTests: XCTestCase {
    override func tearDown() async throws {
        MobileProbeWindow.closeAll()
        try await super.tearDown()
    }

    private struct PaletteHost: View {
        @Bindable var store: MobileStore
        var body: some View {
            Color.white
                .fullScreenCover(isPresented: $store.showPalette) {
                    CommandPaletteView().environment(store)
                }
        }
    }

    private func searchField(in view: UIView) -> UISearchTextField? {
        if let field = view as? UISearchTextField { return field }
        for child in view.subviews {
            if let found = searchField(in: child) { return found }
        }
        return nil
    }

    private func presentedSearchField(_ window: UIWindow) -> UISearchTextField? {
        var vc = window.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        guard let vc, vc !== window.rootViewController else { return nil }
        return searchField(in: vc.view)
    }

    /// 打开一次面板，返回搜索栏变成第一响应者花了多久（毫秒）；超时返回 nil。
    private func openAndTimeFocus(_ store: MobileStore, _ window: UIWindow, timeout: Duration = .seconds(3)) async throws -> Double? {
        let clock = ContinuousClock()
        let start = clock.now
        store.showPalette = true
        while clock.now - start < timeout {
            if let field = presentedSearchField(window), field.isFirstResponder {
                let elapsed = clock.now - start
                return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    func testSearchFieldIsFocusedWhenThePaletteOpens() async throws {
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let store = MobileStore()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 390, height: 844), placement: .visibleOnScreen,
                                                 rootView: PaletteHost(store: store).modelContainer(container))
        try await Task.sleep(for: .milliseconds(300))

        // 连开三次：第一次是冷启动的那一下（最容易赶在搜索栏进窗口之前），后两次是再打开。
        for round in 1...3 {
            let ms = try await openAndTimeFocus(store, window)
            let elapsed = try XCTUnwrap(ms, "第 \(round) 次打开：搜索栏没有聚焦")
            print("[palette-focus] round=\(round) focusedAfter=\(String(format: "%.0f", elapsed))ms")
            // 聚焦之后面板还开着、搜索栏还聚焦着（首帧的「未激活」没有被当成「点了取消」把面板关掉）。
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(store.showPalette, "第 \(round) 次打开：面板自己关掉了")
            XCTAssertEqual(presentedSearchField(window)?.isFirstResponder, true, "第 \(round) 次打开：焦点又丢了")

            store.showPalette = false
            for _ in 0..<100 where window.rootViewController?.presentedViewController != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(window.rootViewController?.presentedViewController, "面板没收起")
        }
    }
}
