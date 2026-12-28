import CryptoKit
import Foundation

extension RemoteHostServer {
    // MARK: - 配对

    /// 把配对请求交给 Mac 上的人决定。超时按拒绝处理。
    func requestApproval(connectionID: UUID, deviceName: String, code: String,
                         deviceSymbol: String = "iphone") async -> Bool {
        await withCheckedContinuation { continuation in
            pairingWaiters[connectionID] = continuation
            pairingRequests.append(PairingRequest(id: connectionID, deviceName: deviceName, code: code,
                                                  deviceSymbol: deviceSymbol))
            Task { [weak self] in
                try? await Task.sleep(for: RemoteConstants.pairingTimeout)
                self?.resolvePairing(connectionID, approved: false)
            }
        }
    }

    /// 设置页的「显示二维码」：出示一张邀请。远控进程在服务时由它出示（它要核销），这里等状态推回来再显示。
    func showPairingInvitation() {
        if let agent { return agent.post(.makePairingInvitation) }
        _ = try? makePairingInvitation()
    }

    /// 出示一张新的扫码邀请（旧的作废），`RemoteConstants.invitationLifetime` 后自动作废。
    @discardableResult
    func makePairingInvitation() throws -> RemotePairingInvitation {
        let key = try identity.localIdentity().publicKey.rawRepresentation
        cancelPairingInvitation()
        // 开着公网接入（已注册到中继）才带上中继：否则对方拿着它也找不到这台 Mac。
        let relay = relayLink.flatMap {
            sharedRelay(from: $0.config, lifetime: RemoteRelayConfig.invitationCertificateLifetime)
        }
        invitationGrant = relay?.isCertificate == true ? relay : nil
        let invitation = RemotePairingInvitation(macID: localID, macName: localName, macKey: key,
                                                 token: RemotePairingInvitation.newToken(), relay: relay)
        pairingInvitation = invitation
        invitationExpiry?.cancel()
        invitationExpiry = Task { [weak self] in
            guard (try? await Task.sleep(for: RemoteConstants.invitationLifetime)) != nil else { return }
            if self?.pairingInvitation == invitation { self?.cancelPairingInvitation() }
        }
        return invitation
    }

    /// 收回正在出示的邀请。没用掉的邀请里带的成员证书一并吊销：链接可能已经发出去了。
    func cancelPairingInvitation() {
        if let agent {
            pairingInvitation = nil
            return agent.post(.cancelPairingInvitation)
        }
        invitationExpiry?.cancel()
        invitationExpiry = nil
        pairingInvitation = nil
        if let grant = invitationGrant { revokeRelayGrant(grant) }
        invitationGrant = nil
    }

    /// 凭邀请配上的结果：邀请里带的成员证书（有的话）记到那台设备名下。
    struct PairingRedemption {
        var relayGrant: RemoteRelayConfig?
    }

    /// 对方带来的邀请凭据对得上正在出示的邀请：用掉它（一次性）。对不上返回 nil。
    func redeemPairingProof(_ proof: Data, phoneKey: Data) -> PairingRedemption? {
        guard let invitation = pairingInvitation,
              RemotePairingInvitation.verify(proof, token: invitation.token, phoneKey: phoneKey,
                                             macKey: invitation.macKey) else { return nil }
        let redemption = PairingRedemption(relayGrant: invitationGrant)
        invitationGrant = nil
        cancelPairingInvitation()
        return redemption
    }

    // MARK: - 中继成员证书

    /// 交给别人的中继：中继认证书（1.3.0 起）时是只能连本机、有到期时间的证书，老中继上是共用的成员密钥，
    /// 还不知道中继版本（没注册上）时不给。
    ///
    /// 同一台设备复用上次那张；签发超过 7 天就续（同一把钥匙、新的到期时间，见 `needsRenewal`）。设备每次连上来
    /// 主机都会把它交过去，平时还会经中继来要（`renewRelayGrant`），所以正常用着的设备感觉不到续期。邀请里那张
    /// 只给 `lifetime`（1 天），配上后第一次就续成一年。
    private func sharedRelay(from root: RemoteRelayConfig, peer: inout RemotePeer?,
                             lifetime: TimeInterval = RemoteRelayConfig.certificateLifetime) -> RemoteRelayConfig? {
        guard !root.isCertificate,
              let supported = RemoteRelayVersion.supportsMemberCertificates(relayUpdates.runningVersion) else { return nil }
        guard supported else { return root }
        if var grant = peer?.relayGrant, grant.relayID == root.relayID {
            if grant.needsRenewal(), let renewed = try? grant.renewed(by: root) { grant = renewed }
            // 中继改了地址或名字就跟着改。
            grant.name = root.name
            grant.host = root.host
            grant.port = root.port
            peer?.relayGrant = grant
            return grant
        }
        guard let grant = try? root.certificate(for: localID, lifetime: lifetime) else { return nil }
        if let old = peer?.relayGrant { revokeRelayGrant(old) }
        peer?.relayGrant = grant
        return grant
    }

    private func sharedRelay(from root: RemoteRelayConfig, lifetime: TimeInterval) -> RemoteRelayConfig? {
        var none: RemotePeer?
        return sharedRelay(from: root, peer: &none, lifetime: lifetime)
    }

    /// 交给这台配对过的设备的中继配置（见 `sharedRelay`）。第一次给它发证书时记到它名下。
    func relayConfig(forPeer peerID: UUID) -> RemoteRelayConfig? {
        guard let root = relayConfig, let known = identity.peer(id: peerID) else { return nil }
        var peer: RemotePeer? = known
        let config = sharedRelay(from: root, peer: &peer)
        if let peer, peer != known { try? trust(peer) }
        return config
    }

    /// 设备经中继来续它手里那张证书：只续自己给这台设备记着的那张（公钥对得上、还没过期），勾选过公网接入
    /// （信令那层已核对）。续了还是同一把钥匙；没到续的时候就原样再给一次。
    func renewRelayGrant(peerID: UUID, member: String) -> RemoteRelayConfig? {
        guard let grant = identity.peer(id: peerID)?.relayGrant, grant.memberPublicKey == member,
              !grant.isExpired() else { return nil }
        let renewed = relayConfig(forPeer: peerID)
        guard renewed?.memberPublicKey == member else { return nil }
        return renewed
    }

    /// 吊销一张发出去的证书：先记下，注册在那台中继上时立刻发，否则下次注册上再补。
    func revokeRelayGrant(_ grant: RemoteRelayConfig) {
        guard let member = grant.memberPublicKey else { return }
        relayRevocations.add(member, relayID: grant.relayID, expires: grant.expires)
        relayLink?.sendRevocations()
    }

    /// 中继注册上了：现在知道它的版本，把中继交给已经连着、勾选过的设备，补发没确认的吊销。
    func relayRegistered() {
        for connection in connections.values { connection.sendRelayConfigIfAllowed() }
    }

    func approvePairing(_ id: UUID) {
        if let agent { return agent.post(.approvePairing(id)) }
        resolvePairing(id, approved: true)
    }

    func rejectPairing(_ id: UUID) {
        if let agent { return agent.post(.rejectPairing(id)) }
        resolvePairing(id, approved: false)
    }

    /// 等审批的连接里，有的设备此刻已经被本机信任了（同一把钥匙；刚由设备组 / 担保记下的）：不用再等 Mac 上的人
    /// 输码，直接放行，输码框随之收起。不然那条连接一直挂在「等待确认」，主控端那边也一直显示核对码，
    /// 要断开重连才认出来（先点了一台没配对的 Mac、关掉核对码，再加入设备组，就是这样）。
    func approvePendingPairings() {
        for request in pairingRequests {
            guard let connection = connections[request.id], let peerID = connection.peerID,
                  let peerKey = connection.peerKey, identity.recognizes(id: peerID, publicKey: peerKey) else { continue }
            AppLogger.notice("远控：「\(request.deviceName)」已经被本机信任，不用再输核对码", category: RemoteLog.category)
            resolvePairing(request.id, approved: true)
        }
    }

    func resolvePairing(_ id: UUID, approved: Bool) {
        pairingRequests.removeAll { $0.id == id }
        pairingWaiters.removeValue(forKey: id)?.resume(returning: approved)
    }

    func trust(_ peer: RemotePeer) throws {
        try identity.trust(peer)
        trustedPeers = identity.trustedPeers()
        refreshCustomListener()
    }

    /// 在 Mac 上给已配对的设备改名（只存本机，不告诉对方）。传空或与设备报的名字相同 = 恢复跟着设备报的名字走。
    func rename(_ peerID: UUID, to name: String) throws {
        if let agent { return agent.post(.rename(peerID, name)) }
        guard let peer = identity.peer(id: peerID) else { return }
        let renamed = peer.renamed(name)
        guard renamed != peer else { return }
        try trust(renamed)
        for connection in connections.values where connection.peerID == peerID {
            connection.peerRenamed(to: renamed.displayName)
        }
        if desktopViewer.map({ connections[$0.connection]?.peerID == peerID }) == true {
            desktopViewer?.deviceName = renamed.displayName
        }
        for index in agentViewers.indices where connections[agentViewers[index].connection]?.peerID == peerID {
            agentViewers[index].deviceName = renamed.displayName
        }
        refreshConnectedDevices()
    }

    /// 撤销信任：已连着的这台设备立即断开，之后再连要重新配对。发给它的中继证书一并吊销。
    func revoke(_ peerID: UUID) {
        if let agent { return agent.post(.revoke(peerID)) }
        removeTrust(peerID, blocks: true)
    }

    /// 撤销在本进程里的那一步（远控进程在服务时它在远控进程里做，写入经 `persistSecret` 回到 App）。
    /// `blocks` 为 false：同组设备请求的、设备组撤掉被移除的组员（§8），只删信任与担保来路，不拉黑。
    private func removeTrust(_ peerID: UUID, blocks: Bool) {
        if let grant = identity.peer(id: peerID)?.relayGrant { revokeRelayGrant(grant) }
        try? identity.revoke(id: peerID, blocks: blocks)
        trustedPeers = identity.trustedPeers()
        desktopViewerMemory.forget(peerID, persisting: Set(trustedPeers.map(\.id)))
        refreshCustomListener()
        refreshVouches(notify: false)
        for connection in connections.values where connection.peerID == peerID {
            connection.close()
        }
    }

    // MARK: - 担保

    /// 和这台设备同一组的设备（它自己、它的担保者、经同一组担保的其它设备）。
    func familyMembers(of peerID: UUID) -> [UUID] {
        RemoteVouchPolicy.familyMembers(of: peerID, trusted: trustedPeers, vouches: peerVouches)
    }

    /// 撤销整组。远控进程在服务时逐台转过去（`revoke` 自己会转）。
    func revokeFamily(of peerID: UUID) {
        for id in familyMembers(of: peerID) { revoke(id) }
    }

    /// 一台已认证的设备请本机记下同一个人的另一台设备（`RemoteHostConnection` 收到 `vouchDevice` 时调）。
    func handleVouch(_ request: RemoteVouchRequest, voucherID: UUID, voucherName: String) -> RemoteVouchResult {
        let decision = RemoteVouchPolicy.decide(request, voucherID: voucherID, hostID: localID, enabled: vouchPolicy(),
                                                isBlocked: identity.isBlocked(request.deviceID),
                                                existing: identity.peer(id: request.deviceID))
        switch decision {
        case .notAllowed(let reason):
            AppLogger.info("远控：\(voucherName) 想为「\(request.name)」开通，本机没有允许担保", category: RemoteLog.category)
            return RemoteVouchResult(requestID: request.requestID, outcome: .notAllowed, reason: reason)
        case .rejected(let reason):
            AppLogger.info("远控：拒绝 \(voucherName) 为「\(request.name)」开通：\(reason)", category: RemoteLog.category)
            return RemoteVouchResult(requestID: request.requestID, outcome: .rejected, reason: reason)
        case .alreadyTrusted:
            approvePendingPairings()
            let internet = allowsInternetAccess(request.deviceID)
            return RemoteVouchResult(requestID: request.requestID, outcome: .alreadyTrusted, internetAccess: internet,
                                     relay: internet ? relayConfig(forPeer: request.deviceID) : nil)
        case .add:
            break
        }
        let peer = RemotePeer(id: request.deviceID, name: request.name, publicKey: request.publicKey, pairedAt: Date(),
                              model: request.model, platform: request.platform)
        let vouch = RemotePeerVouch(deviceID: request.deviceID, deviceName: request.name, vouchedBy: voucherID,
                                    voucherName: voucherName,
                                    family: RemoteVouchPolicy.family(of: voucherID, vouches: identity.vouches()),
                                    vouchedAt: Date())
        do {
            // 先记来路再信任：信任写进去了、来路没记上的话，这台设备在列表里就像是手动配对的，整组撤销漏掉它。
            try identity.recordVouch(vouch)
            try trust(peer)
        } catch {
            return RemoteVouchResult(requestID: request.requestID, outcome: .rejected,
                                     reason: String(localized: "这台 Mac 没能保存：\(error.localizedDescription)"))
        }
        // 权限只继承、不放大：担保者此刻能经公网接入，新设备才能。
        let internet = allowsInternetAccess(voucherID)
        if internet { grantInternetAccess(request.deviceID) }
        AppLogger.notice("远控：\(voucherName) 为「\(request.name)」开通了远程控制（公网接入：\(internet ? "是" : "否")）",
                         category: RemoteLog.category)
        refreshVouches(notify: true)
        approvePendingPairings()
        let relay = internet ? relayConfig(forPeer: request.deviceID) : nil
        return RemoteVouchResult(requestID: request.requestID, outcome: .added, internetAccess: internet, relay: relay)
    }

    /// 同一组的另一台设备说这台被移出了设备组：撤销它（断开、吊销它的中继证书，同 `revoke`），但**不拉黑**
    /// （docs/remote-device-group-design.md §8）：那是设备组的决定，不是这台 Mac 主人的；设备找回来重新进组后，
    /// 组员再替它开通要能成功。Mac 主人在 Mac 上撤销的照旧拉黑（`revoke`）。
    ///
    /// 资历（§18）：只能撤自己、自己的上游、比自己晚加到这台 Mac 的（`RemoteVouchPolicy.decideRevoke`，否则 `notSenior`）；
    /// 撤上游时留下那一串里最早加到这台 Mac 的那台（`RemoteVouchPolicy.survivor`），请求者不是那台就连自己一起撤，
    /// 回执里带上 `requesterRevoked`。
    ///
    /// 在连接所在的进程里执行：远控进程在服务时就在远控进程里，信任表的写入经 `persistSecret` 回到 App 的钥匙串，
    /// App 不在时排队（同配对、担保）。XPC 协议没有为此改动。
    func handleSiblingRevoke(_ request: RemoteSiblingRevokeRequest, requesterID: UUID,
                             requesterName: String) -> RemoteSiblingRevokeResult {
        let trusted = identity.trustedPeers()
        let vouches = identity.vouches()
        let outcome = RemoteVouchPolicy.decideRevoke(request, requesterID: requesterID,
                                                     existing: trusted.first { $0.id == request.deviceID },
                                                     vouches: vouches, trusted: trusted)
        switch outcome {
        case .revoked:
            let id = request.deviceID
            let key = request.publicKey
            let name = trusted.first { $0.id == id }?.displayName ?? id.uuidString
            let keeper = RemoteVouchPolicy.survivor(revoking: id, requester: requesterID, trusted: trusted, vouches: vouches)
            let removed = RemoteVouchPolicy.cascade(from: id, keeping: keeper, trusted: trusted.map(\.id), vouches: vouches)
            let requesterRevoked = removed.contains(requesterID)
            AppLogger.notice("远控：\(requesterName) 撤销了同一组的「\(name)」（移出了设备组）"
                             + (requesterRevoked && id != requesterID ? "，留下更早加入的设备，请求者一并撤掉" : ""),
                             category: RemoteLog.category)
            // 下一拍再撤：撤的可能是发请求的这台自己（撤自己，或者它不是那一串里最早的），撤销会断开它的连接，先让结果发出去。
            Task { @MainActor [weak self] in
                // 这一拍之间被重新配对、换了钥匙的不撤。
                guard let self, self.identity.peer(id: id)?.publicKey == key else { return }
                self.removeVouchedSubtree(of: id, keeping: keeper)
            }
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .revoked, requesterRevoked: requesterRevoked)
        case .notTrusted:
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notTrusted)
        case .notInFamily:
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notInFamily,
                                             reason: String(localized: "在这台 Mac 上它不是由你的设备开通的，要到 Mac 上撤销"))
        case .notSenior:
            let name = trusted.first { $0.id == request.deviceID }?.displayName ?? request.deviceID.uuidString
            AppLogger.info("远控：\(requesterName) 想撤销更早加入、又不是它上游的「\(name)」，不撤", category: RemoteLog.category)
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notSenior,
                                             reason: String(localized: "它比本机更早加入这台 Mac，需由更早加入的组员或在 Mac 上撤销"))
        }
    }

    // MARK: - 设备组（这台 Mac 自己是组员）

    /// 设备组：把组里的一台设备记成主控端，来路记成这台 Mac 自己（`RemotePeerVouch.vouchedBy == localID`，
    /// 设置里显示「由设备组添加」）。规则同担保（`handleVouch`，担保者换成本机）：Mac 主人撤销过（拉黑）的不加，
    /// 关了「允许担保」不加，已经认识的公钥不同不替换；公网接入照新配对设备的默认值（不开，担保者是本机，不在公网名单里），
    /// 已经认识、又勾着公网接入的照旧给中继证书。
    ///
    /// 由 App 里的设备组调（远控进程不读名册）。远控进程在服务时转给它（`RemoteHostAgentCommand.groupAddController`），
    /// 它的信任表与担保记录照常经 `persistSecret` 写回 App；转不过去（远控进程不在、版本太旧不认这个操作）回 nil。
    func groupAddController(_ request: RemoteVouchRequest) async -> RemoteVouchResult? {
        if let agent {
            guard let reply = await agent.send(.groupAddController(RemoteHostAgentJSON.encode(request))), reply.ok,
                  let data = reply.data else { return nil }
            return RemoteHostAgentJSON.decode(RemoteVouchResult.self, from: data)
        }
        return handleGroupController(request)
    }

    /// 设备组：组员被移除了，撤掉它（断开、吊销中继证书、不拉黑）。只撤公钥对得上、而且是经担保（设备组或别的设备）
    /// 记下的；Mac 主人在这台 Mac 上手动配对的不动（那要在 Mac 上撤）。远控进程在服务时转给它，转不过去回 nil。
    func groupDropController(_ request: RemoteSiblingRevokeRequest) async -> RemoteSiblingRevokeResult? {
        if let agent {
            guard let reply = await agent.send(.groupDropController(RemoteHostAgentJSON.encode(request))), reply.ok,
                  let data = reply.data else { return nil }
            return RemoteHostAgentJSON.decode(RemoteSiblingRevokeResult.self, from: data)
        }
        return handleGroupDrop(request)
    }

    /// `groupAddController` 在本进程里的那一步。
    func handleGroupController(_ request: RemoteVouchRequest) -> RemoteVouchResult {
        handleVouch(request, voucherID: localID, voucherName: localName)
    }

    /// `groupDropController` 在本进程里的那一步。
    func handleGroupDrop(_ request: RemoteSiblingRevokeRequest) -> RemoteSiblingRevokeResult {
        guard let peer = identity.peer(id: request.deviceID), peer.publicKey == request.publicKey else {
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notTrusted)
        }
        guard identity.vouches()[request.deviceID] != nil else {
            return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .notInFamily,
                                             reason: String(localized: "它是在这台 Mac 上手动配对的，要在这里撤销"))
        }
        AppLogger.notice("远控：「\(peer.displayName)」已被移出设备组，撤掉", category: RemoteLog.category)
        // 请求者是这台 Mac 自己（不是主控端），没有要留的；被连带撤掉的组员下一轮由设备组重新记下。
        removeVouchedSubtree(of: request.deviceID, keeping: nil)
        return RemoteSiblingRevokeResult(requestID: request.requestID, outcome: .revoked)
    }

    /// 同组撤销、设备组撤掉被移除的组员：撤 `root`，连同一层层由它担保的主控端，都不拉黑、各自吊销中继证书、断开
    /// （`RemoteVouchPolicy.cascade`）；`keeping`（`RemoteVouchPolicy.survivor` 挑的那台）留下，它的来路改挂
    /// （`RemoteVouchPolicy.reanchor`，只改担保记录，信任表里的 `pairedAt` 不动）。
    /// 手动配对的、Mac 主人拉黑过的都不受影响（拉黑的本来就不在信任表里，`revoke(blocks: false)` 也不解除拉黑）。
    private func removeVouchedSubtree(of root: UUID, keeping: UUID?) {
        let vouches = identity.vouches()
        let trusted = identity.trustedPeers()
        let removed = RemoteVouchPolicy.cascade(from: root, keeping: keeping, trusted: trusted.map(\.id), vouches: vouches)
        if let keeping, let record = vouches[keeping] {
            let anchored = RemoteVouchPolicy.reanchor(record, root: root, removed: removed, hostID: localID, trusted: trusted,
                                                      vouches: vouches)
            if anchored != record { try? identity.recordVouch(anchored) }
        }
        if removed.count > 1 {
            AppLogger.notice("远控：连带撤掉由它担保的 \(removed.count - 1) 台设备", category: RemoteLog.category)
        }
        for id in removed { removeTrust(id, blocks: false) }
    }

    /// 重读担保记录；`notify` 时对新出现的每一条回调 `onDeviceVouched`。
    func refreshVouches(notify: Bool) {
        let now = identity.vouches()
        guard now != peerVouches else { return }
        // 只算新记下的（以前没有、或重新担保过）：同组撤销后改挂来路不算，不然 App 会为它再发一次通知。
        let added = now.values.filter { peerVouches[$0.deviceID]?.vouchedAt != $0.vouchedAt }
        peerVouches = now
        guard notify else { return }
        for vouch in added.sorted(by: { $0.vouchedAt < $1.vouchedAt }) { onDeviceVouched(vouch) }
    }

    // MARK: - 外部 Provider 临时会话凭据

    /// 宽限期：允许会话续期前后的短暂重连，超过后作废。
    static let providerSessionGrace: TimeInterval = 60

    func sweepExpiredProviderSessions(now: Date = Date()) {
        providerSessionGrants = providerSessionGrants.filter {
            $0.value.expiresAt.addingTimeInterval(Self.providerSessionGrace) >= now
        }
    }

    /// 登记或更新一条临时 Provider 会话凭据。若该会话已有活跃连接，权限收窄时实时同步到连接上。
    func upsertProviderSessionGrant(_ grant: RemoteProviderSessionGrant, now: Date = Date()) {
        sweepExpiredProviderSessions(now: now)
        providerSessionGrants[grant.sessionID] = grant
        for connection in connections.values where connection.providerSessionID == grant.sessionID {
            connection.applyProviderGrant(grant)
        }
    }

    func hasActiveProviderSession(_ sessionID: String, now: Date = Date()) -> Bool {
        sweepExpiredProviderSessions(now: now)
        return providerSessionGrants[sessionID] != nil
    }

    /// 核对外部 Provider 连接带来的临时 `pairingProof`。有效期内可多次核对（支持续期与切换路径重连），
    /// 绝不写入 `identity` / `trustedPeers`。
    func redeemProviderSessionProof(_ proof: Data, phoneKey: Data, macKey: Data,
                                    now: Date = Date()) -> RemoteProviderSessionGrant? {
        sweepExpiredProviderSessions(now: now)
        for grant in providerSessionGrants.values {
            if RemotePairingInvitation.verify(proof, token: grant.token, phoneKey: phoneKey, macKey: macKey) {
                return grant
            }
        }
        return nil
    }

    func startProviderBridge() {
        guard providerBridge == nil else { return }
        let bridge = RemoteProviderHostBridge(server: self, directory: providerBridgeDirectory)
        if bridge.start() {
            providerBridge = bridge
        }
    }

    func stopProviderBridge() {
        providerBridge?.stop()
        providerBridge = nil
    }
}

/// 外部 Provider 经本机 ProviderBridge 预登记的临时会话授权，只存内存。
nonisolated struct RemoteProviderSessionGrant: Equatable, Sendable {
    var sessionID: String
    /// 16 字节随机令牌，与 `RemotePairingInvitation.proof` 同算法核验。
    var token: Data
    var canControl: Bool
    var allowShell: Bool
    var expiresAt: Date
}
