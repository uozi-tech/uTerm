import CoreGraphics
import Foundation

// Metal 文档宿主（`MarkdownDocumentView`，两端）给用处留的几个通用口子：右键菜单按点到的地方追加项、
// 可点的框（悬停露小图标、单击交给用处）。宿主不认识用处，只按源码里的字节问。

/// 右键菜单里用处追加的一项。
struct MarkdownMenuItem {
    let title: String
    let action: () -> Void
}

/// 可点的框：源码里的几段各有一个框，框的位置由用处按那一段在一栏里占的那一条（`band`：一栏宽，上下是核心的
/// `range_place`：那一段第一块的上沿到最后一块的下沿）算（聊天：你说的话那个右对齐的气泡）。段不要带结尾的空行
/// （落在下一块或文档末尾的空块上，下沿就不对了）。指针在框里时右上角露一个小图标；在框里单击（按下时没有选区、没拖动）
/// 交给 `onBoxClick`。点在框外的空白、点只为取消选区，都不算；页面上有选区时没有框。
nonisolated struct MarkdownRowBoxes: Sendable {
    nonisolated struct Box: Sendable {
        /// 源码里的那一段。
        var range: Range<Int>
        /// 那一段的一条（页面坐标）→ 框。
        var frame: @Sendable (_ band: CGRect) -> CGRect
    }

    /// 按在源码里的位置排着（宿主按位置二分）。
    var boxes: [Box]
    /// SF Symbols 的名字（空 = 不露图标）。
    var symbol: String
    /// 悬停提示。
    var help: String
}

/// 宿主记着的框：文档变了、用处说变了（`refreshRowBoxes`）才重新要；那几段的上下按排版版本作废。
nonisolated struct MarkdownRowBoxCache {
    let generation: Int
    var revision: Int
    let boxes: MarkdownRowBoxes?
    var places: [Int: (top: Double, bottom: Double)] = [:]
}
