import CryptoKit
import Darwin
import Foundation
@preconcurrency import Network

/// 经 Provider 交换打洞地址（协议 13.5）：`attempt`、`offer` → `answer`。
nonisolated struct ProviderICEExchange: Sendable {
    let exchange: @Sendable (_ attempt: String, _ offer: String) async throws -> String

    func callAsFunction(attempt: String, offer: String) async throws -> String {
        try await exchange(attempt, offer)
    }
}

/// 把 `links` 里的一个端点接成一条字节流（还没握手）。路由器只认这个协议，测试换成假的。
nonisolated protocol ProviderLinkDialer: Sendable {
    /// - Parameter secret: 打洞的数据报密钥由它派生（13.5）。
    func dial(_ endpoint: ProviderLinkEndpoint, secret: Data, exchangeICE: ProviderICEExchange) async throws -> any RemoteTransport
}

/// 真的四种走法：`tcp`、`ice`、`relay-ws`、`relay-uterm`（协议 13.1）。
nonisolated struct ProviderNetworkLinkDialer: ProviderLinkDialer {
    let connector: any ProviderSocketConnector

    func dial(_ endpoint: ProviderLinkEndpoint, secret: Data, exchangeICE: ProviderICEExchange) async throws -> any RemoteTransport {
        switch endpoint {
        case .tcp(let host, let port, let isLAN):
            var addresses = try await ProviderAddressGuard.resolveAll(host)
            if isLAN {
                addresses = addresses.filter { ProviderLocalSubnet.isOnPhysicalLAN(ip: $0) }
                if addresses.isEmpty { throw ProviderLinkError.timeout }
            }
            return try await Self.connectTCP(addresses: addresses, port: port,
                                             prohibitTunnels: isLAN && !ProviderLocalState.isIsolated)
        case .relayWebSocket(let url, let subprotocols):
            // WebSocket 由 `URLSession` 自己解析，只能挡住字面量的地址。
            guard let host = url.host, ProviderAddressGuard.allowsName(host) else { throw ProviderLinkError.forbiddenAddress }
            return ProviderSocketTransport(socket: try await connector.connect(to: url, subprotocols: subprotocols))
        case .relayUTerm(let relay, let hostID):
            _ = try await ProviderAddressGuard.resolveAll(relay.host)
            // 中继的会话号只用来让主机认出这次拨号；这条路上谁在拨由 13.2 的开头说，这里随机给一个。
            let session = Data(SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) }).base64URLEncoded
            return try await RemoteRelayClient(config: relay).dial(hostID: hostID, session: session)
        case .ice(let stun):
            return try await ProviderICE.dial(stun: stun, secret: secret, exchange: exchangeICE)
        }
    }
}

extension ProviderNetworkLinkDialer {
    /// 一个地址连多久。
    static let addressTimeout: Duration = .seconds(3)

    /// 按解析出的先后一个个连，第一个连上的就用（AAAA 不通时还有 A）。连的是解析出来的地址本身，
    /// 不让 `NWConnection` 再解析一次（再解析就可能解到别处去）。
    static func connectTCP(addresses: [String], port: UInt16, prohibitTunnels: Bool = false) async throws -> any RemoteTransport {
        guard let nwPort = NWEndpoint.Port(rawValue: port), !addresses.isEmpty else { throw ProviderLinkError.forbiddenAddress }
        var lastError: Error = ProviderLinkError.timeout
        for address in addresses.prefix(ProviderAddressGuard.maxAddresses) {
            try Task.checkCancellation()
            let connection = NWConnection(host: NWEndpoint.Host(address), port: nwPort,
                                          using: RemoteLink.parameters(prohibitTunnels: prohibitTunnels))
            do {
                try await RemoteDeadline.run(addressTimeout, timeoutError: ProviderLinkError.timeout) {
                    try await ready(connection)
                }
                return RemoteStartedNWTransport(connection: connection)
            } catch {
                connection.cancel()
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private static func ready(_ connection: NWConnection) async throws {
        let queue = DispatchQueue(label: "com.uozi.uTerm.provider.tcp", qos: .userInitiated)
        let once = ProviderOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { continuation.resume() }
                // 还没连上就走不通（拒绝、不可达）：换下一个地址，不等它自己重试。
                case .waiting(let error), .failed(let error): if once.claim() { continuation.resume(throwing: error) }
                case .cancelled: if once.claim() { continuation.resume(throwing: ProviderLinkError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }
}

/// 只放行一次。
private nonisolated final class ProviderOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

/// 第 9 节：不连本机回环、组播与未指定地址。测试宿主里放行回环，好连本机的假端点。
nonisolated enum ProviderAddressGuard {
    /// 一个 IP 字面量能不能连。不是 IP 字面量返回 nil。
    static func allows(ip: String) -> Bool? {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            return allows(v4: UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        if bytes[0] == 0xFF { return false }
        if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return ProviderLocalState.isIsolated }
        // IPv4 映射地址（::ffff:a.b.c.d）按里面那个 IPv4 判。
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return allows(v4: bytes[12..<16].reduce(0) { $0 << 8 | UInt32($1) })
        }
        return true
    }

    private static func allows(v4 address: UInt32) -> Bool {
        let first = address >> 24
        if first == 0 { return false }
        if first == 127 { return ProviderLocalState.isIsolated }
        if (224...239).contains(first) || address == 0xFFFF_FFFF { return false }
        return true
    }

    /// 主机名（不解析）：IP 字面量照上面判，`localhost` 一类的名字直接挡掉。
    static func allowsName(_ host: String) -> Bool {
        if let verdict = allows(ip: host) { return verdict }
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name == "localhost" || name.hasSuffix(".localhost") { return ProviderLocalState.isIsolated }
        return true
    }

    /// 一个名字至多试这么多个地址。
    static let maxAddresses = 4

    /// 解析出能连的地址（至多 `maxAddresses` 个，按解析出的先后），一个都没有就抛错。域名解析出来的也要核：
    /// Provider 可以给一个解析到 127.0.0.1 的名字。`getaddrinfo` 会阻塞，放到 GCD 上做，不占 Swift 并发的线程。
    static func resolveAll(_ host: String) async throws -> [String] {
        if let verdict = allows(ip: host) {
            guard verdict else { throw ProviderLinkError.forbiddenAddress }
            return [host]
        }
        guard allowsName(host) else { throw ProviderLinkError.forbiddenAddress }
        let addresses = await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: lookup(host))
            }
        }
        var allowed: [String] = []
        for address in addresses where allows(ip: address) == true && !allowed.contains(address) {
            allowed.append(address)
        }
        guard !allowed.isEmpty else { throw ProviderLinkError.forbiddenAddress }
        return Array(allowed.prefix(maxAddresses))
    }

    private static func lookup(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = result
        while let entry = cursor, addresses.count < 16 {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(entry.pointee.ai_addr, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0,
                           NI_NUMERICHOST) == 0 {
                addresses.append(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            cursor = entry.pointee.ai_next
        }
        return addresses
    }
}

/// 判断局域网地址是否真在本机物理网卡（Wi-Fi / 有线 / 雷电桥）的同子网内：
/// 排除 `utun*` / `ipsec*` / `ppp*` / `pdp_ip*` 与点对点隧道，避免跨网时本机透明代理对不可达私网 IP 秒回伪造 TCP SYN-ACK，
/// 拖慢建连或触发 `returnToLocalNetwork` 误判回切掐断在线连接。
nonisolated enum ProviderLocalSubnet {
    struct IPv4Subnet: Equatable, Sendable {
        var address: UInt32
        var netmask: UInt32
    }

    struct IPv6Subnet: Equatable, Sendable {
        var address: [UInt8]
        var netmask: [UInt8]
    }

    private static let excludedPrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "pdp_ip", "awdl", "llw", "anpi"]

    static func isPhysicalLANInterface(name: String, flags: UInt32) -> Bool {
        guard (flags & UInt32(IFF_UP)) != 0,
              (flags & UInt32(IFF_LOOPBACK)) == 0,
              (flags & UInt32(IFF_POINTOPOINT)) == 0 else {
            return false
        }
        let lower = name.lowercased()
        return !excludedPrefixes.contains { lower.hasPrefix($0) }
    }

    static func matches(ip: String, v4Subnets: [IPv4Subnet], v6Subnets: [IPv6Subnet]) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            return matchesV4(UInt32(bigEndian: v4.s_addr), subnets: v4Subnets)
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            let mapped = bytes[12..<16].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return matchesV4(mapped, subnets: v4Subnets)
        }
        return v6Subnets.contains { subnet in
            guard subnet.address.count == 16, subnet.netmask.count == 16,
                  subnet.netmask[0] == 0xFF, subnet.netmask[1] == 0xFF else {
                return false
            }
            for i in 0..<16 where (subnet.address[i] & subnet.netmask[i]) != (bytes[i] & subnet.netmask[i]) {
                return false
            }
            return true
        }
    }

    private static func matchesV4(_ target: UInt32, subnets: [IPv4Subnet]) -> Bool {
        subnets.contains { subnet in
            // 掩码至少 /8，避免异常 0.0.0.0/0 默认路由误判一切地址在同局域网。
            subnet.netmask >= 0xFF00_0000 && (subnet.address & subnet.netmask) == (target & subnet.netmask)
        }
    }

    static func localSubnets() -> (v4: [IPv4Subnet], v6: [IPv6Subnet]) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return ([], []) }
        defer { freeifaddrs(first) }
        var v4: [IPv4Subnet] = []
        var v6: [IPv6Subnet] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let namePtr = entry.pointee.ifa_name,
                  let addrPtr = entry.pointee.ifa_addr,
                  let maskPtr = entry.pointee.ifa_netmask else { continue }
            let name = String(cString: namePtr)
            guard isPhysicalLANInterface(name: name, flags: entry.pointee.ifa_flags) else { continue }
            let family = Int32(addrPtr.pointee.sa_family)
            if family == AF_INET, Int32(maskPtr.pointee.sa_family) == AF_INET {
                let addr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                if mask >= 0xFF00_0000 { v4.append(IPv4Subnet(address: addr, netmask: mask)) }
            } else if family == AF_INET6, Int32(maskPtr.pointee.sa_family) == AF_INET6 {
                let addr = addrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                let mask = maskPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                if mask.count == 16, mask[0] == 0xFF, mask[1] == 0xFF {
                    v6.append(IPv6Subnet(address: addr, netmask: mask))
                }
            }
        }
        return (v4, v6)
    }

    static func isOnPhysicalLAN(ip: String) -> Bool {
        if ProviderLocalState.isIsolated { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1, (UInt32(bigEndian: v4.s_addr) >> 24) == 127 {
            return true
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, ip, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }
        }
        let subnets = localSubnets()
        return matches(ip: ip, v4Subnets: subnets.v4, v6Subnets: subnets.v6)
    }

    static func isOnPhysicalLAN(host: String) -> Bool {
        if ProviderLocalState.isIsolated { return true }
        let trimmed = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if trimmed.hasSuffix(".local") { return true }
        return isOnPhysicalLAN(ip: host)
    }
}

/// 打洞（协议 13.5）：地址经 Provider 交换，数据报用 `secret` 派生的密钥，可靠字节流是 KCP。
/// 底下全用现成的 `RemoteDirectAttempt` / `RemoteP2PTransport`，线格式与它们一致。
nonisolated enum ProviderICE {
    /// `offer` / `answer` 各至多这么大。
    static let maxDescriptionBytes = 4096
    /// 等 ICE 打通多久。比远控自己的 3 秒长：端点那头网卡多（utun、bridge、IPv6）时，对端选定候选对实测要 3.5 秒左右。
    static let connectLimit: Duration = .seconds(6)

    struct Keys {
        let data: RemoteDatagramKeys
        let check: RemoteDatagramKeys
    }

    /// `HKDF-SHA256(ikm = secret, salt = attempt, info, 32)`。`initiator` 为 true 是客户端这一侧。
    static func keys(secret: Data, attempt: String, initiator: Bool = true) -> Keys {
        func derive(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(attempt.utf8),
                                   info: Data(info.utf8), outputByteCount: 32)
        }
        let dataC2E = derive("uterm-ice-v1 data c2e"), dataE2C = derive("uterm-ice-v1 data e2c")
        let checkC2E = derive("uterm-ice-v1 check c2e"), checkE2C = derive("uterm-ice-v1 check e2c")
        return initiator
            ? Keys(data: RemoteDatagramKeys(send: dataC2E, receive: dataE2C),
                   check: RemoteDatagramKeys(send: checkC2E, receive: checkE2C))
            : Keys(data: RemoteDatagramKeys(send: dataE2C, receive: dataC2E),
                   check: RemoteDatagramKeys(send: checkE2C, receive: checkC2E))
    }

    /// 16–64 个可见 ASCII：24 字节随机数的 base64url，32 个字符。
    static func newAttempt() -> String {
        Data(SymmetricKey(size: .init(bitCount: 192)).withUnsafeBytes { Array($0) }).base64URLEncoded
    }

    /// 交出去或收进来的一段描述：去掉链路本地、ULA（同 `RemoteICEDescriptionFilter.keep`）与第 9 节不许连的地址；
    /// 私有 IPv4 留着，同一局域网里两端靠它通。超过 4096 字节就从后往前丢候选行。
    static func filtered(_ description: String) -> String {
        let kept = RemoteICEDescriptionFilter.keep(description, family: nil)
        var lines = kept.split(separator: "\r\n", omittingEmptySubsequences: true).map(String.init).filter { line in
            guard line.hasPrefix("a=candidate:") else { return true }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let typ = fields.firstIndex(of: "typ"), typ >= 2 else { return false }
            return ProviderAddressGuard.allows(ip: String(fields[typ - 2])) ?? false
        }
        func joined() -> String { lines.map { $0 + "\r\n" }.joined() }
        while joined().utf8.count > maxDescriptionBytes,
              let last = lines.lastIndex(where: { $0.hasPrefix("a=candidate:") }) {
            lines.remove(at: last)
        }
        return joined()
    }

    static func dial(stun: [ProviderHostPort], secret: Data, exchange: ProviderICEExchange) async throws -> any RemoteTransport {
        try await dialP2P(stun: stun, secret: secret, exchange: exchange)
    }

    static func dialP2P(stun: [ProviderHostPort], secret: Data, exchange: ProviderICEExchange) async throws -> RemoteP2PTransport {
        var stunHost: String?
        var stunPort: UInt16 = 0
        if let server = stun.first {
            stunHost = try await ProviderAddressGuard.resolveAll(server.host)[0]
            stunPort = server.port
        }
        guard let direct = RemoteDirectAttempt(stunHost: stunHost, stunPort: stunPort), direct.gather() else {
            throw ProviderLinkError.timeout
        }
        var handedOff = false
        defer { if !handedOff { direct.close() } }
        // 不做 trickle：收集完（拿到 `srflx` 后快速收敛，或至多 1.2 秒）再一次交出去。
        await direct.waitForGathering(limit: RemoteDirectAttempt.gatherLimit)
        guard let local = direct.localDescription() else { throw ProviderLinkError.timeout }
        let attempt = newAttempt()
        let answer = try await exchange(attempt: attempt, offer: filtered(local))
        try Task.checkCancellation()
        guard answer.utf8.count <= maxDescriptionBytes, direct.setRemote(filtered(answer)),
              await direct.waitForConnection(limit: connectLimit) else {
            throw ProviderLinkError.timeout
        }
        let keys = keys(secret: secret, attempt: attempt)
        // 确认路径：每 30 ms 一个 1200 字节的 `kind` 6，1.5 秒内收到回应才算通（13.5）。
        guard await direct.verify(keys: keys.check), let transport = direct.makeTransport(keys: keys.data) else {
            throw ProviderLinkError.timeout
        }
        handedOff = true
        return transport
    }
}

/// 把一条 WebSocket 当成字节流（`relay-ws`）：二进制消息连起来是流，一条至多 64 KiB，边界没有意义；文本消息不理。
nonisolated final class ProviderSocketTransport: RemoteTransport, @unchecked Sendable {
    static let maxMessageBytes = 64 * 1024

    private let socket: any ProviderSocket
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var onEvent: (@Sendable (RemoteTransportEvent) -> Void)?
    /// 发送排成一条链：每一段等前一段发完，字节才不会乱序。
    private var sending: Task<Void, Never>?
    private var leftover = Data()
    private var isCancelled = false

    init(socket: any ProviderSocket) {
        self.socket = socket
    }

    func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        lock.withLock {
            self.queue = queue
            self.onEvent = onEvent
        }
        queue.async { onEvent(.ready) }
    }

    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        let socket = self.socket
        lock.withLock {
            let previous = sending
            let queue = self.queue ?? .global()
            sending = Task {
                await previous?.value
                var failure: Error?
                var offset = data.startIndex
                while offset < data.endIndex, failure == nil {
                    let end = min(data.endIndex, offset + Self.maxMessageBytes)
                    do { try await socket.send(Data(data[offset..<end])) } catch { failure = error }
                    offset = end
                }
                let error = failure
                queue.async { completion(error) }
            }
        }
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        let socket = self.socket
        Task {
            let queue = lock.withLock { self.queue } ?? .global()
            if let chunk = takeLeftover(maximumLength) { return queue.async { completion(chunk, false, nil) } }
            do {
                while true {
                    guard case .binary(let data) = try await socket.receive(), !data.isEmpty else { continue }
                    let chunk = Data(data.prefix(maximumLength))
                    if data.count > chunk.count { lock.withLock { leftover = Data(data.dropFirst(chunk.count)) } }
                    return queue.async { completion(chunk, false, nil) }
                }
            } catch {
                queue.async { completion(nil, true, error) }
            }
        }
    }

    private func takeLeftover(_ limit: Int) -> Data? {
        lock.withLock {
            guard !leftover.isEmpty else { return nil }
            let chunk = Data(leftover.prefix(limit))
            leftover = Data(leftover.dropFirst(chunk.count))
            return chunk
        }
    }

    func cancel() {
        let first = lock.withLock { () -> Bool in
            defer { isCancelled = true; onEvent = nil }
            return !isCancelled
        }
        if first { socket.close() }
    }
}
