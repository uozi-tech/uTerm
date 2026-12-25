import Foundation

/// 会话应答里的 `links`（协议 13.1）：经哪些路能直接连到端点，以及建链路要的凭据。
///
/// `secret` 与 `relay-uterm` 的 `key` 是凭据：只放内存，不落盘、不进日志，所以这个类型不实现
/// `CustomStringConvertible` 之类会把它们打出来的东西，调试输出里也别整个打印它。
nonisolated struct ProviderLinks: Codable, Equatable, Sendable {
    /// 告诉端点这是哪个会话。可见 ASCII，1–255 字节，不是秘密。
    var ticket: String
    /// 这个会话的共享密钥，恰好 32 字节。
    var secret: Data
    /// 至多 `maxEndpoints` 个，不认识的、坏的已经跳过。至少有一个，否则整份 `links` 当作没有。
    var endpoints: [ProviderLinkEndpoint]

    static let maxEndpoints = 16
    static let secretBytes = 32
    /// 请求里列出的、这个客户端会的走法（协议 13.1）。
    static let kinds = ["tcp", "ice", "relay-ws", "relay-uterm"]

    init(ticket: String, secret: Data, endpoints: [ProviderLinkEndpoint]) {
        self.ticket = ticket
        self.secret = secret
        self.endpoints = endpoints
    }

    private enum CodingKeys: String, CodingKey {
        case ticket, secret, endpoints
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ticket = try container.decode(String.self, forKey: .ticket)
        guard Self.isValidTicket(ticket),
              let secret = Data(base64Encoded: try container.decode(String.self, forKey: .secret)),
              secret.count == Self.secretBytes else {
            throw DecodingError.dataCorruptedError(forKey: .secret, in: container, debugDescription: "bad ticket or secret")
        }
        self.secret = secret
        // 一个一个解：一个端点坏了、或是这个版本不认识的走法，跳过它，别让整份 `links` 解不开。
        var list = try container.nestedUnkeyedContainer(forKey: .endpoints)
        var endpoints: [ProviderLinkEndpoint] = []
        while !list.isAtEnd {
            if let raw = try? list.decode(ProviderLinkEndpoint.Raw.self) {
                if let endpoint = ProviderLinkEndpoint(raw), endpoints.count < Self.maxEndpoints {
                    endpoints.append(endpoint)
                }
            } else {
                // 解不开的那一项也要越过去，否则游标停在原地。
                _ = try list.decode(ProviderSkip.self)
            }
        }
        guard !endpoints.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .endpoints, in: container, debugDescription: "no usable endpoint")
        }
        self.endpoints = endpoints
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ticket, forKey: .ticket)
        try container.encode(secret.base64EncodedString(), forKey: .secret)
        try container.encode(endpoints.map(\.raw), forKey: .endpoints)
    }

    /// 1–255 字节的可见 ASCII（0x21–0x7E）。它的长度要放进 13.2 开头的一个字节里。
    static func isValidTicket(_ ticket: String) -> Bool {
        let bytes = Array(ticket.utf8)
        return (1...255).contains(bytes.count) && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }
}

/// 什么都收、什么都不留：跳过一项解不开的数组元素。
private nonisolated struct ProviderSkip: Decodable {
    init(from decoder: any Decoder) throws {}
}

/// 一条到端点的路（协议 13.1 的那张表）。
nonisolated enum ProviderLinkEndpoint: Equatable, Sendable {
    case tcp(host: String, port: UInt16, lan: Bool)
    /// `stun` 可以为空：那样只有本机地址，跨 NAT 的洞打不了，同一局域网里照样通。
    case ice(stun: [ProviderHostPort])
    case relayWebSocket(url: URL, subprotocols: [String])
    /// 经一台 uterm-relay：成员证书、主机 ID 都在 `relay` 里（`scope` 就是端点注册的主机 ID，按 Provider 给的原样）。
    case relayUTerm(relay: RemoteRelayConfig, hostID: String)

    /// 13.6 的好坏：数小的好。
    var rank: Int {
        switch self {
        case .tcp(_, _, let lan): lan ? 0 : 1
        case .ice: 1
        case .relayWebSocket, .relayUTerm: 2
        }
    }

    var route: ProviderRoute {
        switch self {
        case .tcp(_, _, let lan): lan ? .lan : .direct
        case .ice: .direct
        case .relayWebSocket, .relayUTerm: .relay
        }
    }

    /// 线上的样子：各种走法的字段并在一起，全是可选的，解出来再按 `kind` 核对。
    struct Raw: Codable, Sendable {
        var kind: String?
        var scope: String?
        var host: String?
        var port: Int?
        var stun: [StunServer]?
        var url: String?
        var subprotocols: [String]?
        var relayID: String?
        var hostID: String?
        var key: String?
        var cert: String?
        var exp: Int64?

        /// `stun` 里单个坏了不连累别的。
        struct StunServer: Codable, Sendable {
            var host: String?
            var port: Int?
        }
    }

    init?(_ raw: Raw) {
        switch raw.kind {
        case "tcp":
            guard let host = raw.host, let port = ProviderHostPort(host: host, port: raw.port) else { return nil }
            self = .tcp(host: port.host, port: port.port, lan: raw.scope == "lan")
        case "ice":
            let servers = (raw.stun ?? []).compactMap { ProviderHostPort(host: $0.host ?? "", port: $0.port) }
            self = .ice(stun: Array(servers.prefix(4)))
        case "relay-ws":
            guard let text = raw.url, let url = URL(string: text), ProviderSessionGrant.isSecure(url),
                  let subprotocols = raw.subprotocols, !subprotocols.isEmpty,
                  subprotocols.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 }) else { return nil }
            self = .relayWebSocket(url: url, subprotocols: subprotocols)
        case "relay-uterm":
            guard let host = raw.host, let address = ProviderHostPort(host: host, port: raw.port),
                  let relayID = raw.relayID, !relayID.isEmpty, relayID.utf8.count <= 256,
                  let hostID = raw.hostID, UUID(uuidString: hostID) != nil,
                  let key = raw.key, let cert = raw.cert, let exp = raw.exp else { return nil }
            // 证书的 `scope` 写的就是主机 ID：用中继自己的那一套核对（成员私钥解得开、证书是 base64……）。
            let relay = RemoteRelayConfig(name: address.host, host: address.host, port: Int(address.port),
                                          relayID: relayID, key: key, scope: hostID, cert: cert, expires: exp)
            guard relay.isValid else { return nil }
            self = .relayUTerm(relay: relay, hostID: hostID)
        default:
            return nil
        }
    }

    fileprivate var raw: Raw {
        switch self {
        case .tcp(let host, let port, let lan):
            Raw(kind: "tcp", scope: lan ? "lan" : "wan", host: host, port: Int(port))
        case .ice(let stun):
            Raw(kind: "ice", stun: stun.map { Raw.StunServer(host: $0.host, port: Int($0.port)) })
        case .relayWebSocket(let url, let subprotocols):
            Raw(kind: "relay-ws", url: url.absoluteString, subprotocols: subprotocols)
        case .relayUTerm(let relay, let hostID):
            Raw(kind: "relay-uterm", host: relay.host, port: relay.port, relayID: relay.relayID,
                hostID: hostID, key: relay.key, cert: relay.cert, exp: relay.expires)
        }
    }
}

/// 一个主机名或 IP 加端口。主机名至多 253 字节（DNS 的上限），端口 1–65535。
nonisolated struct ProviderHostPort: Codable, Equatable, Sendable {
    var host: String
    var port: UInt16

    init?(host: String, port: Int?) {
        // IPv6 字面量可能带着方括号，连的时候不要。
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard !bare.isEmpty, bare.utf8.count <= 253, !bare.contains(where: { $0.isWhitespace || $0 == "/" }),
              let port, (1...65535).contains(port) else { return nil }
        self.host = bare
        self.port = UInt16(port)
    }

    private enum CodingKeys: String, CodingKey { case host, port }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decode(Int.self, forKey: .port)
        guard let valid = Self(host: host, port: port) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid host/port"))
        }
        self = valid
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(host, forKey: .host)
        try container.encode(Int(port), forKey: .port)
    }
}
