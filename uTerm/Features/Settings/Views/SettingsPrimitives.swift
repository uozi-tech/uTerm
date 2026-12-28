import SwiftUI
import UDesignKit

/// 设置页的尺寸常量，与别的 app 共用一份。
typealias SettingsMetrics = UDSettingsMetrics

/// 设备列表的图标：机型（老版本没报机型就用名字）里带 iPad 的用 ipad，其余按 iPhone 画。
nonisolated func settingsDeviceSymbol(for name: String) -> String {
    name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
}

/// 配对过的设备的图标：Mac 按机型分笔记本 / 台式，其余按名字分 iPhone / iPad。
nonisolated func settingsDeviceSymbol(for peer: RemotePeer) -> String {
    RemoteDevicePlatform.symbol(platform: peer.platform, model: peer.model, name: peer.name)
}

/// 设备组里的设备的图标，规则同上。
nonisolated func settingsDeviceSymbol(for device: RemoteGroupDevice) -> String {
    RemoteDevicePlatform.symbol(platform: device.platform, model: device.model, name: device.name)
}

extension SettingsTone {
    /// 共享状态色调在 macOS 设置页上的颜色。
    var color: Color {
        switch self {
        case .muted:   return UD.text3
        case .neutral: return UD.text2
        case .active:  return UD.accentInk
        case .warning: return UD.caution
        case .success: return UD.success
        case .danger:  return UD.danger
        }
    }
}
