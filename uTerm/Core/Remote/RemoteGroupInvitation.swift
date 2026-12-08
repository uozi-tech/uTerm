import CryptoKit
import Foundation
import Security

// 邀请入组（docs/remote-cross-account-group-research.md）：不在同一 Apple ID、或没开 iCloud 钥匙串的设备，钥匙串名册里
// 互相看不到，快通道也不让它进。组员出示一份邀请（二维码 / `uterm://join` 链接），新设备凭它进快通道，然后照旧核对 6 位数。
//
// - 邀请带组员的公开身份、16 字节一次性令牌、到期时间，和一张只能连组员信箱的中继证书（组员有默认中继时）。
// - 新设备连组员时在握手里报邀请号（令牌的摘要，不是令牌本身），会话密钥的输入里混进令牌：没有令牌的算不出密钥、过不了证明帧。
// - 第一台凭这份邀请连上来、握手做完（证明了手里有令牌）的设备占住它（按设备 ID 与两把钥匙），之后别的设备拿同一个令牌也进不来。
//   只看到邀请号（局域网上明文）的人握不完手，占不住。
// - 凭邀请连上的线路只同步这台设备加入要用的记录（`RemoteGroupSyncScope`），进组之后才是全集。令牌被截走也只能弹一次输码框，
//   进不进组仍然看新设备屏幕上的数字。

/// 组员出示的入组邀请。
nonisolated struct RemoteGroupInvitation: Equatable, Sendable, Identifiable {
    static let scheme = "uterm"
    static let host = "join"
    static let version = 1
    static let tokenLength = 16
    static let idLength = 16
    /// 邀请多久内能用（第一次连上来之后，这段时间里断了也能凭它重连）。
    static let lifetime: TimeInterval = 30 * 60

    /// 出示邀请的组员（ID、名字、平台、两把公钥）。
    var inviter: RemoteGroupDevice
    var token: Data
    var expires: Date
    /// 只能连组员信箱的中继证书。nil = 只能在同一局域网里用。
    var relay: RemoteRelayConfig?

    /// 握手里报的邀请号：令牌的摘要（令牌本身不上线）。
    var id: Data { Self.id(for: token) }

    static func id(for token: Data) -> Data {
        Data(SHA256.hash(data: Data("uTerm device-group invite id v1".utf8) + token).prefix(idLength))
    }

    static func newToken() -> Data {
        var bytes = [UInt8](repeating: 0, count: tokenLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, tokenLength, &bytes)
        return Data(bytes)
    }

    func isExpired(at now: Date) -> Bool { now >= expires }

    /// `uterm://join?v=1&d=<设备 ID>&n=<名字>&p=<平台>&k=<远控公钥>&s=<签名公钥>&t=<令牌>&e=<到期 Unix 秒>`，二进制用
    /// base64url。带中继时再加 `rn` / `rh` / `rp` / `ri` / `rk` / `rs` / `rc` / `re`（同配对邀请）。
    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        var items = [
            URLQueryItem(name: "v", value: String(Self.version)),
            URLQueryItem(name: "d", value: inviter.id.uuidString),
            URLQueryItem(name: "n", value: inviter.name),
        ]
        if let platform = inviter.platform { items.append(URLQueryItem(name: "p", value: platform)) }
        items += [
            URLQueryItem(name: "k", value: inviter.publicKey.base64URLEncoded),
            URLQueryItem(name: "s", value: inviter.signingKey.base64URLEncoded),
            URLQueryItem(name: "t", value: token.base64URLEncoded),
            URLQueryItem(name: "e", value: String(Int64(expires.timeIntervalSince1970.rounded(.down)))),
        ]
        if let relay, let key = Data(base64Encoded: relay.key), let scope = relay.scope,
           let cert = relay.cert.flatMap({ Data(base64Encoded: $0) }) {
            items += [
                URLQueryItem(name: "rn", value: relay.name),
                URLQueryItem(name: "rh", value: relay.host),
                URLQueryItem(name: "rp", value: String(relay.port)),
                URLQueryItem(name: "ri", value: relay.relayID),
                URLQueryItem(name: "rk", value: key.base64URLEncoded),
                URLQueryItem(name: "rs", value: scope),
                URLQueryItem(name: "rc", value: cert.base64URLEncoded),
            ]
            if let expires = relay.expires { items.append(URLQueryItem(name: "re", value: String(expires))) }
        }
        components.queryItems = items
        return components.url!
    }

    init(inviter: RemoteGroupDevice, token: Data, expires: Date, relay: RemoteRelayConfig?) {
        self.inviter = inviter
        self.token = token
        self.expires = expires
        self.relay = relay
    }

    /// 解析扫到或粘贴的内容。不是入组邀请、版本不认识、字段不全都返回 nil（过期的照样解出来，由调用方说「过期了」）。
    init?(scanned text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == Self.scheme, components.host == Self.host else { return nil }
        let items = Dictionary((components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
                               uniquingKeysWith: { first, _ in first })
        guard items["v"] == String(Self.version),
              let id = items["d"].flatMap(UUID.init(uuidString:)),
              let name = items["n"], !name.isEmpty,
              let key = items["k"].flatMap(Data.init(base64URLEncoded:)), key.count == RemoteGroupFormat.keyLength,
              let signing = items["s"].flatMap(Data.init(base64URLEncoded:)), signing.count == RemoteGroupFormat.keyLength,
              let token = items["t"].flatMap(Data.init(base64URLEncoded:)), token.count == Self.tokenLength,
              let expires = items["e"].flatMap(Int64.init) else { return nil }
        let inviter = RemoteGroupDevice(id: id, name: String(name.prefix(128)), model: nil, platform: items["p"],
                                        publicKey: key, signingKey: signing,
                                        updatedAt: Date(timeIntervalSince1970: 0))
        self.init(inviter: inviter, token: token, expires: Date(timeIntervalSince1970: TimeInterval(expires)),
                  relay: Self.relay(from: items, inviter: id))
    }

    /// 中继参数缺一个、不是证书、证书能连的不是邀请人的信箱，都当没带：邀请仍能在局域网里用。
    private static func relay(from items: [String: String], inviter: UUID) -> RemoteRelayConfig? {
        guard let host = items["rh"], let port = items["rp"].flatMap(Int.init), let relayID = items["ri"],
              let key = items["rk"].flatMap(Data.init(base64URLEncoded:)),
              let scope = items["rs"], scope == RemoteGroupMailbox.hostID(for: inviter).uuidString,
              let cert = items["rc"].flatMap(Data.init(base64URLEncoded:)) else { return nil }
        let config = RemoteRelayConfig(name: items["rn"] ?? host, host: host, port: port, relayID: relayID,
                                       key: key.base64EncodedString(), scope: scope, cert: cert.base64EncodedString(),
                                       expires: items["re"].flatMap(Int64.init))
        return config.isValid ? config : nil
    }

    /// 混进会话密钥的那份秘密（局域网与中继两种握手都用）：令牌经 HKDF 换一个用途，免得同一份字节在两处直接当钥匙。
    static func handshakeSecret(token: Data) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: token), salt: Data("uTerm device-group invite v1".utf8),
                               info: Data("handshake".utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }
}

/// 新设备手里的邀请（握手时报邀请号、混令牌）。
nonisolated struct RemoteGroupInviteTicket: Equatable, Sendable {
    var id: Data
    var token: Data

    init(id: Data, token: Data) {
        self.id = id
        self.token = token
    }

    init(_ invitation: RemoteGroupInvitation) {
        self.init(id: invitation.id, token: invitation.token)
    }

    var secret: Data { RemoteGroupInvitation.handshakeSecret(token: token) }
}

/// 组员这边发出去、还在有效期里的邀请（只在内存：App 重开就作废，要重新出示）。线程安全，局域网与中继的握手在各自的队列上查它。
nonisolated final class RemoteGroupInviteBook: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        var id: Data
        var token: Data
        var expires: Date
        /// 第一台凭它连上来的设备。占住之后别的设备进不来。
        var guest: RemoteGroupDevice?
    }

    /// 最多同时有几份没过期的邀请（再发一份时丢掉最旧的）。
    static let maxEntries = 8

    private let lock = NSLock()
    private var entries: [Data: Entry] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// 记下一份新邀请，返回令牌与到期时间。
    func issue(lifetime: TimeInterval = RemoteGroupInvitation.lifetime) -> (token: Data, expires: Date) {
        let token = RemoteGroupInvitation.newToken()
        let time = now()
        let expires = Date(timeIntervalSince1970: (time.addingTimeInterval(lifetime).timeIntervalSince1970).rounded(.down))
        lock.withLock {
            prune(at: time)
            while entries.count >= Self.maxEntries, let oldest = entries.values.min(by: { $0.expires < $1.expires }) {
                entries[oldest.id] = nil
            }
            let id = RemoteGroupInvitation.id(for: token)
            entries[id] = Entry(id: id, token: token, expires: expires)
        }
        return (token, expires)
    }

    /// 凭邀请号连上来的设备：邀请没过期、没被别的设备占住（或占住的就是它，ID 与两把钥匙都一样）时返回令牌。不占住：
    /// 握手做完（`bind`）才占，只知道邀请号、算不出密钥的连接占不住。
    func token(for id: Data, device: RemoteGroupDevice) -> Data? {
        let time = now()
        return lock.withLock {
            prune(at: time)
            guard let entry = entries[id] else { return nil }
            if let guest = entry.guest, !guest.sameKeys(as: device) { return nil }
            return entry.token
        }
    }

    /// 凭邀请的握手做完了：占住这份邀请。已被别的设备占住（两台拿着同一个令牌同时连）、或邀请没了时返回 false，连接应断开。
    func bind(id: Data, device: RemoteGroupDevice) -> Bool {
        let time = now()
        return lock.withLock {
            prune(at: time)
            guard var entry = entries[id] else { return false }
            if let guest = entry.guest { return guest.sameKeys(as: device) }
            entry.guest = device
            entries[id] = entry
            return true
        }
    }

    func revoke(id: Data) {
        _ = lock.withLock { entries.removeValue(forKey: id) }
    }

    func revokeAll() {
        lock.withLock { entries.removeAll() }
    }

    /// 没过期的邀请（测试、界面用）。
    var active: [Entry] {
        let time = now()
        return lock.withLock {
            prune(at: time)
            return entries.values.sorted { $0.expires < $1.expires }
        }
    }

    private func prune(at time: Date) {
        entries = entries.filter { $0.value.expires > time }
    }
}

/// 一条凭邀请或凭中继通行证建的线路上同步什么。
nonisolated enum RemoteGroupSyncScope: Equatable, Sendable {
    /// 全部记录（钥匙串名册里登记过的设备、组员）。
    case full
    /// 只有这台新设备加入要用的：它自己的 `device` / `join`，回给它的 `answer`，它回的 `done`。
    case join(candidate: UUID)

    func allows(account: String) -> Bool {
        guard case .join(let candidate) = self else { return true }
        let id = candidate.uuidString
        return account == RemoteGroupRecord.deviceAccount(candidate) || account == RemoteGroupJoin.account(candidate)
            || account.hasPrefix("answer.\(id).") || account.hasPrefix("done.\(id).")
    }
}

/// 组员发给跨账号组员的中继通行证：只能连这台组员信箱的成员证书（一年），封给对象设备（`RemoteGroupRelaySeal`）。
///
/// 跨账号的设备钥匙串里没有默认中继（默认中继经 iCloud 钥匙串同步），注册不了信箱，也拨不了别人的信箱；凭通行证它能拨
/// 发证组员的信箱，不在同一局域网时也能同步名册。名册里的 account 是 `pass.<对象>.<签名者>`。
nonisolated struct RemoteGroupRelayPass: Codable, Equatable, Sendable {
    static let label = "uTerm device-group relay pass v1"
    /// 剩不到这么久就重签一张。
    static let renewBefore: TimeInterval = 60 * 86_400

    var deviceID: UUID
    var publicKey: Data
    var signingKey: Data
    /// 证书所在中继（换了默认中继就重签）。
    var relayID: String
    /// 证书到期时间（Unix 秒）。
    var expires: Int64
    /// 封好的 `RemoteRelayConfig`。
    var relay: Data
    var signer: UUID
    var signerKey: Data
    var signedAt: RemoteGroupTime
    var signature: Data

    var account: String { Self.account(device: deviceID, signer: signer) }

    static func account(device: UUID, signer: UUID) -> String {
        "pass.\(device.uuidString).\(signer.uuidString)"
    }

    var signedBytes: Data {
        var canonical = RemoteGroupCanonical(label: Self.label)
        canonical.append(deviceID)
        canonical.append(publicKey)
        canonical.append(signingKey)
        canonical.append(relayID)
        canonical.append(withUnsafeBytes(of: expires.bigEndian) { Data($0) })
        canonical.append(relay)
        canonical.append(signer)
        canonical.append(signerKey)
        canonical.append(signedAt)
        return canonical.bytes
    }

    static func make(target: RemoteGroupDevice, config: RemoteRelayConfig, signer: RemoteGroupDevice,
                     identityKey: Curve25519.KeyAgreement.PrivateKey, signedAt: RemoteGroupTime,
                     key: Curve25519.Signing.PrivateKey) throws -> RemoteGroupRelayPass {
        guard let expires = config.expires else { throw RemoteRelayError.notConfigured }
        let seal = try RemoteGroupRelaySeal.key(local: identityKey, remote: target.publicKey)
        let sealed = try RemoteGroupRelaySeal.seal(config, key: seal, signer: signer.id, target: target.id,
                                                   host: RemoteGroupMailbox.hostID(for: signer.id))
        var pass = RemoteGroupRelayPass(deviceID: target.id, publicKey: target.publicKey, signingKey: target.signingKey,
                                        relayID: config.relayID, expires: expires, relay: sealed, signer: signer.id,
                                        signerKey: signer.signingKey, signedAt: signedAt, signature: Data())
        pass.signature = try key.signature(for: pass.signedBytes)
        return pass
    }

    var hasValidSignature: Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signerKey) else { return false }
        return key.isValidSignature(signature, for: signedBytes)
    }

    func isFor(_ device: RemoteGroupDevice) -> Bool {
        deviceID == device.id && publicKey == device.publicKey && signingKey == device.signingKey
    }

    var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(expires)) }

    /// 对象设备打开封着的证书：必须是只能连签名者信箱的那种。
    func open(identityKey: Curve25519.KeyAgreement.PrivateKey, signerPublicKey: Data) -> RemoteRelayConfig? {
        guard let seal = try? RemoteGroupRelaySeal.key(local: identityKey, remote: signerPublicKey),
              let config = RemoteGroupRelaySeal.open(relay, key: seal, signer: signer, target: deviceID,
                                                     host: RemoteGroupMailbox.hostID(for: signer)),
              config.isValid, config.isCertificate, config.relayID == relayID,
              config.scope == RemoteGroupMailbox.hostID(for: signer).uuidString else { return nil }
        return config
    }
}

/// 快通道里一条只能拨、不开信箱的中继线路：凭邀请里的证书拨邀请人，或凭通行证拨发证的组员。
nonisolated struct RemoteGroupRelayCredential: Equatable, Sendable {
    /// 要拨的那台（邀请人，或发通行证的组员）。
    var peer: RemoteGroupDevice
    /// 只能连它信箱的成员证书。
    var config: RemoteRelayConfig
    /// 凭邀请拨时带上（握手里报邀请号、混令牌）。
    var ticket: RemoteGroupInviteTicket?

    /// 同一台对端、同一张证书、同一份邀请就是同一条。
    var key: String {
        "\(peer.id.uuidString)|\(peer.publicKey.base64EncodedString())|\(config.relayID)|\(config.cert ?? "")|\(ticket?.id.base64EncodedString() ?? "")"
    }
}
