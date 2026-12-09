// uTerm/Editor/EditorTheme.swift
import AppKit

/// 编辑器配色单点真相。**随 app 外观切换**：深色背景跟工作区基底一致，浅 = VS Code Light+。
/// 与 AppTheme.Palette 隔离 —— 编辑器色域闭环（17 token），混进全局会污染。
///
/// 实现：每个 token 是动态 `NSColor(name:dynamicProvider:)`，按当前绘制外观解析。
/// 因此所有 consumer（scrollView.backgroundColor / textColor / 文本 `.foregroundColor`
/// 属性 / gutter 在 draw() 内取色 / selection / caret）都随窗口 effectiveAppearance
/// **自动重解析**——AppKit 在外观变化时重绘视图、重算动态色，无需重跑高亮。
/// 唯一例外是 CAShapeLayer 的 CGColor 快照（见 `ActiveLineOverlay`，它自己重设）。
nonisolated enum EditorTheme {

    /// 把 (深 hex, 浅 hex)[+alpha] 合成随外观切换的动态 NSColor。
    /// 闭包只捕获 UInt32/CGFloat（Sendable），不捕获 NSColor —— Swift6 strict 安全。
    private static func dyn(_ darkHex: UInt32, _ lightHex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let h = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkHex : lightHex
            return NSColor(srgbRed: CGFloat((h >> 16) & 0xFF) / 255,
                           green: CGFloat((h >> 8) & 0xFF) / 255,
                           blue: CGFloat(h & 0xFF) / 255,
                           alpha: alpha)
        }
    }

    // MARK: 内容表面（深 = Workspace bg / 浅 VS Code Light）
    /// 编辑器内容背景 = 卡面色：Dark #1C1C1E（`UD.panel`）/ Light #FFFFFF。预览正文直接铺在
    /// 工作区内容卡上，纯黑会在暗夜成一块黑底（与终端底同改）。
    static let background = dyn(0x1C1C1E, 0xFFFFFF)
    /// 编辑器默认（未高亮）文字色。Dark #CCCCCC / Light #3B3B3B。
    static let foreground = dyn(0xCCCCCC, 0x3B3B3B)

    // MARK: 字体（与终端共用设置默认值）
    static let textFontName = TerminalSettings.fontName
    static let textFontSize = CGFloat(TerminalSettings.fontSize)

    @MainActor
    static func textFont(fontName: String = textFontName,
                         fontSize: CGFloat = textFontSize) -> NSFont {
        if fontName == textFontName {
            return TerminalSettings.textFont(ofSize: fontSize)
        }
        return NSFont(name: fontName, size: fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    // MARK: 选中 / 光标 / 当前行
    static let selectionBg       = dyn(0x264F78, 0xADD6FF)            // 浅色用 VS Code 选区蓝
    static let caret             = dyn(0xAEAFAD, 0x000000)            // 浅色深 caret
    static let activeLineBg      = dyn(0xFFFFFF, 0x000000, 0.04)      // 深=白叠加 / 浅=黑叠加
    static let sameWordOutline   = dyn(0x575B61, 0xB5B5B5)
    static let findMatchBg       = dyn(0x613A14, 0xA8AC94)
    static let findMatchActiveBg = dyn(0xEA5C00, 0xEA5C00, 0.40)
    static let findMatchBorder   = dyn(0xF38518, 0xF38518)

    static func selectionBackground(dark: Bool) -> NSColor {
        var resolved = selectionBg
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            resolved = selectionBg.usingColorSpace(.sRGB) ?? selectionBg
        }
        return resolved
    }

    // MARK: 语法高亮（capture name → color）。色值与归类在共享的 `SyntaxColorRole`（iOS 同一套）。
    private static func dyn(_ role: SyntaxColorRole) -> NSColor {
        dyn(role.hex.dark, role.hex.light)
    }

    static let synKeyword        = dyn(.keyword)
    static let synStorageType    = dyn(.storageType)
    static let synString         = dyn(.string)
    static let synStringEscape   = dyn(.stringEscape)
    static let synNumber         = dyn(.number)
    static let synFunction       = dyn(.function)
    static let synVariable       = dyn(.variable)
    static let synConstant       = dyn(.constant)
    static let synType           = dyn(.type)
    static let synComment        = dyn(.comment)
    static let synPunctuation    = dyn(.punctuation)
    static let synDefault        = dyn(.other)

    /// tree-sitter capture name → 颜色。
    static func color(for capture: String) -> NSColor {
        color(for: SyntaxColorRole.role(for: capture))
    }

    static func color(for role: SyntaxColorRole) -> NSColor {
        switch role {
        case .keyword:      synKeyword
        case .storageType:  synStorageType
        case .string:       synString
        case .stringEscape: synStringEscape
        case .number:       synNumber
        case .function:     synFunction
        case .variable:     synVariable
        case .constant:     synConstant
        case .type:         synType
        case .comment:      synComment
        case .punctuation:  synPunctuation
        case .other:        synDefault
        }
    }
}
