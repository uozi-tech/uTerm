import SwiftUI

extension View {
    /// 浮在远程画面上的控件的底：iOS 26 起是系统的液态玻璃，更早退回磨砂材质加描边。
    ///
    /// `shade`：玻璃里垫多深的黑。画面底下常是整片白的窗口，不垫的话白图标看不清
    /// （2026-11-18 user：「按钮的配色很灾难」；2026-12-25 user：「功能按钮也要换成液态玻璃」）。
    @ViewBuilder
    func mFloatingGlass<S: InsettableShape>(in shape: S, shade: Double = 0.42) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.tint(.black.opacity(shade)), in: shape)
        } else {
            background(.black.opacity(shade), in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
        }
    }
}
