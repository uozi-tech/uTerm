import SwiftUI

/// 浮在内容上面的控件的底：iOS 26 起是系统的液态玻璃，更早的系统由调用处给退路。
///
/// 只给浮层用（胶囊、提示条、输入区、标签条上的按钮），卡片、列表行这些内容仍是实底；玻璃里面不再叠第二层玻璃（HIG）。
/// 玻璃自带边缘高光和投影，`fallback` 里的描边、投影别再加到玻璃上。
extension View {
    /// `interactive`：按住时玻璃跟着手指略微放大、发亮。四周要有余量，贴着屏幕边的控件别开（见 `mWorkspaceGlass`）；
    /// 按钮配 `MGlassPressStyle`，不配 `MPressStyle`（两套按压反馈会叠在一起）。
    @ViewBuilder
    func mGlass<S: Shape, Fallback: View>(in shape: S, tint: Color? = nil, interactive: Bool = false,
                                          @ViewBuilder fallback: (Self) -> Fallback) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            fallback(self)
        }
    }

    /// 浮在终端上的查找栏、提示条：更早的系统退回系统材质。
    func mFloatingGlass<S: Shape>(in shape: S) -> some View {
        mGlass(in: shape) { $0.background(.regularMaterial, in: shape) }
    }

    /// 浮在聊天、会话记录上的跳转胶囊：更早的系统是浮层实底、细描边、淡而散的投影。
    func mFloatingPill() -> some View {
        mGlass(in: Capsule(), interactive: true) {
            $0.background(M.overlay, in: Capsule())
                .overlay { Capsule().strokeBorder(M.border) }
                // 2026-12-14 用户嫌原来的 0.18 / 5 太重。
                .shadow(color: .black.opacity(0.08), radius: 12, y: 3)
        }
        .contentShape(Capsule())
    }
}

/// 可交互玻璃上的按钮：iOS 26 起画面反馈由玻璃自己给，这里只震一下；更早的系统同 `MPressStyle`。
struct MGlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                configuration.label
            } else {
                configuration.label.modifier(MPressEffect(pressed: configuration.isPressed))
            }
        }
        .onChange(of: configuration.isPressed) { _, pressed in
            if pressed { MHaptics.press(intensity: 0.7) }
        }
    }
}
