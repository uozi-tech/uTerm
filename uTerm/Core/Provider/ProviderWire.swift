import Foundation

/// uTerm Provider 协议版本 1 的线上类型。协议见 `docs/provider-protocol-v1.md`，这里的字段名与它一字不差。
///
/// 协议只加不改：不认识的字段忽略、不认识的取值按「不支持」处理。所以取值开放的字段（`kind`、`features`、
/// `privilege`、`availability.state`、`transport`、`profile`）都存成 `String`，认识的那几个另给计算属性，
/// 不用 `enum` 解码——用了的话 Provider 多出一个取值，整份目录就解不开。
nonisolated enum ProviderProtocol {
    static let version = 1
    static let utermNative = "uterm-native-v1"
    static let framedWebSocket = "framed-ws-v1"
    /// 这个客户端会的传输，按偏好排序。
    static let transports = [utermNative, framedWebSocket]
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
    /// 一台没有画面的机器，只有终端、文件、命令（协议第 14 节）。
    case host
}

nonisolated enum ProviderFeature: String, Sendable {
    case screen, pointer, touch, keyboard, hardware, text, clipboard, unlock, rotate, terminal, files, exec, sudo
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

/// `uterm-native-v1` 会话应答里的原生连接凭据：让客户端直接复用 `RemoteMacClient` 接入目标 Mac 上的 `uTermRemoteHost`。
nonisolated struct ProviderNativeGrant: Codable, Equatable, Sendable {
    var macId: String
    var publicKey: String
    var token: String
    var ticket: String
    var secret: String
    var tcp: [ProviderHostPort]?
    var stun: [ProviderHostPort]?
    var relayUrl: String?
}

nonisolated struct ProviderSessionGrant: Codable, Equatable, Sendable {
    /// 允许开的一种通道。`url` 是 Provider 网关的地址；给了 `links` 时可以没有，这个通道就只能经链路开（协议 13.1）。
    struct Channel: Codable, Equatable, Sendable {
        var url: String?
    }

    struct Input: Codable, Equatable, Sendable {
        var url: String?
        var profile: String
    }

    var session: String
    var transport: String
    var privilege: String
    /// 没有要画面时没有（协议 5.1）。
    var screen: Channel?
    var input: Input?
    var terminal: Channel?
    var files: Channel?
    var exec: Channel?
    /// 连接凭据。对客户端不透明，只原样作为 `Sec-WebSocket-Protocol` 提出；不进 URL、不进日志。
    /// 一条 `url` 都没有时 Provider 可以不给（这里是空数组）。
    var subprotocols: [String]
    var expiresAt: Date
    var maxLifetimeSeconds: Int?
    /// 经链路访问目标要的东西（协议 13.1）。只放内存。
    var links: ProviderLinks?
    /// `uterm-native-v1` 原生 uTerm 连接参数。只放内存。
    var native: ProviderNativeGrant?

    var isSupported: Bool { ProviderProtocol.transports.contains(transport) }

    /// 应答里有没有这种通道：有才允许开。
    func offers(_ kind: ProviderChannelKind) -> Bool {
        switch kind {
        case .screen: screen != nil
        case .input: input != nil
        case .terminal: terminal != nil
        case .files: files != nil
        case .exec: exec != nil
        }
    }

    /// 这种通道在 Provider 网关上的地址；只能经链路开时为 nil。
    func url(for kind: ProviderChannelKind) -> URL? {
        rawURL(for: kind).flatMap(URL.init(string:))
    }

    private func rawURL(for kind: ProviderChannelKind) -> String? {
        switch kind {
        case .screen: screen?.url
        case .input: input?.url
        case .terminal: terminal?.url
        case .files: files?.url
        case .exec: exec?.url
        }
    }

    /// 按协议 5.1、13.1 核对：地址必须是 `wss`，有地址就要有凭据，每个给出的通道都要有一条能走的路。
    /// 坏的 `links` 在解码时已经丢掉（`links` 为 nil），没了它又没有地址的通道就走不通，整份不收。
    var isWellFormed: Bool {
        if transport == ProviderProtocol.utermNative {
            guard let native,
                  UUID(uuidString: native.macId) != nil,
                  Data(base64Encoded: native.publicKey)?.count == 32,
                  Data(base64Encoded: native.token)?.count == 16,
                  Data(base64Encoded: native.secret)?.count == 32,
                  !native.ticket.isEmpty else { return false }
            let hasTCP = !(native.tcp ?? []).isEmpty
            let hasSTUN = !(native.stun ?? []).isEmpty
            let hasRelay = native.relayUrl != nil
            guard hasTCP || hasSTUN || hasRelay else { return false }
            if let rawRelay = native.relayUrl {
                guard let url = URL(string: rawRelay), Self.isSecure(url), !subprotocols.isEmpty else { return false }
            }
            return true
        }
        let offered = ProviderChannelKind.allCases.filter(offers)
        guard !offered.isEmpty else { return false }
        var hasURL = false
        for kind in offered {
            if let raw = rawURL(for: kind) {
                guard let url = URL(string: raw), Self.isSecure(url) else { return false }
                hasURL = true
            } else if links == nil {
                return false
            }
        }
        return !hasURL || !subprotocols.isEmpty
    }

    /// 凭据只在子协议里，所以地址必须是加密的那种；测试宿主里放行 `ws`，好连本机的假 Provider。
    static func isSecure(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), url.host?.isEmpty == false else { return false }
        return scheme == "wss" || (ProviderLocalState.isIsolated && scheme == "ws")
    }
}

nonisolated extension ProviderSessionGrant {
    private enum CodingKeys: String, CodingKey {
        case session, transport, privilege, screen, input, terminal, files, exec, subprotocols, expiresAt,
             maxLifetimeSeconds, links, native
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        session = try container.decode(String.self, forKey: .session)
        transport = try container.decode(String.self, forKey: .transport)
        privilege = try container.decode(String.self, forKey: .privilege)
        screen = try container.decodeIfPresent(Channel.self, forKey: .screen)
        input = try container.decodeIfPresent(Input.self, forKey: .input)
        terminal = try container.decodeIfPresent(Channel.self, forKey: .terminal)
        files = try container.decodeIfPresent(Channel.self, forKey: .files)
        exec = try container.decodeIfPresent(Channel.self, forKey: .exec)
        subprotocols = try container.decodeIfPresent([String].self, forKey: .subprotocols) ?? []
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        maxLifetimeSeconds = try container.decodeIfPresent(Int.self, forKey: .maxLifetimeSeconds)
        // 链路是可选的走法：`links` 坏了只是不走链路，不连累整份应答（有网关地址的通道照样能开）。
        links = (try? container.decodeIfPresent(ProviderLinks.self, forKey: .links)) ?? nil
        native = try container.decodeIfPresent(ProviderNativeGrant.self, forKey: .native)
    }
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
