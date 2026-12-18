import Foundation

// Metal 文档宿主（`MarkdownDocumentView`，两端）给用处留的几个通用口子：右键菜单按点到的地方追加项、
// 悬停在某一段上时右上角露一个小图标。宿主不认识用处，只按源码里的字节问。

/// 右键菜单里用处追加的一项。
struct MarkdownMenuItem {
    let title: String
    let action: () -> Void
}

/// 指针停在这几段里的某一段上时，在那一段的右上角露一个小图标（Mac：聊天里你说的话「点击编辑」的铅笔）。
/// 只是提示，不接点击（点击照常交给页面）。
nonisolated struct MarkdownRowAccessory: Equatable, Sendable {
    /// 源码里的几段，按顺序（宿主按位置二分找指针下面那一段）。
    var ranges: [Range<Int>]
    /// SF Symbols 的名字。
    var symbol: String
    /// 悬停提示。
    var help: String
}
