import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// `M.sans` / `M.mono` 跟着系统「文字大小」缩放：默认档与原来的定死字号逐点相同（排版不变），
/// 调大了变大，字重和等宽照旧，中文照常画。
@MainActor
final class MDynamicTypeTests: XCTestCase {

    override func tearDown() async throws {
        AppTextScale.shared.dynamicTypeSize = .large
        try await super.tearDown()
    }

    /// 字体在设好档位之后才建（`M.sans` 建的时候按当时的档位算字号）。
    private func size(_ text: String, _ font: () -> Font, _ type: DynamicTypeSize = .large) -> CGSize {
        AppTextScale.shared.dynamicTypeSize = type
        defer { AppTextScale.shared.dynamicTypeSize = .large }
        let host = UIHostingController(rootView: Text(verbatim: text).font(font()).fixedSize())
        return host.sizeThatFits(in: CGSize(width: 2000, height: 2000))
    }

    func testDefaultSizeMatchesTheOldFixedFont() {
        for points: CGFloat in [11, 12.5, 13, 15, 17, 22] {
            for weight: Font.Weight in [.regular, .semibold] {
                let text = "Host 主机 ホスト 0123"
                XCTAssertEqual(size(text, { M.sans(points, weight: weight) }).width,
                               size(text, { .system(size: points, weight: weight) }).width, accuracy: 0.5,
                               "sans \(points) \(weight)")
                XCTAssertEqual(size(text, { M.mono(points, weight: weight) }).width,
                               size(text, { .system(size: points, weight: weight, design: .monospaced) }).width,
                               accuracy: 0.5, "mono \(points) \(weight)")
            }
        }
    }

    func testGrowsWithTheTextSizeSetting() {
        let text = "uTerm 终端"
        let base = size(text, { M.sans(13) })
        let larger = size(text, { M.sans(13) }, .xxxLarge)
        let smaller = size(text, { M.sans(13) }, .xSmall)
        XCTAssertGreaterThan(larger.width, base.width * 1.2)
        XCTAssertGreaterThan(larger.height, base.height)
        XCTAssertLessThan(smaller.width, base.width)
    }

    func testWeightAndFixedWidthSurviveScaling() {
        XCTAssertGreaterThan(size("Semibold text", { M.sans(15, weight: .semibold) }, .xxxLarge).width,
                             size("Semibold text", { M.sans(15) }, .xxxLarge).width, "字重还在")
        XCTAssertEqual(size("iiiiiiii", { M.mono(13) }, .xxxLarge).width,
                       size("WWWWWWWW", { M.mono(13) }, .xxxLarge).width, accuracy: 0.5, "仍是等宽")
    }

    /// 根视图把环境里的档位交给 `AppTextScale`；视图在 body 里读了它，档位变了就重画。
    func testRootTracksTheEnvironment() async throws {
        // 挂进真窗口：不在窗口里的宿主不一定跑 `onChange(initial:)`。
        let (window, host) = MobileProbeWindow.make(size: CGSize(width: 200, height: 100), rootView:
            Text(verbatim: "x").mTracksDynamicType().environment(\.dynamicTypeSize, .xxLarge))
        defer { MobileProbeWindow.close(window) }
        for _ in 0..<100 where AppTextScale.shared.dynamicTypeSize != .xxLarge {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(AppTextScale.shared.dynamicTypeSize, .xxLarge)
    }

    func testNearestTextStyle() {
        XCTAssertEqual(AppTextStyle.nearest(to: 11), .caption2)
        XCTAssertEqual(AppTextStyle.nearest(to: 12.5), .caption1)
        XCTAssertEqual(AppTextStyle.nearest(to: 13), .footnote)
        XCTAssertEqual(AppTextStyle.nearest(to: 15), .subheadline)
        XCTAssertEqual(AppTextStyle.nearest(to: 17), .body)
        XCTAssertEqual(AppTextStyle.nearest(to: 30), .title1)
    }
}
