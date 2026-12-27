import AppKit
import SwiftUI
import UDesignKit

extension ForwardKind {
    /// 本地跟强调色、远程紫、动态绿。放在界面这一层，模型不依赖界面库。
    @MainActor
    var tint: NSColor {
        switch self {
        case .local: UDNSColor.accentInk
        case .remote: NSColor(srgbRed: 0.749, green: 0.353, blue: 0.949, alpha: 1)
        case .dynamic: UDNSColor.success
        }
    }
}
