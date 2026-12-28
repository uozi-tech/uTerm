import AppKit
import SwiftUI
import UDesignKit

/// 管理类窗口（设置、密钥、分组…）自绘的扁平标题栏：38pt 高，标题居中，空白处拖动窗口，底部一条 1pt 线。
/// 左侧留给红绿灯。标题太长时在两侧让位之间截断。
struct WindowTitleBar: View {
    let title: String
    var symbol: String?

    var body: some View {
        AppKitHost { WindowTitleBarView(title: title, symbol: symbol) }.frame(height: WindowTitleBarView.height)
    }
}

final class WindowTitleBarView: NSView {
    static let height: CGFloat = 38

    private let drag: NSView
    /// 纯展示，不接鼠标：否则会截走标题栏上的双击（缩放）和拖动。
    private let caption = PassthroughView()
    private let icon: UDSymbolView?
    private let text: UDLabel
    private let line: NSView?

    init(title: String, symbol: String? = nil, fill: NSColor = WS.panelNSColor, separator: Bool = true) {
        drag = WindowDragHandle.DragView(fill: fill)
        icon = symbol.map { UDSymbolView($0, size: 12, color: UDNSColor.accentInk) }
        text = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        line = separator ? FillView(UDNSColor.border) : nil
        super.init(frame: .zero)
        for view in [drag, caption, line].compactMap({ $0 }) { addSubview(view) }
        for view in [icon, text].compactMap({ $0 }) { caption.addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // 直接摆位置：窗口里只要有一处用约束，系统就给每个控件都建一套，打开跟着变慢。
    override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        drag.place(bounds)
        line?.place(NSRect(x: 0, y: 0, width: bounds.width, height: 1))
        let mark = icon?.intrinsicContentSize ?? .zero, gap: CGFloat = icon == nil ? 0 : 9, size = text.intrinsicContentSize
        // 左边 80pt 是红绿灯。
        let width = min(ceil(size.width) + mark.width + gap, max(0, bounds.width - 160)), height = max(mark.height, size.height)
        caption.place(NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - height) / 2).rounded(), width: width, height: height))
        let isRightToLeft = userInterfaceLayoutDirection == .rightToLeft
        icon?.place(NSRect(x: isRightToLeft ? width - mark.width : 0, y: ((height - mark.height) / 2).rounded(), width: mark.width, height: mark.height))
        text.place(text.frame(forAlignmentRect: NSRect(x: isRightToLeft ? 0 : mark.width + gap, y: ((height - size.height) / 2).rounded(), width: max(0, width - mark.width - gap), height: size.height)))
    }
}

/// 只给人看的内容，鼠标穿过去。
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
