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

    init(title: String, symbol: String? = nil, fill: NSColor = WS.panelNSColor, separator: Bool = true) {
        super.init(frame: .zero)
        self.fill(with: WindowDragHandle.DragView(fill: fill))
        // 纯展示，不接鼠标：否则会截走标题栏上的双击（缩放）和拖动。
        let label = PassthroughView()
        let text = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        label.fill(with: symbol.map { UDDialogStack.row([UDSymbolView($0, size: 12, color: UDNSColor.accentInk), text], spacing: 9) } ?? text)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 80),
        ])
        guard separator else { return }
        let line = FillView.hairline()
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// 只给人看的内容，鼠标穿过去。
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
