import UDesignKit
import SwiftUI
import AppKit

/// 工作区窗口的**钉色 NSColor**。视图层配色已统一走 DesignKit `UD` token（深 / 浅
/// 动态）；这里只剩 AppKit 层窗口去玻璃 / 不透明底所需的 `NSColor`（SwiftUI `Color`
/// 不便直接给 `window.backgroundColor` / `layer.backgroundColor`），与
/// `UD.bg`/`UD.panel` 同值，随外观深/浅动态解析。
///
/// 标 `nonisolated` 让常量能在任意上下文读取；`NSColor` 常量跨线程安全。
enum WS {
    /// `UD.bg` 的 NSColor 版（深 #000000 / 浅 #FFFFFF）—— 窗口不透明底色 / AppKit 去玻璃用。
    nonisolated static let bgNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    }
    /// `UD.panel` 的 NSColor 版（深 #1C1C1E / 浅 #FFFFFF）—— 标题栏拖动手柄实色底。
    /// 日间与 `bgNSColor` 同值（全部统一纯白 = UDInput 的白）：标题栏 chrome 与窗口底无缝。
    nonisolated static let panelNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 28/255, green: 28/255, blue: 30/255, alpha: 1)
            : NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    }
    /// `UD.pageBg` 的 NSColor 版（深 #000000 / 浅 #F5F5F5）—— 分区方案 v3 的**窗口画布**：
    /// 标题栏 / 状态栏 / 导航侧栏直接画在它上面，内容卡浮在其上。给已改成「画布 + 内容卡」
    /// 的窗口（工作区 / 纯终端 / SFTP / 欢迎）做窗口钉色与标题栏拖动手柄底色。
    nonisolated static let canvasNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            : NSColor(srgbRed: 245/255, green: 245/255, blue: 245/255, alpha: 1)
    }
}

/// 把宿主 `NSWindow` 去玻璃 + 不透明底色，但**不改标题栏样式**，外观跟随全局设置
///（`NSApp.appearance`，由 `AppAppearanceSync` 驱动） —— 给保留系统窗口 chrome 的
/// 窗口用（如新建服务器表单 `ServerFormView`、密钥管理窗口）。工作区主窗口用更激进
/// 的 `WorkspaceWindowChrome`（透明标题栏 + full-size content）。
struct WorkspaceWindowAppearance: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PinView() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? PinView)?.apply() }

    private final class PinView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                MainActor.assumeIsolated { self?.apply() }
            }
        }
        func apply() {
            guard let window else { return }
            window.appearance = nil   // 跟随 NSApp.appearance（密钥管理 / 新建服务器表单也随主题）
            window.isOpaque = true
            window.backgroundColor = WS.bgNSColor
            var root: NSView? = window.contentView
            while let parent = root?.superview { root = parent }
            if let root { Self.deglass(root) }
        }
        private static func deglass(_ view: NSView) {
            if let effect = view as? NSVisualEffectView {
                effect.blendingMode = .withinWindow
                effect.state = .inactive
                effect.material = .windowBackground
            }
            for sub in view.subviews { deglass(sub) }
        }
    }
}
