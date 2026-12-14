import Foundation

/// uTerm Provider 协议版本 1 的线上类型。协议见 `docs/provider-protocol-v1.md`，这里的字段名与它一字不差。
///
/// 协议只加不改：不认识的字段忽略、不认识的取值按「不支持」处理。所以取值开放的字段（`kind`、`features`、
/// `privilege`、`availability.state`、`transport`、`profile`）都存成 `String`，认识的那几个另给计算属性，
/// 不用 `enum` 解码——用了的话 Provider 多出一个取值，整份目录就解不开。
nonisolated enum ProviderProtocol {
    static let version = 1
    static let framedWebSocket = "framed-ws-v1"
    /// 这个客户端会的传输，按偏好排序。
    static let transports = [framedWebSocket]
    /// 一帧连头至多这么大（协议 6.2）。
    static let maxFrameBytes = 4 << 20
    /// 客户端发的画面控制消息至多这么大（协议 6.1）。
    static let maxControlBytes = 2048
}

nonisolated struct ProviderMeta: Codable, Equatable, Sendable {
    var name: String
    var protocolVersions: [Int]
    var transports: [String]
    var targetKinds: [String]?

    /// 这个客户端能不能和它说话。不能时在添加那一步就说「需要更新的 uTerm」，不留到连接时。
    var isSupported: Bool {
        protocolVersions.contains(ProviderProtocol.version)
            && transports.contains(where: ProviderProtocol.transports.contains)
    }
}

nonisolated enum ProviderTargetKind: String, Sendable {
    /// 一台 Mac 的桌面，用指针操作。
    case mac
    /// 一台 iOS 虚拟机，用直接触控操作。
    case iosVM = "ios-vm"
}

nonisolated enum ProviderFeature: String, Sendable {
    case screen, pointer, touch, keyboard, hardware, text, clipboard, unlock, rotate
}

nonisolated struct ProviderTarget: Codable, Equatable, Sendable, Identifiable {
    struct Availability: Codable, Equatable, Sendable {
        var state: String
        var code: String?
        var reason: String?

        static let ready = Availability(state: "ready")
        var isReady: Bool { state == "ready" }
    }

    /// 不透明，只用来请求会话。
    var id: String
    var kind: String
    var name: String
    var group: String?
    var detail: String?
    var privilege: String
    var features: [String]
    var availability: Availability

    /// nil = 这个版本不认识的目标类别，照样列出，标成「需要更新的 uTerm」。
    var knownKind: ProviderTargetKind? { ProviderTargetKind(rawValue: kind) }
    var canControl: Bool { privilege == "control" }
    func has(_ feature: ProviderFeature) -> Bool { features.contains(feature.rawValue) }
    /// 有没有任何一种输入。没有的话打开会话时不要输入通道。
    var acceptsInput: Bool {
        canControl && [ProviderFeature.pointer, .touch, .keyboard, .hardware, .text, .clipboard].contains(where: has)
    }
}

nonisolated struct ProviderCatalogPayload: Codable, Equatable, Sendable {
    var revision: String?
    var targets: [ProviderTarget]
}

/// 设备授权第 1 步的应答。
nonisolated struct ProviderAuthorizationGrant: Codable, Equatable, Sendable {
    var deviceCode: String
    var userCode: String
    var verificationUri: String
    var verificationUriComplete: String?
    var expiresAt: Date
    var intervalSeconds: Int?

    /// 在浏览器里打开的那个地址。只认 https：这是 Provider 给的，别让它把人带到别的 scheme 上。
    var verificationURL: URL? {
        guard let url = URL(string: verificationUriComplete ?? verificationUri), url.scheme?.lowercased() == "https" else {
            return nil
        }
        return url
    }

    var pollInterval: TimeInterval { TimeInterval(min(60, max(1, intervalSeconds ?? 5))) }
}

nonisolated struct ProviderTokenPair: Codable, Equatable, Sendable {
    var tokenId: String
    var accessToken: String
    var accessTokenExpiresAt: Date
    var refreshToken: String
    var refreshTokenExpiresAt: Date
    var accountName: String?
}

nonisolated struct ProviderSessionGrant: Codable, Equatable, Sendable {
    struct Screen: Codable, Equatable, Sendable {
        var url: String
    }

    struct Input: Codable, Equatable, Sendable {
        var url: String
        var profile: String
    }

    var session: String
    var transport: String
    var privilege: String
    var screen: Screen
    var input: Input?
    /// 连接凭据。对客户端不透明，只原样作为 `Sec-WebSocket-Protocol` 提出；不进 URL、不进日志。
    var subprotocols: [String]
    var expiresAt: Date
    var maxLifetimeSeconds: Int?

    var isSupported: Bool { transport == ProviderProtocol.framedWebSocket }
}

nonisolated enum ProviderInputProfile: String, Sendable {
    case pointer, touch
}

nonisolated struct ProviderUnlockResult: Codable, Equatable, Sendable {
    var outcome: String
    var reason: String?

    var unlocked: Bool { outcome == "ok" }
}

nonisolated struct ProviderErrorBody: Codable, Equatable, Sendable {
    var code: String
    var message: String?
}

nonisolated enum ProviderJSON {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an RFC 3339 time"))
            }
            return date
        }
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(.iso8601))
        }
        // 请求体的摘要进签名，键的顺序要确定，否则重发时摘要会变。
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// RFC 3339，秒的小数部分可有可无、位数不定。`JSONDecoder` 自带的 `.iso8601` 不收小数秒，
    /// 而服务端常见的时间序列化（Go 的 `time.Time`）会带上纳秒。
    static func date(from text: String) -> Date? {
        var whole = text
        var fraction = 0.0
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix(while: \.isASCIIDigit)
            guard !digits.isEmpty, let value = Double("0." + digits) else { return nil }
            fraction = value
            whole = String(text[..<dot]) + text[text.index(dot, offsetBy: digits.count + 1)...]
        }
        guard let date = try? Date(whole, strategy: .iso8601) else { return nil }
        return date.addingTimeInterval(fraction)
    }
}

private extension Character {
    nonisolated var isASCIIDigit: Bool { isASCII && isNumber }
}
