import CoreGraphics
import Foundation

/// 远程桌面的画布与键盘交出来的输入（`RemoteDesktopInput`），翻成 Provider 能收的 `input-v1` 消息。
///
/// 两处对不上，所以要记状态：
/// - 远程桌面的按键自带修饰状态，`input-v1` 的修饰键是普通的键（协议 7.4）。Mac 的画布会把修饰键本身也当按键发，
///   手机的键盘条不会，只在别的键上带着修饰位：没被真按下的修饰键由这里补一次按下、抬起。
/// - `touch` 档的目标没有指针。左键按着的那段是一根手指；滚动换成一根手指的拖动。
nonisolated struct ProviderDesktopInputTranslator {
    enum Output: Equatable {
        case message(ProviderInputMessage)
        /// 一段文字：交给 `ProviderViewerModel.paste`（`pointer` 档经对方的剪贴板，`touch` 档直接输入）。
        case paste(String)
    }

    let profile: ProviderInputProfile
    /// 目标收不收按键。不收、只收文字的，回车这几个键改成对应的字。
    let acceptsKeys: Bool
    let acceptsText: Bool

    private var pointer = (x: 0.5, y: 0.5)
    private var touching = false
    /// 滚动换成的那根手指此刻在哪。nil = 没在滚。
    private var scrollFinger: (x: Double, y: Double)?
    /// 真按着的修饰键（Mac 的画布发来的）。
    private var heldModifiers: Set<UInt16> = []
    /// 替某个键、某个鼠标键补按下的修饰键，等它抬起时一起放开。
    private var lentModifiers: [Int: [UInt16]] = [:]

    init(profile: ProviderInputProfile, acceptsKeys: Bool, acceptsText: Bool) {
        self.profile = profile
        self.acceptsKeys = acceptsKeys
        self.acceptsText = acceptsText
    }

    init(profile: ProviderInputProfile, target: ProviderTarget) {
        self.init(profile: profile, acceptsKeys: target.has(.keyboard), acceptsText: target.has(.text))
    }

    /// 那一头已经把按着的都放开了（`release`、画面换了尺寸）：这里跟着忘掉。
    mutating func reset() {
        touching = false
        scrollFinger = nil
        heldModifiers = []
        lentModifiers = [:]
    }

    /// - Parameter display: 目标的显示尺寸（点）。滚动量按它换成画面上的比例；不知道时按常见的手机屏算。
    mutating func translate(_ input: RemoteDesktopInput, display: CGSize? = nil) -> [Output] {
        switch input {
        case .move(let x, let y):
            pointer = (Double(x), Double(y))
            switch profile {
            case .pointer: return [.message(.move(x: pointer.x, y: pointer.y))]
            case .touch: return touching ? [.message(.touch(.move, x: pointer.x, y: pointer.y))] : []
            }
        case .button(let button, let down, _, let x, let y, let modifiers):
            pointer = (Double(x), Double(y))
            switch profile {
            case .pointer:
                let press = ProviderInputMessage.button(Self.button(button), down: down, x: pointer.x, y: pointer.y)
                return wrapped(press, down: down, modifiers: modifiers, token: Self.buttonToken + Int(button.rawValue))
            case .touch:
                return finger(button, down: down)
            }
        case .scroll(let dx, let dy, let phase, let precise, _):
            let scale: Float = precise ? 1 : RemoteDesktopInput.legacyLineScrollPixels
            let px = dx * scale, py = dy * scale
            switch profile {
            case .pointer:
                guard px != 0 || py != 0 else { return [] }
                // `RemoteDesktopInput` 的滚动量是 AppKit 的（正的 dy 内容往下走），协议沿用浏览器 `WheelEvent` 的符号。
                return [.message(.wheel(dx: Double(-px), dy: Double(-py), x: pointer.x, y: pointer.y))]
            case .touch:
                return swipe(dx: Double(px), dy: Double(py), phase: phase, display: display)
            }
        case .key(let code, let down, let modifiers):
            return key(code, down: down, modifiers: modifiers)
        case .text(let text):
            guard !text.isEmpty else { return [] }
            switch profile {
            case .pointer: return [.paste(text)]
            case .touch: return acceptsText ? [.message(.text(text))] : []
            }
        }
    }

    // MARK: - 手指

    private mutating func finger(_ button: RemoteMouseButton, down: Bool) -> [Output] {
        guard button == .left else { return [] }
        if down {
            var out = liftScrollFinger()
            touching = true
            out.append(.message(.touch(.down, x: pointer.x, y: pointer.y)))
            return out
        }
        guard touching else { return [] }
        touching = false
        return [.message(.touch(.up, x: pointer.x, y: pointer.y))]
    }

    private mutating func liftScrollFinger() -> [Output] {
        guard let finger = scrollFinger else { return [] }
        scrollFinger = nil
        return [.message(.touch(.up, x: finger.x, y: finger.y))]
    }

    /// 手指离画面边缘这么近就抬起来、回到起点再按下，长距离的滚动才不会卡在边上。
    private static let swipeMargin = 0.04
    private static let fallbackDisplay = CGSize(width: 390, height: 844)

    private mutating func swipe(dx: Double, dy: Double, phase: RemoteScrollPhase, display: CGSize?) -> [Output] {
        // 真有手指按着时不滚；惯性那一段不发，目标自己会在手指抬起后续上。
        guard !touching else { return [] }
        switch phase {
        case .momentumBegan, .momentum, .momentumEnded:
            return []
        case .ended:
            return liftScrollFinger()
        case .none, .began, .changed:
            break
        }
        guard dx != 0 || dy != 0 else { return [] }
        let size = display.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? Self.fallbackDisplay
        var out: [Output] = []
        var finger = scrollFinger ?? startScrollFinger(&out)
        var x = finger.x + dx / size.width, y = finger.y + dy / size.height
        let range = Self.swipeMargin...(1 - Self.swipeMargin)
        if !range.contains(x) || !range.contains(y) {
            out += liftScrollFinger()
            finger = startScrollFinger(&out)
            x = min(range.upperBound, max(range.lowerBound, finger.x + dx / size.width))
            y = min(range.upperBound, max(range.lowerBound, finger.y + dy / size.height))
        }
        scrollFinger = (x, y)
        out.append(.message(.touch(.move, x: x, y: y)))
        // 不带阶段的滚轮没有「结束」：一格就是一次完整的拖动。
        if phase == .none { out += liftScrollFinger() }
        return out
    }

    private mutating func startScrollFinger(_ out: inout [Output]) -> (x: Double, y: Double) {
        let range = Self.swipeMargin...(1 - Self.swipeMargin)
        let start = (x: min(range.upperBound, max(range.lowerBound, pointer.x)),
                     y: min(range.upperBound, max(range.lowerBound, pointer.y)))
        scrollFinger = start
        out.append(.message(.touch(.down, x: start.x, y: start.y)))
        return start
    }

    // MARK: - 按键

    private static let buttonToken = 0x1_0000

    private static func button(_ button: RemoteMouseButton) -> ProviderInputMessage.Button {
        switch button {
        case .left: .left
        case .right: .right
        default: .middle
        }
    }

    /// 修饰键的虚拟键码 → 它的修饰位。左右两颗同一个位。
    private static func modifier(ofKey code: UInt16) -> RemoteKeyModifiers? {
        switch code {
        case 0x38, 0x3C: .shift
        case 0x3B, 0x3E: .control
        case 0x3A, 0x3D: .option
        case 0x37, 0x36: .command
        default: nil
        }
    }

    /// 修饰位对应的虚拟键码（左侧那颗），按下的顺序。大写锁定与 fn 不补：前者按一下会改变对方的状态，后者没有对应的键位。
    static func modifierKeys(_ modifiers: RemoteKeyModifiers) -> [UInt16] {
        var codes: [UInt16] = []
        if modifiers.contains(.control) { codes.append(0x3B) }
        if modifiers.contains(.option) { codes.append(0x3A) }
        if modifiers.contains(.shift) { codes.append(0x38) }
        if modifiers.contains(.command) { codes.append(0x37) }
        return codes
    }

    private static func keyMessage(_ code: UInt16, down: Bool) -> Output? {
        ProviderKeyCode.code(forVirtualKey: code).map { .message(.key(code: $0, down: down)) }
    }

    private mutating func key(_ code: UInt16, down: Bool, modifiers: RemoteKeyModifiers) -> [Output] {
        guard acceptsKeys else {
            // 不收按键、只收文字的目标：回车、Tab、空格这几个由键盘发成按键的，改成对应的字。
            guard down, acceptsText, modifiers.isSubset(of: [.shift, .capsLock]),
                  let text = Self.textEquivalent(of: code) else { return [] }
            return [.message(.text(text))]
        }
        if Self.modifier(ofKey: code) != nil {
            if down { heldModifiers.insert(code) } else { heldModifiers.remove(code) }
            return Self.keyMessage(code, down: down).map { [$0] } ?? []
        }
        guard let press = Self.keyMessage(code, down: down), case .message(let message) = press else { return [] }
        return wrapped(message, down: down, modifiers: modifiers, token: Int(code))
    }

    /// 按下时先补上还没被真按着的修饰键，抬起时把补的放开。
    private mutating func wrapped(_ message: ProviderInputMessage, down: Bool, modifiers: RemoteKeyModifiers,
                                  token: Int) -> [Output] {
        guard acceptsKeys else { return [.message(message)] }
        if down {
            let held = heldModifiers.reduce(into: RemoteKeyModifiers()) { held, code in
                if let flag = Self.modifier(ofKey: code) { held.insert(flag) }
            }
            let missing = Self.modifierKeys(modifiers.subtracting(held))
            // 同一个键连着按下两次（按住重复）：第一次补的还按着，不再补。
            let lend = lentModifiers[token] == nil ? missing : []
            if !lend.isEmpty { lentModifiers[token] = lend }
            return lend.compactMap { Self.keyMessage($0, down: true) } + [.message(message)]
        }
        let lent = lentModifiers.removeValue(forKey: token) ?? []
        return [.message(message)] + lent.reversed().compactMap { Self.keyMessage($0, down: false) }
    }

    private static func textEquivalent(of code: UInt16) -> String? {
        switch code {
        case RemoteKeyMap.Key.returnKey: "\n"
        case RemoteKeyMap.Key.tab: "\t"
        case RemoteKeyMap.Key.space: " "
        default: nil
        }
    }
}
