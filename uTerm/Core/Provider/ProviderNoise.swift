import CryptoKit
import Foundation

/// `Noise_NNpsk0_25519_ChaChaPoly_SHA256`（Noise 协议框架第 34 版），协议 13.3 的握手与加密。
///
/// 只写这一个模式要的那几步，照规范的名字（`MixHash`、`MixKey`、`MixKeyAndHash`……）一一对应，方便对着规范核：
///
/// ```text
/// NNpsk0:
///   -> psk, e
///   <- e, ee
/// ```
///
/// 用公开的测试向量（cacophony 的 `Noise_NNpsk0_25519_ChaChaPoly_SHA256`）核过，见 `ProviderNoiseTests`。
nonisolated enum ProviderNoise {
    static let protocolName = "Noise_NNpsk0_25519_ChaChaPoly_SHA256"
    static let keyBytes = 32
    static let tagBytes = 16
    /// 一个方向用到这么多条就得重建链路（协议 13.3）；规范本身把 2^64−1 留作保留值。
    static let nonceLimit: UInt64 = 1 << 63

    enum Failure: Error, Equatable {
        /// 对方的消息长度不对、解不开、或者 DH 的结果不合法。
        case malformed
        /// 这个方向的计数器用到了上限。
        case exhausted
    }

    /// `HKDF(chaining_key, input_key_material, num_outputs)`，规范第 4.3 节：HMAC-SHA256 按 Noise 自己的定义串起来，
    /// 不是 RFC 5869 的 HKDF（两者的 info / 计数写法不同）。
    static func hkdf(chainingKey: Data, input: Data, outputs: Int) -> [Data] {
        let tempKey = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: chainingKey))))
        var results: [Data] = []
        var previous = Data()
        for index in 1...outputs {
            var message = previous
            message.append(UInt8(index))
            previous = Data(HMAC<SHA256>.authenticationCode(for: message, using: tempKey))
            results.append(previous)
        }
        return results
    }
}

/// 一个方向的 `CipherState`：ChaChaPoly，nonce 是 4 个零字节加 8 字节**小端**的计数器（Noise 的规定；
/// 13.5 的数据报用的是大端，别弄混）。
nonisolated struct ProviderNoiseCipher: Sendable {
    private let key: SymmetricKey
    private(set) var nonce: UInt64 = 0

    init(key: Data) {
        self.key = SymmetricKey(data: key)
    }

    mutating func seal(_ plaintext: Data, ad: Data = Data()) throws -> Data {
        guard nonce < ProviderNoise.nonceLimit else { throw ProviderNoise.Failure.exhausted }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(nonce), authenticating: ad)
        nonce += 1
        // `box.ciphertext` 可能是切片（下标不从 0 起）：拼成一份新的，调用方才能按 0 起的下标用。
        var sealed = Data(capacity: box.ciphertext.count + ProviderNoise.tagBytes)
        sealed.append(box.ciphertext)
        sealed.append(box.tag)
        return sealed
    }

    mutating func open(_ ciphertext: Data, ad: Data = Data()) throws -> Data {
        guard nonce < ProviderNoise.nonceLimit else { throw ProviderNoise.Failure.exhausted }
        guard ciphertext.count >= ProviderNoise.tagBytes else { throw ProviderNoise.Failure.malformed }
        let split = ciphertext.endIndex - ProviderNoise.tagBytes
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(nonce), ciphertext: ciphertext[ciphertext.startIndex..<split],
                                               tag: ciphertext[split...])
            let plain = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonce += 1
            return plain
        } catch {
            throw ProviderNoise.Failure.malformed
        }
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        // 12 字节，构造不会失败。
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

/// 一次 NNpsk0 握手的 `HandshakeState`。客户端是发起方；应答方的那一半给测试里的假端点用，也拿来对向量。
nonisolated struct ProviderNoiseHandshake {
    enum Role { case initiator, responder }

    /// 两条握手消息各是一个 32 字节的临时公钥加一个 AEAD 加密的负载（空负载就是 16 字节的 tag）。
    static let emptyMessageBytes = ProviderNoise.keyBytes + ProviderNoise.tagBytes

    private let role: Role
    private let psk: Data
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private var chainingKey: Data
    private var hash: Data
    private var cipher: ProviderNoiseCipher?
    private var step = 0

    /// - Parameter ephemeral: 只有对测试向量时才指定，平时每次握手生成新的。
    init(role: Role, prologue: Data, psk: Data,
         ephemeral: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) {
        self.role = role
        self.psk = psk
        self.ephemeral = ephemeral
        // 名字长于 32 字节，`h` 取它的摘要。
        let name = Data(ProviderNoise.protocolName.utf8)
        hash = Data(SHA256.hash(data: name))
        chainingKey = hash
        mixHash(prologue)
    }

    /// 握手结束时的 `h`，对向量用。
    var handshakeHash: Data { hash }

    // MARK: - 发起方

    /// `-> psk, e`，返回第一条消息。
    mutating func writeFirst(payload: Data = Data()) throws -> Data {
        precondition(role == .initiator && step == 0)
        step = 1
        mixKeyAndHash(psk)
        let publicKey = ephemeral.publicKey.rawRepresentation
        mixHash(publicKey)
        mixKey(publicKey)
        return publicKey + (try encryptAndHash(payload))
    }

    /// `<- e, ee`，返回第二条消息的负载。
    mutating func readSecond(_ message: Data) throws -> Data {
        precondition(role == .initiator && step == 1)
        step = 2
        let remote = try readEphemeral(message)
        try mixKey(dh(remote))
        return try decryptAndHash(message.dropFirst(ProviderNoise.keyBytes))
    }

    // MARK: - 应答方

    mutating func readFirst(_ message: Data) throws -> Data {
        precondition(role == .responder && step == 0)
        step = 1
        mixKeyAndHash(psk)
        _ = try readEphemeral(message)
        return try decryptAndHash(message.dropFirst(ProviderNoise.keyBytes))
    }

    mutating func writeSecond(payload: Data = Data()) throws -> Data {
        precondition(role == .responder && step == 1)
        step = 2
        let publicKey = ephemeral.publicKey.rawRepresentation
        mixHash(publicKey)
        mixKey(publicKey)
        guard let remoteEphemeral else { throw ProviderNoise.Failure.malformed }
        try mixKey(dh(remoteEphemeral))
        return publicKey + (try encryptAndHash(payload))
    }

    // MARK: - 结束

    /// `Split()`：两个方向各一把。`send` 是本方发出去用的。
    func split() -> (send: ProviderNoiseCipher, receive: ProviderNoiseCipher) {
        precondition(step == 2)
        let keys = ProviderNoise.hkdf(chainingKey: chainingKey, input: Data(), outputs: 2)
        let initiatorToResponder = ProviderNoiseCipher(key: keys[0])
        let responderToInitiator = ProviderNoiseCipher(key: keys[1])
        return role == .initiator ? (initiatorToResponder, responderToInitiator)
            : (responderToInitiator, initiatorToResponder)
    }

    // MARK: - SymmetricState

    private mutating func readEphemeral(_ message: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard message.count >= Self.emptyMessageBytes else { throw ProviderNoise.Failure.malformed }
        let raw = Data(message.prefix(ProviderNoise.keyBytes))
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw) else {
            throw ProviderNoise.Failure.malformed
        }
        remoteEphemeral = key
        mixHash(raw)
        // psk 模式下 `e` 还要 `MixKey`（规范第 9.2 节）。
        mixKey(raw)
        return key
    }

    private func dh(_ remote: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        // 小阶点会算出全零，CryptoKit 这时抛错：按解不开处理。
        guard let shared = try? ephemeral.sharedSecretFromKeyAgreement(with: remote) else {
            throw ProviderNoise.Failure.malformed
        }
        return shared.withUnsafeBytes { Data($0) }
    }

    private mutating func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    private mutating func mixKey(_ input: Data) {
        let outputs = ProviderNoise.hkdf(chainingKey: chainingKey, input: input, outputs: 2)
        chainingKey = outputs[0]
        cipher = ProviderNoiseCipher(key: outputs[1])
    }

    private mutating func mixKeyAndHash(_ input: Data) {
        let outputs = ProviderNoise.hkdf(chainingKey: chainingKey, input: input, outputs: 3)
        chainingKey = outputs[0]
        mixHash(outputs[1])
        cipher = ProviderNoiseCipher(key: outputs[2])
    }

    private mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        // 这个模式里第一条消息之前就有 psk 的密钥，所以总是加密的。
        guard var cipher else { throw ProviderNoise.Failure.malformed }
        let ciphertext = try cipher.seal(plaintext, ad: hash)
        self.cipher = cipher
        mixHash(ciphertext)
        return ciphertext
    }

    private mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        guard var cipher else { throw ProviderNoise.Failure.malformed }
        let plaintext = try cipher.open(Data(ciphertext), ad: hash)
        self.cipher = cipher
        mixHash(Data(ciphertext))
        return plaintext
    }
}
