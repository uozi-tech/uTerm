import SwiftData
import SwiftUI

/// 设置 › 连接：进 `ConnectionSettingsScreen`（SSH 超时 / 主机密钥校验 / SFTP 并发，与 Mac 同步），
/// 以及前置 VPN 的列表（`VPNsScreen`；中国区商店下载的不显示，见 `VPNAvailability`）。
struct SettingsConnectionSection: View {
    @Query private var vpns: [VPNProfile]
    @State private var vpnAvailable = false
    @AppStorage(DefaultsKey.sshConnectTimeout) private var connectTimeout = ConnectionPresentation.defaultTimeout
    @AppStorage(DefaultsKey.sshHostKeyPolicy) private var hostKeyPolicyRaw = SSHHostKeyPolicy.ask.rawValue

    private var summary: String {
        let policy = SSHHostKeyPolicy(rawValue: hostKeyPolicyRaw) ?? .ask
        return String(localized: "超时 \(ConnectionPresentation.timeoutLabel(connectTimeout)) · 密钥校验\(policy.localizedLabel)")
    }

    var body: some View {
        MInsetGroup(header: String(localized: "settings.connection", defaultValue: "连接", comment: "设置分区：SSH 连接（名词）")) {
            NavigationLink(value: SettingsRoute.connection) {
                MInsetRow(icon: "network", label: String(localized: "settings.connection", defaultValue: "连接", comment: "设置分区：SSH 连接（名词）"), sub: summary, chevron: true,
                          last: !vpnAvailable)
            }.buttonStyle(MRowStyle())
            if vpnAvailable {
                NavigationLink(value: SettingsRoute.vpns) {
                    MInsetRow(icon: "vpn", label: String(localized: "VPN"), sub: vpnSummary, chevron: true, last: true)
                }.buttonStyle(MRowStyle())
            }
        }
        .task { vpnAvailable = await VPNAvailability.isAvailable() }
    }

    private var vpnSummary: String {
        vpns.isEmpty ? String(localized: "连主机之前先建 IPSec VPN") : String(localized: "\(vpns.count) 个 VPN")
    }
}
