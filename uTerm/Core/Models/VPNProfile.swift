import Foundation
import SwiftData

/// VPN 的种类（协议 + 认证方式）。以 rawValue 持久化；**已有的值永远不改**（改了 = 丢已保存的 VPN）。
nonisolated enum VPNKind: String, CaseIterable, Sendable {
    /// IKEv2 + 预共享密钥。
    case ikev2SharedSecret = "ikev2-psk"
    /// IKEv2 + 用户名密码（EAP-MSCHAPv2），服务器用证书证明自己。
    case ikev2Password = "ikev2-eap"
    /// IKEv2 + 客户端证书（.p12）。
    case ikev2Certificate = "ikev2-cert"
    /// Cisco IPSec（IKEv1）：组名 + 组密码，可选 XAuth 用户名密码。
    case ciscoIPSec = "ikev1-cisco"

    var label: String {
        switch self {
        case .ikev2SharedSecret: String(localized: "IKEv2 · 共享密钥")
        case .ikev2Password: String(localized: "IKEv2 · 用户名和密码")
        case .ikev2Certificate: String(localized: "IKEv2 · 证书")
        case .ciscoIPSec: String(localized: "Cisco IPSec")
        }
    }

    /// 选种类时的一句说明。
    var detail: String {
        switch self {
        case .ikev2SharedSecret: String(localized: "本机和服务器用同一个密钥认证")
        case .ikev2Password: String(localized: "用户名和密码登录（EAP-MSCHAPv2），服务器出示证书")
        case .ikev2Certificate: String(localized: "用客户端证书（.p12）登录，服务器出示证书")
        case .ciscoIPSec: String(localized: "IKEv1：组名和组密码，可加用户名密码（XAuth）")
        }
    }

    /// 要不要用户名密码（EAP 一定要，Cisco 的 XAuth 可选）。
    var usesUsername: Bool { self == .ikev2Password || self == .ciscoIPSec }
    var usesSharedSecret: Bool { self == .ikev2SharedSecret || self == .ciscoIPSec }
    var usesCertificate: Bool { self == .ikev2Certificate }
    /// 服务器用证书证明自己（可导入 CA、要核对证书上的名字）。
    var serverUsesCertificate: Bool { self == .ikev2Password || self == .ikev2Certificate }
}

/// 一个前置 VPN：连某些主机之前先建的 IPsec 隧道（uTerm 自己跑的用户态隧道，只走 uTerm 的连接，不改系统网络）。
///
/// 密钥不入库：共享密钥、密码、客户端证书（.p12）与它的密码按 `id` 存进 `KeychainStore`
/// （`id/gatewaySecret` 等，见 `SecretKind`），经 iCloud 钥匙串同步。主机经 `ServerProfile.vpnID` 引用它
/// （外键，同 `keyID` 的做法），删 VPN 时由 `VPNProfileStore.delete` 清掉引用。
///
/// **持久化名字刻意中性**（这个功能不往前摆）：SwiftData 的实体名取类名，所以模型类叫 `HostGateway`
/// （CloudKit 里是 `CD_HostGateway`），主机上的外键存成 `gatewayID`，钥匙串条目的后缀是 `gateway…`；
/// 代码里照旧用 `VPNProfile` / `vpnID`。这几个名字已经上了 CloudKit 之后**永远不改**。
///
/// CloudKit 约束：所有属性有默认值或可空，无 `@Attribute(.unique)`，不用 `@Relationship`。
typealias VPNProfile = HostGateway

@Model
final class HostGateway {
    var id: UUID = UUID()
    var name: String = ""
    /// `VPNKind` 的 rawValue。
    var kindRaw: String = VPNKind.ikev2SharedSecret.rawValue
    /// 服务器地址（域名或 IP）。
    var server: String = ""
    /// 服务器的身份（IKEv2 的 IDr；空 = 不核对，证书认证时退到核对服务器地址）。
    var remoteIdentifier: String = ""
    /// 本机的身份：IKEv2 的 IDi；Cisco IPSec 的组名（空 = Main Mode）。
    var localIdentifier: String = ""
    /// EAP / XAuth 的用户名（Cisco 留空 = 不做 XAuth）。
    var username: String = ""
    /// 用户导入的根 CA（DER）。服务器证书不是系统信任的 CA 签的时用。
    var trustedCertificate: Data?
    /// 用户确认过的服务器证书指纹（SHA-256 十六进制，逗号分隔）。
    var pinnedFingerprints: String = ""
    var createdAt: Date = Date()
    /// 影响协商的设置改过的时间：隧道按「id + 它」共用，改了设置旧隧道空闲后断开、下次按新设置建。
    var modifiedAt: Date = Date()
    var sortOrder: Int = 0

    init() {}

    var kind: VPNKind {
        get { VPNKind(rawValue: kindRaw) ?? .ikev2SharedSecret }
        set { kindRaw = newValue.rawValue }
    }

    var fingerprintSet: Set<String> {
        Set(pinnedFingerprints.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty })
    }

    func pin(fingerprint: String) {
        var set = fingerprintSet
        set.insert(fingerprint.lowercased())
        pinnedFingerprints = set.sorted().joined(separator: ",")
        modifiedAt = Date()
    }

    /// 列表里的副标题：「IKEv2 · 共享密钥 · vpn.example.com」。
    var summary: String { "\(kind.label) · \(server)" }
}
