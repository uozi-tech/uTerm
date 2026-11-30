import AppKit
import SwiftUI
import UDesignKit

/// 面板色 `UD.panel` 在深 / 浅外观下的 sRGB 值。
///
/// 终端底、编辑器 / 预览底、标题栏拖动手柄都要等于它（都坐在面板色的卡里），又各自写着一份 AppKit / 终端配色要的常量。
/// 用例都拿它比、不写死色值：2026-11-17 uAppKit 把暗夜面板从 #141414 调到 #1C1C1E，这三处没跟上，暗夜下终端
/// 比四周深一档（2026-11-30 user：「暗夜模式这个终端的背景色有点突兀」）。
enum PanelColorReference {
    static func rgb(dark: Bool) -> (red: Double, green: Double, blue: Double) {
        var out = (red: 0.0, green: 0.0, blue: 0.0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let color = NSColor(UD.panel).usingColorSpace(.sRGB)!
            out = (Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent))
        }
        return out
    }

    /// `#RRGGBB`（大写，同 `TerminalRGB.hex`）。
    static func hex(dark: Bool) -> String {
        let c = rgb(dark: dark)
        return String(format: "#%02X%02X%02X", Int((c.red * 255).rounded()), Int((c.green * 255).rounded()),
                      Int((c.blue * 255).rounded()))
    }
}
