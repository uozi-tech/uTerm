import Darwin
import Foundation

/// 这台 Mac 上几个系统操作此刻绑着哪个快捷键（系统设置 › 键盘 › 键盘快捷键）。
///
/// 从 WindowServer 读（`SLSGetSymbolicHotKeyValue`，只读）：没改过的键在偏好文件里没有记录，沙盒里也读不到那份文件。
/// 符号不在了就什么都不报，主控端用系统默认键。
nonisolated enum RemoteSystemHotKeys {
    /// 系统给这些操作的编号。
    static let identifiers: [RemoteSystemAction: Int32] = [
        .missionControl: 32, .appWindows: 33, .showDesktop: 36, .spotlight: 64, .desktopLeft: 79, .desktopRight: 81,
    ]

    private typealias Value = @convention(c) (Int32, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt16>,
                                              UnsafeMutablePointer<UInt32>) -> Int32
    private typealias Enabled = @convention(c) (Int32) -> Bool

    private static let functions: (value: Value, enabled: Enabled)? = {
        let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        guard let library, let value = dlsym(library, "SLSGetSymbolicHotKeyValue"),
              let enabled = dlsym(library, "SLSIsSymbolicHotKeyEnabled") else { return nil }
        return (unsafeBitCast(value, to: Value.self), unsafeBitCast(enabled, to: Enabled.self))
    }()

    static func current() -> [String: RemoteSystemShortcut]? {
        guard let functions else { return nil }
        var found: [String: RemoteSystemShortcut] = [:]
        for (action, id) in identifiers {
            var character: UInt16 = 0, code: UInt16 = 0, flags: UInt32 = 0
            guard functions.value(id, &character, &code, &flags) == 0 else { continue }
            // 没绑键时键码是 0xFFFF。
            let enabled = functions.enabled(id) && code != .max
            found[action.rawValue] = RemoteSystemShortcut(code: code, modifiers: modifiers(flags).rawValue, enabled: enabled ? nil : false)
        }
        return found
    }

    /// `NSEvent.ModifierFlags` 的位 → 链路上的修饰键。
    static func modifiers(_ flags: UInt32) -> RemoteKeyModifiers {
        var result: RemoteKeyModifiers = []
        if flags & (1 << 17) != 0 { result.insert(.shift) }
        if flags & (1 << 18) != 0 { result.insert(.control) }
        if flags & (1 << 19) != 0 { result.insert(.option) }
        if flags & (1 << 20) != 0 { result.insert(.command) }
        if flags & (1 << 23) != 0 { result.insert(.function) }
        return result
    }
}
