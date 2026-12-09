import Foundation

/// 语法高亮的配色角色：tree-sitter 的 capture 名（规则高亮用同一套名字）先归到角色，各端再按角色取色。
/// 两端共用这张表：Mac 的 `EditorTheme` 与 iOS 的 `MSyntaxPalette` 用同一组色值（深 = VS Code Dark+，浅 = Light+）。
nonisolated enum SyntaxColorRole: UInt8, CaseIterable, Sendable {
    case keyword
    case storageType
    case string
    case stringEscape
    case number
    case function
    case variable
    case constant
    case type
    case comment
    case punctuation
    /// 有 capture 但不属于上面任何一类。Mac 编辑器给它一个默认色，iOS 用正文色。
    case other

    /// (深色外观, 浅色外观) 的 sRGB 色值。
    var hex: (dark: UInt32, light: UInt32) {
        switch self {
        case .keyword:      (0xC586C0, 0x0000FF)
        case .storageType:  (0x569CD6, 0x0000FF)
        case .string:       (0xCE9178, 0xA31515)
        case .stringEscape: (0xD7BA7D, 0xEE0000)
        case .number:       (0xB5CEA8, 0x098658)
        case .function:     (0xDCDCAA, 0x795E26)
        case .variable:     (0x9CDCFE, 0x001080)
        case .constant:     (0x4FC1FF, 0x0070C1)
        case .type:         (0x4EC9B0, 0x267F99)
        case .comment:      (0x6A9955, 0x008000)
        case .punctuation:  (0xD4D4D4, 0x000000)
        case .other:        (0xE8EAEF, 0x3B3B3B)
        }
    }

    /// capture 名 → 角色。capture 常带点分的子类（`keyword.function`、`function.method`），按语义归类。
    static func role(for capture: String) -> SyntaxColorRole {
        func matches(_ name: String) -> Bool { capture == name || capture.hasPrefix(name + ".") }
        if matches("keyword") || capture == "conditional" || capture == "repeat" ||
            capture == "storage.modifier" {
            return .keyword
        }
        if capture == "storage.type" || capture == "boolean" || capture == "constant.builtin.boolean" {
            return .storageType
        }
        if capture == "string.escape" { return .stringEscape }
        if matches("string") { return .string }
        if matches("number") || capture == "constant.numeric" { return .number }
        if matches("function") { return .function }
        if matches("variable") || capture == "property" || capture == "field" ||
            capture == "attribute" || capture == "tag.attribute" {
            return .variable
        }
        if matches("constant") { return .constant }
        if matches("type") || capture == "class" || capture == "interface" ||
            capture == "namespace" || capture == "module" {
            return .type
        }
        if matches("comment") { return .comment }
        if matches("punctuation") || capture == "operator" { return .punctuation }
        if capture == "tag.name" { return .storageType }
        return .other
    }
}
