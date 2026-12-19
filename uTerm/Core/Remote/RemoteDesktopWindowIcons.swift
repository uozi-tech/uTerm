import SwiftUI

/// 窗口列表带来的 App 图标（`RemoteDesktopWindowList.icons`），解码一次后按 App 名取。三处窗口选择器共用。
/// 老 Mac 不发图标：这时是空的，选择器照旧只显示名字。
struct RemoteDesktopWindowIcons {
    private var images: [String: Image] = [:]

    init() {}

    init(_ list: RemoteDesktopWindowList) {
        for (app, data) in list.icons ?? [:] {
            images[app] = Image(remoteImage: data)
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
