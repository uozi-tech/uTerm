import AppKit

/// 小折线：样本值域 0…1，至少两个才画。
final class SparklineView: NSView {
    var samples: [Double] = [] { didSet { if samples != oldValue { needsDisplay = true } } }
    var color: NSColor { didSet { needsDisplay = true } }
    /// 横轴总共容得下几个样本：没攒满时靠右画、往左长。0 = 有几个就铺满几个。
    private let capacity: Int

    init(color: NSColor, capacity: Int = 0) {
        self.color = color
        self.capacity = capacity
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard samples.count >= 2 else { return }
        let step = bounds.width / CGFloat(max(capacity, samples.count) - 1)
        let line = NSBezierPath()
        for (index, value) in samples.enumerated() {
            let point = NSPoint(x: bounds.width - CGFloat(samples.count - 1 - index) * step, y: bounds.height * CGFloat(min(1, max(0, value))))
            index == 0 ? line.move(to: point) : line.line(to: point)
        }
        let area = line.copy() as! NSBezierPath
        area.line(to: NSPoint(x: bounds.width, y: 0))
        area.line(to: NSPoint(x: bounds.width - CGFloat(samples.count - 1) * step, y: 0))
        area.close()
        NSGradient(starting: color.withAlphaComponent(0.35), ending: color.withAlphaComponent(0))?.draw(in: area, angle: -90)
        line.lineWidth = 1.4
        line.lineJoinStyle = .round
        color.setStroke()
        line.stroke()
    }
}
