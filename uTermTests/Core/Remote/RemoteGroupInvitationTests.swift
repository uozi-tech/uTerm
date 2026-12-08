import CryptoKit
import Foundation
import XCTest
@testable import uTerm

/// 入组邀请的纯逻辑：链接来回、邀请簿（占住、过期、上限）、同步范围、中继通行证的签名与封装、中继 invite 盒子的编码。
final class RemoteGroupInvitationTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func inviter(_ id: UUID = UUID()) -> RemoteGroupDevice {
        RemoteGroupDevice(id: id, name: "Mac mini", model: nil, platform: RemoteDevicePlatform.mac.rawValue,
                          publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                          signingKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                          updatedAt: Date(timeIntervalSince1970: 0))
    }

    // MARK: - 链接

    func test_url_round_trips_without_relay() throws {
        let invitation = RemoteGroupInvitation(inviter: inviter(), token: RemoteGroupInvitation.newToken(),
                                               expires: t0, relay: nil)
        let parsed = try XCTUnwrap(RemoteGroupInvitation(scanned: invitation.url.absoluteString))
        XCTAssertEqual(parsed, invitation)
        XCTAssertEqual(parsed.id, invitation.id)
        XCTAssertEqual(parsed.id.count, RemoteGroupInvitation.idLength)
        XCTAssertFalse(invitation.url.absoluteString.contains(invitation.id.base64URLEncoded), "邀请号不进链接")
    }

    func test_url_round_trips_with_a_certificate_for_the_inviters_mailbox() throws {
        let device = inviter()
        let cert = try RelayFixtures.memberConfig().certificate(for: RemoteGroupMailbox.hostID(for: device.id),
                                                                lifetime: 86_400, now: t0)
        let invitation = RemoteGroupInvitation(inviter: device, token: RemoteGroupInvitation.newToken(), expires: t0, relay: cert)
        let parsed = try XCTUnwrap(RemoteGroupInvitation(scanned: invitation.url.absoluteString))
        XCTAssertEqual(parsed.relay, cert)
        XCTAssertTrue(parsed.relay?.isCertificate ?? false)
    }

    func test_a_certificate_for_another_host_or_the_root_key_is_dropped() throws {
        let device = inviter()
        let other = try RelayFixtures.memberConfig().certificate(for: UUID(), lifetime: 86_400, now: t0)
        let invitation = RemoteGroupInvitation(inviter: device, token: RemoteGroupInvitation.newToken(), expires: t0, relay: other)
        XCTAssertNil(RemoteGroupInvitation(scanned: invitation.url.absoluteString)?.relay, "不是邀请人信箱的证书")
        let root = RemoteGroupInvitation(inviter: device, token: RemoteGroupInvitation.newToken(), expires: t0,
                                         relay: RelayFixtures.memberConfig())
        XCTAssertFalse(root.url.absoluteString.contains("rk="), "中继本身的成员密钥不进链接")
    }

    func test_other_links_and_broken_fields_are_not_invitations() {
        let good = RemoteGroupInvitation(inviter: inviter(), token: RemoteGroupInvitation.newToken(), expires: t0, relay: nil)
        XCTAssertNil(RemoteGroupInvitation(scanned: "uterm://pair?v=1"))
        XCTAssertNil(RemoteGroupInvitation(scanned: "https://example.com/join"))
        XCTAssertNil(RemoteGroupInvitation(scanned: good.url.absoluteString.replacingOccurrences(of: "v=1", with: "v=2")))
        var short = URLComponents(url: good.url, resolvingAgainstBaseURL: false)!
        short.queryItems = short.queryItems!.map { $0.name == "t" ? URLQueryItem(name: "t", value: "AAAA") : $0 }
        XCTAssertNil(RemoteGroupInvitation(scanned: short.url!.absoluteString), "令牌长度不对")
        var missing = URLComponents(url: good.url, resolvingAgainstBaseURL: false)!
        missing.queryItems = missing.queryItems!.filter { $0.name != "s" }
        XCTAssertNil(RemoteGroupInvitation(scanned: missing.url!.absoluteString), "缺签名公钥")
        XCTAssertNotNil(RemoteGroupInvitation(scanned: "  " + good.url.absoluteString + "\n"), "两头的空白不算")
    }

    // MARK: - 邀请簿

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    func test_the_first_device_to_finish_the_handshake_binds_the_invitation_and_others_cannot() {
        let clock = Clock(t0)
        let book = RemoteGroupInviteBook(now: { clock.now })
        let issued = book.issue()
        let id = RemoteGroupInvitation.id(for: issued.token)
        let phone = FastSyncFixtures.device("iPhone"), stranger = FastSyncFixtures.device("Stranger")
        XCTAssertEqual(book.token(for: id, device: stranger), issued.token, "握手做完之前谁都没占住")
        XCTAssertEqual(book.token(for: id, device: phone), issued.token)
        XCTAssertTrue(book.bind(id: id, device: phone))
        XCTAssertTrue(book.bind(id: id, device: phone), "同一台重连照样认")
        XCTAssertEqual(book.token(for: id, device: phone), issued.token)
        XCTAssertNil(book.token(for: id, device: stranger), "被占住了")
        XCTAssertFalse(book.bind(id: id, device: stranger))
        var reinstalled = phone
        reinstalled.signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        XCTAssertNil(book.token(for: id, device: reinstalled), "同一个 ID、换了钥匙也不行")
        XCTAssertNil(book.token(for: Data(repeating: 1, count: 16), device: phone), "不认识的邀请号")
        XCTAssertFalse(book.bind(id: Data(repeating: 1, count: 16), device: phone))
    }

    func test_invitations_expire_and_can_be_revoked() {
        let clock = Clock(t0)
        let book = RemoteGroupInviteBook(now: { clock.now })
        let first = book.issue(), second = book.issue()
        XCTAssertEqual(first.expires.timeIntervalSince(t0), RemoteGroupInvitation.lifetime, accuracy: 1)
        book.revoke(id: RemoteGroupInvitation.id(for: second.token))
        XCTAssertNil(book.token(for: RemoteGroupInvitation.id(for: second.token), device: FastSyncFixtures.device("A")))
        clock.advance(RemoteGroupInvitation.lifetime)
        XCTAssertNil(book.token(for: RemoteGroupInvitation.id(for: first.token), device: FastSyncFixtures.device("A")), "到点作废")
        XCTAssertTrue(book.active.isEmpty)
    }

    func test_the_book_keeps_at_most_a_few_invitations() {
        let book = RemoteGroupInviteBook()
        let tokens = (0..<(RemoteGroupInviteBook.maxEntries + 2)).map { _ in book.issue().token }
        XCTAssertEqual(book.active.count, RemoteGroupInviteBook.maxEntries)
        XCTAssertNotNil(book.token(for: RemoteGroupInvitation.id(for: tokens.last!), device: FastSyncFixtures.device("A")))
    }

    // MARK: - 同步范围

    func test_join_scope_only_lets_the_candidates_join_records_through() {
        let candidate = UUID(), other = UUID()
        let scope = RemoteGroupSyncScope.join(candidate: candidate)
        XCTAssertTrue(scope.allows(account: RemoteGroupRecord.deviceAccount(candidate)))
        XCTAssertTrue(scope.allows(account: RemoteGroupJoin.account(candidate)))
        XCTAssertTrue(scope.allows(account: RemoteGroupAnswer.account(candidate: candidate, member: other)))
        XCTAssertTrue(scope.allows(account: RemoteGroupDone.account(candidate: candidate, member: other)))
        XCTAssertFalse(scope.allows(account: RemoteGroupRecord.deviceAccount(other)))
        XCTAssertFalse(scope.allows(account: RemoteGroupJoin.account(other)))
        XCTAssertFalse(scope.allows(account: RemoteGroupAnswer.account(candidate: other, member: candidate)))
        XCTAssertFalse(scope.allows(account: RemoteGroupAdmit.account(device: candidate, signer: other)))
        XCTAssertFalse(scope.allows(account: RemoteGroupRelayPass.account(device: candidate, signer: other)))
        XCTAssertTrue(RemoteGroupSyncScope.full.allows(account: RemoteGroupAdmit.account(device: candidate, signer: other)))
    }

    // MARK: - 中继通行证

    private struct Party {
        let identity = Curve25519.KeyAgreement.PrivateKey()
        let signing = Curve25519.Signing.PrivateKey()
        var device: RemoteGroupDevice {
            RemoteGroupDevice(id: id, name: "设备", model: nil, platform: nil, publicKey: identity.publicKey.rawRepresentation,
                              signingKey: signing.publicKey.rawRepresentation, updatedAt: Date(timeIntervalSince1970: 0))
        }
        let id = UUID()
    }

    func test_a_pass_round_trips_and_only_the_target_opens_it() throws {
        let signer = Party(), target = Party(), outsider = Party()
        let config = try RelayFixtures.memberConfig().certificate(for: RemoteGroupMailbox.hostID(for: signer.id), now: t0)
        let pass = try RemoteGroupRelayPass.make(target: target.device, config: config, signer: signer.device,
                                                 identityKey: signer.identity, signedAt: RemoteGroupTime(t0), key: signer.signing)
        let decoded = try XCTUnwrap(RemoteGroupRecord.decode(RemoteGroupRecord.pass(pass).encoded()))
        guard case .pass(let back) = decoded else { return XCTFail("应当是 pass") }
        XCTAssertEqual(back, pass)
        XCTAssertEqual(decoded.account, RemoteGroupRelayPass.account(device: target.id, signer: signer.id))
        XCTAssertEqual(decoded.kind, "pass")
        XCTAssertTrue(back.isFor(target.device))
        XCTAssertEqual(back.open(identityKey: target.identity, signerPublicKey: signer.device.publicKey), config)
        XCTAssertNil(back.open(identityKey: outsider.identity, signerPublicKey: signer.device.publicKey), "别人打不开")

        var tampered = pass
        tampered.expires += 1
        XCTAssertNil(RemoteGroupRecord.decode(try RemoteGroupRecord.pass(tampered).encoded()), "改了字段签名就不对")
        let roster = RemoteGroupRoster(storage: RemoteMemorySyncedStorage())
        try roster.save(.pass(pass))
        XCTAssertEqual(roster.load().passes, [pass])
    }

    func test_a_pass_whose_certificate_is_not_for_the_signers_mailbox_does_not_open() throws {
        let signer = Party(), target = Party()
        let wrong = try RelayFixtures.memberConfig().certificate(for: UUID(), now: t0)
        let pass = try RemoteGroupRelayPass.make(target: target.device, config: wrong, signer: signer.device,
                                                 identityKey: signer.identity, signedAt: RemoteGroupTime(t0), key: signer.signing)
        XCTAssertNil(pass.open(identityKey: target.identity, signerPublicKey: signer.device.publicKey))
    }

    // MARK: - 中继的 invite 盒子

    func test_relay_invite_box_round_trips() throws {
        let hello = RemoteGroupRelayHello(linkID: RemoteGroupRelayBox.random(RemoteGroupRelayBox.linkIDLength),
                                          nonce: RemoteGroupRelayBox.random(RemoteGroupRelayBox.nonceLength),
                                          clientKey: Data(repeating: 1, count: 32), ownerKey: Data(repeating: 2, count: 32))
        let device = try RemoteGroupFormat.encoder().encode(FastSyncFixtures.device("iPhone"))
        let box = RemoteGroupRelayBox.invite(hello, invite: Data(repeating: 3, count: RemoteGroupInvitation.idLength), device: device)
        XCTAssertEqual(RemoteGroupRelayBox.decode(box.encoded()), box)
        XCTAssertEqual(box.linkID, hello.linkID)
        let tooBig = RemoteGroupRelayBox.invite(hello, invite: Data(repeating: 3, count: 16),
                                                device: Data(repeating: 0x20, count: RemoteGroupRelayBox.maxDeviceLength + 1))
        XCTAssertNil(RemoteGroupRelayBox.decode(tooBig.encoded()))
    }

    func test_invite_secret_changes_the_lan_keys() throws {
        let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey()
        let helloA = RemoteGroupLANHandshake.Hello(v: 1, id: UUID(), key: a.publicKey.rawRepresentation,
                                                   nonce: RemoteGroupLANHandshake.newNonce())
        let helloB = RemoteGroupLANHandshake.Hello(v: 1, id: UUID(), key: b.publicKey.rawRepresentation,
                                                   nonce: RemoteGroupLANHandshake.newNonce())
        func keys(_ secret: Data?) throws -> RemoteGroupLANHandshake.Keys {
            try RemoteGroupLANHandshake.keys(identityKey: a, peerKey: b.publicKey.rawRepresentation, initiator: helloA,
                                             responder: helloB, transcript: Data("t".utf8), isInitiator: true, inviteSecret: secret)
        }
        let plain = try keys(nil)
        let invited = try keys(RemoteGroupInvitation.handshakeSecret(token: RemoteGroupInvitation.newToken()))
        let other = try keys(RemoteGroupInvitation.handshakeSecret(token: RemoteGroupInvitation.newToken()))
        let bytes = { (key: SymmetricKey) in key.withUnsafeBytes { Data($0) } }
        XCTAssertNotEqual(bytes(plain.send), bytes(invited.send))
        XCTAssertNotEqual(bytes(invited.send), bytes(other.send), "令牌不同，密钥不同")
    }
}
