import CryptoKit
import Foundation
@preconcurrency import Network
import XCTest
@testable import uTerm

/// 端到端：不在同一 Apple ID 的两台设备（各自一份「钥匙串」，彼此**什么都不同步**，连 `device` 记录都看不到），只凭邀请
/// 进组。局域网是真的 `NWListener` + `NWConnection` 走回环；中继是内存里的假中继，新设备只有邀请里的证书、之后是通行证。
/// 模型、叠加层、同步层、快通道都是真的；每一步像服务那样 `refresh()` 之后把组员、邀请、证书交给快通道。
@MainActor
final class RemoteGroupInviteJoinTests: XCTestCase {
    private let clock = FastSyncClock()

    @MainActor
    private final class Peer {
        let model: RemoteDeviceGroup
        let keychain: LaggingKeychain
        let overlay: RemoteGroupOverlayStorage
        let identity: Curve25519.KeyAgreement.PrivateKey
        let relay: FakeGroupRelay?
        let rootConfig: RelayConfigBox
        var channel: RemoteGroupFastChannel!

        init(model: RemoteDeviceGroup, keychain: LaggingKeychain, overlay: RemoteGroupOverlayStorage,
             identity: Curve25519.KeyAgreement.PrivateKey, relay: FakeGroupRelay?, rootConfig: RelayConfigBox) {
            self.model = model
            self.keychain = keychain
            self.overlay = overlay
            self.identity = identity
            self.relay = relay
            self.rootConfig = rootConfig
        }

        var id: UUID { model.local.id }
        var accounts: Set<String> { Set(overlay.snapshot().items.map(\.account)) }
        var names: Set<String> { Set(model.members.filter { !$0.isLocal }.map(\.device.name)) }
    }

    /// `root`：这台设备的默认中继（成员密钥），nil = 没有（跨账号的设备通常没有）。`relay`：接哪台假中继。
    private func makePeer(_ name: String, root: RemoteRelayConfig? = nil, relay: FakeGroupRelay? = nil) -> Peer {
        let keychain = LaggingKeychain()
        let overlay = RemoteGroupOverlayStorage(base: keychain, now: clock.closure)
        let store = RemoteGroupLocalStore(storage: RemoteMemoryStorage())
        let key = try! store.signingKey()
        let identity = Curve25519.KeyAgreement.PrivateKey()
        let local = RemoteGroupDevice(id: UUID(), name: name, model: nil, platform: RemoteDevicePlatform.mobile.rawValue,
                                      publicKey: identity.publicKey.rawRepresentation,
                                      signingKey: key.publicKey.rawRepresentation, updatedAt: clock.now)
        let clock = clock
        let model = RemoteDeviceGroup(local: local, signingKey: key, identityKey: identity,
                                      roster: RemoteGroupRoster(storage: overlay), store: store,
                                      invites: RemoteGroupInviteBook(now: clock.closure), now: clock.closure)
        let box = RelayConfigBox(root)
        model.relayConfig = { box.config }
        let peer = Peer(model: model, keychain: keychain, overlay: overlay, identity: identity, relay: relay, rootConfig: box)
        startChannel(peer)
        return peer
    }

    private func startChannel(_ peer: Peer) {
        let timing = RelayFixtures.fastTiming()
        let relayOptions = peer.relay.flatMap { relay in
            peer.rootConfig.config == nil ? nil : RelayFixtures.options(relay, config: peer.rootConfig, timing: timing)
        }
        let fake = peer.relay
        let channel = RemoteGroupFastChannel(
            local: peer.model.local, identityKey: peer.identity, overlay: peer.overlay, invites: peer.model.invites,
            advertises: false, browses: false, relay: relayOptions,
            dialing: { credential in
                fake.map { .dialing(credential, dialer: $0, timing: timing, watchesNetwork: false) }
            },
            syncCoalesceDelay: 0.005, syncInterval: 0.5) { _ in }
        peer.channel = channel
        addTeardownBlock { channel.stop() }
        channel.start()
        update(peer)
    }

    /// 像服务那样：读一轮名册，再把组员、邀请、只拨的线路交给快通道。
    private func step(_ peer: Peer) {
        clock.advance(1)
        peer.model.refresh()
        update(peer)
    }

    private func update(_ peer: Peer) {
        peer.channel.update(members: peer.model.memberDevices, invitations: peer.model.fastChannelInvitations,
                            credentials: peer.model.relayCredentials)
    }

    private func endpoint(_ peer: Peer) -> NWEndpoint {
        awaitFast("监听好") { peer.channel.lan.port != nil }
        return .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: peer.channel.lan.port ?? 0)!)
    }

    private func code(_ peer: Peer, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case .showingCode(let code, _) = peer.model.joinState else {
            XCTFail("应当显示着数：\(String(describing: peer.model.joinState))", file: file, line: line)
            return ""
        }
        return code
    }

    /// `phone` 已经凭邀请连上了 `mac`：从 Mac 看到加入请求走到两边都认、邀请收起。
    private func completeJoin(_ phone: Peer, via mac: Peer, file: StaticString = #filePath, line: UInt = #line) {
        awaitFast("join 到了 Mac", file: file, line: line) { mac.model.roster.load().join(for: phone.id) != nil }
        step(mac)
        XCTAssertEqual(mac.model.joinRequests.map(\.candidate.id), [phone.id], "Mac 弹出输码框", file: file, line: line)
        XCTAssertTrue(mac.model.submitCode(code(phone, file: file, line: line), for: phone.id), file: file, line: line)
        awaitFast("answer 到了 iPhone", file: file, line: line) {
            phone.model.roster.load().answers.contains { $0.candidate == phone.id }
        }
        step(phone)
        XCTAssertEqual(phone.model.joinState, .joined, "iPhone 核对通过", file: file, line: line)
        awaitFast("done 到了 Mac", file: file, line: line) {
            mac.model.roster.load().dones.contains { $0.candidate == phone.id }
        }
        step(mac)
        XCTAssertEqual(mac.names, [phone.model.local.name], "Mac 认下 iPhone", file: file, line: line)
        awaitFast("Mac 签的 admit 到了 iPhone", file: file, line: line) {
            phone.model.roster.load().admits.contains { $0.device.id == phone.id && $0.signer == mac.id }
        }
        step(phone)
        XCTAssertNil(phone.model.awaitingAcknowledgement, file: file, line: line)
        XCTAssertNil(phone.model.invitation, "进组、对方认了之后收起邀请", file: file, line: line)
        XCTAssertEqual(phone.names, [mac.model.local.name], file: file, line: line)
    }

    // MARK: - 局域网

    func test_a_device_on_another_apple_id_joins_with_an_invitation_over_the_lan() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone")
        step(mac)
        step(phone)
        let invitation = try mac.model.makeInvitation()
        XCTAssertNil(invitation.relay, "Mac 没有默认中继：只能局域网")
        try phone.model.accept(invitation)
        update(phone)
        phone.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        awaitFast("凭邀请连上") {
            mac.channel.sync.connectedPeers == [phone.id] && phone.channel.sync.connectedPeers == [mac.id]
        }
        awaitFast("join 到了 Mac") { mac.model.roster.load().join(for: phone.id) != nil }
        XCTAssertFalse(phone.accounts.contains(RemoteGroupRecord.deviceAccount(mac.id)), "进组之前只同步加入要用的那几条")
        XCTAssertTrue(mac.keychain.loadAll().compactMap(RemoteGroupRecord.decode).allSatisfy { $0.account != RemoteGroupJoin.account(phone.id) },
                      "收到的只进叠加层")

        completeJoin(phone, via: mac)
        awaitFast("进组之后是全集") { phone.accounts.contains(RemoteGroupRecord.deviceAccount(mac.id)) }

        // 断开后不凭邀请也连得上：两边都按组员认对方。
        mac.channel.stop()
        startChannel(mac)
        step(mac)
        phone.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        awaitFast("按组员重连") { mac.channel.sync.connectedPeers == [phone.id] }
    }

    func test_an_invitation_claimed_by_one_device_does_not_let_another_in() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone"), stranger = makePeer("Stranger")
        for peer in [mac, phone, stranger] { step(peer) }
        let invitation = try mac.model.makeInvitation()
        try phone.model.accept(invitation)
        update(phone)
        phone.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        awaitFast("iPhone 先占住") { mac.channel.sync.connectedPeers == [phone.id] }

        try stranger.model.accept(invitation)
        update(stranger)
        stranger.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        idleFast(0.8)
        XCTAssertEqual(mac.channel.sync.connectedPeers, [phone.id])
        XCTAssertTrue(stranger.channel.sync.connectedPeers.isEmpty)
        XCTAssertNil(mac.model.roster.load().join(for: stranger.id), "它的 join 进不来")
    }

    func test_a_forged_token_cannot_connect() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone")
        step(mac)
        step(phone)
        var forged = try mac.model.makeInvitation()
        forged.token = RemoteGroupInvitation.newToken()
        try phone.model.accept(forged)
        update(phone)
        phone.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        idleFast(0.8)
        XCTAssertTrue(mac.channel.sync.connectedPeers.isEmpty)
        XCTAssertTrue(phone.channel.sync.connectedPeers.isEmpty)
    }

    func test_without_an_invitation_a_device_outside_the_keychain_cannot_connect() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone")
        step(mac)
        step(phone)
        // iPhone 手里有 Mac 的公钥（比如曾经扫过、邀请过期了），但 Mac 的钥匙串里没有它。
        phone.keychain.put(try RemoteGroupRecord.device(mac.model.local).encoded(), account: RemoteGroupRecord.deviceAccount(mac.id))
        phone.channel.lan.connect(to: endpoint(mac), peer: mac.id)
        idleFast(0.8)
        XCTAssertTrue(mac.channel.sync.connectedPeers.isEmpty)
    }

    func test_expired_and_own_invitations_are_refused() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone")
        step(mac)
        let invitation = try mac.model.makeInvitation()
        XCTAssertThrowsError(try mac.model.accept(invitation)) { XCTAssertEqual($0 as? RemoteDeviceGroup.InvitationError, .ownInvitation) }
        clock.advance(RemoteGroupInvitation.lifetime + 1)
        XCTAssertThrowsError(try phone.model.accept(invitation)) { XCTAssertEqual($0 as? RemoteDeviceGroup.InvitationError, .expired) }
        XCTAssertNil(phone.model.invitation)
        XCTAssertNil(phone.model.joinState)
    }

    func test_cancelling_before_the_code_is_checked_drops_the_invitation() throws {
        let mac = makePeer("Mac"), phone = makePeer("iPhone")
        step(mac)
        try phone.model.accept(try mac.model.makeInvitation())
        XCTAssertNotNil(phone.model.invitation)
        phone.model.cancelJoin()
        XCTAssertNil(phone.model.invitation)
        XCTAssertTrue(phone.model.fastChannelInvitations.isEmpty)
    }

    // MARK: - 中继

    func test_over_the_relay_the_invited_device_joins_and_then_keeps_syncing_with_a_pass() throws {
        let relay = FakeGroupRelay()
        let mac = makePeer("Mac", root: RelayFixtures.memberConfig(), relay: relay)
        let phone = makePeer("iPhone", relay: relay)
        step(mac)
        step(phone)
        awaitFast("Mac 的信箱注册好") { mac.channel.relay?.isRegistered == true }
        let invitation = try mac.model.makeInvitation()
        let cert = try XCTUnwrap(invitation.relay, "Mac 有默认中继：邀请带一张只能连它信箱的证书")
        XCTAssertEqual(cert.scope, RemoteGroupMailbox.hostID(for: mac.id).uuidString)
        try phone.model.accept(invitation)
        update(phone)
        XCTAssertEqual(phone.channel.dialingCredentials.count, 1, "凭邀请里的证书拨 Mac")
        awaitFast("凭邀请经中继连上") {
            mac.channel.sync.linkKinds[phone.id] == .relay && phone.channel.sync.linkKinds[mac.id] == .relay
        }
        completeJoin(phone, via: mac)

        // Mac 给钥匙串里看不到的 iPhone 发通行证；iPhone 收起邀请后改凭通行证拨。
        awaitFast("通行证到了 iPhone") {
            phone.model.roster.load().passes.contains { $0.deviceID == phone.id && $0.signer == mac.id }
        }
        step(phone)
        XCTAssertEqual(phone.model.relayCredentials.count, 1, "通行证到了，邀请里那张证书就不留了")
        XCTAssertNil(phone.model.relayCredentials.first?.ticket, "通行证那条不带邀请")
        XCTAssertNotEqual(phone.model.relayCredentials.first?.config, invitation.relay)
        awaitFast("凭通行证经中继连着") { phone.channel.sync.linkKinds[mac.id] == .relay }

        // 不再重复发；进组之后的全集也经中继送到。
        step(mac)
        XCTAssertTrue(mac.model.roster.load().passes.contains { $0.deviceID == phone.id }, "不重复发")
        XCTAssertEqual(mac.model.roster.load().passes.filter { $0.deviceID == phone.id }.count, 1)
        awaitFast("全集经中继到了 iPhone") { phone.accounts.contains(RemoteGroupRecord.deviceAccount(mac.id)) }
    }

    func test_passes_are_not_issued_to_members_in_the_same_keychain_and_are_withdrawn_when_they_leave() throws {
        let relay = FakeGroupRelay()
        let mac = makePeer("Mac", root: RelayFixtures.memberConfig(), relay: relay)
        let phone = makePeer("iPhone", relay: relay)
        step(mac)
        step(phone)
        try phone.model.accept(try mac.model.makeInvitation())
        update(phone)
        awaitFast("连上") { mac.channel.sync.connectedPeers == [phone.id] }
        completeJoin(phone, via: mac)
        step(mac)
        XCTAssertEqual(mac.model.roster.load().passes.count, 1)

        // iPhone 的 device 记录也到了 Mac 的钥匙串（比如之后登了同一个 Apple ID）：不再需要通行证。
        let phoneDevice = try XCTUnwrap(phone.model.roster.load().device(phone.id))
        mac.keychain.put(try RemoteGroupRecord.device(phoneDevice).encoded(), account: RemoteGroupRecord.deviceAccount(phone.id))
        step(mac)
        XCTAssertTrue(mac.model.roster.load().passes.filter { $0.signer == mac.id }.isEmpty)
    }
}
