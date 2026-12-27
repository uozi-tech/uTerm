import SwiftUI

/// 每扇窗口内容的最外层：主题、语言、标题栏拖动区、应用锁，以及离开 `Scene` 后要自己给的环境值。
struct AppWindowRoot<Content: View>: View {
    let window: AppWindowState
    /// nil = 免锁（调试窗口）。
    let lock: AppLockModel?
    /// 见 `AppLockGate.mountsContentWhileLocked`。
    var mountsContentWhileLocked = false
    /// 远程桌面那类固定深色的窗口不跟主题。
    var followsAppearance = true
    @ViewBuilder let content: Content

    @AppStorage(DefaultsKey.appearancePreference) private var appearance = AppearancePreference.system.rawValue
    @AppStorage(DefaultsKey.appLanguage) private var language = AppLanguage.system.rawValue

    var body: some View {
        Group {
            if followsAppearance {
                content.modifier(AppAppearanceSync(preference: AppearancePreference(rawValue: appearance) ?? .system))
            } else {
                content
            }
        }
        .modifier(LocaleOverride(locale: (AppLanguage(rawValue: language) ?? .system).locale))
        .modifier(TitlebarDragRegion())
        .modifier(OptionalAppLockGate(lock: lock, mountsContentWhileLocked: mountsContentWhileLocked))
        .environment(\.scenePhase, window.scenePhase)
        .environment(\.closeWindow, { [weak window] in window?.close() })
    }
}

private struct OptionalAppLockGate: ViewModifier {
    let lock: AppLockModel?
    let mountsContentWhileLocked: Bool

    func body(content: Content) -> some View {
        if let lock {
            content.appLockGate(lock, mountsContentWhileLocked: mountsContentWhileLocked)
        } else {
            content
        }
    }
}
