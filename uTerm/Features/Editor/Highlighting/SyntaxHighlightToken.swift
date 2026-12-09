import Foundation

/// 一段要上色的文字：位置（UTF-16，同 `NSRange`）+ tree-sitter 的 capture 名（规则高亮也用同一套名字）。
/// 两端共用；颜色由各端按 `SyntaxColorRole` 取。
nonisolated struct SyntaxHighlightToken: Sendable, Equatable {
    let range: NSRange
    let captureName: String
}
