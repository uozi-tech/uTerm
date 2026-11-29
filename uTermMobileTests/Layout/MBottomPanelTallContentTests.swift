import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 底部面板的内容高过屏幕时（「文字大小」到辅助功能档、Duo 折叠横握）整块可以滚，上沿不被顶出屏幕；
/// 放得下时仍是内容多高面板多高。
@MainActor
final class MBottomPanelTallContentTests: XCTestCase {
    private struct Token: Identifiable { let id = 1 }

    /// 面板里内容顶端在窗口里的位置与面板（内容）的高度。
    final class Readout {
        var top: CGFloat?
        var height: CGFloat?
    }

    private struct Harness: View {
        let contentHeight: CGFloat
        let readout: Readout
        @State private var item: Token?

        var body: some View {
            Color.white
                .ignoresSafeArea()
                .mBottomPanel(item: $item) { _ in
                    Color.gray.frame(height: contentHeight)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            readout.top = frame.minY
                            readout.height = frame.height
                        }
                }
                .task {
                    try? await Task.sleep(for: .milliseconds(300))
                    item = Token()
                }
        }
    }

    private func present(contentHeight: CGFloat) async throws -> (readout: Readout, window: UIWindow) {
        let readout = Readout()
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 402, height: 600), placement: .visibleOnScreen,
                                                 isolateHost: true,
                                                 rootView: Harness(contentHeight: contentHeight, readout: readout))
        let controller = try XCTUnwrap(window.rootViewController)
        for _ in 0..<50 where controller.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotNil(controller.presentedViewController, "面板没有弹出来")
        // 等卡片滑入的弹簧动画收尾。
        try await Task.sleep(for: .milliseconds(900))
        return (readout, window)
    }

    func testTallContentScrollsInsteadOfOverflowingTheTop() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (readout, window) = try await present(contentHeight: 1200)
        let top = try XCTUnwrap(readout.top)
        // 不滚的话内容底对齐、往上长，顶端在窗口上沿之外（约 600 - 1200 = 负几百）。
        XCTAssertGreaterThanOrEqual(top, window.frame.minY - 0.5, "内容上沿被顶出屏幕")
        XCTAssertEqual(try XCTUnwrap(readout.height), 1200, accuracy: 0.5, "内容按自己的高度排（在滚动视图里）")
    }

    func testShortContentKeepsItsOwnHeight() async throws {
        defer { MobileProbeWindow.closeAll() }
        let (readout, window) = try await present(contentHeight: 120)
        XCTAssertEqual(try XCTUnwrap(readout.height), 120, accuracy: 0.5)
        // 面板贴着底部：内容顶端在窗口下半截。
        XCTAssertGreaterThan(try XCTUnwrap(readout.top), window.frame.midY)
    }
}
