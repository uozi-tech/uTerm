import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 只建看得见的卡片的网格（`MCardWindow`）。
@MainActor
final class MCardWindowTests: XCTestCase {
    private final class Seen { var schemes: [Int: ColorScheme] = [:] }

    private struct Card: View {
        let index: Int
        let seen: Seen
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            seen.schemes[index] = scheme
            return Color.clear.frame(height: 60)
        }
    }

    /// 首页在外壳另起的宿主里（`MobileTabShellHost`），那一层把外面的环境整份传进来。
    private struct Nested<Content: View>: UIViewControllerRepresentable {
        let content: Content
        private func root(_ context: Context) -> AnyView {
            AnyView(MHostedContent(environment: context.environment) { content })
        }
        func makeUIViewController(context: Context) -> UIHostingController<AnyView> { UIHostingController(rootView: root(context)) }
        func updateUIViewController(_ controller: UIHostingController<AnyView>, context: Context) { controller.rootView = root(context) }
    }

    private func mount(_ count: Int, seen: Seen, nested: Bool = false) throws -> UIWindow {
        let grid = ScrollView { MCardWindow(ids: Array(0..<count)) { Card(index: $0, seen: seen) } }
        let view = nested ? AnyView(Nested(content: grid)) : AnyView(grid)
        let window = UIWindow(windowScene: try XCTUnwrap(MobileProbeWindow.activeScene()))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        return window
    }

    /// 切换深浅色后，卡片里的 SwiftUI 视图拿到的是新的外观。
    func testCardsFollowAppearanceChanges() async throws {
        for nested in [false, true] {
            try await checkAppearance(nested: nested)
        }
    }

    private func checkAppearance(nested: Bool) async throws {
        let seen = Seen()
        let window = try mount(3, seen: seen, nested: nested)
        defer { window.isHidden = true }
        for (style, scheme) in [(UIUserInterfaceStyle.light, ColorScheme.light), (.dark, .dark), (.light, .light)] {
            window.overrideUserInterfaceStyle = style
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(seen.schemes, [0: scheme, 1: scheme, 2: scheme], "套着宿主：\(nested)")
        }
    }

    /// 几百张卡片只建露出来的那几张；总高一开始就是准的。
    func testOnlyBuildsVisibleCards() async throws {
        let seen = Seen()
        let window = try mount(500, seen: seen)
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(seen.schemes.count, 5)
        XCTAssertLessThan(seen.schemes.count, 40)
        let scroll = try XCTUnwrap(window.rootViewController?.view.firstScrollView())
        XCTAssertEqual(scroll.contentSize.height, 500 * 60 + 499 * mCardSpacing(for: 390), accuracy: 2)
        scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(seen.schemes[499], "滚到底，最后一张要建出来")
        XCTAssertNil(seen.schemes[250], "中间没露出来过的不该建")
    }
}
