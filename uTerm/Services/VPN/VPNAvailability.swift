import Foundation
#if os(iOS)
import StoreKit
#endif

/// 前置 VPN 在这台设备上能不能用。中国大陆不允许未经许可的 VPN 功能：iOS 版在中国区商店下载的不给入口，
/// 已经从别的设备同步过来、引用了 VPN 的主机连接时报错（不改成直连）。Mac 版不走 App Store 分发，不受影响。
nonisolated enum VPNAvailability {
    static func isAvailable() async -> Bool {
        #if os(iOS)
        guard let storefront = await Storefront.current else { return true }
        return storefront.countryCode != "CHN"
        #else
        return true
        #endif
    }
}
