import AppKit
import SwiftUI
import UDesignKit

/// 主机头像的 AppKit 版（见 `HostAvatar`）：分组色色块加首字母，右下角圆点是在线状态。
///
/// 在窗口里期间登记这台主机的在线探测，移出就注销。
final class HostAvatarView: NSView {
    private let metrics: HostAvatarMetrics
    private var monogram = ""
    private var tint: NSColor?
    private var key: HostEndpointKey?
    private var watching: Task<Void, Never>?
    private var status: UDObservation?

    init(size: CGFloat = HostAvatar.defaultSize) {
        metrics = HostAvatarMetrics(size: size)
        super.init(frame: .zero)
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            setContentHuggingPriority(.required, for: axis)
            setContentCompressionResistancePriority(.required, for: axis)
        }
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: metrics.size, height: metrics.size) }

    deinit { watching?.cancel() }

    /// - Parameter key: 在线探测的端点；走跳板机的主机为 nil，不探也不画圆点。
    func show(monogram: String, tint: NSColor?, key: HostEndpointKey?) {
        self.monogram = monogram
        self.tint = tint
        needsDisplay = true
        guard key != self.key else { return }
        self.key = key
        watch()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch()
    }

    private func watch() {
        watching?.cancel()
        watching = nil
        status = nil
        guard window != nil, let key else { return }
        watching = Task { await HostReachabilityMonitor.shared.watch(key) }
        let entry = HostReachabilityMonitor.shared.entry(for: key)
        status = UDObservation { [weak self] in
            _ = entry.status
            self?.needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let entry = key.map(HostReachabilityMonitor.shared.entry(for:))
        let shape = HostAvatarShape(cornerRadius: metrics.cornerRadius, cutoutDiameter: entry == nil ? 0 : metrics.cutoutDiameter,
                                    cutoutOffset: metrics.cutoutOffset)
        context.addPath(shape.path(in: bounds).cgPath)
        context.setFillColor((tint?.withAlphaComponent(0.14) ?? NSColor(UD.fillSoft)).cgColor)
        context.fillPath()

        let font = UDNSFont.mono((metrics.size * HostAvatar.defaultMonogramScale).rounded(), weight: .semibold)
        let text = NSAttributedString(string: monogram, attributes: [.font: font, .foregroundColor: tint ?? UDNSColor.text3])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))

        guard let entry else { return }
        let color = switch entry.status {
        case .online: UDNSColor.success
        case .offline: UDNSColor.danger
        case .unknown: UDNSColor.text4
        }
        let origin = bounds.width - metrics.badge + metrics.badgeOffset
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: origin, y: origin, width: metrics.badge, height: metrics.badge)).fill()
    }
}

/// 同一副头像，中间是符号：「我的 Mac」、Provider 的目标。右下角圆点是能不能连。
final class SymbolAvatarView: NSView {
    private let metrics: HostAvatarMetrics
    private var dot = NSColor.clear { didSet { needsDisplay = true } }
    private var tint = NSColor.clear
    private let icon = SlotView()
    private var symbol = ""

    init(size: CGFloat = HostAvatar.defaultSize) {
        metrics = HostAvatarMetrics(size: size)
        super.init(frame: .zero)
        _ = pinned(width: size, height: size)
        clipsToBounds = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ symbol: String, tint: NSColor, dot: NSColor) {
        if symbol != self.symbol {
            self.symbol = symbol
            icon.show(UDSymbolView(symbol, size: metrics.size * 0.45, weight: .medium))
        }
        (icon.arrangedSubviews.first as? UDSymbolView)?.color = tint
        self.tint = tint
        self.dot = dot
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let shape = HostAvatarShape(cornerRadius: metrics.cornerRadius, cutoutDiameter: metrics.cutoutDiameter, cutoutOffset: metrics.cutoutOffset)
        context.addPath(shape.path(in: bounds).cgPath)
        context.setFillColor(tint.withAlphaComponent(0.14).cgColor)
        context.fillPath()
        let origin = bounds.width - metrics.badge + metrics.badgeOffset
        dot.setFill()
        NSBezierPath(ovalIn: NSRect(x: origin, y: origin, width: metrics.badge, height: metrics.badge)).fill()
    }
}
