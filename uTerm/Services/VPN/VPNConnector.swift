import Foundation
import NIOCore
import os
import Security
import UIPSecKit
import USSHKit

/// 把 VPN 接到 SSH 的第一跳：建隧道的参数在隧道真的要建时才从钥匙串读（`IPSecTunnelRegistry` 只在没有现成隧道时调）。
/// 凭据不全、服务器连不上都直接报错——**绝不**退回不经 VPN 直连。
nonisolated enum VPNConnector {
    /// 最后一条连接收尾后隧道再留多久。
    static let idleTimeout: Duration = .seconds(30)

    /// 测试用：换掉建隧道时读密钥的钥匙串（真连用例不往用户的钥匙串里写东西）。App 里恒为 nil。
    static let keychainOverride = OSAllocatedUnfairLock<(any KeychainReading & Sendable)?>(initialState: nil)

    static func firstHop(for vpn: VPNSnapshot, keychain: (any KeychainReading & Sendable)? = nil) -> SSHFirstHop {
        let keychain = keychain ?? keychainOverride.withLock { $0 } ?? KeychainStore()
        let inner = IPSecTunnelRegistry.shared.dialer(key: vpn.tunnelKey, idleTimeout: idleTimeout) {
            try await configuration(for: vpn, keychain: keychain)
        }
        return SSHFirstHop(id: "vpn:\(vpn.tunnelKey)", dialer: VPNDialer(inner: inner, vpnName: vpn.name))
    }

    /// 由 VPN 设置与钥匙串里的密钥组出协商参数。`approve` 给「测试连接」问用户要不要信服务器证书。
    static func configuration(for vpn: VPNSnapshot, keychain: any KeychainReading & Sendable = KeychainStore(),
                              approve: (@Sendable (IKEv2CertificateProblem) async -> Bool)? = nil)
        async throws -> IPSecConfiguration {
        guard await VPNAvailability.isAvailable() else { throw VPNConnectError(vpnName: vpn.name, reason: .unavailable) }
        guard !vpn.server.isEmpty else { throw VPNConnectError(vpnName: vpn.name, reason: .missingServer) }
        func secret(_ kind: SecretKind) throws -> String {
            let value: String?
            do {
                value = try keychain.load(profileID: vpn.id, kind: kind)
            } catch {
                throw VPNConnectError(vpnName: vpn.name, reason: .keychain(FriendlyError.describe(error)))
            }
            guard let value, !value.isEmpty else {
                throw VPNConnectError(vpnName: vpn.name, reason: .missingCredential(kind))
            }
            return value
        }
        let address = try await resolve(vpn)
        switch vpn.kind {
        case .ciscoIPSec:
            let group = vpn.localIdentifier
            var configuration = IKEv1SessionConfiguration(
                server: address,
                localID: IKEv2Identification(type: IKEv2Identification.keyID,
                                             data: Array((group.isEmpty ? "uterm" : group).utf8)),
                presharedKey: Array(try secret(.vpnSharedSecret).utf8))
            configuration.mode = group.isEmpty ? .main : .aggressive
            if !vpn.username.isEmpty {
                configuration.xauth = .init(username: vpn.username, password: try secret(.vpnPassword))
            }
            return .ikev1(configuration)
        case .ikev2SharedSecret, .ikev2Password, .ikev2Certificate:
            let authentication: IKEv2Authentication
            var localID = vpn.localIdentifier.isEmpty ? nil : IKEv2Identification(text: vpn.localIdentifier)
            switch vpn.kind {
            case .ikev2Password:
                guard !vpn.username.isEmpty else { throw VPNConnectError(vpnName: vpn.name, reason: .missingUsername) }
                // 选填的共享密钥：拨号网关（FortiGate 等）用它证明自己，没填就要服务器出示证书。
                let gatewaySecret: String?
                do {
                    gatewaySecret = try keychain.load(profileID: vpn.id, kind: .vpnSharedSecret)
                } catch {
                    throw VPNConnectError(vpnName: vpn.name, reason: .keychain(FriendlyError.describe(error)))
                }
                authentication = .eapMSCHAPv2(
                    username: vpn.username, password: try secret(.vpnPassword),
                    serverSharedSecret: gatewaySecret.flatMap { $0.isEmpty ? nil : Array($0.utf8) })
                localID = localID ?? IKEv2Identification(text: vpn.username)
            case .ikev2Certificate:
                guard let data = Data(base64Encoded: try secret(.vpnCertificate)) else {
                    throw VPNConnectError(vpnName: vpn.name, reason: .missingCredential(.vpnCertificate))
                }
                let password = (try? keychain.load(profileID: vpn.id, kind: .vpnCertificatePassword)) ?? nil
                let identity: IKEv2ClientIdentity
                do {
                    identity = try IKEv2ClientIdentity.pkcs12(data, password: password ?? "")
                } catch let error as IKEv2ClientIdentity.ImportError {
                    throw VPNConnectError(vpnName: vpn.name, reason: .certificateImport(error))
                }
                authentication = .certificate(identity)
                localID = localID ?? identity.distinguishedName
            default:
                authentication = .presharedKey(Array(try secret(.vpnSharedSecret).utf8))
            }
            var configuration = IKEv2SessionConfiguration(
                server: address,
                localID: localID ?? IKEv2Identification(type: IKEv2Identification.keyID, data: Array("uterm".utf8)),
                remoteID: vpn.remoteIdentifier.isEmpty ? nil : IKEv2Identification(text: vpn.remoteIdentifier),
                authentication: authentication)
            configuration.serverName = vpn.server
            configuration.serverTrust = IKEv2ServerTrust(
                anchors: vpn.trustedCertificate.map { [Array($0)] } ?? [],
                pinnedFingerprints: Set(vpn.pinnedFingerprints.compactMap(Self.bytes(hex:))),
                approve: approve)
            return .ikev2(configuration)
        }
    }

    /// 服务器地址交给系统解析（隧道还没建，只能用本机的 DNS），优先 IPv4。
    private static func resolve(_ vpn: VPNSnapshot) async throws -> SocketAddress {
        let host = vpn.server
        return try await Task.detached {
            if let literal = try? SocketAddress(ipAddress: host, port: 500) { return literal }
            var hints = addrinfo()
            hints.ai_socktype = SOCK_DGRAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, "500", &hints, &result) == 0, let result else {
                throw VPNConnectError(vpnName: vpn.name, reason: .unresolvedServer(host))
            }
            defer { freeaddrinfo(result) }
            var addresses: [SocketAddress] = []
            var cursor: UnsafeMutablePointer<addrinfo>? = result
            while let info = cursor {
                if let raw = info.pointee.ai_addr {
                    switch info.pointee.ai_family {
                    case AF_INET:
                        let v4 = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        addresses.append(SocketAddress(v4, host: host))
                    case AF_INET6:
                        let v6 = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                        addresses.append(SocketAddress(v6, host: host))
                    default:
                        break
                    }
                }
                cursor = info.pointee.ai_next
            }
            guard let chosen = addresses.first(where: { $0.protocol == .inet }) ?? addresses.first else {
                throw VPNConnectError(vpnName: vpn.name, reason: .unresolvedServer(host))
            }
            if isProxyFakeAddress(chosen) {
                throw VPNConnectError(vpnName: vpn.name, reason: .proxyFakeAddress(host))
            }
            return chosen
        }.value
    }

    /// 198.18.0.0/15：Surge 等代理工具「增强模式」给域名的假地址（这一段本是测试用的保留地址），
    /// IKE 发过去永远没有回应。
    nonisolated static func isProxyFakeAddress(_ address: SocketAddress) -> Bool {
        guard case .v4(let v4) = address else { return false }
        let value = UInt32(bigEndian: v4.address.sin_addr.s_addr)
        return value & 0xFFFE_0000 == 0xC612_0000
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    static func bytes(hex: String) -> [UInt8]? {
        let clean = hex.replacingOccurrences(of: ":", with: "")
        guard clean.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}

/// 包一层：隧道的错误换成带 VPN 名字、按界面语言写的文案（SSH 层原样转述 `LocalizedError`）。
nonisolated struct VPNDialer: SSHDialer {
    let inner: LwIPTCPDialer
    let vpnName: String

    func dial(host: String, port: Int, timeout: Duration) async throws -> CInt {
        do {
            return try await inner.dial(host: host, port: port, timeout: timeout)
        } catch let error as IPSecError {
            throw VPNConnectError(vpnName: vpnName, reason: .tunnel(error))
        } catch let error as LwIPDialError {
            switch error {
            case .unresolvedHost(let name): throw VPNConnectError(vpnName: vpnName, reason: .unresolvedInTunnel(name))
            case .invalidPort: throw error
            }
        }
    }
}
