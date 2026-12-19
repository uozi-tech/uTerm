import UDesignKit
import UIKit
import XCTest
@testable import uTermMobile

/// 每处的气泡都是 `UD.fillSoft`，代码块没有底，气泡里的行内代码和气泡分得开（同 Mac 的 `MarkdownDocumentStyleTests`）。
@MainActor
final class MarkdownDocumentStyleMobileTests: XCTestCase {
    func testEveryUseHasTheSameBubbleAndNoGrayCodeBlocks() {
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
                let colors = style.colors, surface = rgba(colors.surface, look)
                XCTAssertEqual(rgba(colors.codeBlock, look), surface, "\(use) 的代码块有底色")
                func over(_ color: UIColor) -> Int {
                    let top = rgba(color, look), a = Double(top[3]) / 255
                    return Int((Double(top[0]) * a + Double(surface[0]) * (1 - a)).rounded())
                }
                XCTAssertGreaterThanOrEqual(abs(over(colors.codeBackground) - over(colors.bubble)), 6, "\(use) 气泡里的行内代码和气泡分不开")
            }
        }
    }
}
