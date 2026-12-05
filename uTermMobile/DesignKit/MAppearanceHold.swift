import SwiftUI

/// 外观偏好（同 `preferredColorScheme`）；跟随系统（`preferred == nil`）时，App 在后台期间停在离开那一刻的外观，
/// 回前台再跟上系统。
///
/// App 一进后台，系统就为切换器拍快照：把外观翻到另一种、拍一张、再翻回来。跟随系统的窗口每翻一次，整棵界面的
/// 文字、颜色都重新解析一遍（`CoveredFreezeCostProbeTests`：400 行文字约 200 ms），每个终端还要整份重载 Ghostty 配置，
/// 而这期间没有人在看——人要是马上切回来，主线程正忙着这些，界面不动（实机 iPhone Duo，2026-12-04：离开再回来卡五六秒，
/// 其中一段就是它）。外观设成深色 / 浅色的本来就没有这一段：窗口上有明确的外观，系统翻不动。这里让跟随系统的在后台期间
/// 也这样。
///
/// 代价：系统为另一种外观备的那张快照和当前外观一样。App 挂起期间系统外观变了（日落自动切），切换器里那张卡片
/// 还是旧外观，点开后才换——和设成深色 / 浅色时一样。
private struct MAppearanceHold: ViewModifier {
    let preferred: ColorScheme?

    @Environment(\.scenePhase) private var phase
    /// 此刻显示的外观（偏好经窗口生效后，这里读到的就是偏好值）。
    @Environment(\.colorScheme) private var shown
    @State private var held: ColorScheme?

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(preferred ?? held)
            .onChange(of: phase, initial: true) { _, phase in
                held = phase == .background ? shown : nil
            }
    }
}

extension View {
    /// 外观偏好；跟随系统时后台期间不跟着系统翻外观。见 `MAppearanceHold`。
    func mPreferredColorScheme(_ scheme: ColorScheme?) -> some View {
        modifier(MAppearanceHold(preferred: scheme))
    }
}
