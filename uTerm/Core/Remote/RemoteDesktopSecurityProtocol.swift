import Foundation

/// Mac → 手机：锁屏与帘幕状态（`desktopScreenState`，桌面通道）。只发给声明了 `desktop-unlock` 的手机。
nonisolated struct RemoteDesktopScreenState: Codable, Equatable, Sendable {
    /// Mac 停在锁屏界面上。
    var locked: Bool
    /// 帘幕模式开着：Mac 的物理屏是黑的，本机键鼠暂停。
    var curtained: Bool
    /// 这台 Mac 允许手机远程解锁、挂帘幕（开了设置里的开关，并且有「辅助功能」授权）。
    var unlockAvailable: Bool
    /// 屏上正等着验证的系统框（要 Touch ID 或登录密码的那种）。只发给声明了 `desktop-auth-prompt` 的对端；
    /// 老对端解码时忽略这个键。
    var authPrompt: RemoteDesktopAuthPrompt? = nil
    /// Mac 此刻开着安全输入（`IsSecureEventInputEnabled()`），为 false 时省略。这是整机的开关，不等于正在输密码：
    /// 开着「安全键盘输入」的终端、后台的密码管理器也算。要不要换密码键盘看 `expectsPassword`。
    var secureInput: Bool? = nil
    /// 锁着、允许远程解锁，却没有自动解锁的原因，主控端在解锁界面上说明。插件正常、没查到时不带；老主控端忽略这个键。
    var autoUnlockIssue: RemoteDesktopAutoUnlockIssue? = nil
    /// 看整块显示器时，那块屏顶上此刻显示着的菜单栏多高（显示器的点）。没显示（App 全屏、自动隐藏、锁屏）、只看一个
    /// 窗口时不带；老 Mac 不发，老主控端忽略这个键。手机据此把菜单栏两端收进屏幕圆角以内（`RemoteDesktopMenuBarFit`）。
    var menuBarHeight: Double? = nil
    /// 几个系统操作在这台 Mac 上实际绑着哪个快捷键（键是 `RemoteSystemAction` 的 rawValue）。老 Mac 不发，主控端用系统默认键。
    var shortcuts: [String: RemoteSystemShortcut]? = nil
    /// 帘幕开着时，正在看的那块屏上是不是真的盖着黑窗口（没接显示器的 Mac 不盖）。没开帘幕时不带；老 Mac 不发。
    var curtainCovers: Bool? = nil

    /// 触摸会落在帘幕的黑窗口上，只能模拟鼠标。老 Mac 开着帘幕时一律不收触摸。
    var curtainBlocksTouch: Bool { curtained && curtainCovers != false }

    /// 现在打的字确定是密码：停在锁屏上，或者屏上有要密码的系统框。主控端只在这时换密码键盘——
    /// 密码键盘切不到中文等输入法，只凭 `secureInput` 就换会让人一直打不了中文。
    var expectsPassword: Bool { secureInput == true && (locked || authPrompt != nil) }
}

/// 主控端能一键触发的系统操作。Mac 上没有公开的接口直接做这些事，只能按它们的快捷键。
nonisolated enum RemoteSystemAction: String, CaseIterable, Sendable {
    case missionControl, appWindows, showDesktop, spotlight, desktopLeft, desktopRight

    /// 系统的默认键，Mac 没报实际绑定时用。
    var defaultShortcut: RemoteSystemShortcut {
        func key(_ code: UInt16, _ modifiers: RemoteKeyModifiers) -> RemoteSystemShortcut {
            RemoteSystemShortcut(code: code, modifiers: modifiers.rawValue)
        }
        switch self {
        case .missionControl: return key(RemoteKeyMap.Key.up, .control)
        case .appWindows: return key(RemoteKeyMap.Key.down, .control)
        case .showDesktop: return key(RemoteKeyMap.Key.function[10], [])
        case .spotlight: return key(RemoteKeyMap.Key.space, .command)
        case .desktopLeft: return key(RemoteKeyMap.Key.left, .control)
        case .desktopRight: return key(RemoteKeyMap.Key.right, .control)
        }
    }
}

/// 一个系统操作绑着的快捷键。
nonisolated struct RemoteSystemShortcut: Codable, Equatable, Sendable {
    var code: UInt16
    var modifiers: UInt32
    /// 用户在系统设置里关掉了、或没绑键，是 false；开着时不带。
    var enabled: Bool? = nil

    /// 按下、抬起各一下；关掉了的是 nil。
    var strokes: [RemoteKeyStroke]? {
        guard enabled != false else { return nil }
        let modifiers = RemoteKeyModifiers(rawValue: modifiers)
        return [RemoteKeyStroke(code: code, down: true, modifiers: modifiers), RemoteKeyStroke(code: code, down: false, modifiers: modifiers)]
    }
}

/// 这台 Mac 锁着时为什么没有免密码自动解锁（「锁屏接入」插件的状态）。
nonisolated enum RemoteDesktopAutoUnlockIssue: String, Codable, Equatable, Sendable {
    case pluginMissing
    case pluginOutdated
    /// 以后的 Mac 说出的新原因，老主控端不提示。
    case other

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// Mac 上一个等着验证身份的系统框：管理员授权（SecurityAgent）或 App 调 LocalAuthentication（coreautha）。
/// 指纹没法远程给，主控端能做的是让 Mac 点「使用密码」、填登录密码，或取消这个框。
nonisolated struct RemoteDesktopAuthPrompt: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// 系统授权（装软件、改系统设置、`sudo`、脚本要管理员权限）：只有密码框。
        case authorization
        /// App 要验证身份（LocalAuthentication）：先是 Touch ID，可以改用密码。
        case localAuthentication
        /// 以后的 Mac 认出的新种类，老主控端按通用文案显示。
        case other

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .other
        }
    }

    /// 那个框的窗口号。主控端回应时带上，Mac 据此确认要填的还是同一个框（中途换了框就不填）。
    var id: UInt32
    var kind: Kind
}

/// 主控端 → Mac：回应屏上的验证框（`desktopAuthPrompt`，桌面通道）。密码只在 Mac 内存里用一次。
nonisolated struct RemoteDesktopAuthPromptRequest: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    enum Action: String, Codable, Sendable {
        /// 改用密码并填入登录密码、确认。
        case fill
        /// 取消这个框（等同在 Mac 上点「取消」）。
        case cancel
    }

    var requestID: UUID
    var promptID: UInt32
    var action: Action
    /// `fill` 时的登录密码。
    var password: String?

    /// 不让密码经 `print` / 字符串插值意外进日志。
    var description: String { "RemoteDesktopAuthPromptRequest(\(requestID), \(action.rawValue))" }
    var debugDescription: String { description }
}

/// Mac → 主控端：回应验证框的结果（`desktopAuthPromptResult`，桌面通道）。
nonisolated struct RemoteDesktopAuthPromptResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        /// 填完密码后框关了（通过了）。
        case accepted
        /// 填完密码后框还在：密码不对。
        case rejected
        /// 已取消。
        case cancelled
        /// 那个框已经不在了（Mac 前有人处理掉了，或换成了另一个框）。
        case gone
        /// 没能把框切到前台、或没找到密码输入框：密码没有输，免得打进别的 App。
        case notFocused
        /// 框在前台，但它没有可填的密码框（只是个提示，或只认指纹）：密码没有输。Mac 之后不再报这个框。
        /// 老主控端不认这个值，解不开结果、按超时处理。
        case noPasswordField
        /// Mac 没开远程解锁，或没有「辅助功能」授权，或这台设备不是正在看屏幕的那台。
        case notAllowed
        /// 等不到结果。
        case timedOut

        /// 以后的 Mac 加的新结果，老主控端按「等不到结果」显示，而不是整条结果解不开、干等到超时。
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Outcome(rawValue: raw) ?? .timedOut
        }
    }

    var requestID: UUID
    var outcome: Outcome
}

/// 手机 → Mac：用登录密码解锁锁屏（`desktopUnlock`，桌面通道）。密码只在 Mac 内存里用一次。
nonisolated struct RemoteDesktopUnlockRequest: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible {
    var requestID: UUID
    var password: String

    /// 不让密码经 `print` / 字符串插值意外进日志。
    var description: String { "RemoteDesktopUnlockRequest(\(requestID))" }
    var debugDescription: String { description }
}

/// Mac → 手机：解锁结果（`desktopUnlockResult`，桌面通道）。
nonisolated struct RemoteDesktopUnlockResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        /// 解开了，帘幕已挂上。
        case unlocked
        /// 输完密码回车后 Mac 仍锁着。不等于密码不对：Mac 读不到锁屏「拒绝了这个密码」的信号，
        /// 密码也可能根本没进锁屏的输入框（2026-11-08：一个卡住的选区截图抓着键盘，按键全被它吃掉）。
        /// 线上值沿用老版的 "rejected"，老手机照旧认得。
        case stillLocked = "rejected"
        /// Mac 上有程序占着键盘（截图选区等），按 Esc 也没让开：密码没有输。只发给声明了
        /// `desktopUnlockOutcomes` 的手机。
        case inputBlocked
        /// Mac 本来就没锁。
        case notLocked
        /// Mac 没开远程解锁，或没有「辅助功能」授权，或这台手机不是正在看屏幕的那台。
        case notAllowed
        /// 等不到锁屏状态变化。
        case timedOut
    }

    var requestID: UUID
    var outcome: Outcome
}

/// 手机 → Mac：开 / 关帘幕（`desktopCurtain`，桌面通道）。
nonisolated struct RemoteDesktopCurtainRequest: Codable, Equatable, Sendable {
    var on: Bool
}
