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

    // MARK: - 辅助功能档

    /// 挂在给定档位下量尺寸（`AppTextScale` 与环境都设成这一档，同 App 根视图同步后的样子）。
    private func fit<V: View>(_ type: DynamicTypeSize, width: CGFloat = 402, _ view: () -> V) -> CGSize {
        AppTextScale.shared.dynamicTypeSize = type
        defer { AppTextScale.shared.dynamicTypeSize = .large }
        let host = UIHostingController(rootView: view().environment(\.dynamicTypeSize, type))
        return host.sizeThatFits(in: CGSize(width: width, height: 4000))
    }

    /// 定高的栏用 `upTo:` 封顶：辅助功能档下和封顶那一档一样大，封顶之下照常缩放。
    func testUpToCapsTheScale() {
        let text = "web-00 终端"
        let capped = size(text, { M.mono(12.5, upTo: M.barTextLimit) }, .accessibility5)
        let atLimit = size(text, { M.mono(12.5) }, M.barTextLimit)
        XCTAssertEqual(capped.width, atLimit.width, accuracy: 0.5)
        XCTAssertEqual(capped.height, atLimit.height, accuracy: 0.5)
        XCTAssertGreaterThan(size(text, { M.mono(12.5) }, .accessibility5).height, capped.height * 1.5, "不封顶的照样放大")
        XCTAssertEqual(size(text, { M.mono(12.5, upTo: M.barTextLimit) }, .xLarge).width,
                       size(text, { M.mono(12.5) }, .xLarge).width, accuracy: 0.5, "封顶之下不受影响")
    }

    /// 分段控件定高：辅助功能档下整块仍是默认档的高度（30pt 的段 + 2pt 边）。
    func testSegmentedKeepsItsHeight() {
        let segmented = { MSegmented(items: [(0, "AI"), (1, "按键")], selection: .constant(0)) }
        XCTAssertEqual(fit(.accessibility5, segmented).height, fit(.large, segmented).height, accuracy: 0.5)
        // 段里的字放得进 30pt（不封顶时 AX5 的字有 50pt 高，上下被裁掉）。
        let label = fit(.accessibility5) { Text(verbatim: "按键").font(MSegmentedFont.font(active: true)).fixedSize() }
        XCTAssertLessThanOrEqual(label.height, 30)
    }

    /// `MAdaptiveStack`：平时横排，辅助功能档改竖排。
    func testAdaptiveStackGoesVerticalAtAccessibilitySizes() {
        let stack = {
            MAdaptiveStack(spacing: 10) {
                Color.red.frame(width: 100, height: 20)
                Color.blue.frame(width: 100, height: 20)
            }
        }
        XCTAssertEqual(fit(.xxxLarge, stack), CGSize(width: 210, height: 20))
        XCTAssertEqual(fit(.accessibility1, stack), CGSize(width: 100, height: 50))
    }

    /// 按钮在辅助功能档下跟着字长高，字不被裁（默认档仍是给的高度）。
    func testButtonGrowsWithText() {
        let button = { MBtn(title: "连接终端", icon: "term", full: true, height: 44) {} }
        XCTAssertEqual(fit(.large, button).height, 44, accuracy: 0.5)
        // 调用处最矮的 34pt：默认档下不被内边距撑高。
        XCTAssertEqual(fit(.large) { MBtn(title: "取消", icon: "x", height: 34) {} }.height, 34, accuracy: 0.5)
        let text = fit(.accessibility5) { Text(verbatim: "连接终端").font(M.sans(16, weight: .semibold)).fixedSize() }
        XCTAssertGreaterThanOrEqual(fit(.accessibility5, button).height, text.height + 12 - 0.5)
    }

    /// 文件行：默认档 56pt；辅助功能档跟着两行字长高，不和上下行叠在一起。
    func testFileRowGrowsWithText() {
        let entry = RemoteEntry(name: ".env.production", posixPermissions: 0o100644, size: 1024, modifiedAt: nil)
        let row = { SFTPRow(entry: entry) }
        XCTAssertEqual(fit(.large, row).height, 56, accuracy: 0.5)
        let name = fit(.accessibility5) { Text(verbatim: "x").font(M.sans(15)).fixedSize() }
        let sub = fit(.accessibility5) { Text(verbatim: "x").font(M.mono(11.5)).fixedSize() }
        XCTAssertGreaterThanOrEqual(fit(.accessibility5, row).height, name.height + sub.height + 2 + 16 - 0.5)
    }

    /// 设置行：辅助功能档下右侧的值挪到标题下面（行变高），标题不再和它挤一行。
    func testInsetRowStacksValueAtAccessibilitySizes() {
        let withValue = { MInsetRow(label: "主机地址", value: "10.0.0.1") }
        let without = { MInsetRow(label: "主机地址") }
        XCTAssertEqual(fit(.xxxLarge, withValue).height, fit(.xxxLarge, without).height, accuracy: 0.5, "平时同一行")
        let value = fit(.accessibility3) { Text(verbatim: "10.0.0.1").font(M.sans(14)).fixedSize() }
        XCTAssertGreaterThanOrEqual(fit(.accessibility3, withValue).height,
                                    fit(.accessibility3, without).height + value.height - 0.5, "值在下一行")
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
