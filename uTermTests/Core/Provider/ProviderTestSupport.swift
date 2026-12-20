import CryptoKit
import Foundation
import Security
import XCTest
@testable import uTerm

/// 先进先出的信箱：一头放、一头等。测试里的假连接与事件记录都用它。
final class ProviderTestMailbox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []
    private var waiters: [CheckedContinuation<Value, Never>] = []

    func put(_ value: Value) {
        let waiter = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            if waiters.isEmpty {
                items.append(value)
                return nil
            }
            return waiters.removeFirst()
        }
        waiter?.resume(returning: value)
    }

    func take() async -> Value {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Value? in
                if items.isEmpty {
                    waiters.append(continuation)
                    return nil
                }
                return items.removeFirst()
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    var snapshot: [Value] { lock.withLock { items } }
}

/// 等一个异步结果，超时就让用例失败而不是把整套测试挂住。
/// 是自由函数而不是 `XCTestCase` 的方法：主线程上的用例调方法要把用例对象送出去，Swift 6 不让。
func within<T: Sendable>(_ seconds: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                         _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    // 不用任务组：组要等子任务结束才返回，而信箱的 `take` 不理会取消，等不到时整套测试就挂在那里。
    do {
        return try await RemoteDeadline.run(.seconds(seconds), timeoutError: ProviderTestTimeout(), operation: operation)
    } catch is ProviderTestTimeout {
        XCTFail("没有在 \(seconds) 秒内等到结果", file: file, line: line)
        throw CancellationError()
    }
}

private struct ProviderTestTimeout: Error {}

/// 按请求算应答的假 HTTP：记下每个请求，交给 `respond`。
final class ProviderFakeTransport: ProviderHTTPTransport, @unchecked Sendable {
    struct Call: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var respond: @Sendable (Call, Int) throws -> ProviderHTTPResponse

    init(_ respond: @escaping @Sendable (Call, Int) throws -> ProviderHTTPResponse) {
        self.respond = respond
    }

    /// 只算应答、不记账：包一层改掉其中几次时用。
    func answer(_ call: Call, _ index: Int) throws -> ProviderHTTPResponse { try respond(call, index) }

    var calls: [Call] { lock.withLock { recorded } }
    func calls(to suffix: String) -> [Call] { calls.filter { $0.path.hasSuffix(suffix) } }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let call = Call(method: request.httpMethod ?? "", path: request.url?.path ?? "",
                        headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody ?? Data())
        let index = lock.withLock { () -> Int in
            recorded.append(call)
            return recorded.count - 1
        }
        return try respond(call, index)
    }

    static func json(_ status: Int = 200, _ object: Any, headers: [String: String] = [:]) -> ProviderHTTPResponse {
        ProviderHTTPResponse(status: status, headers: headers,
                             body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    static func failure(_ status: Int, _ code: String) -> ProviderHTTPResponse {
        json(status, ["code": code, "message": code.lowercased()])
    }

    static func tokens(_ suffix: String, accessExpiresIn: TimeInterval = 900) -> ProviderHTTPResponse {
        json(200, [
            "tokenId": "tok-\(suffix)", "accessToken": "at-\(suffix)", "refreshToken": "rt-\(suffix)",
            "accessTokenExpiresAt": Date().addingTimeInterval(accessExpiresIn).formatted(.iso8601),
            "refreshTokenExpiresAt": Date().addingTimeInterval(86400 * 30).formatted(.iso8601),
            "accountName": "jacky",
        ])
    }
}

/// 读得出与读不出可以随时切换的存储：设备锁着时钥匙串回 `errSecInteractionNotAllowed`。写照常放行，
/// 好看出「读不出来」有没有被当成「没有」、拿空的写了回去。
final class ProviderLockableStorage: RemoteSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private let items = RemoteMemoryStorage()
    private var lockedPrefix: String?

    /// 账号名以 `prefix` 开头的读不出来（空串 = 全部）；nil = 解锁。
    func setLocked(_ prefix: String?) { lock.withLock { lockedPrefix = prefix } }

    func load(_ account: String) throws -> Data? {
        if let prefix = lock.withLock({ lockedPrefix }), account.hasPrefix(prefix) {
            throw KeychainError.unexpectedStatus(errSecInteractionNotAllowed)
        }
        return try items.load(account)
    }

    func save(_ data: Data, account: String) throws { try items.save(data, account: account) }
    func delete(_ account: String) throws { try items.delete(account) }
}

/// 签不出名的密钥：抛给定的错误。
struct ProviderFailingKey: ProviderDeviceKey {
    /// 锁着的 Mac 上隔区密钥签名时 CryptoKit 抛的（2026-12-20 量的，`AKSError` 是 kIOReturnNotPermitted）。
    static let locked = ProviderFailingKey(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed), aks: -536_870_174)
    /// 没锁、但密文坏了时抛的。
    static let damaged = ProviderFailingKey(domain: "CryptoTokenKit", code: -3, aks: -536_362_989)

    var domain: String
    var code: Int
    var aks: Int

    var publicKey: Data { Data(count: 65) }
    var stored: Data { Data() }
    func signature(for message: Data) throws -> Data {
        throw NSError(domain: domain, code: code, userInfo: ["AKSError": aks])
    }
}

enum ProviderTestFixture {
    static let client = ProviderClientInfo(deviceName: "Test Mac", platform: "macos", appVersion: "9.9.9")
    static let endpoint = ProviderEndpoint("https://provider.example.com/fleet")!

    /// 一个已经授权的账户，连同密钥与令牌存进一份内存里的存储。
    static func authorizedStore(accessExpiresIn: TimeInterval = 900, storage: any RemoteSecretStorage = RemoteMemoryStorage())
        throws -> (ProviderAccountStore, ProviderAccount) {
        let store = ProviderAccountStore(storage: storage)
        let account = ProviderAccount(id: UUID(), baseURL: endpoint.text, name: "Example Fleet",
                                      deviceID: "device-1", addedAt: Date())
        try store.save(account)
        try store.saveKey(ProviderDeviceKeys.generate(preferEnclave: false), for: account.id)
        try store.saveTokens(ProviderTokenPair(
            tokenId: "tok-0", accessToken: "at-0", accessTokenExpiresAt: Date().addingTimeInterval(accessExpiresIn),
            refreshToken: "rt-0", refreshTokenExpiresAt: Date().addingTimeInterval(86400), accountName: "jacky"), for: account.id)
        return (store, store.account(account.id)!)
    }

    static func grant(session: String = "s1", ticket: String = "ticket-1", expiresIn: TimeInterval = 300,
                      input: Bool = true, profile: String = "pointer") -> ProviderSessionGrant {
        ProviderSessionGrant(session: session, transport: ProviderProtocol.framedWebSocket, privilege: "control",
                             screen: .init(url: "wss://console.example.com/screen"),
                             input: input ? .init(url: "wss://console.example.com/input", profile: profile) : nil,
                             subprotocols: ["uterm.ticket", ticket], expiresAt: Date().addingTimeInterval(expiresIn),
                             maxLifetimeSeconds: 900)
    }

    static func frame(type: UInt8, flags: UInt8 = 0, epoch: UInt16 = 0, seq: UInt32 = 0, capture: UInt64 = 0,
                      payload: Data = Data()) -> Data {
        var writer = RemoteByteWriter(capacity: 16 + payload.count)
        writer.u8(type)
        writer.u8(flags)
        writer.u16(epoch)
        writer.u32(seq)
        writer.u64(capture)
        return writer.data + payload
    }

    static func jsonFrame(type: UInt8, epoch: UInt16 = 0, _ object: Any) -> Data {
        frame(type: type, epoch: epoch, payload: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}

/// 会话请求的假实现：记下调用，按脚本给凭据。
final class ProviderFakeBroker: ProviderSessionBroker, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var counter = 0
    var renewError: ProviderError?
    var openError: ProviderError?
    var grantLifetime: TimeInterval = 300
    var offersInput = true
    var profile = "pointer"
    /// 应答里带的 `links`（协议 13.1）。每次打开与续都给这一份，测试中途可以换。
    var links: ProviderLinks? {
        get { lock.withLock { storedLinks } }
        set { lock.withLock { storedLinks = newValue } }
    }
    /// 续出来的 `links`（换了 ticket 之类）；nil = 照旧给 `links`。
    var renewedLinks: ProviderLinks? {
        get { lock.withLock { storedRenewedLinks } }
        set { lock.withLock { storedRenewedLinks = newValue } }
    }
    /// false = 各通道没有网关地址，只能经链路开。
    var offersGateway = true
    private var storedLinks: ProviderLinks?
    private var storedRenewedLinks: ProviderLinks?

    var calls: [String] { lock.withLock { log } }

    private func next(_ call: String, session: String) -> ProviderSessionGrant {
        lock.withLock {
            log.append(call)
            counter += 1
            var grant = ProviderTestFixture.grant(session: session, ticket: "ticket-\(counter)", expiresIn: grantLifetime,
                                                  input: offersInput, profile: profile)
            grant.links = call == "renew" ? storedRenewedLinks ?? storedLinks : storedLinks
            if !offersGateway {
                grant.screen?.url = nil
                grant.input?.url = nil
            }
            return grant
        }
    }

    /// 交换地址：测试给的话交给它（经它连到假端点），不给就当 Provider 不支持打洞。
    var iceAnswer: (@Sendable (String, String) async throws -> String)?

    func openSession(targetID: String, channels: [ProviderChannelKind]) async throws -> ProviderSessionGrant {
        if let openError {
            lock.withLock { log.append("open!") }
            throw openError
        }
        return next("open", session: "s\(calls.count)")
    }

    func renewSession(_ session: String) async throws -> ProviderSessionGrant {
        if let renewError {
            lock.withLock { log.append("renew!") }
            throw renewError
        }
        return next("renew", session: session)
    }

    func endSession(_ session: String) async {
        lock.withLock { log.append("end") }
    }

    /// 交换地址时带来的 ticket。
    var iceTickets: [String] { lock.withLock { tickets } }
    private var tickets: [String] = []

    func exchangeICE(session: String, ticket: String, attempt: String, offer: String) async throws -> String {
        lock.withLock {
            log.append("ice")
            tickets.append(ticket)
        }
        guard let iceAnswer else { throw ProviderError.rejected(status: 503, code: "TARGET_UNAVAILABLE", message: "", retryAfter: nil) }
        return try await iceAnswer(attempt, offer)
    }

    func unlock(session: String) async throws -> ProviderUnlockResult {
        lock.withLock { log.append("unlock") }
        return ProviderUnlockResult(outcome: "ok", reason: nil)
    }
}

/// 一条由测试喂消息的假 WebSocket。
final class ProviderFakeSocket: ProviderSocket, @unchecked Sendable {
    private let inbox = ProviderTestMailbox<Result<ProviderSocketMessage, ProviderSocketError>>()
    let sent = ProviderTestMailbox<String>()
    let sentData = ProviderTestMailbox<Data>()
    private let lock = NSLock()
    private var closed = false

    func feed(_ message: ProviderSocketMessage) { inbox.put(.success(message)) }
    func feed(_ data: Data) { feed(.binary(data)) }
    /// 服务端以这个关闭码结束连接。
    func finish(code: Int?) { inbox.put(.failure(.closed(code: code))) }

    func send(_ text: String) async throws {
        if lock.withLock({ closed }) { throw ProviderSocketError.closed(code: nil) }
        sent.put(text)
    }

    func send(_ data: Data) async throws {
        if lock.withLock({ closed }) { throw ProviderSocketError.closed(code: nil) }
        sentData.put(data)
    }

    func receive() async throws -> ProviderSocketMessage {
        try await inbox.take().get()
    }

    func ping() async throws {}

    func close() {
        let already = lock.withLock { () -> Bool in
            defer { closed = true }
            return closed
        }
        if !already { inbox.put(.failure(.closed(code: nil))) }
    }

    /// 等到客户端发来一条 `t` 为这个值的消息，返回它的字段。
    func expect(_ type: String) async -> ProviderTestMessage {
        while true {
            let message = ProviderTestMessage(await sent.take())
            if message["t"] as? String == type { return message }
        }
    }
}

/// 客户端发出的一条 JSON 消息。字段是 `Any`，所以包一层才能跨任务传。
struct ProviderTestMessage: @unchecked Sendable {
    let fields: [String: Any]

    init(_ text: String) {
        fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    subscript(key: String) -> Any? { fields[key] }
    var type: String { fields["t"] as? String ?? "" }
}

/// 按顺序交出准备好的连接；用完了、或排的是错误，就握手失败。
final class ProviderFakeConnector: ProviderSocketConnector, @unchecked Sendable {
    enum Step {
        case socket(ProviderFakeSocket)
        case refuse(Int?)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var offered: [[String]] = []
    private var urls: [URL] = []

    init(_ steps: [Step]) { self.steps = steps }

    var subprotocols: [[String]] { lock.withLock { offered } }
    var connected: [URL] { lock.withLock { urls } }

    func connect(to url: URL, subprotocols: [String]) async throws -> any ProviderSocket {
        let step = lock.withLock { () -> Step? in
            offered.append(subprotocols)
            urls.append(url)
            return steps.isEmpty ? nil : steps.removeFirst()
        }
        switch step {
        case .socket(let socket): return socket
        case .refuse(let status): throw ProviderSocketError.handshake(status: status)
        case nil: throw ProviderSocketError.handshake(status: nil)
        }
    }
}

/// 测试里的「等一阵」：只让出一下，免得退避把用例拖成几十秒，又不至于空转。
let providerTestSleep: @Sendable (TimeInterval) async throws -> Void = { _ in
    try await Task.sleep(for: .milliseconds(2))
}
