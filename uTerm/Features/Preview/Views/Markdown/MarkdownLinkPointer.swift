#if canImport(AppKit)
import AppKit
#endif
import SwiftUI

/// Markdown 正文里的链接（网址、控制台里可点的路径）悬停时换成手形光标（Mac）。
///
/// 链接是 `Text` 里的一段（`AttributedString.link`），SwiftUI 不会为它换光标，也不告诉我们它画在哪里。所以把链接那几段
/// 打上自定义标记（`MarkdownLinkMark`）拼成一个 `Text`，画的时候（`MarkdownLinkRenderer`）顺手记下带标记的那几段的位置。
/// 鼠标进到这一段时，文字上面盖一层 `MarkdownLinkPointerView`，只在鼠标移到链接上时认领这一点，换成手形；点按、拖选、滚动照常落到文字上。
/// 没有链接的段落照旧是一个普通的 `Text`，不挂这些。iOS 上只拼 `Text`。
///
/// 不能在文字外面挂 `pointerStyle`：可选中的文字（`.textSelection(.enabled)`）在最里层自带 I 形指针，SwiftUI 取最里层
/// 那个，外面挂的不起作用。盖在上面的一层是另一支，命中它就用它的。
nonisolated struct MarkdownLinkMark: TextAttribute {}

enum MarkdownLinkText {
    /// 有没有链接。
    static func hasLinks(_ string: AttributedString) -> Bool {
        string.runs[\.link].contains { $0.0 != nil }
    }

    /// 同 `Text(string)`，只是链接那几段带 `MarkdownLinkMark`。
    static func text(_ string: AttributedString) -> Text {
        let runs = string.runs[\.link]
        // 拼成一个 `Text`：用 `Text` 的插值（`+` 已弃用）。插值出来的键是一串 `%@`，不能拿去文案目录里查，
        // 所以指定一张不存在的表：查不到就按原样排出各段。
        var pieces = LocalizedStringKey.StringInterpolation(literalCapacity: 0, interpolationCount: runs.count)
        for (link, range) in runs {
            let piece = Text(AttributedString(string[range]))
            pieces.appendInterpolation(link == nil ? piece : piece.customAttribute(MarkdownLinkMark()))
        }
        return Text(LocalizedStringKey(stringInterpolation: pieces), tableName: "MarkdownLinkText")
    }
}

/// 画的时候记下的链接位置（在 `Text` 自己的坐标里）。画是渲染的一部分，不能在这里改视图状态，所以放在一个引用里。
final class MarkdownLinkRects: @unchecked Sendable {
    var rects: [CGRect] = []

    func contains(_ point: CGPoint) -> Bool {
        rects.contains { $0.insetBy(dx: -1, dy: -2).contains(point) }
    }
}

/// 照常画每一行，顺手记下带 `MarkdownLinkMark` 的那几段的位置。
struct MarkdownLinkRenderer: TextRenderer {
    let box: MarkdownLinkRects

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        var rects: [CGRect] = []
        for line in layout {
            for run in line where run[MarkdownLinkMark.self] != nil {
                rects.append(run.typographicBounds.rect)
            }
            context.draw(line)
        }
        box.rects = rects
    }
}

extension View {
    /// 这段文字里有链接时：悬停在链接上换成手形光标（Mac）。
    func markdownLinkPointer(_ hasLinks: Bool) -> some View {
        modifier(MarkdownLinkPointer(enabled: hasLinks))
    }
}

private struct MarkdownLinkPointer: ViewModifier {
    let enabled: Bool
    @State private var box = MarkdownLinkRects()
    /// 鼠标在这一段里。盖的那层是一个 NSView，只在这时挂上：常挂着的话大文档会多出上万个（`MarkdownPreviewCostTests`）。
    @State private var hovering = false

    func body(content: Content) -> some View {
        #if os(macOS)
        if enabled {
            content
                .textRenderer(MarkdownLinkRenderer(box: box))
                .overlay {
                    if hovering {
                        MarkdownLinkPointerLayer(box: box)
                            .pointerStyle(.link)
                            .accessibilityHidden(true)
                    }
                }
                // 放在最外面：放在里层的话，盖上的那层认领了鼠标就算离开，会反复挂上、拿掉。
                .onHover { hovering = $0 }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if os(macOS)
private struct MarkdownLinkPointerLayer: NSViewRepresentable {
    let box: MarkdownLinkRects

    func makeNSView(context: Context) -> MarkdownLinkPointerView { MarkdownLinkPointerView(box: box) }
    func updateNSView(_ view: MarkdownLinkPointerView, context: Context) {}
}

/// 盖在文字上、只管换光标的一层：什么都不画，鼠标移动时落在链接上才算命中，别的事件一律让给下面的文字。
final class MarkdownLinkPointerView: NSView {
    /// 现在在处理的事件。测试里换成固定的。
    static var eventType: () -> NSEvent.EventType? = { NSApp.currentEvent?.type }

    private let box: MarkdownLinkRects

    init(box: MarkdownLinkRects) {
        self.box = box
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 和 `Text` 同一个坐标：原点在左上。
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        switch Self.eventType() {
        case .mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate:
            box.contains(convert(point, from: superview)) ? self : nil
        default:
            nil
        }
    }
}
#endif
