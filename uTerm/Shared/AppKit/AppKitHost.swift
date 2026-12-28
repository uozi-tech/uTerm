import AppKit
import SwiftUI
import UDesignKit

/// 把一块 AppKit 界面放进还没迁完的 SwiftUI 外壳，铺满给它的位置。视图只建一次，之后的变化由它自己观察数据；
/// 要换一份内容就给外壳换 `.id(_:)`。
///
/// 垫一层 `Color.clear` 隔开：里面任何一处约束变动（表格滚动时每一行换位置都算）都会让 SwiftUI 认为这块的尺寸可能变了，
/// 不隔开的话整扇窗口跟着重新量一遍，滚动每一帧都多付这笔。
struct AppKitHost: View {
    let make: @MainActor () -> NSView
    let update: @MainActor (NSView) -> Void

    /// `update`：外壳重算时来一次，把还由 SwiftUI 给的值递进去。
    init(_ make: @escaping @MainActor () -> NSView, update: @escaping @MainActor (NSView) -> Void = { _ in }) {
        self.make = make
        self.update = update
    }

    var body: some View { Color.clear.overlay { AppKitHostView(make: make, update: update) } }
}

extension View {
    /// 整扇窗口都是一个 AppKit 页面：内容顶进系统标题栏区，限定最小尺寸。
    func windowPageFrame(minWidth: CGFloat, minHeight: CGFloat) -> some View {
        ignoresSafeArea(.container, edges: .top).background(UD.pageBg).frame(minWidth: minWidth, minHeight: minHeight).disablesInitialAutoFocus()
    }
}

private struct AppKitHostView: NSViewRepresentable {
    let make: @MainActor () -> NSView
    let update: @MainActor (NSView) -> Void

    func makeNSView(context: Context) -> Container { Container(make()) }
    func updateNSView(_ nsView: Container, context: Context) { update(nsView.content) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    /// 内容的大小直接按外面给的摆。SwiftUI 给它的宽度不是必须满足的约束，里面有抱得紧的控件时整块会缩窄。
    final class Container: NSView {
        let content: NSView

        init(_ content: NSView) {
            self.content = content
            super.init(frame: .zero)
            content.translatesAutoresizingMaskIntoConstraints = true
            // 外面还没定尺寸时先给个够大的：按零宽零高排，里面每一条留白都会报约束冲突，一扇窗口几百条，打开也跟着变慢。
            content.frame = NSRect(x: 0, y: 0, width: 1200, height: 900)
        }

        /// 进了窗口再放内容：先放的话，挂到父视图、进窗口时整棵树的约束各算一遍。
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { mount() }
        }

        private func mount() {
            guard content.superview !== self else { return }
            if !bounds.isEmpty { content.frame = bounds }
            addSubview(content)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            // 没有窗口也要排（测试里量大小）。
            mount()
            if !bounds.isEmpty, content.frame != bounds { content.frame = bounds }
        }
    }
}

/// 同上，但高度跟着内容走（宽度仍由外面定），内容长高变矮时外面跟着变。
struct AppKitFittingHost: NSViewRepresentable {
    let make: @MainActor () -> NSView

    init(_ make: @escaping @MainActor () -> NSView) { self.make = make }

    func makeNSView(context: Context) -> Container { Container(make()) }
    func updateNSView(_ nsView: Container, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        let width = proposal.width ?? 0
        return CGSize(width: width, height: nsView.height(for: width))
    }

    final class Container: NSView {
        private let content: NSView
        private var reportedHeight: CGFloat = 0
        private lazy var measuringWidth = content.widthAnchor.constraint(equalToConstant: 0)

        init(_ content: NSView) {
            self.content = content
            super.init(frame: .zero)
            content.translatesAutoresizingMaskIntoConstraints = false
            addSubview(content)
            NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor),
                                         content.topAnchor.constraint(equalTo: topAnchor)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        fileprivate func height(for width: CGFloat) -> CGFloat {
            // SwiftUI 试最小尺寸时给的是零宽，按它排只会报一串约束冲突。
            guard width > 0 else { return reportedHeight }
            measuringWidth.constant = width
            measuringWidth.isActive = true
            reportedHeight = content.fittingSize.height
            return reportedHeight
        }

        override func layout() {
            // SwiftUI 会拿几种宽度来试，最后一次不一定是采用的那个。
            if bounds.width > 0, measuringWidth.constant != bounds.width { measuringWidth.constant = bounds.width }
            super.layout()
            // 在布局里直接报会来回触发布局，推到下一轮；高度没变就不报。
            guard content.frame.height != reportedHeight else { return }
            reportedHeight = content.frame.height
            DispatchQueue.main.async { [weak self] in self?.invalidateIntrinsicContentSize() }
        }
    }
}

/// 同上，但宽高都跟着内容走（状态栏里的小件）。
struct AppKitInlineHost: NSViewRepresentable {
    let make: @MainActor () -> NSView

    init(_ make: @escaping @MainActor () -> NSView) { self.make = make }

    func makeNSView(context: Context) -> Container { Container(make()) }
    func updateNSView(_ nsView: Container, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? { nsView.report() }

    final class Container: NSView {
        private let content: NSView
        private var reported = CGSize.zero

        init(_ content: NSView) {
            self.content = content
            super.init(frame: .zero)
            fill(with: content)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        fileprivate func report() -> CGSize {
            reported = content.fittingSize
            return reported
        }

        override func layout() {
            super.layout()
            guard content.fittingSize != reported else { return }
            // 在布局里直接报会来回触发布局，推到下一轮。
            DispatchQueue.main.async { [weak self] in self?.invalidateIntrinsicContentSize() }
        }
    }
}

/// 内容会整个换掉的位置（状态、提示、按钮轮流出现）；没有内容时不占位。
final class SlotView: NSStackView {
    init(_ content: NSView? = nil) {
        super.init(frame: .zero)
        distribution = .fill
        alignment = .centerY
        // 低于页面「撑满宽度」的约束：单独占一行时跟着页面宽，放在行尾时由旁边的文字让出空间。
        setHuggingPriority(.defaultLow, for: .horizontal)
        show(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: NSView?) {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let content { addArrangedSubview(content) }
        isHidden = content == nil
    }
}

/// 整页整块换内容的位置（连接中、出错、正文轮流出现）：内容铺满。没有内容时是空的，仍占着地方。
final class PageSlot: NSView {
    init() {
        super.init(frame: .zero)
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] { setContentHuggingPriority(.init(1), for: axis) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ content: NSView?) {
        subviews.forEach { $0.removeFromSuperview() }
        if let content { fill(with: content) }
        isHidden = content == nil
    }
}

@MainActor
enum Pasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 竖着滚的一列：内容和可视区等宽，高了才滚。
final class ScrollColumn: NSScrollView {
    init(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        super.init(frame: .zero)
        let document = FlippedView()
        document.fill(with: content, insets: insets)
        document.translatesAutoresizingMaskIntoConstraints = false
        contentView = FlippedClipView()
        documentView = document
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: contentView.topAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }
    private final class FlippedClipView: NSClipView { override var isFlipped: Bool { true } }
}

/// 成块的内容（代码、预览、清单）：和页面同底，用 1pt 细边框圈出来，不铺灰。
final class BorderedBox: NSView {
    private let radius: CGFloat
    private let border: NSColor

    init(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero, radius: CGFloat = 8, border: NSColor = UDNSColor.border) {
        self.radius = radius
        self.border = border
        super.init(frame: .zero)
        wantsLayer = true
        fill(with: content, insets: insets)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = border.cgColor
        }
        layer?.borderWidth = 1
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 分区方案 v3 的内容卡（同 SwiftUI 的 `.udCard()`）：卡面底色、圆角、1pt 细轮廓，浅色下一层极轻的投影。
final class CardView: NSView {
    private let clip = NSView()

    private let hostsExtension: Bool

    /// `hostsExtension`：内容是别的进程画的（`ToloNativeView`）。描边让出一圈、画在内容外面：扩展的画面上面盖着任何一层，
    /// 哪怕透明、不接点击，系统就把鼠标交给 uTerm 而不是扩展，画面正常，点什么都没反应（2026-12-28 用真实鼠标逐种试过，
    /// 裁圆角没有影响）。
    init(_ content: NSView, hostsExtension: Bool = false) {
        self.hostsExtension = hostsExtension
        super.init(frame: .zero)
        wantsLayer = true
        clip.wantsLayer = true
        clip.layer?.cornerRadius = UD.Layout.cardRadius - (hostsExtension ? 1 : 0)
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.fill(with: content)
        let inset: CGFloat = hostsExtension ? 1 : 0
        fill(with: clip, insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = UDNSColor.panel.cgColor
            (hostsExtension ? layer : clip.layer)?.borderColor = NSColor(UD.cardRing).cgColor
        }
        (hostsExtension ? layer : clip.layer)?.borderWidth = 1
        layer?.cornerRadius = UD.Layout.cardRadius
        layer?.cornerCurve = .continuous
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        // 直接写 layer 的阴影会被 AppKit 覆盖。
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.04)
        shadow.shadowBlurRadius = 1
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        self.shadow = dark ? nil : shadow
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 圆角方块里一个符号或一个首字母，底是同色的 14%。
final class SymbolTile: NSView {
    var tint: NSColor { didSet { needsDisplay = true } }
    private let content: NSView

    convenience init(_ symbol: String, side: CGFloat, tint: NSColor = UDNSColor.accentInk) {
        self.init(UDSymbolView(symbol, size: side * 0.45, color: tint), side: side, tint: tint)
    }

    convenience init(monogram: String, side: CGFloat, tint: NSColor = UDNSColor.accentInk) {
        self.init(UDLabel(monogram, style: UDTextStyle(size: side * 0.43, line: side * 0.6, weight: .semibold), color: tint, lines: 1), side: side, tint: tint)
    }

    private init(_ content: NSView, side: CGFloat, tint: NSColor) {
        self.tint = tint
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        _ = pinned(width: side, height: side)
        layer?.cornerRadius = side * 0.25
        setAccessibilityElement(false)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([content.centerXAnchor.constraint(equalTo: centerXAnchor), content.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var monogram: String {
        get { (content as? UDLabel)?.text ?? "" }
        set { (content as? UDLabel)?.text = newValue }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        (content as? UDSymbolView)?.color = tint
        (content as? UDLabel)?.color = tint
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 浅色圆角底。
final class TintBox: NSView {
    /// `.clear` 时改画细边框。
    var color: NSColor { didSet { needsDisplay = true } }
    private let radius: CGFloat

    init(_ content: NSView, _ color: NSColor, radius: CGFloat, insets: NSEdgeInsets) {
        self.color = color
        self.radius = radius
        super.init(frame: .zero)
        fill(with: content, insets: insets)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if color == .clear {
            UDNSColor.border.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
        } else {
            color.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
    }
}

/// 浮在内容上面的小卡片（提示、浮条）：淡边框加淡阴影，自己画，不用系统的窗口阴影（会沿轮廓多描一圈深色线）。
/// 单独占一扇窗口时四周留 `RemoteOverlayShadow.insets`，阴影才淡得完。
class FloatingCard: NSView {
    private let radius: CGFloat

    init(_ content: NSView, radius: CGFloat, insets: NSEdgeInsets) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        fill(with: content, insets: insets)
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(RemoteOverlayShadow.opacity)
        shadow.shadowBlurRadius = RemoteOverlayShadow.radius
        shadow.shadowOffset = NSSize(width: 0, height: -RemoteOverlayShadow.offset)
        self.shadow = shadow
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = UDNSColor.overlayHi.cgColor
            layer?.borderColor = UDNSColor.border.cgColor
        }
        layer?.borderWidth = 1
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
