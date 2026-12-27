import AppKit
import UDesignKit

/// 设置 · 终端里的预览：用终端的字体与配色画几行假输出（不建真的终端，避免起 PTY）。
///
/// 整块作为单个示意元素给读屏；示意的是终端画面，从右到左的界面语言下也不镜像（真终端同样不镜像）。
final class TerminalPreviewView: NSView {
    private static let inset = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
    private static let font = TerminalSettings.textFont(ofSize: CGFloat(TerminalSettings.fontSize))
    private static let lineGap = CGFloat(TerminalSettings.fontSize) * (TerminalSettings.lineHeight - 1)
    private static let rowHeight = ceil(font.ascender - font.descender + font.leading)

    /// 一段字和它的颜色：前景、前景的六成，或 ANSI 色号。
    private enum Ink { case plain, dim, ansi(Int) }
    private static let prompt: [(Ink, String)] = [(.ansi(2), "root@demo-server"), (.dim, ":"), (.ansi(4), "~"), (.dim, "$ ")]
    private static let lines: [[(Ink, String)]] = [
        prompt + [(.plain, "ls -la")],
        [(.ansi(6), "drwxr-xr-x"), (.plain, "  4 root  staff   128 May 25 14:22 "), (.ansi(4), "src")],
        [(.ansi(6), "-rw-r--r--"), (.plain, "  1 root  staff  2480 May 25 12:08 "), (.plain, "README.md")],
        prompt + [(.plain, "echo \"hello\"")],
        [(.ansi(1), "error:"), (.plain, " not a git repository")],
    ]

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "终端外观实时预览"))
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let count = CGFloat(Self.lines.count)
        return NSSize(width: NSView.noIntrinsicMetric,
                      height: Self.inset.top + Self.inset.bottom + count * Self.rowHeight + (count - 1) * Self.lineGap)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let scheme = TerminalColorScheme.resolve(dark: dark)
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        scheme.backgroundColor.setFill()
        shape.fill()
        // 浅色下终端底与卡片同为白：留一条细线才看得出预览框。
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6.5, yRadius: 6.5).stroke()

        shape.addClip()
        for (index, line) in Self.lines.enumerated() {
            let text = NSMutableAttributedString()
            for (ink, string) in line {
                text.append(NSAttributedString(string: string, attributes: [.font: Self.font, .foregroundColor: color(ink, scheme)]))
            }
            text.draw(at: NSPoint(x: Self.inset.left, y: Self.inset.top + CGFloat(index) * (Self.rowHeight + Self.lineGap)))
        }
    }

    private func color(_ ink: Ink, _ scheme: TerminalColorScheme) -> NSColor {
        switch ink {
        case .plain: return scheme.foregroundColor
        case .dim: return scheme.foregroundColor.withAlphaComponent(0.6)
        case .ansi(let index):
            let color = scheme.ansiColors[index]
            return NSColor(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
        }
    }
}
