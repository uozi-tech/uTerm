#if os(macOS)
import AppKit
import SwiftUI
import UDesignKit

/// 定长数字码输入（Mac）：`length` 个格子各显示一位，三位一组（和显示端的「123 456」对上）。
///
/// 按验证码输入的通行做法：
/// - 整个控件是一个输入焦点，不逐格切：打字接在后面，退格删最后一位，⌘V 粘贴整串（带空格、横线也行）；
/// - 只收数字，全角数字换成半角；
/// - 输满即回调 `onComplete`，不用再点按钮；回车在输满时也回调；
/// - 当前位描强调色边并画一道光标（不闪：常驻动画会让整窗每帧重画）；`isError` 时描红，`shake()` 左右晃一下；
/// - 读屏当成一个文本框，值一位一位念。
///
/// 收键的是视图自己，不是 `NSTextField`：文本框一拿到焦点就全选，接着打的第一位会把已经输的冲掉；浮动面板
///（`.nonactivatingPanel`）成为 key 窗口而 App 不在前台时，⌘V 也到不了「编辑 › 粘贴」那条菜单，
/// 要自己在 `performKeyEquivalent` 里接。
final class UCodeKeyView: NSView {
    private let length: Int
    private(set) var code = ""
    var isError = false { didSet { needsDisplay = true } }
    var onChange: (String) -> Void = { _ in }
    var onComplete: (String) -> Void = { _ in }
    private var isFocused = false { didSet { if isFocused != oldValue { needsDisplay = true } } }
    /// ⌘V 读的剪贴板（测试里换成自己的一块，不碰系统那块）。
    var pasteboard: NSPasteboard = .general

    private static let cell = NSSize(width: 40, height: 48), spacing: CGFloat = 8, groupSpacing: CGFloat = 18, groupSize = 3

    init(length: Int = 6) {
        self.length = length
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        setAccessibilityLabel(String(localized: "数字码"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didResignKeyNotification, object: window)
        // 一出现就把焦点放在这里。自己不抢 key 窗口：弹面板的一方负责 `makeKey`（配对审批、设备组加入都是），
        // 窗口一成为 key 就能直接打字。
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder !== self else { return }
            window.makeFirstResponder(self)
        }
    }

    @objc private func windowKeyChanged() {
        reportFocus()
    }

    override func becomeFirstResponder() -> Bool {
        defer { reportFocus(isFirstResponder: true) }
        return true
    }

    override func resignFirstResponder() -> Bool {
        defer { reportFocus(isFirstResponder: false) }
        return true
    }

    private func reportFocus(isFirstResponder: Bool? = nil) {
        let first = isFirstResponder ?? (window?.firstResponder === self)
        isFocused = first && window?.isKeyWindow == true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func insertText(_ insertString: Any) {
        let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        set(CodeFieldInput.appending(text, to: code, length: length))
    }

    override func deleteBackward(_ sender: Any?) {
        set(CodeFieldInput.deletingLast(from: code))
    }

    override func deleteToBeginningOfLine(_ sender: Any?) {
        set("")
    }

    override func insertNewline(_ sender: Any?) {
        if code.count == length { onComplete(code) }
    }

    /// 别的编辑命令（方向键、Esc……）不处理也不响铃；Tab 照常走焦点链。
    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(deleteBackward(_:)): deleteBackward(nil)
        case #selector(deleteToBeginningOfLine(_:)): deleteToBeginningOfLine(nil)
        case #selector(insertNewline(_:)): insertNewline(nil)
        case #selector(insertTab(_:)): window?.selectNextKeyView(self)
        case #selector(insertBacktab(_:)): window?.selectPreviousKeyView(self)
        default: break
        }
    }

    /// ⌘V：面板是 key 窗口而 App 不在前台时菜单接不到，这里直接接。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v" else {
            return super.performKeyEquivalent(with: event)
        }
        paste(nil)
        return true
    }

    @objc func paste(_ sender: Any?) {
        guard let text = pasteboard.string(forType: .string) else { return }
        set(CodeFieldInput.pasting(text, over: code, length: length))
    }

    /// 清掉输入（核对没过），不回调。
    func clear() { show("") }

    private func set(_ value: String) {
        guard value != code else { return }
        show(value)
        onChange(value)
        if value.count == length { onComplete(value) }
    }

    private func show(_ value: String) {
        code = value
        setAccessibilityValue(CodeFieldInput.spoken(value))
        needsDisplay = true
    }

    // MARK: - 画

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.cell.height + 6) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 码不对时左右晃三个来回。
    func shake() {
        wantsLayer = true
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = (0...24).map { 6 * sin(Double($0) / 24 * .pi * 6) }
        animation.duration = 0.36
        layer?.add(animation, forKey: "shake")
    }

    /// 各格从左到右排，整组居中。
    private var cells: [NSRect] {
        var x: CGFloat = 0
        let frames = (0..<length).map { index in
            if index > 0 { x += index % Self.groupSize == 0 ? Self.groupSpacing : Self.spacing }
            defer { x += Self.cell.width }
            return NSRect(origin: NSPoint(x: x, y: 3), size: Self.cell)
        }
        return frames.map { $0.offsetBy(dx: ((bounds.width - x) / 2).rounded(), dy: 0) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let digits = Array(code)
        for (index, frame) in cells.enumerated() {
            // 当前位 = 下一个要输入的位；输满后是最后一位。
            let isCurrent = isFocused && index == min(digits.count, length - 1), radius = UD.Radius.md
            if isError || isCurrent {
                let ring = NSBezierPath(roundedRect: frame.insetBy(dx: -1.5, dy: -1.5), xRadius: radius + 1.5, yRadius: radius + 1.5)
                ring.lineWidth = 3
                (isError ? UDNSColor.danger.withAlphaComponent(0.12) : UDNSColor.accentInk.withAlphaComponent(0.13)).setStroke()
                ring.stroke()
            }
            NSColor(UD.inputBg).setFill()
            NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius).fill()
            (isError ? UDNSColor.danger : isCurrent ? UDNSColor.accentLine : UDNSColor.border).setStroke()
            NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
            if index < digits.count {
                let text = NSAttributedString(string: String(digits[index]), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .semibold), .foregroundColor: UDNSColor.text,
                ])
                let size = text.size()
                text.draw(at: NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
            } else if isCurrent {
                UDNSColor.accentInk.setFill()
                NSBezierPath(roundedRect: NSRect(x: frame.midX - 1, y: frame.midY - 11, width: 2, height: 22), xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}
#endif
