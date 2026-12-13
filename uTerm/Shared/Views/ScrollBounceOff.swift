import SwiftUI

extension View {
    /// 外层滚动视图滚到头不回弹。挂在 `ScrollView` 的内容上（不是 `ScrollView` 本身）。
    ///
    /// SwiftUI 的 `scrollBounceBehavior(.basedOnSize)` 只在内容不满一屏时不弹，内容一长照样弹，所以 Mac 上直接改底下
    /// `NSScrollView` 的弹性。iOS 保留系统的回弹。2026-12-12 用户要求 Markdown 预览和会话记录关掉。
    func scrollBounceOff() -> some View {
        #if os(macOS)
        background(ScrollElasticityOff())
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct ScrollElasticityOff: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        /// SwiftUI 更新滚动视图时可能把弹性改回去，每次布局都再核一遍（只是比较两个值）。
        override func layout() {
            super.layout()
            apply()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func apply() {
            guard let scroll = enclosingScrollView else { return }
            if scroll.verticalScrollElasticity != .none { scroll.verticalScrollElasticity = .none }
            if scroll.horizontalScrollElasticity != .none { scroll.horizontalScrollElasticity = .none }
        }
    }
}
#endif
