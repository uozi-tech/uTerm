import AppKit

// MARK: - 主列表键位映射（纯函数，便于单测）

/// Welcome 主机列表的键盘动作。`WelcomeKeymap.listAction` 把一次 keyDown 归类成这些动作之一。
nonisolated enum WelcomeListKey: Equatable, Sendable {
    case prev          // ↑ 上一台
    case next          // ↓ 下一台
    case first         // ⌘↑ 第一台
    case last          // ⌘↓ 最后一台
    case edit          // ⌘E 编辑选中
    case delete        // ⌘⌫ 删除选中
    case duplicate     // ⌘D 复制选中主机为新服务器（预填新建表单）
}

/// 把一次按键（已拆成 keyCode / 字符 / 修饰键 / 是否在文本编辑）映射成主机列表动作。
///
/// 纯函数、无副作用：命令面板开关、有没有选中等判断留给 `WelcomeModel.handleKey`，这里只做「键 → 语义」翻译。
nonisolated enum WelcomeKeymap {
    // macOS 虚拟键码（HIToolbox `Events.h`）。
    static let upArrow: UInt16 = 126
    static let downArrow: UInt16 = 125
    /// 主键盘与小键盘的回车。
    static let returnKeys: Set<UInt16> = [36, 76]
    private static let deleteKey: UInt16 = 51   // ⌫ backspace

    /// 回车打开选中的主机：↵ 工作区、⌥↵ 终端、⌘↵ SFTP、⇧↵ Code；「仅 SFTP」的主机 ↵ 就是 SFTP，别的都不接。
    @MainActor
    static func openAction(_ modifiers: NSEvent.ModifierFlags, sftpOnly: Bool) -> WelcomeModel.HostAction? {
        if sftpOnly { return modifiers.isEmpty ? .openSFTP : nil }
        return switch modifiers {
        case []: .connect
        case .option: .openTerminalWindow
        case .command: .openSFTP
        case .shift: .openCode
        default: nil
        }
    }

    static func listAction(keyCode: UInt16,
                           chars: String,
                           command: Bool,
                           option: Bool,
                           control: Bool,
                           isTextEditing: Bool) -> WelcomeListKey? {
        // 带 ⌥ / ⌃ 的组合留给侧栏（⌥↑↓）或系统，主列表一概不接。
        if option || control { return nil }

        if command {
            switch keyCode {
            case upArrow:   return .first
            case downArrow: return .last
            // 文本编辑态下 ⌘⌫ = 删到行首，必须放行，绝不当成「删服务器」。
            case deleteKey: return isTextEditing ? nil : .delete
            default: break
            }
            switch chars {
            case "e": return .edit
            // ⌘D 复制为新服务器；文本编辑态下放行（不抢输入框）。
            case "d": return isTextEditing ? nil : .duplicate
            default:  return nil
            }
        }

        // 裸方向键（含 fn / numericPad 标志，故只判 command/option/control）：移动选中。
        switch keyCode {
        case upArrow:   return .prev
        case downArrow: return .next
        default:        return nil
        }
    }
}

// MARK: - 侧栏可导航条目顺序（纯函数，便于单测）

/// 侧栏一个可键盘跳转的目标：某个主机分区，或「快捷命令」/「我的 Mac」/「Provider」/「VPN」面板。
nonisolated enum WelcomeNavTarget: Hashable, Sendable {
    case section(NavSection)
    case quickCommands
    case remoteMacs
    case providers
    case vpns
}

/// 侧栏 ⌘1…⌘9 / ⌥↑↓ 的条目顺序——必须与 `WelcomeSidebar` 里各行的顺序逐项对齐，
/// 否则数字提示与实际跳转会错位。抽成纯函数以便单测锁定顺序。
nonisolated enum WelcomeSidebarNav {
    static func entries(pinnedCount: Int,
                        recentCount: Int,
                        showsGroupSection: Bool,
                        groupNames: [String],
                        ungroupedCount: Int,
                        showsVPNs: Bool = false) -> [WelcomeNavTarget] {
        var result: [WelcomeNavTarget] = []
        if pinnedCount > 0 { result.append(.section(.pinned)) }
        if recentCount > 0 { result.append(.section(.recent)) }
        if showsGroupSection { result.append(.section(.allHosts)) }
        for name in groupNames { result.append(.section(.group(name))) }
        if ungroupedCount > 0 { result.append(.section(.ungrouped)) }
        result.append(.quickCommands)
        result.append(.remoteMacs)
        result.append(.providers)
        // 前置 VPN 不往前摆：还没有 VPN 时侧栏不出这一项（从主机表单的「前置 VPN」新建）。
        if showsVPNs { result.append(.vpns) }
        return result
    }

    /// 第 `target` 项的 ⌘ 数字提示（"⌘1"…"⌘9"）；超过 9 项或不在表内返回 nil。
    static func shortcutHint(for target: WelcomeNavTarget, in entries: [WelcomeNavTarget]) -> String? {
        guard let idx = entries.firstIndex(of: target), idx < 9 else { return nil }
        return "⌘\(idx + 1)"
    }
}

// MARK: - 窗口级 keyDown 监听

/// 欢迎窗口的按键先交给 `handle`，返回 true 就不再往下发。不用先点中列表，焦点在搜索框里也管用；
/// 只看本窗口的事件，弹窗（编辑表单等）是另一扇窗口，天然排除在外。
final class WelcomeKeyMonitor: NSView {
    private let handle: @MainActor (NSEvent) -> Bool
    nonisolated(unsafe) private var monitor: Any?

    init(_ handle: @escaping @MainActor (NSEvent) -> Bool) {
        self.handle = handle
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window, event.window === window else { return event }
            return handle(event) ? nil : event
        }
    }
}
