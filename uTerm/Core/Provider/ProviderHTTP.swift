import Foundation

/// Provider 的地址（协议第 1 节的 `<base>`）：`https://`，可以带路径前缀，结尾不带 `/`，没有查询串。
nonisolated struct ProviderEndpoint: Equatable, Sendable {
    let base: URL

    /// - Parameter allowsLoopbackHTTP: 只给测试用：对着本机回环上的假 Provider 时放行 `http://`。
    init?(_ text: String, allowsLoopbackHTTP: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed), let host = parts.host, !host.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else { return nil }
        let scheme = parts.scheme?.lowercased()
        let loopback = allowsLoopbackHTTP && scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)
        guard scheme == "https" || loopback else { return nil }
        parts.scheme = scheme
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let url = parts.url else { return nil }
        base = url
    }

    var host: String { base.host ?? "" }
    var text: String { base.absoluteString }

    /// `<base>` 后接几段路径。每段按 RFC 3986 的非保留字符之外一律转义：目标与会话的编号对客户端不透明，
    /// 里面有什么都不能让它改变路径的结构。
    func url(_ segments: String...) -> URL {
        url(segments)
    }

    func url(_ segments: [String]) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        let escaped = segments.map { $0.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? "" }
        parts.percentEncodedPath += "/" + escaped.joined(separator: "/")
        return parts.url ?? base
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// `uterm://provider?v=1&u=<base>`（协议第 2 节）。只把地址取出来；要不要添加由用户看过主机名之后决定。
    static func fromLink(_ url: URL) -> ProviderEndpoint? {
        guard url.scheme?.lowercased() == "uterm", url.host?.lowercased() == "provider",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "v" })?.value == String(ProviderProtocol.version),
              let base = items.first(where: { $0.name == "u" })?.value else { return nil }
        return ProviderEndpoint(base)
    }
}

nonisolated enum ProviderError: Error, Equatable, Sendable {
    /// 请求没有到达 Provider，或者应答没回来。
    case unreachable(String)
    /// Provider 答了一个错误（协议第 8 节）。
    case rejected(status: Int, code: String, message: String, retryAfter: TimeInterval?)
    /// 应答不是协议里写的样子。
    case malformed
    /// Provider 要的协议版本或传输这个版本的 uTerm 不会。
    case needsNewerApp
    /// 这台设备的授权没了（被撤销、过期，或本机的密钥读不出来），要用户重新授权。
    case needsAuthorization
    case canceled

    var code: String? {
        if case .rejected(_, let code, _, _) = self { return code }
        return nil
    }

    var status: Int? {
        if case .rejected(let status, _, _, _) = self { return status }
        return nil
    }

    /// 隔一阵再试有没有意义：网络问题、5xx、限速是；4xx 的其余不是。
    var isTransient: Bool {
        switch self {
        case .unreachable: return true
        case .rejected(let status, let code, _, _):
            return status >= 500 || code == "RATE_LIMITED" || code == "IDEMPOTENCY_IN_PROGRESS"
        case .malformed, .needsNewerApp, .needsAuthorization, .canceled: return false
        }
    }
}

nonisolated struct ProviderHTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

nonisolated protocol ProviderHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse
}

nonisolated struct ProviderURLSessionTransport: ProviderHTTPTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ProviderError.malformed }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            return ProviderHTTPResponse(status: http.statusCode, headers: headers, body: data)
        } catch let error as ProviderError {
            throw error
        } catch is CancellationError {
            throw ProviderError.canceled
        } catch let error as URLError where error.code == .cancelled {
            throw ProviderError.canceled
        } catch {
            throw ProviderError.unreachable(error.localizedDescription)
        }
    }
}

/// 一次请求用哪份身份签名。
nonisolated struct ProviderRequestIdentity: Sendable {
    var deviceID: String
    var key: any ProviderDeviceKey
    /// 还没有令牌时两个都是 nil。
    var tokenID: String?
    var bearer: String?
}

/// 拼出带签名头的请求，发出去，把错误体归成 `ProviderError`。
nonisolated struct ProviderRequester: Sendable {
    let endpoint: ProviderEndpoint
    let transport: any ProviderHTTPTransport
    var clientVersion: String = ""
    var acceptLanguage: String = Locale.preferredLanguages.prefix(3).joined(separator: ", ")
    var now: @Sendable () -> Date = { Date() }
    var nonce: @Sendable () -> String = ProviderRandom.nonce

    func request(method: String, path: [String], body: Data? = nil, identity: ProviderRequestIdentity?,
                 idempotencyKey: String? = nil, ifNoneMatch: String? = nil) throws -> URLRequest {
        let url = endpoint.url(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !acceptLanguage.isEmpty { request.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let ifNoneMatch { request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        guard let identity else { return request }

        let signed = ProviderSignedRequest(
            method: method,
            path: URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path,
            body: body ?? Data(),
            deviceID: identity.deviceID,
            tokenID: identity.tokenID ?? "",
            timestamp: String(Int(now().timeIntervalSince1970)),
            nonce: nonce(),
            idempotencyKey: idempotencyKey)
        request.setValue(identity.deviceID, forHTTPHeaderField: "UTerm-Device-Id")
        if let tokenID = identity.tokenID { request.setValue(tokenID, forHTTPHeaderField: "UTerm-Token-Id") }
        request.setValue(signed.timestamp, forHTTPHeaderField: "UTerm-Timestamp")
        request.setValue(signed.nonce, forHTTPHeaderField: "UTerm-Nonce")
        do {
            request.setValue(try signed.signature(with: identity.key), forHTTPHeaderField: "UTerm-Signature")
        } catch {
            // 密钥用不了（隔区里的那把没了、钥匙串被清过）：这台设备签不出请求，只能重新授权。
            throw ProviderError.needsAuthorization
        }
        if !clientVersion.isEmpty { request.setValue(clientVersion, forHTTPHeaderField: "UTerm-Client-Version") }
        if let bearer = identity.bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        return request
    }

    /// 2xx 与 304 原样返回，其余抛 `ProviderError.rejected`。
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let response = try await transport.send(request)
        if (200..<300).contains(response.status) || response.status == 304 { return response }
        let body = try? ProviderJSON.decoder().decode(ProviderErrorBody.self, from: response.body)
        let retryAfter = response.header("Retry-After").flatMap(TimeInterval.init)
        throw ProviderError.rejected(status: response.status, code: body?.code ?? "", message: body?.message ?? "",
                                     retryAfter: retryAfter)
    }

    func decode<T: Decodable>(_ type: T.Type, from response: ProviderHTTPResponse) throws -> T {
        do {
            return try ProviderJSON.decoder().decode(type, from: response.body)
        } catch {
            throw ProviderError.malformed
        }
    }

    func meta() async throws -> ProviderMeta {
        try decode(ProviderMeta.self, from: try await send(try request(method: "GET", path: ["v1", "meta"], identity: nil)))
    }
}
