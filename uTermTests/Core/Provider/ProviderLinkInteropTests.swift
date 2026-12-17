import XCTest
@testable import uTerm

/// 对着参考 Provider（`provider-testserver/`）走一遍通道：网关或链路的某一种走法上跑命令、开终端、续会话。
///
/// 默认跳过。`scripts/test-provider-e2e.sh` 每种走法起一个 Provider，经环境变量 `UTERM_PROVIDER_E2E`
///（`{"mode": "gateway|tcp|relay-ws|relay-uterm|ice|renew", "base": "http://…"}`）把地址交过来；那个 Provider 只开这一种
/// 走法，所以客户端只能走它。另一头是独立写的 Go 实现，核的是 Noise、分帧、流控、打洞与 RENEW 的线格式。
/// `renew` 是 tcp，端点只靠 ticket 知道期限（凭据 20 秒，过期 5 秒后断开链路）：链路要活过期限，全靠按期续之后发的 RENEW。
final class ProviderLinkInteropTests: XCTestCase {
    private struct Config: Decodable {
        var mode: String
        var base: String
        /// `renew` 时终端闲着挂多久（秒），不写是 32。接凭据更长的 Provider 时调大到过了它的期限。
        var hold: Int?
    }

    func testChannelsOverTheConfiguredRoute() async throws {
        guard let raw = ProcessInfo.processInfo.environment["UTERM_PROVIDER_E2E"],
              let config = try? JSONDecoder().decode(Config.self, from: Data(raw.utf8)) else {
            throw XCTSkip("没有在跑的参考 Provider（见 scripts/test-provider-e2e.sh）")
        }
        let endpoint = try XCTUnwrap(ProviderEndpoint(config.base, allowsLoopbackHTTP: true), config.base)
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let transport = ProviderURLSessionTransport()
        let info = ProviderClientInfo(deviceName: "e2e", platform: "macos", appVersion: "0.0.0")
        let flow = try await ProviderAuthorization.begin(endpoint: endpoint, client: info, store: store, transport: transport,
                                                         preferEnclave: false)
        let account = try await within(60) { try await flow.waitForApproval() }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport, client: info))
        guard case .catalog(let payload, _) = try await client.targets() else { return XCTFail("应当拿到目录") }
        let target = try XCTUnwrap(payload.targets.first { $0.has(.exec) && $0.has(.terminal) && $0.availability.isReady })

        // 先一个个端点单独握手：哪一种走法、错在哪一步，失败时看得清。
        if config.mode != "gateway" {
            let probe = try await client.openSession(targetID: target.id, channels: [.exec])
            let links = try XCTUnwrap(probe.links, "应答里应当有 links")
            let dialer = ProviderNetworkLinkDialer(connector: ProviderURLSessionConnector())
            let exchange = ProviderICEExchange { attempt, offer in
                try await client.exchangeICE(session: probe.session, ticket: links.ticket, attempt: attempt, offer: offer)
            }
            for endpoint in links.endpoints {
                do {
                    let candidate = try await within(30) {
                        let transport = try await dialer.dial(endpoint, secret: links.secret, exchangeICE: exchange)
                        return try await ProviderLinkHandshake.initiate(transport, endpoint: endpoint, ticket: links.ticket,
                                                                       secret: links.secret)
                    }
                    candidate.discard()
                } catch {
                    XCTFail("\(endpoint.route) 握不上手：\(error)")
                }
            }
            await client.endSession(probe.session)
        }

        let lease = ProviderSessionLease(broker: client, targetID: target.id, channels: [.exec, .terminal])
        let router = ProviderRouter(lease: lease)
        defer {
            Task {
                await router.close()
                await lease.end()
            }
        }

        let (stdout, stderr, code) = try await within(40) { try await Self.run("printf hi; printf err >&2", on: router) }
        XCTAssertEqual(stdout, Data("hi".utf8))
        XCTAssertEqual(stderr, Data("err".utf8))
        XCTAssertEqual(code, 0)
        let route = await router.currentRoute()
        let expected: ProviderRoute = switch config.mode {
        case "gateway": .gateway
        case "relay-ws", "relay-uterm": .relay
        case "ice": .direct
        default: .lan
        }
        XCTAssertEqual(route, expected, config.mode)

        // 比窗口（1 MiB）大得多的输出：流控与分段。
        let (bulk, _, bulkCode) = try await within(60) { try await Self.run("head -c 3000000 /dev/zero", on: router) }
        XCTAssertEqual(bulk.count, 3_000_000)
        XCTAssertEqual(bulkCode, 0)

        if config.mode == "renew" {
            // 只靠按期续：开着一个终端什么都不做，等过了凭据的期限加宽限（20 + 5 秒），它还得是活的。
            await lease.setKeepingAlive(true)
            let held = try await within(20) { try await router.open(.terminal) }
            try await held.send(#"{"t":"start","protocol":1,"cols":80,"rows":24}"#)
            try await Task.sleep(for: .seconds(config.hold ?? 32))
            try await held.send(Data("echo kept-$((6*7))\r".utf8))
            try await within(20) {
                var screen = Data()
                while !String(decoding: screen, as: UTF8.self).contains("kept-42") {
                    if case .binary(let data) = try await held.receive() { screen.append(data) }
                }
            }
            held.close()
            await lease.setKeepingAlive(false)
        }

        // 续会话：链路上发 RENEW，链路照旧能用。
        try await router.renewCredential()
        let (after, _, _) = try await within(40) { try await Self.run("printf again", on: router) }
        XCTAssertEqual(after, Data("again".utf8))

        // 终端：打字、看到回显、结束。
        let terminal = try await within(40) { try await router.open(.terminal) }
        try await terminal.send(#"{"t":"start","protocol":1,"cols":80,"rows":24}"#)
        try await terminal.send(Data("echo uterm-$((40+2))\r".utf8))
        try await within(20) {
            var screen = Data()
            while !String(decoding: screen, as: UTF8.self).contains("uterm-42") {
                if case .binary(let data) = try await terminal.receive() { screen.append(data) }
            }
        }
        try await terminal.send(#"{"t":"terminate"}"#)
        terminal.close()
    }

    /// 经 `exec-v1` 跑一条命令，收齐标准输出、标准错误与退出码。
    private static func run(_ command: String, on router: ProviderRouter) async throws -> (Data, Data, Int?) {
        let socket = try await router.open(.exec)
        defer { socket.close() }
        let start = try JSONSerialization.data(withJSONObject: ["t": "start", "protocol": 1, "command": command, "stdin": false])
        try await socket.send(String(decoding: start, as: UTF8.self))
        var stdout = Data(), stderr = Data()
        while true {
            switch try await socket.receive() {
            case .binary(let data):
                guard let source = data.first else { continue }
                if source == 1 { stdout.append(data.dropFirst()) } else if source == 2 { stderr.append(data.dropFirst()) }
            case .text(let text):
                let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                if fields?["t"] as? String == "exit" { return (stdout, stderr, fields?["code"] as? Int) }
            }
        }
    }
}
