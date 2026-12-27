#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 窗口列表带来的 App 图标（`RemoteDesktopWindowList.icons`），解码一次后按 App 名取。三处窗口选择器共用。
/// 老 Mac 不发图标：这时是空的，选择器照旧只显示名字。
struct RemoteDesktopWindowIcons {
    private var images: [String: RemotePlatformImage] = [:]

    init() {}

    init(_ list: RemoteDesktopWindowList) {
        for (app, data) in list.icons ?? [:] {
            images[app] = RemotePlatformImage(data: data)
        }
    }

    var isEmpty: Bool { images.isEmpty }

    subscript(app: String) -> RemotePlatformImage? { images[app] }
}
