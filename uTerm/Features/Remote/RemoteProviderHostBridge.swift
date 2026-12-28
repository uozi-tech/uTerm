#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// 本机回环（127.0.0.1:0）上的 Provider 桥接服务：供同一登录用户的本机受控网关
/// 探测本机状态、预登记临时会话凭据、交换 ICE 打洞应答，以及经 `Upgrade: uterm-remote-v1` 接入中继字节流。
///
/// 为什么不用 Unix Domain Socket：App Sandbox 容器内路径超过 macOS `sockaddr_un.sun_path` 103 字节上限（`ENAMETOOLONG`）。
/// 监听地址严格限定在 `INADDR_LOOPBACK`，所有接口要求 `0600` 文件 `ProviderBridge/bridge.json` 中的 256-bit Bearer 令牌。
nonisolated final class RemoteProviderHostBridge: @unchecked Sendable {
    private weak var server: RemoteHostServer?
    private let bridgeDir: URL
    private let queue = DispatchQueue(label: "com.uozi.uTerm.remote.provider-bridge", qos: .userInitiated)
    private let tokenBytes: [UInt8]
    private let tokenHex: String

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var boundPort: UInt16 = 0
    private var bridgeFileURL: URL?
    private var isStopped = false

    private static let maxHeaderBytes = 16 * 1024
    private static let maxBodyBytes = 64 * 1024
    private static let maxICEBytes = 4096

    static func defaultBridgeDirectory() -> URL {
        let homeURL: URL
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let path = String(cString: dir)
            if !path.isEmpty {
                homeURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            } else {
                homeURL = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            }
        } else {
            homeURL = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        }
        return homeURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("uTerm", isDirectory: true)
            .appendingPathComponent("ProviderBridge", isDirectory: true)
    }

    init(server: RemoteHostServer, directory: URL? = nil) {
        self.server = server
        bridgeDir = directory ?? Self.defaultBridgeDirectory()
        var raw = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        tokenBytes = raw
        tokenHex = raw.map { String(format: "%02x", $0) }.joined()
    }

    deinit {
        stop()
    }

    var port: UInt16 { lock.withLock { boundPort } }
    var bearerToken: String { tokenHex }
    var fileURL: URL { bridgeDir.appendingPathComponent("bridge.json", isDirectory: false) }

    @discardableResult
    func start() -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            return false
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            return false
        }
        let port = UInt16(bigEndian: actual.sin_port)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        guard writeBridgeFile(port: port) else {
            Darwin.close(fd)
            return false
        }

        // Remove any legacy container-scoped bridge.json left by earlier builds so
        // non-container peers under the same user never hit TCC EPERM.
        if let containerSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let legacyFile = containerSupport
                .appendingPathComponent("ProviderBridge", isDirectory: true)
                .appendingPathComponent("bridge.json", isDirectory: false)
            if legacyFile.standardizedFileURL != fileURL.standardizedFileURL {
                try? FileManager.default.removeItem(at: legacyFile)
            }
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        lock.withLock {
            listenFD = fd
            boundPort = port
            acceptSource = source
            bridgeFileURL = fileURL
            isStopped = false
        }
        source.resume()
        AppLogger.info("ProviderBridge 已在 127.0.0.1:\(port) 启动", category: RemoteLog.category)
        return true
    }

    func stop() {
        let (source, url) = lock.withLock { () -> (DispatchSourceRead?, URL?) in
            guard !isStopped else { return (nil, nil) }
            isStopped = true
            let s = acceptSource
            acceptSource = nil
            listenFD = -1
            boundPort = 0
            let u = bridgeFileURL
            bridgeFileURL = nil
            return (s, u)
        }
        source?.cancel()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func writeBridgeFile(port: UInt16) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: bridgeDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let payload: [String: Any] = [
                "port": Int(port),
                "token": tokenHex,
                "pid": Int(getpid()),
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let target = fileURL
            let tmp = bridgeDir.appendingPathComponent("bridge.json.tmp.\(getpid())", isDirectory: false)
            _ = Darwin.unlink(tmp.path)
            let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { return false }
            let written = data.withUnsafeBytes { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return Darwin.write(fd, base, buf.count)
            }
            _ = Darwin.fchmod(fd, 0o600)
            Darwin.close(fd)
            guard written == data.count else {
                _ = Darwin.unlink(tmp.path)
                return false
            }
            guard Darwin.rename(tmp.path, target.path) == 0 else {
                _ = Darwin.unlink(tmp.path)
                return false
            }
            return true
        } catch {
            AppLogger.info("ProviderBridge 写入 bridge.json 失败：\(error.localizedDescription)", category: RemoteLog.category)
            return false
        }
    }

    private func acceptPending() {
        let fd = lock.withLock { listenFD }
        guard fd >= 0 else { return }
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(fd, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }
            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            // BSD/Darwin accept() 会继承 listenFD 的 O_NONBLOCK，清掉后再按 SO_RCVTIMEO 同步读完 HTTP 请求。
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 { _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK) }
            // 回环 HTTP 请求在独立任务里同步读完头部/正文后分派，避免阻塞 accept 循环。
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    // MARK: - HTTP 请求解析与路由

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        var leftover: Data
    }

    private func handleClient(fd: Int32) {
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let req = readHTTPRequest(fd: fd) else {
            Darwin.close(fd)
            return
        }
        guard authorized(req.headers["authorization"]) else {
            Self.writeHTTP(fd: fd, status: "401 Unauthorized", body: Data("{\"error\":\"unauthorized\"}".utf8))
            Darwin.close(fd)
            return
        }

        if req.method == "GET" && req.path == "/v1/relay" {
            handleRelayUpgrade(fd: fd, req: req)
            return
        }

        Task { [weak self] in
            defer { Darwin.close(fd) }
            guard let self else { return }
            switch (req.method, req.path) {
            case ("GET", "/v1/status"):
                await self.handleStatus(fd: fd)
            case ("POST", "/v1/sessions"):
                await self.handleSessions(fd: fd, body: req.body)
            case ("POST", "/v1/ice"):
                await self.handleICE(fd: fd, body: req.body)
            default:
                Self.writeHTTP(fd: fd, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            }
        }
    }

    private func authorized(_ header: String?) -> Bool {
        guard let header, header.hasPrefix("Bearer ") else { return false }
        let presented = Array(header.dropFirst("Bearer ".count).utf8)
        let expected = Array(tokenHex.utf8)
        guard presented.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(presented, expected) { diff |= a ^ b }
        return diff == 0
    }

    private func readHTTPRequest(fd: Int32) -> HTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data([13, 10, 13, 10])
        var headerEnd: Data.Index?

        while headerEnd == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            if buffer.count > Self.maxHeaderBytes + Self.maxBodyBytes { return nil }
            if let range = buffer.range(of: separator) {
                headerEnd = range.upperBound
                if range.lowerBound > Self.maxHeaderBytes { return nil }
            }
        }
        guard let end = headerEnd,
              let head = String(data: buffer[..<end], encoding: .utf8) else { return nil }
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard contentLength >= 0, contentLength <= Self.maxBodyBytes else { return nil }
        var rest = Data(buffer[end...])
        while rest.count < contentLength {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            rest.append(chunk, count: n)
            if rest.count > Self.maxBodyBytes + 4096 { return nil }
        }
        let body = Data(rest.prefix(contentLength))
        let leftover = Data(rest.dropFirst(contentLength))
        return HTTPRequest(method: method, path: path, headers: headers, body: body, leftover: leftover)
    }

    private static func writeHTTP(fd: Int32, status: String, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        _ = writeAll(fd: fd, data: out)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    // MARK: - Endpoints

    private func handleStatus(fd: Int32) async {
        guard let server else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"stopped\"}".utf8))
            return
        }
        let snapshot = await MainActor.run { () -> (macID: String, publicKey: String, tcpPort: Int, activeSessions: Int, env: RemoteDesktopEnvironment)? in
            guard let key = try? server.identity.localIdentity().publicKey.rawRepresentation.base64EncodedString(),
                  let port = server.port else { return nil }
            let now = Date()
            let activeSessions = server.connections.values.reduce(into: 0) { count, conn in
                guard conn.isAuthorized, !conn.isClosed, conn.isProviderSession else { return }
                // 已开桌面流，或刚完成握手正在走 startDesktop 预解锁等待（15 秒内）的连接均计为活跃会话；
                // 无桌面流的纯文件/命令空闲连接超过 15 秒后不阻止 90 秒自动回锁。
                let startingDesktop = conn.authorizedAt.map { now.timeIntervalSince($0) < 15 } ?? false
                if !conn.desktops.isEmpty || startingDesktop {
                    count += 1
                }
            }
            return (server.localID.uuidString, key, Int(port), activeSessions, server.desktopEnvironment)
        }
        guard let snapshot else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"starting\"}".utf8))
            return
        }
        async let sr = snapshot.env.screenCaptureAuthorized()
        async let ax = snapshot.env.canPostEvents()
        let (screenRecording, accessibility) = await (sr, ax)
        let payload: [String: Any] = [
            "macId": snapshot.macID,
            "publicKey": snapshot.publicKey,
            "tcpPort": snapshot.tcpPort,
            "activeSessions": snapshot.activeSessions,
            "screenRecording": screenRecording,
            "accessibility": accessibility,
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        Self.writeHTTP(fd: fd, status: "200 OK", body: body)
    }

    private struct SessionGrantRequest: Decodable {
        var sessionId: String
        var token: String
        var privilege: String
        var allowShell: Bool?
        var expiresAt: Double
    }

    private func handleSessions(fd: Int32, body: Data) async {
        guard let server else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"stopped\"}".utf8))
            return
        }
        guard let req = try? JSONDecoder().decode(SessionGrantRequest.self, from: body),
              !req.sessionId.isEmpty,
              let tokenData = Data(base64Encoded: req.token), tokenData.count == 16 else {
            Self.writeHTTP(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"invalid grant\"}".utf8))
            return
        }
        let grant = RemoteProviderSessionGrant(
            sessionID: req.sessionId,
            token: tokenData,
            canControl: req.privilege == "control",
            allowShell: req.allowShell ?? false,
            expiresAt: Date(timeIntervalSince1970: req.expiresAt)
        )
        await MainActor.run { server.upsertProviderSessionGrant(grant) }
        Self.writeHTTP(fd: fd, status: "200 OK", body: Data("{\"ok\":true}".utf8))
    }

    private struct ICERequest: Decodable {
        var sessionId: String
        var attempt: String
        var secret: String
        var offer: String
        var stun: [String]?
    }

    private func handleICE(fd: Int32, body: Data) async {
        guard let server else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"stopped\"}".utf8))
            return
        }
        guard let req = try? JSONDecoder().decode(ICERequest.self, from: body),
              !req.sessionId.isEmpty,
              (16...64).contains(req.attempt.utf8.count),
              req.offer.utf8.count <= Self.maxICEBytes,
              let secretData = Data(base64Encoded: req.secret), secretData.count == 32 else {
            Self.writeHTTP(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"invalid ice request\"}".utf8))
            return
        }
        let active = await MainActor.run { server.hasActiveProviderSession(req.sessionId) }
        guard active else {
            Self.writeHTTP(fd: fd, status: "403 Forbidden", body: Data("{\"error\":\"unknown session\"}".utf8))
            return
        }

        let (stunHost, stunPort) = Self.parseFirstSTUN(req.stun)
        guard let direct = RemoteDirectAttempt(stunHost: stunHost, stunPort: stunPort),
              direct.answer(Self.filteredSDP(req.offer)) else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"ice init failed\"}".utf8))
            return
        }
        await direct.waitForGathering(limit: RemoteDirectAttempt.gatherLimit)
        guard let local = direct.localDescription() else {
            direct.close()
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"ice gather failed\"}".utf8))
            return
        }
        let answerSDP = Self.filteredSDP(local)
        let answerPayload = (try? JSONSerialization.data(withJSONObject: ["answer": answerSDP])) ?? Data("{}".utf8)
        Self.writeHTTP(fd: fd, status: "200 OK", body: answerPayload)

        let keys = Self.deriveResponderICEKeys(secret: secretData, attempt: req.attempt)
        Task.detached { [weak server] in
            var handedOff = false
            defer { if !handedOff { direct.close() } }
            guard await direct.waitForConnection(limit: .seconds(6)),
                  await direct.waitForCheck(keys: keys.check),
                  let transport = direct.makeTransport(keys: keys.data) else {
                return
            }
            handedOff = true
            await MainActor.run {
                server?.accept(transport: transport, origin: .providerBridge(path: .direct))
            }
        }
    }

    private func handleRelayUpgrade(fd: Int32, req: HTTPRequest) {
        guard let server else {
            Self.writeHTTP(fd: fd, status: "503 Service Unavailable", body: Data("{\"error\":\"stopped\"}".utf8))
            Darwin.close(fd)
            return
        }
        guard req.headers["upgrade"]?.lowercased() == "uterm-remote-v1" else {
            Self.writeHTTP(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"bad upgrade\"}".utf8))
            Darwin.close(fd)
            return
        }
        let reply = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: uterm-remote-v1\r\n\r\n"
        guard Self.writeAll(fd: fd, data: Data(reply.utf8)) else {
            Darwin.close(fd)
            return
        }
        var zeroTV = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &zeroTV, socklen_t(MemoryLayout<timeval>.size))

        let transport = RemotePOSIXSocketTransport(fd: fd, initialBuffer: req.leftover)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                server.accept(transport: transport, origin: .providerBridge(path: .relay))
            }
        }
    }

    // MARK: - ICE 工具（自包含，不依赖 Provider 模块，使 uTermRemoteHost 独立编译）

    private static func deriveResponderICEKeys(secret: Data, attempt: String) -> (data: RemoteDatagramKeys, check: RemoteDatagramKeys) {
        func derive(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret),
                                   salt: Data(attempt.utf8),
                                   info: Data(info.utf8),
                                   outputByteCount: 32)
        }
        return (
            data: RemoteDatagramKeys(send: derive("uterm-ice-v1 data e2c"), receive: derive("uterm-ice-v1 data c2e")),
            check: RemoteDatagramKeys(send: derive("uterm-ice-v1 check e2c"), receive: derive("uterm-ice-v1 check c2e"))
        )
    }

    private static func filteredSDP(_ description: String) -> String {
        let kept = RemoteICEDescriptionFilter.keep(description, family: nil)
        var lines = kept.split(separator: "\r\n", omittingEmptySubsequences: true).map(String.init).filter { line in
            guard line.hasPrefix("a=candidate:") else { return true }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let typ = fields.firstIndex(of: "typ"), typ >= 2 else { return false }
            return allowsCandidateIP(String(fields[typ - 2]))
        }
        func joined() -> String { lines.map { $0 + "\r\n" }.joined() }
        while joined().utf8.count > maxICEBytes,
              let last = lines.lastIndex(where: { $0.hasPrefix("a=candidate:") }) {
            lines.remove(at: last)
        }
        return joined()
    }

    private static func allowsCandidateIP(_ ip: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let addr = UInt32(bigEndian: v4.s_addr)
            let first = addr >> 24
            if first == 0 || first == 127 || (224...239).contains(first) || addr == 0xFFFF_FFFF { return false }
            return true
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) || bytes[0] == 0xFF { return false }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return false }
        return true
    }

    private static func parseFirstSTUN(_ list: [String]?) -> (String?, UInt16) {
        guard let first = list?.first, let colon = first.lastIndex(of: ":") else { return (nil, 0) }
        let host = String(first[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard let port = UInt16(first[first.index(after: colon)...]), port > 0, !host.isEmpty else { return (nil, 0) }
        return (resolveIPv4OrIPv6(host) ?? host, port)
    }

    private static func resolveIPv4OrIPv6(_ host: String) -> String? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return host }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 { return host }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let res else { return nil }
        defer { freeaddrinfo(res) }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(res.pointee.ai_addr, res.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
}

/// 把已升级完成的回环 POSIX TCP 套接字包装成 `RemoteTransport`，保留 HTTP 头之后可能多读到的首包字节。
nonisolated final class RemotePOSIXSocketTransport: RemoteTransport, @unchecked Sendable {
    private let fd: Int32
    private var initialBuffer: Data
    private var queue: DispatchQueue?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var isReadSuspended = true
    private var isWriteSuspended = true
    private var activeSources = 0
    private var isClosed = false
    private var pendingRead: (limit: Int, completion: @Sendable (Data?, Bool, Error?) -> Void)?
    private var pendingWrites: [(data: Data, offset: Int, completion: @Sendable (Error?) -> Void)] = []
    private let lock = NSLock()

    init(fd: Int32, initialBuffer: Data = Data()) {
        self.fd = fd
        self.initialBuffer = initialBuffer
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    deinit {
        cancel()
    }

    func start(queue: DispatchQueue, onEvent: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        queue.async { [self] in
            if lock.withLock({ isClosed }) {
                onEvent(.cancelled)
                return
            }
            self.queue = queue
            let closeFD = self.fd
            self.activeSources = 2
            let rs = DispatchSource.makeReadSource(fileDescriptor: closeFD, queue: queue)
            rs.setEventHandler { [weak self] in self?.drainRead() }
            rs.setCancelHandler { [weak self] in
                guard let self else { Darwin.close(closeFD); return }
                self.activeSources -= 1
                if self.activeSources == 0 { Darwin.close(closeFD) }
            }
            self.readSource = rs

            let ws = DispatchSource.makeWriteSource(fileDescriptor: closeFD, queue: queue)
            ws.setEventHandler { [weak self] in self?.drainWrite() }
            ws.setCancelHandler { [weak self] in
                guard let self else { return }
                self.activeSources -= 1
                if self.activeSources == 0 { Darwin.close(closeFD) }
            }
            self.writeSource = ws

            onEvent(.ready)
        }
    }

    func send(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        let q = lock.withLock { queue } ?? .global()
        q.async { [self] in
            guard !lock.withLock({ isClosed }) else {
                completion(RemoteProtocolError.closed)
                return
            }
            guard !data.isEmpty else {
                completion(nil)
                return
            }
            pendingWrites.append((data, 0, completion))
            drainWrite()
        }
    }

    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Error?) -> Void) {
        let q = lock.withLock { queue } ?? .global()
        q.async { [self] in
            guard !lock.withLock({ isClosed }) else {
                completion(nil, true, RemoteProtocolError.closed)
                return
            }
            if !initialBuffer.isEmpty {
                let chunk = Data(initialBuffer.prefix(maximumLength))
                initialBuffer.removeFirst(chunk.count)
                completion(chunk, false, nil)
                return
            }
            pendingRead = (maximumLength, completion)
            drainRead()
        }
    }

    func cancel() {
        let already = lock.withLock { () -> Bool in
            if isClosed { return true }
            isClosed = true
            return false
        }
        if already { return }
        if let q = queue {
            q.async { [self] in tearDownOnQueue() }
        } else {
            Darwin.close(fd)
        }
    }

    private func tearDownOnQueue() {
        let hadSources = readSource != nil || writeSource != nil
        if let rs = readSource {
            if isReadSuspended { rs.resume(); isReadSuspended = false }
            rs.cancel()
            readSource = nil
        }
        if let ws = writeSource {
            if isWriteSuspended { ws.resume(); isWriteSuspended = false }
            ws.cancel()
            writeSource = nil
        }
        if !hadSources {
            Darwin.close(fd)
        }
        if let read = pendingRead {
            pendingRead = nil
            read.completion(nil, true, RemoteProtocolError.closed)
        }
        let writes = pendingWrites
        pendingWrites.removeAll()
        for w in writes { w.completion(RemoteProtocolError.closed) }
    }

    private func drainRead() {
        guard !lock.withLock({ isClosed }), let req = pendingRead else {
            pauseRead()
            return
        }
        var buf = [UInt8](repeating: 0, count: max(1, min(req.limit, 65536)))
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        if n > 0 {
            pendingRead = nil
            pauseRead()
            req.completion(Data(buf.prefix(n)), false, nil)
        } else if n == 0 {
            pendingRead = nil
            pauseRead()
            req.completion(nil, true, nil)
        } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
            resumeRead()
        } else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            pendingRead = nil
            pauseRead()
            req.completion(nil, false, err)
        }
    }

    private func drainWrite() {
        guard !lock.withLock({ isClosed }) else {
            pauseWrite()
            return
        }
        while !pendingWrites.isEmpty {
            let item = pendingWrites[0]
            let remaining = item.data.count - item.offset
            let n = item.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.send(fd, base.advanced(by: item.offset), remaining, 0)
            }
            if n > 0 {
                if item.offset + n >= item.data.count {
                    pendingWrites.removeFirst()
                    item.completion(nil)
                } else {
                    pendingWrites[0].offset += n
                }
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                resumeWrite()
                return
            } else {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE)
                let all = pendingWrites
                pendingWrites.removeAll()
                pauseWrite()
                for w in all { w.completion(err) }
                return
            }
        }
        pauseWrite()
    }

    private func resumeRead() {
        if isReadSuspended, let rs = readSource {
            isReadSuspended = false
            rs.resume()
        }
    }

    private func pauseRead() {
        if !isReadSuspended, let rs = readSource {
            isReadSuspended = true
            rs.suspend()
        }
    }

    private func resumeWrite() {
        if isWriteSuspended, let ws = writeSource {
            isWriteSuspended = false
            ws.resume()
        }
    }

    private func pauseWrite() {
        if !isWriteSuspended, let ws = writeSource {
            isWriteSuspended = true
            ws.suspend()
        }
    }
}
#endif
