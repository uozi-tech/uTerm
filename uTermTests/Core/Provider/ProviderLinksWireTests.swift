import CryptoKit
import Darwin
import XCTest
@testable import uTerm

/// 会话应答里的通道与 `links`（协议 5.1、13.1）、地址的门禁（第 9 节）、打洞的密钥与描述（13.5）。
final class ProviderLinksWireTests: XCTestCase {
    private let secret = Data(repeating: 9, count: 32).base64EncodedString()

    private func decode(_ json: String) throws -> ProviderSessionGrant {
        try ProviderJSON.decoder().decode(ProviderSessionGrant.self, from: Data(json.utf8))
    }

    private func grant(_ fields: String) throws -> ProviderSessionGrant {
        try decode(#"{"session":"s","transport":"framed-ws-v1","privilege":"control","expiresAt":"2030-01-01T00:00:00Z",\#(fields)}"#)
    }

    private var relayKey: String { P256.Signing.PrivateKey().rawRepresentation.base64EncodedString() }

    func testLinksSkipUnknownAndBrokenEndpointsAndKeepAtMostSixteen() throws {
        var endpoints = [
            #"{"kind":"quic","host":"a.example","port":1}"#,                 // 不认识的走法
            #"{"kind":"tcp","host":"","port":47320}"#,                       // 坏的：没有主机
            #"{"kind":"tcp","host":"192.168.1.20","port":"47320"}"#,         // 坏的：端口类型不对
            #"{"kind":"tcp","scope":"lan","host":"192.168.1.20","port":47320}"#,
            #"{"kind":"ice","stun":[{"host":"stun.example.com","port":3478},{"host":"","port":1}]}"#,
            #"{"kind":"relay-ws","url":"https://relay.example.com/x","subprotocols":["a"]}"#,   // 坏的：不是 wss
            #"{"kind":"relay-ws","url":"wss://relay.example.com/x","subprotocols":["a"]}"#,
            #"{"kind":"relay-uterm","host":"relay.example.com","port":47310,"relayID":"R","hostID":"\#(UUID().uuidString.lowercased())","key":"\#(relayKey)","cert":"AAAA","exp":1790000000}"#,
            #"{"kind":"relay-uterm","host":"relay.example.com","port":47310,"relayID":"R","hostID":"not-a-uuid","key":"\#(relayKey)","cert":"AAAA","exp":1}"#,
            #"7"#,
        ]
        endpoints += (0..<20).map { #"{"kind":"tcp","host":"10.0.0.\#($0)","port":1}"# }
        let decoded = try grant(#"""
            "terminal":{},"links":{"ticket":"t-1","secret":"\#(secret)","endpoints":[\#(endpoints.joined(separator: ","))]}
            """#)
        let links = try XCTUnwrap(decoded.links)
        XCTAssertEqual(links.ticket, "t-1")
        XCTAssertEqual(links.secret, Data(repeating: 9, count: 32))
        XCTAssertEqual(links.endpoints.count, ProviderLinks.maxEndpoints)
        XCTAssertEqual(links.endpoints[0], .tcp(host: "192.168.1.20", port: 47320, lan: true))
        XCTAssertEqual(links.endpoints[1], .ice(stun: [ProviderHostPort(host: "stun.example.com", port: 3478)!]))
        XCTAssertEqual(links.endpoints[2], .relayWebSocket(url: URL(string: "wss://relay.example.com/x")!, subprotocols: ["a"]))
        guard case .relayUTerm(let relay, let hostID) = links.endpoints[3] else { return XCTFail("relay-uterm") }
        XCTAssertEqual(relay.scope, hostID, "证书的 scope 就是端点注册的主机 ID")
        XCTAssertEqual(relay.expires, 1_790_000_000)
        XCTAssertEqual(links.endpoints[4], .tcp(host: "10.0.0.0", port: 1, lan: false), "没有 scope 当作 wan")
        XCTAssertTrue(decoded.isWellFormed, "终端只能经链路开，没有 url 也没有 subprotocols")
        XCTAssertEqual(decoded.subprotocols, [])
        XCTAssertNil(decoded.url(for: .terminal))
    }

    func testBadTicketOrSecretDropsTheLinks() throws {
        func links(ticket: String, secret: String) throws -> ProviderLinks? {
            try grant(#"""
                "screen":{"url":"wss://a/s"},"subprotocols":["x"],
                "links":{"ticket":\#(ticket),"secret":"\#(secret)","endpoints":[{"kind":"tcp","host":"192.0.2.1","port":1}]}
                """#).links
        }
        XCTAssertNotNil(try links(ticket: #""ok""#, secret: secret))
        XCTAssertNil(try links(ticket: #""""#, secret: secret), "ticket 至少 1 字节")
        XCTAssertNil(try links(ticket: "\"\(String(repeating: "a", count: 256))\"", secret: secret), "至多 255 字节")
        XCTAssertNil(try links(ticket: #""a b""#, secret: secret), "空格不是可见 ASCII")
        XCTAssertNil(try links(ticket: #""票""#, secret: secret))
        XCTAssertNil(try links(ticket: #""ok""#, secret: Data(count: 31).base64EncodedString()), "secret 恰好 32 字节")
        XCTAssertNil(try links(ticket: #""ok""#, secret: "%%%"))
        // 端点一个都用不了，也就没有 links。
        let none = try grant(#""screen":{"url":"wss://a/s"},"subprotocols":["x"],"links":{"ticket":"t","secret":"\#(secret)","endpoints":[{"kind":"x"}]}"#)
        XCTAssertNil(none.links)
        XCTAssertTrue(none.isWellFormed, "links 坏了只是不走链路，有网关地址的照样能开")
    }

    func testGrantNeedsARouteForEveryChannelAndCredentialsForEveryURL() throws {
        let links = #""links":{"ticket":"t","secret":"\#(secret)","endpoints":[{"kind":"tcp","host":"192.0.2.1","port":1}]}"#
        XCTAssertFalse(try grant(#""terminal":{}"#).isWellFormed, "没有 url 又没有 links：走不通")
        XCTAssertTrue(try grant(#""terminal":{},\#(links)"#).isWellFormed)
        XCTAssertFalse(try grant(#""terminal":{"url":"wss://a/t"}"#).isWellFormed, "有 url 就要有 subprotocols")
        XCTAssertEqual(try grant(#""terminal":{"url":"ws://a/t"},"subprotocols":["x"]"#).isWellFormed, ProviderLocalState.isIsolated,
                       "测试宿主里放行 ws（连本机的假 Provider），正式版只收 wss")
        XCTAssertFalse(try grant(#""terminal":{"url":"https://a/t"},"subprotocols":["x"]"#).isWellFormed)
        XCTAssertFalse(try grant(#""terminal":{"url":"wss://"},"subprotocols":["x"]"#).isWellFormed, "没有主机")
        XCTAssertFalse(try grant(#""subprotocols":["x"]"#).isWellFormed, "一个通道都没有")
        let mixed = try grant(#""screen":{"url":"wss://a/s"},"input":{"profile":"touch"},"exec":{},"subprotocols":["x"],\#(links)"#)
        XCTAssertTrue(mixed.isWellFormed)
        XCTAssertTrue(mixed.offers(.input))
        XCTAssertNil(mixed.url(for: .input))
        XCTAssertFalse(mixed.offers(.files))
        XCTAssertEqual(mixed.url(for: .screen)?.absoluteString, "wss://a/s")
    }

    func testOpenSessionAsksForChannelsAndLinksAndICEExchangeIsBounded() async throws {
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let transport = ProviderFakeTransport { call, _ in
            if call.path.hasSuffix("/ice") {
                return ProviderFakeTransport.json(200, ["answer": String(repeating: "a", count: 5000)])
            }
            return ProviderFakeTransport.json(201, [
                "session": "s1", "transport": "framed-ws-v1", "privilege": "control", "terminal": [String: String](),
                "expiresAt": "2030-01-01T00:00:00Z",
                "links": ["ticket": "t", "secret": Data(count: 32).base64EncodedString(),
                          "endpoints": [["kind": "tcp", "host": "192.0.2.1", "port": 1]]],
            ])
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        let opened = try await client.openSession(targetID: "host_1", channels: [.terminal, .exec])
        XCTAssertNotNil(opened.links)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.calls.last).body) as? [String: Any])
        XCTAssertEqual(body["want"] as? [String], ["terminal", "exec"])
        XCTAssertEqual((body["links"] as? [String: Any])?["kinds"] as? [String], ["tcp", "ice", "relay-ws", "relay-uterm"])

        do {
            _ = try await client.exchangeICE(session: "s1", ticket: "t", attempt: "attempt-attempt-1", offer: "a=ice-ufrag:x\r\n")
            XCTFail("answer 超过 4096 字节不收")
        } catch {
            XCTAssertEqual(error as? ProviderError, .malformed)
        }
        let call = try XCTUnwrap(transport.calls.last)
        XCTAssertEqual(call.path, "/fleet/v1/sessions/s1/ice")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: call.body) as? [String: String])
        XCTAssertEqual(sent, ["ticket": "t", "attempt": "attempt-attempt-1", "offer": "a=ice-ufrag:x\r\n"])
    }

    // MARK: - 地址

    func testAddressGuard() async throws {
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "192.168.1.20"), true)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "8.8.8.8"), true)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "0.0.0.0"), false, "未指定")
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "224.0.0.251"), false, "组播")
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "255.255.255.255"), false)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "::"), false)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "ff02::1"), false)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "::ffff:224.0.0.1"), false, "映射的 IPv4 按里面那个判")
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "2001:db8::1"), true)
        XCTAssertNil(ProviderAddressGuard.allows(ip: "example.com"))
        // 回环只在测试宿主里放行（这里就是测试宿主）。
        XCTAssertTrue(ProviderLocalState.isIsolated)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "127.0.0.1"), true)
        XCTAssertEqual(ProviderAddressGuard.allows(ip: "::1"), true)
        do {
            _ = try await ProviderAddressGuard.resolveAll("0.0.0.0")
            XCTFail("未指定地址不连")
        } catch {
            XCTAssertEqual(error as? ProviderLinkError, .forbiddenAddress)
        }
        let resolved = try await ProviderAddressGuard.resolveAll("localhost")
        XCTAssertTrue(resolved.contains("127.0.0.1"), "\(resolved)")
        XCTAssertLessThanOrEqual(resolved.count, ProviderAddressGuard.maxAddresses)
        XCTAssertTrue(resolved.allSatisfy { ProviderAddressGuard.allows(ip: $0) == true })
    }

    // MARK: - 打洞

    func testICEKeysMirrorAndDifferPerAttempt() {
        func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }
        let secret = Data(repeating: 1, count: 32)
        let client = ProviderICE.keys(secret: secret, attempt: "attempt-0123456789")
        let endpoint = ProviderICE.keys(secret: secret, attempt: "attempt-0123456789", initiator: false)
        XCTAssertEqual(bytes(client.data.send), bytes(endpoint.data.receive))
        XCTAssertEqual(bytes(client.data.receive), bytes(endpoint.data.send))
        XCTAssertEqual(bytes(client.check.send), bytes(endpoint.check.receive))
        XCTAssertEqual(Set([client.data.send, client.data.receive, client.check.send, client.check.receive].map(bytes)).count, 4)
        // 规格写的派生：HKDF-SHA256(ikm = secret, salt = attempt, info, 32)。
        let expected = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data("attempt-0123456789".utf8),
                                              info: Data("uterm-ice-v1 data c2e".utf8), outputByteCount: 32)
        XCTAssertEqual(bytes(client.data.send), bytes(expected))
        let other = ProviderICE.keys(secret: secret, attempt: "attempt-other-attempt")
        XCTAssertNotEqual(bytes(client.data.send), bytes(other.data.send))
        let attempt = ProviderICE.newAttempt()
        XCTAssertTrue((16...64).contains(attempt.count))
        XCTAssertTrue(attempt.utf8.allSatisfy { (0x21...0x7E).contains($0) })
    }

    func testICEDescriptionKeepsPrivateLANAddressesDropsForbiddenAndFitsTheLimit() {
        var lines = ["a=ice-ufrag:abcd", "a=ice-pwd:efghefghefghefghefghefgh",
                     "a=candidate:1 1 UDP 2122317823 192.168.1.2 49160 typ host",
                     "a=candidate:2 1 UDP 2122317823 0.0.0.0 49161 typ host",
                     "a=candidate:3 1 UDP 2122317823 224.0.0.9 49162 typ host",
                     "a=candidate:4 1 UDP 2122317823 fe80::1 49163 typ host",
                     "a=candidate:5 1 UDP 1686052607 203.0.113.9 50000 typ srflx raddr 192.168.1.2 rport 49160"]
        let filtered = ProviderICE.filtered(lines.joined(separator: "\r\n"))
        XCTAssertTrue(filtered.contains("192.168.1.2 49160 typ host"), "同一局域网两端靠私有地址通")
        XCTAssertTrue(filtered.contains("203.0.113.9"))
        XCTAssertFalse(filtered.contains("0.0.0.0"))
        XCTAssertFalse(filtered.contains("224.0.0.9"))
        XCTAssertFalse(filtered.contains("fe80::1"))
        XCTAssertTrue(filtered.hasPrefix("a=ice-ufrag:abcd\r\na=ice-pwd:"))

        lines += (0..<200).map { "a=candidate:\($0 + 10) 1 UDP 2122317823 10.1.\($0 / 250).\($0 % 250) 40000 typ host" }
        let capped = ProviderICE.filtered(lines.joined(separator: "\r\n"))
        XCTAssertLessThanOrEqual(capped.utf8.count, ProviderICE.maxDescriptionBytes)
        XCTAssertTrue(capped.contains("a=ice-pwd:"), "超长时丢的是候选行，凭据留着")
    }

    func testNativeTransportGrantValidationAndOpenSessionTransports() async throws {
        let pub = Data(repeating: 2, count: 32).base64EncodedString()
        let tok = Data(repeating: 3, count: 16).base64EncodedString()
        let valid = try decode(#"""
            {
              "session": "rs_nat_1",
              "transport": "uterm-native-v1",
              "privilege": "control",
              "subprotocols": ["vphone-console.v1", "ticket.abc", "link.def"],
              "expiresAt": "2030-01-01T00:00:00Z",
              "native": {
                "macId": "11111111-2222-3333-4444-555555555555",
                "publicKey": "\#(pub)",
                "token": "\#(tok)",
                "ticket": "lt-1",
                "secret": "\#(secret)",
                "tcp": [{"host": "192.168.1.20", "port": 51234}],
                "relayUrl": "wss://console.example.com/m/h1/v1/native-link"
              }
            }
            """#)
        XCTAssertTrue(valid.isSupported)
        XCTAssertTrue(valid.isWellFormed)
        XCTAssertEqual(valid.native?.tcp?.first?.port, 51234)

        var badNoRoute = valid
        badNoRoute.native?.tcp = nil
        badNoRoute.native?.stun = nil
        badNoRoute.native?.relayUrl = nil
        XCTAssertFalse(badNoRoute.isWellFormed)

        var badRelayNoSub = valid
        badRelayNoSub.subprotocols = []
        XCTAssertFalse(badRelayNoSub.isWellFormed)

        var badTokenLen = valid
        badTokenLen.native?.token = Data(repeating: 3, count: 8).base64EncodedString()
        XCTAssertFalse(badTokenLen.isWellFormed)

        let (store, account) = try ProviderTestFixture.authorizedStore()
        let transport = ProviderFakeTransport { _, _ in
            ProviderFakeTransport.json(201, [
                "session": "s1", "transport": "framed-ws-v1", "privilege": "control",
                "screen": ["url": "wss://a/s"], "subprotocols": ["x"],
                "expiresAt": "2030-01-01T00:00:00Z",
            ])
        }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport,
                                                         client: ProviderTestFixture.client))
        _ = try await client.openSession(targetID: "mac_1", channels: [.screen], transports: ProviderProtocol.transports)
        let nativeBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.calls.last).body) as? [String: Any])
        XCTAssertEqual(nativeBody["transports"] as? [String], ["uterm-native-v1", "framed-ws-v1"])

        _ = try await client.openSession(targetID: "mac_1", channels: [.screen])
        let defaultBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.calls.last).body) as? [String: Any])
        XCTAssertEqual(defaultBody["transports"] as? [String], ["framed-ws-v1"])
    }

    func testPhysicalLANSubnetGateAndTunnelExclusion() {
        let up = UInt32(IFF_UP)
        let upP2P = UInt32(IFF_UP | IFF_POINTOPOINT)
        let upLoop = UInt32(IFF_UP | IFF_LOOPBACK)
        XCTAssertTrue(ProviderLocalSubnet.isPhysicalLANInterface(name: "en0", flags: up))
        XCTAssertTrue(ProviderLocalSubnet.isPhysicalLANInterface(name: "bridge0", flags: up))
        XCTAssertFalse(ProviderLocalSubnet.isPhysicalLANInterface(name: "utun4", flags: up))
        XCTAssertFalse(ProviderLocalSubnet.isPhysicalLANInterface(name: "en0", flags: upP2P))
        XCTAssertFalse(ProviderLocalSubnet.isPhysicalLANInterface(name: "lo0", flags: upLoop))
        XCTAssertFalse(ProviderLocalSubnet.isPhysicalLANInterface(name: "pdp_ip0", flags: up))
        XCTAssertFalse(ProviderLocalSubnet.isPhysicalLANInterface(name: "ipsec0", flags: up))

        func v4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> UInt32 {
            (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
        }
        let lan = [ProviderLocalSubnet.IPv4Subnet(address: v4(192, 168, 31, 15), netmask: v4(255, 255, 255, 0))]
        XCTAssertTrue(ProviderLocalSubnet.matches(ip: "192.168.31.107", v4Subnets: lan, v6Subnets: []))
        XCTAssertTrue(ProviderLocalSubnet.matches(ip: "::ffff:192.168.31.107", v4Subnets: lan, v6Subnets: []))
        XCTAssertFalse(ProviderLocalSubnet.matches(ip: "192.168.2.107", v4Subnets: lan, v6Subnets: []))
        XCTAssertFalse(ProviderLocalSubnet.matches(ip: "10.0.0.5", v4Subnets: lan, v6Subnets: []))

        let zeroMask = [ProviderLocalSubnet.IPv4Subnet(address: v4(192, 168, 31, 15), netmask: 0)]
        XCTAssertFalse(ProviderLocalSubnet.matches(ip: "192.168.2.107", v4Subnets: zeroMask, v6Subnets: []))
    }

    func testServerReflexiveCandidateDetection() {
        XCTAssertTrue(RemoteDirectAttempt.isServerReflexiveCandidate(
            "a=candidate:2 1 UDP 1686052607 203.0.113.9 50000 typ srflx raddr 192.168.31.15 rport 49160"
        ))
        XCTAssertFalse(RemoteDirectAttempt.isServerReflexiveCandidate(
            "a=candidate:1 1 UDP 2122317823 192.168.31.15 49160 typ host"
        ))
    }

    @MainActor
    func testNativeDesktopCoordinatorHoldsRouteDefersUnlockAndRacesRelayWhenICEStalls() async throws {
        let pub = Data(repeating: 2, count: 32).base64EncodedString()
        let tok = Data(repeating: 3, count: 16).base64EncodedString()
        let nativeGrant = try decode(#"""
            {
              "session": "rs_race_1",
              "transport": "uterm-native-v1",
              "privilege": "control",
              "subprotocols": ["vphone-console.v1", "ticket.abc", "link.def"],
              "expiresAt": "2030-01-01T00:00:00Z",
              "native": {
                "macId": "11111111-2222-3333-4444-555555555555",
                "publicKey": "\#(pub)",
                "token": "\#(tok)",
                "ticket": "lt-1",
                "secret": "\#(secret)",
                "relayUrl": "wss://console.example.com/m/h1/v1/native-link"
              }
            }
            """#)
        let broker = ProviderFakeBroker()
        let socket = ProviderFakeSocket()
        let connector = ProviderFakeConnector([.socket(socket)])
        let target = ProviderTarget(
            id: "mac_1", kind: "mac", name: "mac-01", group: nil, detail: nil,
            privilege: "control", features: ["screen", "input", "unlock"], availability: .ready
        )

        let coordinator = try XCTUnwrap(ProviderNativeDesktopCoordinator(
            target: target, grant: nativeGrant, broker: broker, connector: connector
        ))
        defer { coordinator.close() }
        XCTAssertEqual(coordinator.client.holdsRoute?(), true, "Provider 原生连接应禁止后台局域网回切探针误掐断在线公网连接")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(broker.calls.contains("unlock"), "初始化阶段尚未建好桌面流，不应抢先调用 unlock")

        let handler = try XCTUnwrap(coordinator.makeUnlockHandler())
        let unlockResult = await handler()
        XCTAssertEqual(unlockResult?.outcome, "ok")
        XCTAssertTrue(broker.calls.contains("unlock"), "桌面流就绪后经回调应触发 unlock")

        let viewBroker = ProviderFakeBroker()
        var viewGrant = nativeGrant
        viewGrant.privilege = "view"
        let viewCoordinator = try XCTUnwrap(ProviderNativeDesktopCoordinator(
            target: target, grant: viewGrant, broker: viewBroker, connector: ProviderFakeConnector([])
        ))
        defer { viewCoordinator.close() }
        XCTAssertNil(viewCoordinator.makeUnlockHandler(), "只读会话不得提供 unlock 回调")
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(viewBroker.calls.contains("unlock"), "只读会话不得触发 unlock")

        let dialer = ProviderNativeDesktopCoordinator.makeInternetDialer(
            sessionID: nativeGrant.session,
            readGrant: { nativeGrant },
            broker: broker,
            connector: connector,
            relayStartDelay: .milliseconds(20),
            directPriorityWindow: .milliseconds(60),
            iceDialer: { _, _, _ in
                try await Task.sleep(for: .seconds(5))
                throw ProviderLinkError.timeout
            }
        )
        let started = ContinuousClock.now
        let dialed = try await dialer(RemoteDialContext(pairingToken: nil, trace: .silent()))
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(dialed.path, .relay)
        XCTAssertLessThan(elapsed, .seconds(1), "ICE 卡住时中继竞速应在优先级窗口后立即胜出，不得干等 ICE 超时")
        dialed.transport.cancel()
    }
}
