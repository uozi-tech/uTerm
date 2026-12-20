import AppKit
import SwiftUI
import XCTest
@testable import uTerm

final class ConnectionStatusDisplayTests: XCTestCase {
    func testIdle() {
        let d = ConnectionStatusDisplay(state: .idle)
        XCTAssertEqual(d.tint, .neutral)
        XCTAssertEqual(d.label, "未连接")
    }
    func testConnecting() {
        let d = ConnectionStatusDisplay(state: .connecting)
        XCTAssertEqual(d.tint, .warning)
        XCTAssertEqual(d.label, "连接中")
    }
    func testConnected() {
        let d = ConnectionStatusDisplay(state: .connected)
        XCTAssertEqual(d.tint, .success)
        XCTAssertEqual(d.label, "已连接")
    }
    func testDisconnected() {
        let d = ConnectionStatusDisplay(state: .disconnected)
        XCTAssertEqual(d.tint, .caution)
        XCTAssertEqual(d.label, "已断开")
    }
    func testFailed() {
        let d = ConnectionStatusDisplay(state: .failed("boom"))
        XCTAssertEqual(d.tint, .error)
        XCTAssertEqual(d.label, "连接失败")
    }
}

/// 比容器还宽的子视图要按容器宽折行，不能按理想宽度摆出去溢出容器。
@MainActor
final class FlowLayoutTests: XCTestCase {
    private let longLabel = String(repeating: "很长的标签文字 ", count: 12)

    private func height(of root: some View, width: CGFloat) -> CGFloat {
        let host = NSHostingController(rootView: root)
        return host.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    func testOversizedSubviewWrapsWithinTheContainerWidth() {
        let oneLine = height(of: FlowLayout(spacing: 6) { Text(verbatim: "短") }, width: 120)
        let wrapped = height(of: FlowLayout(spacing: 6) { Text(verbatim: longLabel) }, width: 120)
        // 旧实现按 `.unspecified` 量：长标签只占一行高、宽度溢出；按容器宽量就会折成好几行。
        XCTAssertGreaterThan(wrapped, oneLine * 2, "长标签应在 120pt 宽里折行")
    }

    func testSubviewsThatFitKeepTheirIdealSizeOnOneRow() {
        let oneChip = height(of: FlowLayout(spacing: 6) { Text(verbatim: "a") }, width: 400)
        let threeChips = height(of: FlowLayout(spacing: 6) {
            Text(verbatim: "a"); Text(verbatim: "b"); Text(verbatim: "c")
        }, width: 400)
        XCTAssertEqual(threeChips, oneChip, accuracy: 0.5, "放得下的几个标签仍在同一行")
    }
}

@MainActor
final class ULogoTests: XCTestCase {
    func test_default_size_is_32() {
        let logo = ULogo()
        XCTAssertEqual(logo.size, 32)
    }

    func test_custom_size_propagates() {
        for s: CGFloat in [16, 32, 64, 96, 256] {
            XCTAssertEqual(ULogo(size: s).size, s)
        }
    }

    func test_asset_exists_in_main_bundle() {
        let img = NSImage(named: "ULogoMark")
        XCTAssertNotNil(img, "ULogoMark imageset 必须在 main bundle 内（asset catalog 加入构建）")
    }
}
