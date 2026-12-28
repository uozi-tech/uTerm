import AppKit

/// 快捷键归谁（docs/tolo-embed.md「快捷键」）。界面会先收到全部 ⌘ 组合键，所以属于 uTerm 的要在给它之前拿走。
nonisolated enum ToloShortcut {
    case uTerm
    /// uTerm 的菜单里也有，但只对终端窗口起作用，在这里归 Tolo，不再传给菜单。
    case tolo
    /// 界面不处理时再给菜单。
    case either

    static func owner(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> ToloShortcut {
        let modifiers = modifiers.intersection([.command, .shift, .option, .control])
        switch (key.lowercased(), modifiers) {
        case ("w", .command), ("n", .command), ("n", [.command, .shift]), (",", .command), ("q", .command), ("h", .command),
             ("h", [.command, .option]), ("m", .command), ("k", [.command, .option]), ("`", .command): return .uTerm
        case ("t", .command), ("s", .command), ("d", .command), ("d", [.command, .shift]): return .tolo
        default: return .either
        }
    }
}
