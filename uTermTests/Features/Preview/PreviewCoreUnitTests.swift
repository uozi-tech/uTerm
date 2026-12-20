import AppKit
import SwiftUI
import XCTest
@testable import uTerm

final class MarkdownImageLayoutTests: XCTestCase {
    func testSmallBadgeKeepsIntrinsicSize() {
        let size = MarkdownImageLayout.displaySize(
            intrinsic: CGSize(width: 105, height: 20),
            availableWidth: 1_000)

        XCTAssertEqual(size.width, 105)
        XCTAssertEqual(size.height, 20)
    }

    func testWideImageScalesDownToAvailableWidth() {
        let size = MarkdownImageLayout.displaySize(
            intrinsic: CGSize(width: 1_200, height: 600),
            availableWidth: 600)

        XCTAssertEqual(size.width, 600)
        XCTAssertEqual(size.height, 300)
    }

    func testTallImageScalesDownToMaximumHeight() {
        let size = MarkdownImageLayout.displaySize(
            intrinsic: CGSize(width: 400, height: 1_000),
            availableWidth: 800)

        XCTAssertEqual(size.width, 208)
        XCTAssertEqual(size.height, 520)
    }
}

/// Markdown 标签顶上的「预览 / 编辑」切换：二选一，默认预览，存着认不出的值也退回预览。
final class MarkdownViewModeTests: XCTestCase {
    func testDefaultsToPreview() {
        XCTAssertEqual(MarkdownViewMode.stored(nil), .preview)
        XCTAssertEqual(MarkdownViewMode.stored("split"), .preview, "旧值、坏值都退回预览")
    }

    func testRoundTripsTheStoredChoice() {
        for mode in MarkdownViewMode.allCases {
            XCTAssertEqual(MarkdownViewMode.stored(mode.rawValue), mode)
        }
    }
}

// 改造前这里还有一条 `test_tabBarBackground_matches_editor_background_in_dark_mode`：
// 预览区自绘的标签条把底色调成 `EditorTheme.background`，好和下方编辑器无缝衔接。
// 标签条现在由共享组件 `UPaneGroupArea` 画，底色统一成 `UD.panel`（与 uTable 的
// 编辑组一致），那条断言的对象已经不存在。
@MainActor
final class PreviewTabMenuTests: XCTestCase {
    func test_contextMenuCloseTargets_followTabOrderAndScope() {
        let first = UUID()
        let target = UUID()
        let third = UUID()
        let fourth = UUID()
        let ordered = [first, target, third, fourth]

        XCTAssertEqual(
            PreviewTabMenuPlanner.closeTargets(
                for: .selected, targetID: target, orderedIDs: ordered),
            [target])
        XCTAssertEqual(
            PreviewTabMenuPlanner.closeTargets(
                for: .others, targetID: target, orderedIDs: ordered),
            [first, third, fourth])
        XCTAssertEqual(
            PreviewTabMenuPlanner.closeTargets(
                for: .tabsToRight, targetID: target, orderedIDs: ordered),
            [third, fourth])
        XCTAssertEqual(
            PreviewTabMenuPlanner.closeTargets(
                for: .all, targetID: target, orderedIDs: ordered),
            ordered)
    }

    func test_contextMenuCloseTargets_areEmptyForMissingTarget() {
        XCTAssertTrue(
            PreviewTabMenuPlanner.closeTargets(
                for: .all,
                targetID: UUID(),
                orderedIDs: [UUID(), UUID()])
                .isEmpty)
    }
}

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

    /// 行高和常规体一样：14 配 21 不变。
    func test_line_height_matches_the_regular_face() {
        let layout = NSLayoutManager()
        XCTAssertEqual(layout.defaultLineHeight(for: ReadingFont.nsFont(size: 14, languages: ["zh-Hans"])),
                       layout.defaultLineHeight(for: .systemFont(ofSize: 14)), accuracy: 0.01)
    }
}

final class RecentFileEntryTests: XCTestCase {

    func test_codable_roundtrip() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let e = RecentFileEntry(remotePath: "/etc/nginx.conf",
                                kindTag: "code:nginx",
                                lastOpenedAt: now)
        let data = try JSONEncoder().encode(e)
        let decoded = try JSONDecoder().decode(RecentFileEntry.self, from: data)
        XCTAssertEqual(decoded, e)
    }

    func test_idIsRemotePath_forUniqueness() {
        let a = RecentFileEntry(remotePath: "/a", kindTag: "x", lastOpenedAt: .now)
        let b = RecentFileEntry(remotePath: "/a", kindTag: "y", lastOpenedAt: .now)
        XCTAssertEqual(a.id, b.id)   // 路径相同则 id 相同（同条目）
    }
}

@MainActor
final class MarkdownCoreSmokeTests: XCTestCase {
    func test_lays_out_and_draws_a_frame() throws {
        try MarkdownCoreSmokeProbe.verifyFrameDraw()
    }
}
