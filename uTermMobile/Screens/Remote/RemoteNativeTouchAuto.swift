import Foundation

/// 触摸屏模式下自动打开原生触摸：没有开关（2026-12-27 user 定），能用就用，用不了照旧模拟鼠标。
///
/// 每次连上都会走一遍，所以同一件事不能反复打扰：没填密码的 Mac 不再要第二次，没开「屏幕共享」只说一次。
nonisolated enum RemoteNativeTouchStep: Equatable, Sendable {
    /// 已经能用，或者连接换了、新的那条会自己再来。
    case done
    /// 用手机里存着的登录密码再试。
    case useSavedPassword
    /// 请用户输入登录密码。`wrong`：刚才那个没通过。
    case askPassword(wrong: Bool)
    /// 这次打开画面不再试，用模拟鼠标。
    case giveUp(Reason?)

    enum Reason: Equatable, Sendable { case sharingOff, failed }

    /// - Parameters:
    ///   - outcome: Mac 的回复；nil = 等的时候重连了。
    ///   - sentPassword: 这次请求带了密码。
    ///   - hasSaved: 手机里存着这台 Mac 的密码。
    ///   - declined: 用户对这台 Mac 关掉过密码框。
    ///   - toldSharingOff: 说过这台 Mac 没开屏幕共享。
    static func next(after outcome: RemoteNativeTouchResult.Outcome?, sentPassword: Bool, hasSaved: Bool, declined: Bool,
                     toldSharingOff: Bool) -> Self {
        switch outcome {
        case .ready, nil: .done
        case .needsPassword where declined: .giveUp(nil)
        case .needsPassword: hasSaved && !sentPassword ? .useSavedPassword : .askPassword(wrong: false)
        case .rejected: .askPassword(wrong: true)
        case .sharingOff: .giveUp(toldSharingOff ? nil : .sharingOff)
        // 没登录过就谈不上失败，用户也没在等，不用说。
        case .notAllowed, .failed: .giveUp(sentPassword ? .failed : nil)
        case .unsupported: .giveUp(nil)
        }
    }
}

/// 按 Mac 记着的两件事，只存本机。
nonisolated struct RemoteNativeTouchMemory {
    var defaults = UserDefaults.standard

    /// 关掉过密码框：不再主动要。存了新密码就清掉。
    func declined(_ mac: UUID?) -> Bool { contains(mac, DefaultsKey.remoteDesktopNativeTouchDeclined) }
    func setDeclined(_ declined: Bool, _ mac: UUID?) { set(declined, mac, DefaultsKey.remoteDesktopNativeTouchDeclined) }

    /// 说过这台 Mac 没开屏幕共享。
    func toldSharingOff(_ mac: UUID?) -> Bool { contains(mac, DefaultsKey.remoteDesktopNativeTouchSharingTold) }
    func setToldSharingOff(_ mac: UUID?) { set(true, mac, DefaultsKey.remoteDesktopNativeTouchSharingTold) }

    private func contains(_ mac: UUID?, _ key: String) -> Bool {
        guard let mac else { return false }
        return defaults.stringArray(forKey: key)?.contains(mac.uuidString) == true
    }

    private func set(_ on: Bool, _ mac: UUID?, _ key: String) {
        guard let mac else { return }
        let others = (defaults.stringArray(forKey: key) ?? []).filter { $0 != mac.uuidString }
        defaults.set(on ? others + [mac.uuidString] : others, forKey: key)
    }
}
