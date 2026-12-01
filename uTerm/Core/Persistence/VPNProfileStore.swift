import Foundation
import SwiftData

/// VPN 配置的写操作。删 VPN 时一并清掉钥匙串里的密钥与主机上的引用。
@MainActor
struct VPNProfileStore {
    let context: ModelContext

    func all() -> [VPNProfile] {
        let descriptor = FetchDescriptor<VPNProfile>(sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)])
        return (try? context.fetch(descriptor)) ?? []
    }

    func profile(id: UUID) -> VPNProfile? {
        var descriptor = FetchDescriptor<VPNProfile>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// 用到这个 VPN 的主机。
    func hosts(using id: UUID) -> [ServerProfile] {
        let descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.gatewayID == id })
        return (try? context.fetch(descriptor)) ?? []
    }

    func delete(_ vpn: VPNProfile, keychain: KeychainStore = KeychainStore()) {
        let id = vpn.id
        for kind in SecretKind.vpnKinds {
            try? keychain.delete(profileID: id, kind: kind)
        }
        for host in hosts(using: id) {
            host.vpnID = nil
        }
        context.delete(vpn)
        context.saveOrLog("删除 VPN")
    }
}
