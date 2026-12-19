import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// 文档的颜色只有一份（`MarkdownDocumentStyle.Colors.document(on:)`）：每处的气泡都是 `UD.fillSoft`，各处只有底色不同。
@MainActor
final class MarkdownDocumentStyleTests: XCTestCase {
    private static func rgba(_ color: NSColor, _ name: NSAppearance.Name) -> [Int] {
        var result: [Int] = []
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let rgb = color.usingColorSpace(.sRGB)!
            result = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent].map { Int(($0 * 255).rounded()) }
        }
        return result
    }

    func testEveryBubbleIsTheSameSoftFill() {
        let styles: [(String, MarkdownDocumentStyle)] = [
            ("会话记录", .transcript), ("侧栏 Agent", .agentSidebar), ("终端 Agent", .terminalAgent), ("控制台", .console),
            ("计划卡片", .consoleCard()), ("文件预览", .preview),
        ]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let soft = Self.rgba(NSColor(UD.fillSoft), name)
            for (use, style) in styles {
                XCTAssertEqual(Self.rgba(style.colors.bubble, name), soft, "\(use)（\(name.rawValue)）的气泡不是 UD.fillSoft")
            }
        }
    }

    /// 两端的生产代码里只有共用那一处定气泡色。
    func testOnlyTheSharedPaletteSetsTheBubble() throws {
        let root = DefaultsKeyLintTests.repoRoot.path + "/"
        var places: [String] = []
        for file in try DefaultsKeyLintTests.productionSwiftFiles() {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            where line.contains("colors.bubble =") || line.contains("bubble: MarkdownPlatformColor(") || line.contains("bubble: NSColor(")
                || line.contains("bubble: UIColor(") {
                places.append(file.path.replacingOccurrences(of: root, with: ""))
            }
        }
        XCTAssertEqual(places, ["uTerm/Features/Markdown/MarkdownDocumentStyle.swift"], "气泡的颜色只在 `Colors.document(on:)` 里定")
    }

    /// 一栏占满（卡片里的一段字）：视图多宽就多宽。
    func testACardTextFillsItsWidth() {
        let style = MarkdownDocumentStyle.consoleCard()
        XCTAssertNil(style.columnWidth)
        XCTAssertEqual(style.columnWidth(in: 1_200), 1_200)
        XCTAssertEqual(MarkdownDocumentStyle.console.columnWidth(in: 1_200), 760)
    }
}
