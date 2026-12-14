import Foundation
import Observation

/// 「允许手机远程控制终端」开关，持久化在 UserDefaults。
///
/// 默认**关闭**：打开后，同一局域网里配对过的设备能接入这台 Mac 上已打开的终端，等于交出
/// 这些 shell，所以要用户在设置里明确开一次。关着时连 Bonjour 都不广播。
@MainActor
@Observable
final class RemoteControlSettings {
    enum Keys {
        static let enabled = DefaultsKey.remoteEnabled
        static let customPort = DefaultsKey.remoteCustomPort
        static let desktopEnabled = DefaultsKey.remoteDesktopEnabled
        static let desktopUnlockEnabled = DefaultsKey.remoteDesktopUnlockEnabled
        static let desktopAudioEnabled = DefaultsKey.remoteDesktopAudioEnabled
        static let localShellEnabled = DefaultsKey.remoteLocalShellEnabled
        static let internetEnabled = DefaultsKey.remoteInternetEnabled
        static let internetDevices = DefaultsKey.remoteInternetDevices
        static let keepAwakeForInternet = DefaultsKey.remoteKeepAwakeForInternet
        static let deviceVouching = DefaultsKey.remoteDeviceVouching
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var onChange: (@MainActor (RemoteControlSettings) -> Void)?

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Keys.enabled)
            onChange?(self)
        }
    }

    /// 「允许远程桌面」（默认开，见 `freezeCapabilitiesForExistingUsers`）：不想让配对的设备看屏幕、动鼠标键盘就关掉。
    var isDesktopEnabled: Bool {
        didSet {
            guard isDesktopEnabled != oldValue else { return }
            defaults.set(isDesktopEnabled, forKey: Keys.desktopEnabled)
            onChange?(self)
        }
    }

    /// 「允许远程解锁」：Mac 锁屏时，配对过的手机能用登录密码解锁并进入帘幕模式（默认关）。在远程桌面之上
    /// 再单独开一次——解锁等于交出这台 Mac 的登录，比看屏幕更重。同一个开关也管替屏上的系统验证框（Touch ID /
    /// 密码）填登录密码（`desktop-auth-prompt`）：给出去的同样是登录密码。
    var isDesktopUnlockEnabled: Bool {
        didSet {
            guard isDesktopUnlockEnabled != oldValue else { return }
            defaults.set(isDesktopUnlockEnabled, forKey: Keys.desktopUnlockEnabled)
            onChange?(self)
        }
    }

    /// 「允许传输声音」：看桌面时把 Mac 的系统声音传到手机（默认开）。授权就是屏幕录制那一项（系统里叫
    /// 「录屏与系统录音」），所以不用再授权；手机上的扬声器按钮默认关，打开才传。
    var isDesktopAudioEnabled: Bool {
        didSet {
            guard isDesktopAudioEnabled != oldValue else { return }
            defaults.set(isDesktopAudioEnabled, forKey: Keys.desktopAudioEnabled)
            onChange?(self)
        }
    }

    /// 「允许手机打开本机终端」（默认开）：手机能在这台 Mac 上开一个登录 shell，也管远程文件与命令。
    var isLocalShellEnabled: Bool {
        didSet {
            guard isLocalShellEnabled != oldValue else { return }
            defaults.set(isLocalShellEnabled, forKey: Keys.localShellEnabled)
            onChange?(self)
        }
    }

    /// 只保存在被控 Mac 上。0 是系统分配端口的请求，不能存成下次启动时的监听端口。
    private(set) var customPort: UInt16

    func setCustomPort(_ value: UInt16) {
        guard value != 0, value != customPort else { return }
        customPort = value
        defaults.set(Int(value), forKey: Keys.customPort)
        onChange?(self)
    }

    /// 「允许经公网接入」（默认关）：Mac 注册到中继，配对过的设备不在同一局域网也能连。
    var isInternetEnabled: Bool {
        didSet {
            guard isInternetEnabled != oldValue else { return }
            defaults.set(isInternetEnabled, forKey: Keys.internetEnabled)
            onChange?(self)
        }
    }

    /// 以前逐台勾选的「允许经公网连接的设备」。现在不再决定谁能连（见 `allowsInternetAccess`），只照旧存取。
    var internetDevices: Set<UUID> {
        didSet {
            guard internetDevices != oldValue else { return }
            defaults.set(internetDevices.map(\.uuidString).sorted(), forKey: Keys.internetDevices)
            onChange?(self)
        }
    }

    /// 打开公网接入期间不让 Mac 闲置睡眠（默认关）：睡着就掉线，中继叫不醒它。
    var keepsAwakeForInternet: Bool {
        didSet {
            guard keepsAwakeForInternet != oldValue else { return }
            defaults.set(keepsAwakeForInternet, forKey: Keys.keepAwakeForInternet)
            onChange?(self)
        }
    }

    /// 「允许已配对的设备为它主人的其它设备开通」（默认开）。不让已配对设备多出权力：它本来就能经远程桌面
    /// 打开这里出一张邀请。关掉后担保一律拒绝，已经开通的设备不受影响。
    var isDeviceVouchingEnabled: Bool {
        didSet {
            guard isDeviceVouchingEnabled != oldValue else { return }
            defaults.set(isDeviceVouchingEnabled, forKey: Keys.deviceVouching)
            onChange?(self)
        }
    }

    /// 配对即授权（2026-12）：开着公网接入时，配对过的设备都能经公网连，不再逐台勾选。是不是配对过的设备由调用方
    /// 核对（信令与握手都先认身份），这里只看两个开关。`internetDevices` 留着不读：旧版远控进程的快照里还有它。
    func allowsInternetAccess(_ id: UUID) -> Bool {
        isEnabled && isInternetEnabled
    }

    init(defaults: UserDefaults = RemoteLocalState.defaults) {
        self.defaults = defaults
        Self.freezeCapabilitiesForExistingUsers(defaults)
        customPort = RemoteConstants.parseCustomPort(String(defaults.integer(forKey: Keys.customPort))) ?? RemoteConstants.customPort
        isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        isDesktopEnabled = defaults.object(forKey: Keys.desktopEnabled) as? Bool ?? true
        isDesktopUnlockEnabled = defaults.object(forKey: Keys.desktopUnlockEnabled) as? Bool ?? false
        isDesktopAudioEnabled = defaults.object(forKey: Keys.desktopAudioEnabled) as? Bool ?? true
        isLocalShellEnabled = defaults.object(forKey: Keys.localShellEnabled) as? Bool ?? true
        isInternetEnabled = defaults.object(forKey: Keys.internetEnabled) as? Bool ?? false
        internetDevices = Set((defaults.stringArray(forKey: Keys.internetDevices) ?? []).compactMap(UUID.init(uuidString:)))
        keepsAwakeForInternet = defaults.object(forKey: Keys.keepAwakeForInternet) as? Bool ?? false
        isDeviceVouchingEnabled = defaults.object(forKey: Keys.deviceVouching) as? Bool ?? true
    }

    /// 2026-12 起本机终端与远程桌面默认开（打开远程控制就能用，不用再逐项找开关）。已经开着远程控制的 Mac 不跟着变：
    /// 这两项没动过的，在第一次用新版本启动时写成原来的默认值「关」。只做一次。
    private static func freezeCapabilitiesForExistingUsers(_ defaults: UserDefaults) {
        guard defaults.object(forKey: DefaultsKey.remoteCapabilityDefaultsMigrated) == nil else { return }
        defaults.set(true, forKey: DefaultsKey.remoteCapabilityDefaultsMigrated)
        guard defaults.object(forKey: Keys.enabled) as? Bool == true else { return }
        for key in [Keys.desktopEnabled, Keys.localShellEnabled] where defaults.object(forKey: key) == nil {
            defaults.set(false, forKey: key)
        }
    }

    /// 开关变化时回调（起停 `RemoteHostServer`）。设置后立即回调一次，与持久化状态对齐。
    func observe(_ handler: @escaping @MainActor (RemoteControlSettings) -> Void) {
        onChange = handler
        handler(self)
    }
}
