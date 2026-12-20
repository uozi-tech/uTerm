import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 端口框的输入规则：全角数字（中文 / 日文输入法）要换成半角，否则显示「８０８０」却解不出端口。
final class ForwardEditorPortInputTests: XCTestCase {
    func testKeepsAsciiDigits() {
        XCTAssertEqual(ForwardEditorDraft.portDigits("8080"), "8080")
    }

    func testConvertsFullWidthDigitsToAscii() {
        let digits = ForwardEditorDraft.portDigits("８０８０")
        XCTAssertEqual(digits, "8080")
        XCTAssertEqual(Int(digits), 8080)
    }

    func testDropsNonDigitsIncludingOtherScriptNumerals() {
        // 「٣」（阿拉伯-印度数字）和「五」`Character.isNumber` 都放过，`Int(…)` 却解不出来。
        XCTAssertEqual(ForwardEditorDraft.portDigits("80 80"), "8080")
        XCTAssertEqual(ForwardEditorDraft.portDigits("٣五22"), "22")
        XCTAssertEqual(ForwardEditorDraft.portDigits("abc"), "")
    }

    func testDoesNotTruncateLongInput() {
        // 超出范围的端口交给校验报错，不在输入时悄悄截断。
        XCTAssertEqual(ForwardEditorDraft.portDigits("123456"), "123456")
    }
}

final class PortForwardCommandPreviewStyleTests: XCTestCase {
    private func sRGB(_ color: Color, _ appearance: NSAppearance.Name) -> (Double, Double, Double) {
        var out: (Double, Double, Double) = (0, 0, 0)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
            out = (Double(resolved.redComponent),
                   Double(resolved.greenComponent),
                   Double(resolved.blueComponent))
        }
        return out
    }

    @MainActor
    func testCommandPreviewBackgroundFollowsWindowAppearance() {
        let light = sRGB(ForwardEditorSheet.commandPreviewBackground, .aqua)
        let dark = sRGB(ForwardEditorSheet.commandPreviewBackground, .darkAqua)

        XCTAssertGreaterThan(light.0 + light.1 + light.2, 2.2,
                             "Light mode command preview should use a light code surface.")
        XCTAssertLessThan(dark.0 + dark.1 + dark.2, 0.6,
                          "Dark mode command preview should stay on a dark surface.")
    }
}
