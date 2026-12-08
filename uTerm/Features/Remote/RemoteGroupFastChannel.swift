import CryptoKit
import Foundation

/// 设备组快通道（docs/remote-device-group-design.md §7.4，落地见 §16、§17）：同步层（`RemoteGroupFastSync`）加上
/// 两条线路——局域网（`RemoteGroupLANService`）与中继信箱（`RemoteGroupRelayService`）。两条都把握好手的
/// `RemoteGroupPeerLink` 交给 `sync.add`；同一台对端两条都通时同步层留局域网，局域网断了中继那边马上补拨。
///
/// 由 `RemoteDeviceGroupService` 持有、跟着它起停（Mac 上 App 开着就开，iOS 只在前台）。本机没有远控身份、
/// 名册不是叠加层、测试宿主里都不开（`live` 返回 nil）。
///
/// 谁能进（docs/remote-cross-account-group-research.md）：钥匙串名册里登记过的设备、本机认的组员（签名验过，跨账号的
/// 组员钥匙串里没有）、本机拿着邀请的邀请人；另外凭本机发出去的邀请（`invites`）连进来的设备。不在钥匙串名册里、也还不是
/// 组员的对端只同步加入要用的那几条（`RemoteGroupSyncScope`）。服务每读一轮名册就 `update` 一次组员、邀请与中继通行证。
nonisolated final class RemoteGroupFastChannel: @unchecked Sendable {
    let sync: RemoteGroupFastSync
    let lan: RemoteGroupLANService
    let relay: RemoteGroupRelayService?
    /// 本机发出去的邀请（模型发、两条线路的握手查）。
    let invites: RemoteGroupInviteBook

    /// 同步层的「线路断了」要转给中继服务，而中继服务又要问同步层「连着什么」：先建一个空的引用，建好中继再填上。
    private final class RelayReference: @unchecked Sendable {
        weak var service: RemoteGroupRelayService?
    }

    /// `update` 交进来的、线路随时要读的东西。
    private final class Shared: @unchecked Sendable {
        let lock = NSLock()
        var members: [RemoteGroupDevice] = []
        var ticketPeers: [RemoteGroupDevice] = []
        var tickets: [UUID: RemoteGroupInviteTicket] = [:]
        var base: [RemoteGroupDevice] = []
        var baseReadAt = Date.distantPast
    }

    /// 同步层每次收发都问范围：钥匙串名册为此每秒最多读一次。握手照旧现读（记录刚到就要连得上）。
    private static let baseCacheLifetime: TimeInterval = 1

    private let local: RemoteGroupDevice
    private let identityKey: Curve25519.KeyAgreement.PrivateKey
    private let overlay: RemoteGroupOverlayStorage
    private let shared = Shared()
    /// 只拨的中继线路：凭邀请拨邀请人、凭通行证拨发证的组员。按 `RemoteGroupRelayCredential.key`。
    private let dialing: (RemoteGroupRelayCredential) -> RemoteGroupRelayService.Options?
    private let stateLock = NSLock()
    private var guests: [String: RemoteGroupRelayService] = [:]
    private var running = false

    init(local: RemoteGroupDevice, identityKey: Curve25519.KeyAgreement.PrivateKey, overlay: RemoteGroupOverlayStorage,
         invites: RemoteGroupInviteBook = RemoteGroupInviteBook(),
         advertises: Bool = true, browses: Bool = true, relay relayOptions: RemoteGroupRelayService.Options? = nil,
         dialing: ((RemoteGroupRelayCredential) -> RemoteGroupRelayService.Options?)? = nil,
         syncCoalesceDelay: TimeInterval = RemoteGroupFastSync.coalesceDelay,
         syncInterval: TimeInterval = RemoteGroupFastSync.syncInterval,
         onReceive: @escaping @Sendable (RemoteGroupFastSync.Received) -> Void) {
        self.local = local
        self.identityKey = identityKey
        self.overlay = overlay
        self.invites = invites
        // 没给就跟着主中继的有无：App 里（有主中继）真的拨，测试里不拨。
        self.dialing = dialing ?? { credential in relayOptions == nil ? nil : .dialing(credential) }
        let reference = RelayReference()
        let shared = shared
        let localID = local.id
        let trusted: @Sendable () -> [RemoteGroupDevice] = {
            Self.trusted(shared: shared, overlay: overlay)
        }
        let sync = RemoteGroupFastSync(overlay: overlay, coalesceDelay: syncCoalesceDelay, syncInterval: syncInterval,
                                       onLinkClosed: { peer, kind in reference.service?.linkLost(peer, kind: kind) },
                                       scope: { peer in Self.scope(for: peer, local: localID, shared: shared, overlay: overlay) },
                                       onReceive: onReceive)
        self.sync = sync
        lan = RemoteGroupLANService(local: local, identityKey: identityKey, trusted: trusted,
                                    tickets: { shared.lock.withLock { shared.tickets } }, invites: invites,
                                    advertises: advertises, browses: browses) { [weak sync] link in
            guard let sync else { return link.close() }
            sync.add(link)
        }
        relay = relayOptions.map { options in
            RemoteGroupRelayService(local: local, identityKey: identityKey, trusted: trusted, invites: invites, options: options,
                                    hasPreferredLink: { [weak sync] peer in
                                        guard let kind = sync?.linkKind(for: peer) else { return false }
                                        return kind.priority > RemoteGroupLinkKind.relay.priority
                                    }) { [weak sync] link in
                guard let sync else { return link.close() }
                sync.add(link)
            }
        }
        reference.service = relay
    }

    /// App 里用的那一份：模型的名册是叠加层、本机有远控私钥、不是测试宿主时才有。
    @MainActor
    static func live(for model: RemoteDeviceGroup,
                     onReceive: @escaping @Sendable (RemoteGroupFastSync.Received) -> Void) -> RemoteGroupFastChannel? {
        guard !RemoteLocalState.isIsolated, let identityKey = model.identityKey,
              let overlay = model.roster.storage as? RemoteGroupOverlayStorage else { return nil }
        return RemoteGroupFastChannel(local: model.local, identityKey: identityKey, overlay: overlay, invites: model.invites,
                                      relay: .live(), onReceive: onReceive)
    }

    func start() {
        stateLock.withLock { running = true }
        lan.start()
        relay?.start()
        for service in stateLock.withLock({ Array(guests.values) }) { service.start() }
    }

    /// 先关同步层和它手里的线路（中继线路借着还在的控制连接告诉对端；同步层停了，局域网断开也不会叫中继补拨），
    /// 再关两条线路的服务。
    func stop() {
        let all: [RemoteGroupRelayService] = stateLock.withLock {
            running = false
            defer { guests = [:] }
            return Array(guests.values)
        }
        sync.stop()
        lan.stop()
        relay?.stop()
        for service in all { service.stop() }
    }

    /// 每读一轮名册交一次：本机认的组员、本机拿着的邀请（邀请人与邀请）、只拨的中继线路（邀请里的证书、收到的通行证）。
    /// 组员变了就叫同步层对一次 `sync`（凭邀请连的设备进了组，补上全集）。
    func update(members: [RemoteGroupDevice], invitations: [(peer: RemoteGroupDevice, ticket: RemoteGroupInviteTicket)],
                credentials: [RemoteGroupRelayCredential]) {
        let membersChanged: Bool = shared.lock.withLock {
            let changed = Set(shared.members.map(\.signingKey)) != Set(members.map(\.signingKey))
            shared.members = members
            shared.ticketPeers = invitations.map(\.peer)
            shared.tickets = Dictionary(invitations.map { ($0.peer.id, $0.ticket) }, uniquingKeysWith: { first, _ in first })
            return changed
        }
        if membersChanged { sync.resync() }
        updateGuests(credentials)
    }

    /// 此刻开着的只拨线路（测试、诊断用）。
    var dialingCredentials: Set<String> { stateLock.withLock { Set(guests.keys) } }

    private func updateGuests(_ credentials: [RemoteGroupRelayCredential]) {
        var wanted: [String: RemoteGroupRelayCredential] = [:]
        for credential in credentials where credential.peer.id != local.id { wanted[credential.key] = credential }
        let (stale, fresh): ([RemoteGroupRelayService], [RemoteGroupRelayService]) = stateLock.withLock {
            let stale = guests.filter { wanted[$0.key] == nil }
            for key in stale.keys { guests[key] = nil }
            var fresh: [RemoteGroupRelayService] = []
            for (key, credential) in wanted where guests[key] == nil {
                guard let options = dialing(credential) else { continue }
                let peer = credential.peer
                let service = RemoteGroupRelayService(
                    local: local, identityKey: identityKey, trusted: { [peer] }, options: options,
                    // 和它已经有线路（局域网，或主中继拨通的）就不拨：同一台对端一条就够。
                    hasPreferredLink: { [weak sync] id in sync?.linkKind(for: id) != nil }) { [weak sync] link in
                        guard let sync else { return link.close() }
                        sync.add(link)
                    }
                guests[key] = service
                if running { fresh.append(service) }
            }
            return (Array(stale.values), fresh)
        }
        for service in stale { service.stop() }
        for service in fresh { service.start() }
    }

    // MARK: - 谁能进、同步什么

    private static func base(shared: Shared, overlay: RemoteGroupOverlayStorage) -> [RemoteGroupDevice] {
        let now = Date()
        if let cached = shared.lock.withLock({ now.timeIntervalSince(shared.baseReadAt) < baseCacheLifetime ? shared.base : nil }) {
            return cached
        }
        let devices = overlay.baseDevices()
        shared.lock.withLock {
            shared.base = devices
            shared.baseReadAt = now
        }
        return devices
    }

    /// 钥匙串名册里的设备、本机认的组员、拿着邀请时的邀请人。叠加层收到的 `device` 记录不给人进快通道的资格。
    private static func trusted(shared: Shared, overlay: RemoteGroupOverlayStorage) -> [RemoteGroupDevice] {
        let extra = shared.lock.withLock { shared.members + shared.ticketPeers }
        return overlay.baseDevices() + extra
    }

    /// 钥匙串名册里登记过（同一把公钥）、或者是本机认的组员：全集。本机凭邀请连的邀请人（还没进组）：只同步本机加入要用的。
    /// 别的（凭本机的邀请连进来、还没进组的设备）：只同步它加入要用的。
    private static func scope(for peer: RemoteGroupDevice, local: UUID, shared: Shared,
                              overlay: RemoteGroupOverlayStorage) -> RemoteGroupSyncScope {
        let (isMember, isInviter) = shared.lock.withLock {
            (shared.members.contains { $0.sameKeys(as: peer) }, shared.ticketPeers.contains { $0.id == peer.id })
        }
        if isMember { return .full }
        if base(shared: shared, overlay: overlay).contains(where: { $0.id == peer.id && $0.publicKey == peer.publicKey }) {
            return .full
        }
        return .join(candidate: isInviter ? local : peer.id)
    }
}
