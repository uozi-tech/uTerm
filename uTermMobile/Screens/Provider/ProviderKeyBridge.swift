import Foundation

/// 远程桌面的键盘（`RemoteKeyInputView`、`RemoteDesktopKeyBar`）交出来的输入，翻成 Provider 能收的按键与文字。
///
/// 远程桌面的按键自带修饰状态；`input-v1` 的修饰键是普通的键，要按下、抬起各发一条（协议 7.4），
/// 所以带修饰的一键展开成「修饰键按下 → 这个键 → 修饰键抬起」。
nonisolated enum ProviderKeyBridge {
    enum Message: Equatable {
        /// macOS 虚拟键码，交给 `ProviderViewerModel.sendKey`。
        case key(UInt16, down: Bool)
        /// 交给 `ProviderViewerModel.paste`。
        case text(String)
    }

    /// 修饰键对应的虚拟键码（左侧那颗），按下的顺序。大写锁定与 fn 不发：前者按一下会改变对方的状态，后者没有对应的键位。
    static func modifierKeys(_ modifiers: RemoteKeyModifiers) -> [UInt16] {
        var codes: [UInt16] = []
        if modifiers.contains(.control) { codes.append(0x3B) }
        if modifiers.contains(.option) { codes.append(0x3A) }
        if modifiers.contains(.shift) { codes.append(0x38) }
        if modifiers.contains(.command) { codes.append(0x37) }
        return codes
    }

    static func messages(for input: RemoteDesktopInput, target: ProviderTarget) -> [Message] {
        switch input {
        case .text(let text):
            return [.text(text)]
        case .key(let code, let down, let modifiers):
            if target.has(.keyboard) {
                let around = modifierKeys(modifiers)
                return down
                    ? around.map { .key($0, down: true) } + [.key(code, down: true)]
                    : [.key(code, down: false)] + around.reversed().map { .key($0, down: false) }
            }
            // 不收按键、只收文字的目标：回车、Tab、空格这几个由键盘发成按键的，改成对应的字。
            guard down, target.has(.text), modifiers.isSubset(of: [.shift, .capsLock]),
                  let text = textEquivalent(of: code) else { return [] }
            return [.text(text)]
        case .move, .button, .scroll:
            return []
        }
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

extension ProviderViewerModel {
    /// 远程桌面键盘交出来的一次输入，经 `ProviderKeyBridge` 发给目标。
    func sendKeyboardInput(_ input: RemoteDesktopInput) {
        for message in ProviderKeyBridge.messages(for: input, target: target) {
            switch message {
            case .key(let code, let down): sendKey(virtualKey: code, down: down)
            case .text(let text): paste(text)
            }
        }
    }
}
