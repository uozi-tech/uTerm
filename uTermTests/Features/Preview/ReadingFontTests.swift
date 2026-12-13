import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// 记录正文与工具行的字（2026-12-12 用户报「字体偏粗」）：拉丁字母 SF 380；中文用过苹方细体，同日用户报「太轻」，
/// 退回苹方常规。
/// 屏幕上的字本来就不做平滑（文字层是 A8 遮罩，读过真实图层的位图），粗细只能靠字重。
@MainActor
final class ReadingFontTests: XCTestCase {
    private func variationWeight(_ font: NSFont) -> CGFloat? {
        let variation = CTFontCopyVariation(font as CTFont) as? [NSNumber: NSNumber]
        return variation?[NSNumber(value: 0x7767_6874)].map { CGFloat($0.doubleValue) }
    }

    private func face(of character: String, in font: NSFont) -> String {
        CTFontCopyPostScriptName(CTFontCreateForString(font as CTFont, character as CFString, CFRange(location: 0, length: 1))) as String
    }

    func test_latin_is_sf_at_380_and_chinese_is_the_regular_face() {
        let font = ReadingFont.nsFont(size: 14, languages: ["zh-Hans"])
        XCTAssertEqual(font.pointSize, 14)
        XCTAssertEqual(variationWeight(font), 380)
        XCTAssertEqual(face(of: "中", in: font), "PingFangSC-Regular")
        XCTAssertEqual(face(of: "A", in: font), CTFontCopyPostScriptName(font as CTFont) as String, "拉丁字母不走后备字体")
    }

    func test_cjk_face_follows_the_preferred_language() {
        XCTAssertEqual(face(of: "中", in: ReadingFont.nsFont(size: 14, languages: ["zh-Hant-TW"])), "PingFangTC-Regular")
        XCTAssertEqual(face(of: "中", in: ReadingFont.nsFont(size: 14, languages: ["en-US"])), "PingFangSC-Regular")
        XCTAssertEqual(face(of: "한", in: ReadingFont.nsFont(size: 14, languages: ["ko-KR"])), "AppleSDGothicNeo-Regular")
    }

    /// 行高和常规体一样：14 配 21 不变（`MarkdownSelectableTextTests.test_transcript_is_roomier_than_the_side_chat`）。
    func test_line_height_matches_the_regular_face() {
        let layout = NSLayoutManager()
        XCTAssertEqual(layout.defaultLineHeight(for: ReadingFont.nsFont(size: 14, languages: ["zh-Hans"])),
                       layout.defaultLineHeight(for: .systemFont(ofSize: 14)), accuracy: 0.01)
    }

    /// 加粗的字不能还是 380：粗体去掉字重和后备字体，回到系统粗体。
    func test_bold_text_is_really_bold() throws {
        let environment = EnvironmentValues()
        var style = MarkdownStyle.transcript
        style.bodyFont = ReadingFont.font(size: 14)
        let textKit = MarkdownTextKitStyle(style, environment: environment)
        let built = MarkdownAttributedBuilder.build(Array(Document(parsing: "正文 **加粗** 结尾").blockChildren), style: textKit)
        let string = built.text.string as NSString
        let body = try XCTUnwrap(built.text.attribute(.font, at: string.range(of: "正文").location, effectiveRange: nil) as? NSFont)
        let bold = try XCTUnwrap(built.text.attribute(.font, at: string.range(of: "加粗").location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(variationWeight(body), 380)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertNotEqual(face(of: "加", in: bold), "PingFangSC-Regular")
        XCTAssertGreaterThan(variationWeight(bold) ?? 700, 600)
    }
}
