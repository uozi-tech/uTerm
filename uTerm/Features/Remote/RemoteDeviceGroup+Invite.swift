import CryptoKit
import Foundation

// 邀请入组（docs/remote-cross-account-group-research.md）：不在同一 Apple ID、或没开 iCloud 钥匙串的设备，在钥匙串名册里
// 互相看不到。组员出示一份邀请（`makeInvitation`），新设备打开它（`accept`）后照旧显示 6 位数、等组员输码；
// 中间的 `join` / `answer` / `done` 都经快通道走（新设备凭邀请连邀请人，`RemoteGroupFastChannel`）。
//
// 进组之后跨账号的组员钥匙串里没有默认中继，开不了信箱：钥匙串名册里看不到它的组员给它发中继通行证（`pass`，只能连发证
// 组员信箱的成员证书），它凭通行证拨这些组员，不在同一局域网时也能同步。

extension RemoteDeviceGroup {
    enum InvitationError: Error, Equatable {
        /// 本机被移出了、正在加入别的组，或没有远控身份。
        case unavailable
        /// 邀请过期了。
        case expired
        /// 邀请是本机自己发的。
        case ownInvitation
        /// 邀请人已经在本机的组里。
        case alreadyMember
    }

    // MARK: - 本机是组员

    /// 出示一份邀请：一次性令牌记进 `invites`（30 分钟），有默认中继时带一张只能连本机信箱的证书（1 天）。
    func makeInvitation() throws(InvitationError) -> RemoteGroupInvitation {
        guard identityKey != nil, candidate == nil, let state = loadState(), !state.selfRemoved else {
            throw .unavailable
        }
        let issued = invites.issue()
        var relay: RemoteRelayConfig?
        if let root = relayConfig(), root.isValid, !root.isCertificate {
            relay = try? root.certificate(for: RemoteGroupMailbox.hostID(for: local.id),
                                          lifetime: RemoteRelayConfig.invitationCertificateLifetime, now: now())
        }
        AppLogger.notice("设备组：出示邀请（\(relay == nil ? "只能局域网" : "带中继证书")），\(Int(RemoteGroupInvitation.lifetime / 60)) 分钟内有效",
                         category: RemoteLog.category)
        return RemoteGroupInvitation(inviter: local, token: issued.token, expires: issued.expires, relay: relay)
    }

    // MARK: - 本机是新设备

    /// 凭邀请加入：记下邀请（快通道据此连邀请人），然后和点「加入」一样显示一个数。
    func accept(_ invitation: RemoteGroupInvitation) throws(InvitationError) {
        guard !invitation.isExpired(at: now()) else { throw .expired }
        guard invitation.inviter.id != local.id, invitation.inviter.signingKey != local.signingKey else { throw .ownInvitation }
        guard let state = loadState() else { throw .unavailable }
        if !state.selfRemoved, state.member(signingKey: invitation.inviter.signingKey) != nil { throw .alreadyMember }
        setInvitation(invitation)
        AppLogger.notice("设备组：凭「\(invitation.inviter.name)」的邀请加入", category: RemoteLog.category)
        startJoin()
        // 快通道马上就要用邀请里的证书去拨，不等下一轮。
        syncPasses(roster.load(), state)
    }

    /// 每一轮：本机拿着的邀请过期了就收起；凭它进了组、而且组里有设备认了本机（看得到它签的 `admit`）之后也收起，
    /// 之后按组员身份连（邀请人那边早就认了本机）。
    func syncInvitation(_ state: RemoteGroupLocalState) {
        guard let invitation else { return }
        let joined = state.member(signingKey: invitation.inviter.signingKey) != nil
        if joined, state.acknowledgementFrom == nil, sentDone == nil {
            AppLogger.notice("设备组：经邀请加入完成，收起邀请", category: RemoteLog.category)
            if let relay = invitation.relay {
                retainedRelay = RemoteGroupRelayCredential(peer: invitation.inviter, config: relay, ticket: nil)
            }
            setInvitation(nil)
        } else if !joined, invitation.isExpired(at: now()), candidate == nil {
            setInvitation(nil)
        }
    }

    // MARK: - 中继通行证

    /// 发：本机有默认中继（成员密钥）时，给每台钥匙串名册里看不到的组员一张只能连本机信箱的证书（一年，剩两个月就重签，
    /// 换了中继也重签）；不再需要的删掉。收：组员发给本机的、本机打得开的，交给快通道去拨（`relayCredentials`）。
    func syncPasses(_ snapshot: RemoteGroupSnapshot, _ state: RemoteGroupLocalState) {
        let root = relayConfig().flatMap { $0.isValid && !$0.isCertificate ? $0 : nil }
        issuePasses(snapshot, state, root: root)
        setRelayCredentials(collectCredentials(snapshot, state, root: root))
    }

    private func issuePasses(_ snapshot: RemoteGroupSnapshot, _ state: RemoteGroupLocalState, root: RemoteRelayConfig?) {
        let mine = snapshot.passes.filter { $0.signer == local.id && $0.signerKey == local.signingKey }
        var wanted = Set<String>()
        if let root, let identityKey, let overlay = roster.storage as? RemoteGroupOverlayStorage {
            let base = overlay.baseDevices()
            let current = RemoteGroupTime(now())
            for member in state.members.map(\.device)
            where !base.contains(where: { $0.id == member.id && $0.publicKey == member.publicKey }) {
                let account = RemoteGroupRelayPass.account(device: member.id, signer: local.id)
                wanted.insert(account)
                let fresh = mine.contains {
                    $0.isFor(member) && $0.relayID == root.relayID
                        && $0.expiresAt.timeIntervalSince(now()) > RemoteGroupRelayPass.renewBefore
                }
                guard !fresh else { continue }
                do {
                    let config = try root.certificate(for: RemoteGroupMailbox.hostID(for: local.id), now: now())
                    write(.pass(try RemoteGroupRelayPass.make(target: member, config: config, signer: local,
                                                              identityKey: identityKey, signedAt: current, key: signingKey)))
                    AppLogger.notice("设备组：给「\(member.name)」发中继通行证", category: RemoteLog.category)
                } catch {
                    fail(error)
                }
            }
        }
        for pass in mine where !wanted.contains(pass.account) {
            roster.delete(account: pass.account)
        }
    }

    private func collectCredentials(_ snapshot: RemoteGroupSnapshot, _ state: RemoteGroupLocalState,
                                    root: RemoteRelayConfig?) -> [RemoteGroupRelayCredential] {
        var credentials: [RemoteGroupRelayCredential] = []
        if let invitation, let relay = invitation.relay, !invitation.isExpired(at: now()) || candidate != nil || sentDone != nil,
           relay.expires.map({ TimeInterval($0) > now().timeIntervalSince1970 }) ?? false {
            credentials.append(RemoteGroupRelayCredential(peer: invitation.inviter, config: relay,
                                                          ticket: RemoteGroupInviteTicket(invitation)))
        }
        guard let identityKey else { return credentials + retained(passes: []) }
        var newest: [UUID: RemoteGroupRelayPass] = [:]
        for pass in snapshot.passes where pass.isFor(local) && pass.expiresAt > now() {
            // 主中继本来就拨得到它（同一台中继，本机有成员密钥）：不用通行证。
            if let root, root.relayID == pass.relayID { continue }
            guard let signer = state.member(signingKey: pass.signerKey), signer.device.id == pass.signer else { continue }
            if let current = newest[pass.signer], current.signedAt >= pass.signedAt { continue }
            newest[pass.signer] = pass
        }
        for pass in newest.values.sorted(by: { $0.signer.uuidString < $1.signer.uuidString }) {
            guard let signer = state.member(signingKey: pass.signerKey),
                  let config = pass.open(identityKey: identityKey, signerPublicKey: signer.device.publicKey) else { continue }
            credentials.append(RemoteGroupRelayCredential(peer: signer.device, config: config, ticket: nil))
        }
        return credentials + retained(passes: credentials)
    }

    /// 进组后留着的邀请证书：同一台对端已经有通行证（或证书过期）就扔掉。
    private func retained(passes: [RemoteGroupRelayCredential]) -> [RemoteGroupRelayCredential] {
        guard let retainedRelay else { return [] }
        let expired = retainedRelay.config.expires.map { TimeInterval($0) <= now().timeIntervalSince1970 } ?? true
        if expired || passes.contains(where: { $0.peer.id == retainedRelay.peer.id && $0.ticket == nil }) {
            self.retainedRelay = nil
            return []
        }
        return [retainedRelay]
    }

    /// 快通道要认的邀请人（本机拿着邀请时）。
    var fastChannelInvitations: [(peer: RemoteGroupDevice, ticket: RemoteGroupInviteTicket)] {
        guard let invitation else { return [] }
        return [(invitation.inviter, RemoteGroupInviteTicket(invitation))]
    }

    /// 本机认的组员（不含本机）。
    var memberDevices: [RemoteGroupDevice] {
        members.filter { !$0.isLocal }.map(\.device)
    }
}
