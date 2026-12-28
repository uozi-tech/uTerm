import Foundation
import XCTest

/// 全仓源码 lint：`UD.accent` / `M.accent` 只当实心底。
///
/// 主蓝放在暗夜的深底上又暗又糊（对卡面只有 3.3:1），只当实心底、上面压白字；文字图标、淡底、描边各有一档配好的颜色
/// （暗夜的文字图标是亮一档的蓝）。颜色在 uAppKit 的 `UDColor` 里，要取对 token：
/// - 文字、图标、状态点、进度：`accentInk`；
/// - 选中 / 强调的淡底：`accentTint` / `accentSoft` / `rowSelected`；
/// - 聚焦、选中、拖放的描边：`accentLine`；
/// - 主操作按钮：`actionFill` + `actionInk`，或实心的 `accent` + 白字。
///
/// 纯文本扫描，不建窗、不 import uTerm。源码枚举复用 `GestureChainLintTests.swiftFiles()`（`uTerm/` + `uTermMobile/`）。
final class AccentUsageLintTests: XCTestCase {

    /// 不在「铺底」的写法里、但确实是拿去当实心底的几行（文件名 → 行里的特征）。
    private static let allowed: [(file: String, text: String)] = [
        ("MobileTheme.swift", "static var accent: Color { UD.accent }"),
        ("MComponents.swift", "case .primary: return ai ? M.aiAccent : M.accent"),
        ("ParallelRunChrome.swift", "systemImage: \"terminal\", tint: UD.accent"),
        ("DesignKitGallery.swift", "swatchRow([("),
        // `DetailButton` 主操作的实心底，上面是白字。
        ("HostDetailPanel.swift", "fill: NSColor(UD.accent)"),
        ("QuickCommandDetail.swift", "run.fill ="),
        ("RemoteMacsPane.swift", "fill: NSColor(UD.accent)"),
        // AppKit 画的勾选框实心底（`setFill`），上面是白勾。
        ("HostPickerList.swift", "NSColor(UD.accent)).setFill()"),
        // 输入框的光标与选区把手，和别的 `TextField` 从根视图 `.tint(M.accent)` 得到的一样。
        ("PlainTextEditor.swift", "editor.tintColor = UIColor(M.accent)"),
    ]

    private static let token = try! NSRegularExpression(pattern: #"\b(?:UD|M)\.accent\b"#)
    /// 铺底的写法：`.fill(…)`、`.background…`、系统实心控件的 `.tint(…)`、实心按钮的 `.shadow(…)`。
    private static let solidUse = try! NSRegularExpression(
        pattern: #"\.(?:fill|background|tint)\b[^\n]*\b(?:UD|M)\.accent\b(?!\.opacity)|\.shadow\([^\n]*\b(?:UD|M)\.accent\b"#)

    private static func matches(_ regex: NSRegularExpression, _ line: String) -> Bool {
        regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    private static func isOffending(_ line: String) -> Bool {
        matches(token, line) && !matches(solidUse, line)
    }

    func testAccentIsOnlyUsedAsSolidFill() throws {
        var offenders: [String] = []
        for file in try GestureChainLintTests.swiftFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), Self.isOffending(line) else { continue }
                if Self.allowed.contains(where: { $0.file == file.lastPathComponent && line.contains($0.text) }) { continue }
                offenders.append("\(file.lastPathComponent):\(index + 1)  \(trimmed)")
            }
        }
        XCTAssertTrue(offenders.isEmpty, """
            `accent` 只当实心底，下面这些拿它当文字 / 图标 / 淡底 / 描边了（\(offenders.count) 处），暗夜下看不清：
            \(offenders.joined(separator: "\n"))
            文字图标用 accentInk，淡底用 accentTint / accentSoft，描边用 accentLine，主操作用 actionFill + actionInk。
            """)
    }

    /// 自证：该拦的拦得住，实心底放得过。
    func testPatternTellsSolidFillFromInk() {
        for line in [".foregroundStyle(UD.accent)", "MIcon(name: \"plus\", size: 18, color: M.accent)",
                     ".strokeBorder(UD.accent, lineWidth: 1)", ".fill(UD.accent.opacity(0.14))",
                     "case .active: return UD.accent"] {
            XCTAssertTrue(Self.isOffending(line), line)
        }
        for line in [".background { Capsule().fill(UD.accent) }", ".fill(on ? UD.accent : UD.fillMed)",
                     ".buttonStyle(.glassProminent).tint(M.accent)", ".shadow(color: UD.accent.opacity(0.45), radius: 7)",
                     ".foregroundStyle(UD.accentInk)", ".fill(UD.accentTint)"] {
            XCTAssertFalse(Self.isOffending(line), line)
        }
    }
}
