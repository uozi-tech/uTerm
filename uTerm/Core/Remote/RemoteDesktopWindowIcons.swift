import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 窗口列表带来的 App 图标（`RemoteDesktopWindowList.icons`），解码一次后按 App 名取。三处窗口选择器共用。
/// 老 Mac 不发图标：这时是空的，选择器照旧只显示名字。
struct RemoteDesktopWindowIcons {
    private var images: [String: Image] = [:]

    init() {}

    init(_ list: RemoteDesktopWindowList) {
        for (app, data) in list.icons ?? [:] {
            #if canImport(UIKit)
            if let image = UIImage(data: data) { images[app] = Image(uiImage: image) }
            #elseif canImport(AppKit)
            if let image = NSImage(data: data) { images[app] = Image(nsImage: image) }
            #endif
        }
    }

    var isEmpty: Bool { images.isEmpty }

    subscript(app: String) -> Image? { images[app] }
}

/// 组标题上的 App 图标；没有图标时不占位。
struct RemoteDesktopWindowIconView: View {
    let image: Image?
    var side: CGFloat = 18

    var body: some View {
        if let image {
            image.resizable().interpolation(.high)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        }
    }
}
