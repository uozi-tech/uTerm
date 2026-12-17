import Foundation
import XCTest
@testable import uTerm

/// 通道从哪条路开（协议 13.6）：链路的几种走法怎么挑、什么时候回落到网关、凭据被拒时怎么续。
final class ProviderRouterTests: XCTestCase {
    private func endpoint(_ tickets: [String: Data] = ["ticket-a": ProviderTestEndpoint.secret()]) -> ProviderTestEndpoint {
        let endpoint = ProviderTestEndpoint(tickets: tickets)
        addTeardownBlock { endpoint.stop() }
        return endpoint
    }

    private func router(links: ProviderLinks?, gateway: Bool = true, dialer: (any ProviderLinkDialer)? = nil,
                        connector: ProviderFakeConnector = ProviderFakeConnector([]),
                        timing: ProviderRouter.Timing = .standard,
                        broker: ProviderFakeBroker = ProviderFakeBroker()) -> (ProviderRouter, ProviderFakeBroker) {
        broker.links = links
        broker.offersGateway = gateway
        let lease = ProviderSessionLease(broker: broker, targetID: "mac_1", channels: [.screen, .input])
        let router = ProviderRouter(lease: lease, connector: connector, dialer: dialer, timing: timing)
        addTeardownBlock { await router.close() }
        return (router, broker)
    }

    private func timing(grace: Duration = .seconds(30), cutoff: Duration = .seconds(30)) -> ProviderRouter.Timing {
        var timing = ProviderRouter.Timing.standard
        timing.grace = grace
        timing.gatewayCutoff = cutoff
        return timing
    }

    func testWithoutLinksTheGatewayIsUsedRightAway() async throws {
        let gateway = ProviderFakeSocket()
        let connector = ProviderFakeConnector([.socket(gateway)])
        let dialer = ProviderFakeDialer([:])
        let (router, _) = router(links: nil, dialer: dialer, connector: connector)
        let socket = try await within { try await router.open(.screen) }
        XCTAssertTrue(socket as AnyObject === gateway)
        XCTAssertEqual(connector.connected.map(\.absoluteString), ["wss://console.example.com/screen"])
        XCTAssertEqual(connector.subprotocols, [["uterm.ticket", "ticket-1"]])
        let route = await router.currentRoute()
        XCTAssertEqual(route, .gateway)
        XCTAssertTrue(dialer.dialed.snapshot.isEmpty)
    }

    func testLANBeatsARelayThatConnectedFirstWithinTheGrace() async throws {
        let lanEndpoint = endpoint(), relayEndpoint = endpoint()
        let gate = ProviderTestGate()
        let dialer = ProviderFakeDialer(["tcp:lan": .gated(lanEndpoint, gate), "relay-ws": .connect(relayEndpoint)])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan, ProviderLinkFixture.relay]),
                                 dialer: dialer, timing: timing())
        let opening = Task { try await router.open(.screen) }
        try await within { await relayEndpoint.handshaken.take() }
        gate.open()
        _ = try await within { try await opening.value }
        let route = await router.currentRoute()
        XCTAssertEqual(route, .lan)
        try await within { await lanEndpoint.activated.take() }
        let relay = try XCTUnwrap(dialer.transports("relay-ws").first)
        try await within { await relay.cancelled.take() }
        XCTAssertEqual(relayEndpoint.activeCount, 0, "没采用的那条从没发过传输消息，端点不会把它当成在用的链路")
    }

    func testTheBestConnectedRouteIsTakenWhenTheGraceRunsOut() async throws {
        let relayEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:lan": .hang, "relay-ws": .connect(relayEndpoint)])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan, ProviderLinkFixture.relay]),
                                 dialer: dialer, timing: timing(grace: .milliseconds(150)))
        _ = try await within { try await router.open(.screen) }
        let route = await router.currentRoute()
        XCTAssertEqual(route, .relay)
    }

    func testNoWaitingWhenNothingBetterIsStillTrying() async throws {
        let wanEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:wan": .connect(wanEndpoint), "relay-ws": .hang])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.wan, ProviderLinkFixture.relay]),
                                 dialer: dialer, timing: timing())
        // 宽限期是 30 秒：还在试的只有中继（更差），所以直连一通就用，不等。
        _ = try await within { try await router.open(.screen) }
        let route = await router.currentRoute()
        XCTAssertEqual(route, .direct)
    }

    func testGatewayAfterTheCutoffAndLateLinksAreClosed() async throws {
        let lanEndpoint = endpoint()
        let gate = ProviderTestGate()
        let gatewaySockets = [ProviderFakeSocket(), ProviderFakeSocket()]
        let connector = ProviderFakeConnector(gatewaySockets.map { .socket($0) })
        let dialer = ProviderFakeDialer(["tcp:lan": .gated(lanEndpoint, gate), "relay-ws": .hang])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan, ProviderLinkFixture.relay]),
                                 dialer: dialer, connector: connector, timing: timing(cutoff: .milliseconds(150)))
        let socket = try await within { try await router.open(.screen) }
        XCTAssertTrue(socket as AnyObject === gatewaySockets[0])
        let route = await router.currentRoute()
        XCTAssertEqual(route, .gateway)

        // 那条局域网的这时才接通：关掉，端点不会看到它干活。
        gate.open()
        let late = try await within { await dialer.connected.take() }
        try await within { await late.cancelled.take() }
        XCTAssertEqual(lanEndpoint.activeCount, 0)

        // 刚回落过：下一个有网关地址的通道直接走网关，不再白等。
        let dialedBefore = dialer.dialed.snapshot.count
        let input = try await within { try await router.open(.input) }
        XCTAssertTrue(input as AnyObject === gatewaySockets[1])
        XCTAssertEqual(dialer.dialed.snapshot.count, dialedBefore)
    }

    func testLinkOnlyChannelsWaitForTheLinkInsteadOfGivingUpAtTheCutoff() async throws {
        let lanEndpoint = endpoint()
        let gate = ProviderTestGate()
        let dialer = ProviderFakeDialer(["tcp:lan": .gated(lanEndpoint, gate)])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false,
                                 dialer: dialer, timing: timing(cutoff: .zero))
        let opening = Task { try await router.open(.screen) }
        _ = try await within { await dialer.dialed.take() }
        gate.open()
        _ = try await within { try await opening.value }
        let route = await router.currentRoute()
        XCTAssertEqual(route, .lan)
    }

    func testOneLinkCarriesEveryChannelAndIsPickedAgainAfterItDrops() async throws {
        let lanEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false, dialer: dialer)
        let screen = Task { try await router.open(.screen) }
        let input = Task { try await router.open(.input) }
        _ = try await within { (try await screen.value, try await input.value) }
        XCTAssertEqual(dialer.transports("tcp:lan").count, 1, "建链路单飞：两个通道共用一条")
        _ = try await within { await lanEndpoint.opened.take() }
        _ = try await within { await lanEndpoint.opened.take() }

        lanEndpoint.dropAll()
        try await within { await dialer.transports("tcp:lan")[0].cancelled.take() }
        // 断了的链路下次 open 时发现，重新挑一次。
        _ = try await within(10) {
            while true {
                do { return try await router.open(.screen) } catch ProviderSocketError.handshake(status: nil) { continue }
            }
        }
        XCTAssertEqual(dialer.transports("tcp:lan").count, 2)
    }

    func testSilentRejectionRenewsTheCredentialOnceThenRetries() async throws {
        let lanEndpoint = endpoint(["ticket-b": ProviderTestEndpoint.secret()])
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let broker = ProviderFakeBroker()
        broker.renewedLinks = ProviderLinkFixture.links(ticket: "ticket-b", [ProviderLinkFixture.lan])
        let (router, _) = router(links: ProviderLinkFixture.links(ticket: "ticket-a", [ProviderLinkFixture.lan]), gateway: false,
                                 dialer: dialer, broker: broker)
        _ = try await within(10) { try await router.open(.screen) }
        XCTAssertEqual(broker.calls, ["open", "renew"], "握手没有应答就断开 = 凭据不被接受：续一次再试")
        let route = await router.currentRoute()
        XCTAssertEqual(route, .lan)
    }

    func testRejectedEvenAfterRenewingIsReportedAs401() async throws {
        let lanEndpoint = endpoint(["ticket-z": ProviderTestEndpoint.secret()])
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let (router, broker) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false, dialer: dialer)
        do {
            _ = try await within(10) { try await router.open(.screen) }
            XCTFail("应当被拒")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .handshake(status: 401))
        }
        XCTAssertEqual(broker.calls, ["open", "renew"])
    }

    func testEndpointEndingTheSessionMakesTheNextPickRenewFirst() async throws {
        let lanEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let (router, broker) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false, dialer: dialer)
        _ = try await within { try await router.open(.screen) }
        lanEndpoint.closeLinks(code: 4401)
        try await within { await dialer.transports("tcp:lan")[0].cancelled.take() }
        _ = try await within(10) {
            while true {
                do { return try await router.open(.screen) } catch ProviderSocketError.handshake(status: nil) { continue }
            }
        }
        XCTAssertEqual(broker.calls, ["open", "renew"])
    }

    // MARK: - 续期（13.4 的 RENEW）

    func testRenewalTellsTheLiveLinkTheNewTicket() async throws {
        let lanEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let broker = ProviderFakeBroker()
        broker.renewedLinks = ProviderLinkFixture.links(ticket: "ticket-b", [ProviderLinkFixture.lan])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false,
                                 dialer: dialer, broker: broker)
        _ = try await within { try await router.open(.screen) }
        try await router.renewCredential()
        let ticket = try await within { await lanEndpoint.renewed.take() }
        XCTAssertEqual(ticket, "ticket-b")
        // 按期续走的是同一条路。
        try await router.lease.renew()
        let again = try await within { await lanEndpoint.renewed.take() }
        XCTAssertEqual(again, "ticket-b")
        XCTAssertEqual(dialer.transports("tcp:lan").count, 1, "链路照旧用原来的密钥，不重建")
    }

    func testNoRenewWhenTheRenewedSessionCarriesNoLinks() async throws {
        let lanEndpoint = endpoint()
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let (router, broker) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), dialer: dialer)
        _ = try await within { try await router.open(.screen) }
        _ = try await within { await lanEndpoint.opened.take() }
        broker.links = nil
        try await router.renewCredential()
        // 之后开的通道排在（假如有的）RENEW 后面：它到了，RENEW 就不会再来。
        _ = try await within { try await router.open(.input) }
        _ = try await within { await lanEndpoint.opened.take() }
        XCTAssertTrue(lanEndpoint.renewed.snapshot.isEmpty)
    }

    func testNoRenewWithoutALiveLink() async throws {
        let lanEndpoint = endpoint(["ticket-a": ProviderTestEndpoint.secret(), "ticket-b": ProviderTestEndpoint.secret()])
        let dialer = ProviderFakeDialer(["tcp:lan": .connect(lanEndpoint)])
        let broker = ProviderFakeBroker()
        broker.renewedLinks = ProviderLinkFixture.links(ticket: "ticket-b", [ProviderLinkFixture.lan])
        let (router, _) = router(links: ProviderLinkFixture.links([ProviderLinkFixture.lan]), gateway: false,
                                 dialer: dialer, broker: broker)
        _ = try await within { try await router.open(.screen) }
        _ = try await within { await lanEndpoint.opened.take() }
        lanEndpoint.dropAll()
        try await within { await dialer.transports("tcp:lan")[0].cancelled.take() }
        try await router.renewCredential()
        _ = try await within(10) {
            while true {
                do { return try await router.open(.screen) } catch ProviderSocketError.handshake(status: nil) { continue }
            }
        }
        _ = try await within { await lanEndpoint.opened.take() }
        XCTAssertTrue(lanEndpoint.renewed.snapshot.isEmpty, "续的时候链路已经断了；新链路握手用的就是新的 ticket")
        XCTAssertEqual(dialer.transports("tcp:lan").count, 2)
    }

    func testChannelsTheSessionDoesNotOfferAreRefused() async throws {
        let (router, _) = router(links: nil)
        do {
            _ = try await router.open(.terminal)
            XCTFail("应答里没有终端")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .handshake(status: 403))
        }
    }

    // MARK: - 打洞

    /// 交换地址答 400（ticket 不属于这个会话或过期了）：续一次，用续到的那对 ticket / secret 再打一次。
    func testICEExchangeRejectedWithBadRequestRenewsAndRetriesWithTheNewTicket() async throws {
        let broker = ProviderFakeBroker()
        broker.renewedLinks = ProviderLinkFixture.links(ticket: "ticket-b", [.ice(stun: [])])
        broker.iceAnswer = { _, _ in throw ProviderError.rejected(status: 400, code: "INVALID_REQUEST", message: "", retryAfter: nil) }
        let (router, _) = router(links: ProviderLinkFixture.links([.ice(stun: [])]), gateway: false,
                                 dialer: ProviderNetworkLinkDialer(connector: ProviderFakeConnector([])), broker: broker)
        do {
            _ = try await within(20) { try await router.open(.screen) }
            XCTFail("两次都被拒")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .handshake(status: 401))
        }
        XCTAssertEqual(broker.calls, ["open", "ice", "renew", "ice"])
        XCTAssertEqual(broker.iceTickets, ["ticket-a", "ticket-b"])
    }

    /// 两个 libjuice agent 在本机互打：经 Provider 交换地址、确认路径、KCP 上握手与复用。没有非回环网卡的机器跑不了。
    func testICELinkBetweenTwoLocalAgents() async throws {
        let iceEndpoint = endpoint()
        let secret = ProviderTestEndpoint.secret()
        let broker = ProviderFakeBroker()
        let noCandidates = ProviderTestMailbox<Void>()
        broker.iceAnswer = { attempt, offer in
            guard !RemoteICECandidateKind.all(inDescription: offer).isEmpty else {
                noCandidates.put(())
                throw ProviderLinkError.timeout
            }
            guard let agent = RemoteDirectAttempt(stunHost: nil, stunPort: 0), agent.answer(offer) else {
                throw ProviderLinkError.timeout
            }
            await agent.waitForGathering(limit: .seconds(3))
            let answer = try XCTUnwrap(agent.localDescription())
            Task {
                let keys = ProviderICE.keys(secret: secret, attempt: attempt, initiator: false)
                guard await agent.waitForCheck(keys: keys.check), let transport = agent.makeTransport(keys: keys.data) else {
                    return agent.close()
                }
                iceEndpoint.serve(transport)
            }
            return answer
        }
        let (router, _) = router(links: ProviderLinkFixture.links([.ice(stun: [])]), gateway: false,
                                 dialer: ProviderNetworkLinkDialer(connector: ProviderFakeConnector([])), broker: broker)
        let socket: any ProviderSocket
        do {
            socket = try await within(30) { try await router.open(.screen) }
        } catch {
            if !noCandidates.snapshot.isEmpty { throw XCTSkip("这台机器没有非回环网卡，没有候选地址可打") }
            throw error
        }
        XCTAssertTrue(broker.calls.contains("ice"))
        XCTAssertEqual(broker.iceTickets, ["ticket-a"], "交换地址带上派生密钥的那份 ticket")
        let route = await router.currentRoute()
        XCTAssertEqual(route, .direct)
        let remote = try await within { await iceEndpoint.opened.take() }
        let frame = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        await remote.send(.binary(frame))
        let got = try await within(15) { try await socket.receive() }
        XCTAssertEqual(got, .binary(frame))
        try await socket.send(#"{"t":"ack","seq":1}"#)
        let ack = try await within { await remote.received.take() }
        XCTAssertEqual(ack, .text(#"{"t":"ack","seq":1}"#))
        XCTAssertEqual(iceEndpoint.violations, [])
    }
}
