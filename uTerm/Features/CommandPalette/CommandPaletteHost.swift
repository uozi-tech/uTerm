import AppKit
import UDesignKit

/// 盖在窗口页面最上面的命令面板：⌘K 开关，关着时鼠标穿过去。`items` 每次开面板时重新求值，保证主机、最近文件是最新的。
final class CommandPaletteLayer: SettingsSectionView {
    private let model: CommandPaletteModel
    private let search: (@MainActor (String) async -> [CommandPaletteItem])?
    private let items: () -> [CommandPaletteItem]

    /// - Parameter search: 按关键词异步搜出来的，并入面板（如工作区的远程文件）。
    init(model: CommandPaletteModel, search: (@MainActor (String) async -> [CommandPaletteItem])? = nil, items: @escaping () -> [CommandPaletteItem]) {
        self.model = model
        self.search = search
        self.items = items
        super.init()
        observe(distinct: { model.isPresented }, apply: { [weak self] isPresented in
            guard let self else { return }
            subviews.forEach { $0.removeFromSuperview() }
            if isPresented { fill(with: CommandPaletteOverlay(model: model)) }
        })
    }

    override func hitTest(_ point: NSPoint) -> NSView? { model.isPresented ? super.hitTest(point) : nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command, event.charactersIgnoringModifiers == "k" else { return super.performKeyEquivalent(with: event) }
        if model.isPresented {
            model.close()
        } else {
            model.searchProvider = search
            model.open(items: items())
        }
        return true
    }
}

/// 盖满整个窗口的一层：面板居中，最宽 560；点面板外面关掉。背景不变暗。
final class CommandPaletteOverlay: NSView {
    private let model: CommandPaletteModel
    let card: CommandPaletteCard
    /// 打开前的焦点（终端、列表），关掉时还回去。
    private weak var previousFocus: NSResponder?

    init(model: CommandPaletteModel) {
        self.model = model
        card = CommandPaletteCard(model: model)
        super.init(frame: .zero)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        let width = card.widthAnchor.constraint(equalToConstant: 560)
        // 低于窗口自己的尺寸（500）：窗口窄时收窄面板，不把窗口撑宽。
        width.priority = .init(490)
        NSLayoutConstraint.activate([width, card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48), card.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -48)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if !card.frame.contains(convert(event.locationInWindow, from: nil)) { model.close() }
    }

    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func scrollWheel(with event: NSEvent) {}
    override func cancelOperation(_ sender: Any?) { model.close() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // 执行的动作可能已经把焦点放到别处（比如打开了新标签页），那就不动。
        guard newWindow == nil, let window, card.field.currentEditor() != nil else { return }
        window.makeFirstResponder(previousFocus)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // 正在编辑的输入框，焦点在共用的编辑器上，记它的主人。
        let current = window.firstResponder
        previousFocus = (current as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSResponder : nil } ?? current
        // 触发面板的那次按键处理完再要焦点，不然会被原来的控件抢回去。
        Task { [weak self] in
            guard let self, self.window != nil else { return }
            window.makeFirstResponder(card.field)
        }
    }
}
