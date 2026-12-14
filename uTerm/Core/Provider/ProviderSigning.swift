import CryptoKit
import Foundation
import Security

/// 一个 Provider 账户在这台设备上的那把 P-256 密钥（协议第 3 节）。不随 iCloud 同步，不在 Provider 之间共用。
nonisolated protocol ProviderDeviceKey: Sendable {
    /// X9.63 未压缩点，65 字节。
    var publicKey: Data { get }
    /// ECDSA over SHA-256，ASN.1 DER。
    func signature(for message: Data) throws -> Data
    /// 存进钥匙串的样子，`ProviderDeviceKeys.restore` 认得。
    var stored: Data { get }
}

nonisolated enum ProviderDeviceKeyError: Error, Equatable {
    case unreadable
}

nonisolated enum ProviderDeviceKeys {
    private static let softwareTag: UInt8 = 1
    private static let enclaveTag: UInt8 = 2

    /// 生成在安全隔区里；这台机器没有安全隔区、或隔区拒绝时（模拟器、没签名的构建）退回软件密钥。
    static func generate(preferEnclave: Bool = true) -> any ProviderDeviceKey {
        if preferEnclave, SecureEnclave.isAvailable, let key = try? EnclaveKey() {
            return key
        }
        return SoftwareKey(P256.Signing.PrivateKey())
    }

    static func restore(_ stored: Data) throws -> any ProviderDeviceKey {
        guard let tag = stored.first else { throw ProviderDeviceKeyError.unreadable }
        let body = stored.dropFirst()
        switch tag {
        case softwareTag:
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: body) else { throw ProviderDeviceKeyError.unreadable }
            return SoftwareKey(key)
        case enclaveTag:
            guard let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(body)) else {
                throw ProviderDeviceKeyError.unreadable
            }
            return EnclaveKey(key)
        default:
            throw ProviderDeviceKeyError.unreadable
        }
    }

    struct SoftwareKey: ProviderDeviceKey {
        private let key: P256.Signing.PrivateKey

        init(_ key: P256.Signing.PrivateKey) { self.key = key }

        var publicKey: Data { key.publicKey.x963Representation }
        var stored: Data { Data([softwareTag]) + key.rawRepresentation }

        func signature(for message: Data) throws -> Data {
            try key.signature(for: message).derRepresentation
        }
    }

    /// `dataRepresentation` 是隔区包过的密文，只有这台设备的隔区解得开，所以存在钥匙串里也带不走。
    struct EnclaveKey: ProviderDeviceKey, @unchecked Sendable {
        private let key: SecureEnclave.P256.Signing.PrivateKey

        init() throws {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               .privateKeyUsage, &error) else {
                throw ProviderDeviceKeyError.unreadable
            }
            key = try SecureEnclave.P256.Signing.PrivateKey(compactRepresentable: false, accessControl: access)
        }

        init(_ key: SecureEnclave.P256.Signing.PrivateKey) { self.key = key }

        var publicKey: Data { key.publicKey.x963Representation }
        var stored: Data { Data([enclaveTag]) + key.dataRepresentation }

        func signature(for message: Data) throws -> Data {
            try key.signature(for: message).derRepresentation
        }
    }
}

/// 被签名的那段文本（协议 3.1）。字段用 `\n` 连接，结尾没有换行。
nonisolated struct ProviderSignedRequest: Equatable, Sendable {
    var method: String
    /// URL 的路径部分，含 `<base>` 的路径前缀，按发出去的转义形式。
    var path: String
    var body: Data
    var deviceID: String
    /// 还没有令牌时为空串。
    var tokenID: String
    var timestamp: String
    var nonce: String
    var idempotencyKey: String?

    var canonical: String {
        var fields = [
            method.uppercased(),
            path.isEmpty ? "/" : path,
            SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
            deviceID,
            tokenID,
            timestamp,
            nonce,
        ]
        if let idempotencyKey, !idempotencyKey.isEmpty {
            fields.append("idempotency-key:" + idempotencyKey)
        }
        return fields.joined(separator: "\n")
    }

    func signature(with key: any ProviderDeviceKey) throws -> String {
        try key.signature(for: Data(canonical.utf8)).base64EncodedString()
    }
}

nonisolated enum ProviderRandom {
    /// 每个请求一个：16 字节随机数的 base64url，不带填充。
    static func nonce() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func idempotencyKey() -> String { UUID().uuidString.lowercased() }
}
