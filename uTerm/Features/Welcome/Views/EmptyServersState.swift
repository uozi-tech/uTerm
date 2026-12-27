import AppKit
import SwiftUI
import UDesignKit

/// 还没有任何主机时的空态：点阵与微光打底，标志、字标、提示符、「新建主机」和导入入口居中。
final class EmptyServersState: NSView {
    init(onNewServer: @escaping () -> Void) {
        super.init(frame: .zero)
        fill(with: Backdrop())
        let logo = NSHostingView(rootView: ULogo(size: 84))
        let newHost = UDButtonView(String(localized: "新建主机"), systemImage: "plus", onPress: onNewServer)
        let hint = ImportHint()
        let stack = NSStackView(views: [logo, Self.wordmark(), Self.prompt(), newHost, hint])
        stack.orientation = .vertical
        stack.spacing = 18
        stack.setCustomSpacing(10, after: stack.arrangedSubviews[1])
        stack.setCustomSpacing(36, after: stack.arrangedSubviews[2])
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            stack.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func wordmark() -> NSView {
        let font = NSFont.systemFont(ofSize: 36, weight: .thin)
        let text = NSMutableAttributedString(string: "u", attributes: [.font: font, .foregroundColor: UDNSColor.text, .kern: -1.2])
        text.append(NSAttributedString(string: "Term", attributes: [.font: font, .foregroundColor: UDNSColor.accentInk, .kern: -1.2]))
        return NSTextField(labelWithAttributedString: text)
    }

    /// `~ ssh user@host` 加一个静止的光标。
    private static func prompt() -> NSView {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let text = NSMutableAttributedString(string: "~ ssh user@host", attributes: [.font: font, .foregroundColor: UDNSColor.text3])
        text.addAttribute(.foregroundColor, value: UDNSColor.text2, range: NSRange(location: 2, length: 3))
        let row = UDDialogStack.row([NSTextField(labelWithAttributedString: text), FillView(UDNSColor.accentInk).pinned(width: 6, height: 13)], spacing: 4)
        // 终端里的一行，从右到左的界面语言下也从左往右排。
        row.userInterfaceLayoutDirection = .leftToRight
        return row
    }

    private final class ImportHint: HoverRow {
        init() {
            let path = "~/.ssh/config"
            let sentence = String(localized: "或拖拽 \(path) 到此处导入")
            super.init(sentence) { AppWindowOpener()(id: "import") }
            let text = NSMutableAttributedString(string: sentence, attributes: UDTextStyle.note.attributes(color: UDNSColor.text3))
            text.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), range: (sentence as NSString).range(of: path))
            let label = NSTextField(labelWithAttributedString: text)
            label.setAccessibilityElement(false)
            fill(with: label, insets: NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8))
        }
    }

    /// 点阵按 22pt 一格铺、向外淡出，中间一团强调色微光。
    private final class Backdrop: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            NSGradient(starting: UDNSColor.accentInk.withAlphaComponent(0.10), ending: UDNSColor.accentInk.withAlphaComponent(0))?
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: 240, options: [])
            let step: CGFloat = 22, side: CGFloat = 1.5, reach: CGFloat = 320
            for y in stride(from: step / 2, to: bounds.height, by: step) where abs(y - center.y) < reach {
                for x in stride(from: step / 2, to: bounds.width, by: step) {
                    let distance = hypot(x - center.x, y - center.y)
                    guard distance < reach else { continue }
                    let fade = distance < reach / 2 ? 1 : 2 - distance / (reach / 2)
                    NSColor.labelColor.withAlphaComponent(0.05 * fade).setFill()
                    NSBezierPath(ovalIn: NSRect(x: x, y: y, width: side, height: side)).fill()
                }
            }
        }
    }
}
