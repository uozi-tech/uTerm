import Foundation
import SwiftData

/// `VPNProfile` 的值快照（跨隔离域传给建连代码）。不含任何密钥。
nonisolated struct VPNSnapshot: Sendable, Hashable {
    let id: UUID
    let name: String
    let kind: VPNKind
    let server: String
    let remoteIdentifier: String
    let localIdentifier: String
    let username: String
    let trustedCertificate: Data?
    let pinnedFingerprints: Set<String>
    let modifiedAt: Date

    init(_ vpn: VPNProfile) {
        id = vpn.id
        name = vpn.name
        kind = vpn.kind
        server = vpn.server.trimmingCharacters(in: .whitespacesAndNewlines)
        remoteIdentifier = vpn.remoteIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        localIdentifier = vpn.localIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        username = vpn.username.trimmingCharacters(in: .whitespacesAndNewlines)
        trustedCertificate = vpn.trustedCertificate
        pinnedFingerprints = vpn.fingerprintSet
        modifiedAt = vpn.modifiedAt
    }

    init(id: UUID = UUID(), name: String, kind: VPNKind, server: String, remoteIdentifier: String = "",
         localIdentifier: String = "", username: String = "", trustedCertificate: Data? = nil,
         pinnedFingerprints: Set<String> = [], modifiedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.kind = kind
        self.server = server
        self.remoteIdentifier = remoteIdentifier
        self.localIdentifier = localIdentifier
        self.username = username
        self.trustedCertificate = trustedCertificate
        self.pinnedFingerprints = pinnedFingerprints
        self.modifiedAt = modifiedAt
    }

    /// 隧道表里的键：同一个 VPN 的同一份设置共用一条隧道；设置改了换新键（旧隧道空闲后自己断开）。
    var tunnelKey: String { "\(id.uuidString)@\(modifiedAt.timeIntervalSinceReferenceDate)" }
}

extension VPNSnapshot {
    /// 主机引用的 VPN（没设或已经删了返回 nil）。在主机所在的 ModelContext 的隔离域里同步调用。
    nonisolated static func forHost(_ profile: ServerProfile) -> VPNSnapshot? {
        guard let id = profile.vpnID, let context = profile.modelContext else { return nil }
        var descriptor = FetchDescriptor<VPNProfile>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor).first).map(VPNSnapshot.init)
    }
}
