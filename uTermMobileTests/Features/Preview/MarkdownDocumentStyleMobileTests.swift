import UDesignKit
import UIKit
import XCTest
@testable import uTermMobile

/// 每处的气泡都是 `UD.fillSoft`（同 Mac 的 `MarkdownDocumentStyleTests`）。
@MainActor
final class MarkdownDocumentStyleMobileTests: XCTestCase {
    func testEveryBubbleIsTheSameSoftFill() {
        let styles: [(String, MarkdownDocumentStyle)] = [
            ("会话记录", .transcript), ("Agent", .mobileAgent), ("控制台", .consoleMobile), ("计划卡片", .consoleCard()),
            ("文件预览", .preview),
        ]
        func rgba(_ color: UIColor, _ look: UIUserInterfaceStyle) -> [Int] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.resolvedColor(with: UITraitCollection(userInterfaceStyle: look)).getRed(&r, green: &g, blue: &b, alpha: &a)
            return [r, g, b, a].map { Int(($0 * 255).rounded()) }
        }
        for look in [UIUserInterfaceStyle.light, .dark] {
            for (use, style) in styles {
                XCTAssertEqual(rgba(style.colors.bubble, look), rgba(UIColor(UD.fillSoft), look),
                               "\(use)（\(look == .dark ? "深" : "浅")）的气泡不是 UD.fillSoft")
            }
        }
    }
}
