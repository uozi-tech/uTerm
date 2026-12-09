import SwiftUI
import UIKit

/// 所在窗口里第一次有手指按下时调一次 `onTouch`，之后不再报。只看不拦：不取消、不延迟触摸，识别器自己永远不成功
///（同测试里的 `RealTouchWatch`）。从视图树里拿掉时识别器跟着摘掉。
///
/// 用处：启动时恢复上次的标签要等订阅状态读出来，刚装完 App 时要好几秒；这期间用户已经在主机页上点开了东西，
/// 再把工作区滑进来就盖在他打开的东西底下（2026-12-09 Duo：Mac 面板和「在哪个目录打开？」底下滑进来一个终端）。
struct FirstTouchObserver: UIViewRepresentable {
    let onTouch: () -> Void

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.onTouch = onTouch
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        view.onTouch = onTouch
    }

    static func dismantleUIView(_ view: HostView, coordinator: ()) {
        view.detach()
    }

    final class HostView: UIView {
        var onTouch: (() -> Void)?
        private let watch = Watch()
        private weak var attachedWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window, !watch.fired else { return }
            watch.onTouch = { [weak self] in
                self?.onTouch?()
                self?.detach()
            }
            window.addGestureRecognizer(watch)
            attachedWindow = window
        }

        func detach() {
            attachedWindow?.removeGestureRecognizer(watch)
            attachedWindow = nil
        }
    }

    private final class Watch: UIGestureRecognizer {
        var onTouch: (() -> Void)?
        private(set) var fired = false

        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            state = .failed
            guard !fired else { return }
            fired = true
            // 识别器还在处理这次触摸，摘掉它放到下一拍。
            let onTouch = onTouch
            DispatchQueue.main.async { onTouch?() }
        }

        override func canPrevent(_: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by _: UIGestureRecognizer) -> Bool { false }
    }
}
