import Foundation
import UIPSecKit

/// VPN 设置页的「测试连接」：按表单里的值建一次隧道、读出分到的地址，随即断开。不进隧道表，不影响正在用的隧道。
nonisolated enum VPNTester {
    struct Success: Sendable, Equatable {
        let virtualAddress: String
        let dnsServers: [String]

        /// 「已连上，本机地址 10.10.10.2，DNS 10.10.10.1」。
        var message: String {
            if dnsServers.isEmpty {
                return String(localized: "已连上，分到的地址 \(virtualAddress)")
            }
            let dns = dnsServers.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
            return String(localized: "已连上，分到的地址 \(virtualAddress)，DNS \(dns)")
        }
    }

    /// `approve`：服务器证书不受信任时问用户（同意后由调用方把指纹记进草稿）。
    static func run(_ vpn: VPNSnapshot, secrets: any KeychainReading & Sendable,
                    approve: (@Sendable (IKEv2CertificateProblem) async -> Bool)? = nil) async throws -> Success {
        let configuration = try await VPNConnector.configuration(for: vpn, keychain: secrets, approve: approve)
        let tunnel: IPSecTunnel
        do {
            tunnel = try await IPSecTunnel.establish(configuration, timeout: .seconds(20))
        } catch let error as IPSecError {
            throw VPNConnectError(vpnName: vpn.name, reason: .tunnel(error))
        }
        let parameters = await tunnel.parameters
        await tunnel.close()
        return Success(virtualAddress: parameters.map { $0.virtualAddress.description } ?? "",
                       dnsServers: parameters?.dnsServers.map(\.description) ?? [])
    }
}
