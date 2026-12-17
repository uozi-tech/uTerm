import Foundation
import XCTest
@testable import uTerm

/// 链路（协议 13.2–13.4）：经真的回环 TCP，对着 `ProviderTestEndpoint`（另写的一份端点）。
final class ProviderLinkTests: XCTestCase {
    private func endpoint(_ configure: (ProviderTestEndpoint) -> Void = { _ in }) async throws -> (ProviderTestEndpoint, UInt16) {
        let endpoint = ProviderTestEndpoint(tickets: ["ticket-a": ProviderTestEndpoint.secret()])
        configure(endpoint)
        let port = try await endpoint.listen()
        addTeardownBlock { endpoint.stop() }
        return (endpoint, port)
    }

    private func bytes(_ count: Int, seed: UInt8 = 1) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    // MARK: - 握手

    func testHandshakeThenEndpointWaitsForTheFirstTransportMessage() async throws {
        let (endpoint, port) = try await endpoint()
        let candidate = try await within { try await ProviderLinkFixture.candidate(port: port) }
        try await within { await endpoint.handshaken.take() }
        XCTAssertEqual(endpoint.activeCount, 0, "握完手、还没发传输消息：端点什么都不做（13.3）")

        let link = ProviderLink(candidate)
        await link.start()
        try await within { await endpoint.activated.take() }
        XCTAssertEqual(link.route, .lan)

        let socket = try await within { try await link.open(.terminal) }
        let remote = try await within { await endpoint.opened.take() }
        XCTAssertEqual(remote.kind, .terminal)
        try await socket.send("{\"t\":\"start\"}")
        try await socket.send(Data([0x1B, 0x5B, 0x41]))
        let first = try await within { await remote.received.take() }
        let second = try await within { await remote.received.take() }
        XCTAssertEqual(first, .text("{\"t\":\"start\"}"))
        XCTAssertEqual(second, .binary(Data([0x1B, 0x5B, 0x41])))
        await remote.send(.text("{\"t\":\"hello\"}"))
        await remote.send(.binary(Data("$ ".utf8)))
        let hello = try await within { try await socket.receive() }
        let output = try await within { try await socket.receive() }
        XCTAssertEqual(hello, .text("{\"t\":\"hello\"}"))
        XCTAssertEqual(output, .binary(Data("$ ".utf8)))
        try await socket.ping()
        XCTAssertEqual(endpoint.violations, [])
        await link.close()
    }

    func testWrongSecretUnknownTicketAndSilenceAreTellApart() async throws {
        let (_, port) = try await endpoint()
        for (ticket, secret) in [("ticket-a", ProviderTestEndpoint.secret(8)), ("ticket-b", ProviderTestEndpoint.secret())] {
            do {
                _ = try await within { try await ProviderLinkFixture.candidate(port: port, ticket: ticket, secret: secret) }
                XCTFail("应当被拒")
            } catch {
                XCTAssertEqual(error as? ProviderLinkError, .rejected, "\(ticket)：端点不作声地断开 = 凭据不被接受")
            }
        }

        // 连上了、但对面一个字也不回：这条路不通。
        let (client, _) = ProviderMemoryTransport.pair()
        do {
            _ = try await within {
                try await ProviderLinkHandshake.initiate(client, endpoint: ProviderLinkFixture.lan, ticket: "ticket-a",
                                                         secret: ProviderTestEndpoint.secret(), timeout: .milliseconds(200))
            }
            XCTFail("应当超时")
        } catch {
            XCTAssertEqual(error as? ProviderLinkError, .timeout)
        }
        XCTAssertTrue(client.isCancelled)
    }

    func testRefusedChannelReportsTheHTTPStatusAndOtherChannelsStillOpen() async throws {
        let (_, port) = try await endpoint { $0.refusals = [.exec: 4403, .files: 4429] }
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        for (kind, status) in [(ProviderChannelKind.exec, 403), (.files, 429)] {
            do {
                _ = try await within { try await link.open(kind) }
                XCTFail("应当被拒")
            } catch {
                XCTAssertEqual(error as? ProviderSocketError, .handshake(status: status))
            }
        }
        _ = try await within { try await link.open(.terminal) }
        await link.close()
    }

    // MARK: - 流控

    func testMessagesLargerThanTheWindowGoThroughBothWays() async throws {
        let (endpoint, port) = try await endpoint { $0.acceptWindow = 65536 }
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let files = try await within { try await link.open(.files) }
        let remoteFiles = try await within { await endpoint.opened.take() }
        let upload = bytes(3 << 20)
        try await within(10) { try await files.send(upload) }
        let received = try await within(10) { await remoteFiles.received.take() }
        XCTAssertEqual(received, .binary(upload), "比对方的窗口（64 KiB）大得多的消息也收得完：未完的各段收到就还")

        let screen = try await within { try await link.open(.screen) }
        let remoteScreen = try await within { await endpoint.opened.take() }
        let frame = bytes(3 << 20, seed: 7)
        let sending = Task { await remoteScreen.send(.binary(frame), segment: 65000) }
        let got = try await within(10) { try await screen.receive() }
        XCTAssertEqual(got, .binary(frame), "比本端窗口（1 MiB）大的一帧")
        await sending.value
        XCTAssertEqual(endpoint.violations, [], "从不超出对方给的额度、每段不超过 65000 字节")
        await link.close()
    }

    func testASlowReaderStallsOnlyItsOwnChannel() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let files = try await within { try await link.open(.files) }
        let remoteFiles = try await within { await endpoint.opened.take() }
        let terminal = try await within { try await link.open(.terminal) }
        let remoteTerminal = try await within { await endpoint.opened.take() }

        // 本端的上层不读 files：端点发 3 MiB，发到窗口用完就停。
        let chunk = bytes(256 * 1024)
        let flood = Task { for _ in 0..<12 { await remoteFiles.send(.binary(chunk)) } }
        try await within { await remoteFiles.stalled.take() }
        await remoteTerminal.send(.text("still here"))
        let note = try await within { try await terminal.receive() }
        XCTAssertEqual(note, .text("still here"), "别的通道照常")
        try await terminal.send("typed")
        let typed = try await within { await remoteTerminal.received.take() }
        XCTAssertEqual(typed, .text("typed"))
        // 没还的至多一个窗口（1 MiB）；还掉的只有收件箱满（1 MiB）之前拼着的那几段，至多再多一条消息（256 KiB）。
        XCTAssertLessThanOrEqual(remoteFiles.sentBytes, (2 << 20) + 256 * 1024, "发不完 3 MiB")
        for _ in 0..<12 {
            let message = try await within { try await files.receive() }
            XCTAssertEqual(message, .binary(chunk))
        }
        try await within { await flood.value }
        await link.close()
    }

    func testSendSuspendsWhenTheEndpointGrantsNoMoreCredit() async throws {
        let (endpoint, port) = try await endpoint {
            $0.acceptWindow = 65536
            $0.returnsCredit = false
        }
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let files = try await within { try await link.open(.files) }
        let remoteFiles = try await within { await endpoint.opened.take() }
        let terminal = try await within { try await link.open(.terminal) }
        let remoteTerminal = try await within { await endpoint.opened.take() }

        let upload = bytes(200 * 1024)
        let sending = Task { try await files.send(upload) }
        try await terminal.send("ls\n")
        let typed = try await within { await remoteTerminal.received.take() }
        XCTAssertEqual(typed, .text("ls\n"), "files 卡在流控上，终端不受影响")
        XCTAssertEqual(remoteFiles.received.snapshot.count, 0, "额度只够 64 KiB，200 KiB 的消息还没收完")

        endpoint.returnsCredit = true
        remoteFiles.release()
        try await within { try await sending.value }
        let got = try await within { await remoteFiles.received.take() }
        XCTAssertEqual(got, .binary(upload))
        XCTAssertEqual(endpoint.violations, [])
        await link.close()
    }

    func testInputGoesAheadOfABulkFileTransfer() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let files = try await within { try await link.open(.files) }
        _ = try await within { await endpoint.opened.take() }
        let input = try await within { try await link.open(.input) }
        let remoteInput = try await within { await endpoint.opened.take() }

        let payload = bytes(8 << 20)
        let bulk = Task { try await files.send(payload) }
        // 等第一段文件数据到了端点再按键：这时还有几百段排着。
        try await within {
            while !endpoint.dataLog.contains(where: { $0.channel == 1 }) { try await Task.sleep(for: .milliseconds(1)) }
        }
        try await input.send(#"{"t":"key","code":"KeyA","down":true}"#)
        _ = try await within { await remoteInput.received.take() }
        try await within(15) { try await bulk.value }

        let log = endpoint.dataLog
        let key = try XCTUnwrap(log.firstIndex { $0.channel == 2 })
        let lastFile = try XCTUnwrap(log.lastIndex { $0.channel == 1 })
        XCTAssertLessThan(key, lastFile, "键盘输入不排在 8 MiB 的文件后面")
        let fileSegmentsAfterKey = log[key...].filter { $0.channel == 1 }.count
        XCTAssertGreaterThan(fileSegmentsAfterKey, 100)
        await link.close()
    }

    // MARK: - 结束

    func testEndpointClosingAChannelDeliversWhatCameFirstThenTheCode() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let exec = try await within { try await link.open(.exec) }
        let remote = try await within { await endpoint.opened.take() }
        await remote.send(.text(#"{"t":"exit","code":0}"#))
        remote.close(code: 1000)
        let exit = try await within { try await exec.receive() }
        XCTAssertEqual(exit, .text(#"{"t":"exit","code":0}"#))
        do {
            _ = try await within { try await exec.receive() }
            XCTFail("通道已经关了")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: 1000))
        }
        do {
            try await exec.send("late")
            XCTFail("关了的通道发不出去")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: 1000))
        }

        let terminal = try await within { try await link.open(.terminal) }
        let remoteTerminal = try await within { await endpoint.opened.take() }
        terminal.close()
        let code = try await within { await remoteTerminal.closedByClient.take() }
        XCTAssertEqual(code, 1000)
        await link.close()
        let linkCode = try await within { await endpoint.linkClosedByClient.take() }
        XCTAssertEqual(linkCode, 1000)
    }

    func testLosingTheLinkEndsEveryChannel() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let ended = ProviderTestMailbox<Int?>()
        await link.setOnClose { ended.put($0) }
        let terminal = try await within { try await link.open(.terminal) }
        let files = try await within { try await link.open(.files) }
        let reading = Task { try await terminal.receive() }
        endpoint.dropAll()
        do {
            _ = try await within { try await reading.value }
            XCTFail("链路断了")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: nil), "按「没有关闭码就断了」处理")
        }
        do {
            try await files.send(Data([1]))
            XCTFail("链路断了")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: nil))
        }
        let code = try await within { await ended.take() }
        XCTAssertNil(code)
        do {
            _ = try await link.open(.exec)
            XCTFail("断了的链路开不了通道")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: nil))
        }
    }

    func testEndpointEndingTheSessionReportsItsCode() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let ended = ProviderTestMailbox<Int?>()
        await link.setOnClose { ended.put($0) }
        let terminal = try await within { try await link.open(.terminal) }
        endpoint.closeLinks(code: 4401)
        let code = try await within { await ended.take() }
        XCTAssertEqual(code, 4401, "路由器据此先续凭据再建链路")
        do {
            _ = try await within { try await terminal.receive() }
            XCTFail("链路断了")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: nil))
        }
    }

    func testOverrunningTheWindowIsAProtocolViolation() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let ended = ProviderTestMailbox<Int?>()
        await link.setOnClose { ended.put($0) }
        let files = try await within { try await link.open(.files) }
        let remote = try await within { await endpoint.opened.take() }
        // 本端给了 1 MiB 的窗口，上层不读就不还：第 17 条 65000 字节的消息就超了。
        // 完整的消息在上层取走之前不还额度。
        for _ in 0..<17 { remote.sendIgnoringCredit(Data(count: 65000)) }
        let told = try await within { await endpoint.linkClosedByClient.take() }
        XCTAssertEqual(told, 4400)
        _ = try await within { await ended.take() }
        // 没超出之前到齐的那 16 条照样交出来，之后才是「没有关闭码就断了」。
        let error = try await within { () -> ProviderSocketError? in
            for _ in 0..<17 {
                do { _ = try await files.receive() } catch { return error as? ProviderSocketError }
            }
            return nil
        }
        XCTAssertEqual(error, .closed(code: nil))
    }

    // MARK: - 对端作恶时内存有界

    func testAPingFloodFromAPeerThatDoesNotReadQueuesOnlyOnePong() async throws {
        let endpoint = ProviderTestEndpoint(tickets: ["ticket-a": ProviderTestEndpoint.secret()])
        addTeardownBlock { endpoint.stop() }
        let (link, client) = try await within { try await ProviderLinkFixture.memoryLink(to: endpoint) }
        let terminal = try await within { try await link.open(.terminal) }
        let remote = try await within { await endpoint.opened.take() }
        // 本端写出去的都没被接走：写到在途上限就停，之后的 PONG 只能排着。
        client.holdSends(true)
        endpoint.sendPings(20_000)
        await remote.send(.text("after the pings"))
        let marker = try await within(20) { try await terminal.receive() }
        XCTAssertEqual(marker, .text("after the pings"), "PING 之后的消息到了：前面的 PING 都处理过了")
        let queued = await link.queuedControlFrames
        XCTAssertLessThanOrEqual(queued, 2, "待发的 PONG 只留最新的一个")
        client.holdSends(false)
        await link.close()
    }

    func testEndlessEmptyMessagesAreAProtocolViolation() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        _ = try await within { try await link.open(.files) }
        let remote = try await within { await endpoint.opened.take() }
        // 空消息不占额度，上层又不读：条数到了上限就是协议错误。
        for _ in 0...ProviderLink.maxQueuedMessages { remote.sendIgnoringCredit(Data()) }
        let told = try await within(10) { await endpoint.linkClosedByClient.take() }
        XCTAssertEqual(told, 4400)
    }

    func testOnCloseAfterTheFactReportsThePeerCode() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let first = ProviderTestMailbox<Int?>()
        await link.setOnClose { first.put($0) }
        endpoint.closeLinks(code: 4409)
        let code = try await within { await first.take() }
        XCTAssertEqual(code, 4409)
        let late = ProviderTestMailbox<Int?>()
        await link.setOnClose { late.put($0) }
        let lateCode = try await within { await late.take() }
        XCTAssertEqual(lateCode, 4409, "已经关了再接上的也拿得到对端给的关闭码")
    }

    func testTCPMovesOnToTheNextResolvedAddress() async throws {
        let (endpoint, port) = try await endpoint()
        // 端点只在 127.0.0.1 上听：::1 上的那个连不上（拒绝连接），换下一个。
        let transport = try await within(10) {
            try await ProviderNetworkLinkDialer.connectTCP(addresses: ["::1", "127.0.0.1"], port: port)
        }
        let candidate = try await within {
            try await ProviderLinkHandshake.initiate(transport, endpoint: .tcp(host: "localhost", port: port, lan: true),
                                                     ticket: "ticket-a", secret: ProviderTestEndpoint.secret())
        }
        try await within { await endpoint.handshaken.take() }
        candidate.discard()
    }

    // MARK: - 保活

    func testKeepAlivePingsWhenIdleAndGivesUpAfterSilence() async throws {
        let (endpoint, port) = try await endpoint { $0.answersPings = false }
        let clock = ProviderTestClock()
        let link = try await within {
            try await ProviderLinkFixture.link(port: port, clock: { clock.now }, sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })
        }
        let ended = ProviderTestMailbox<Int?>()
        await link.setOnClose { ended.put($0) }
        try await within { await endpoint.pinged.take() }   // start 时立刻发的那个
        let terminal = try await within { try await link.open(.terminal) }

        clock.advance(10.5)
        try await within { await endpoint.pinged.take() }
        XCTAssertTrue(ended.snapshot.isEmpty, "10 秒没发过帧就发 PING，链路还在")

        clock.advance(15)
        _ = try await within { await ended.take() }
        do {
            _ = try await within { try await terminal.receive() }
            XCTFail("25 秒没收到任何帧，链路当作断了")
        } catch {
            XCTAssertEqual(error as? ProviderSocketError, .closed(code: nil))
        }
    }

    func testCancellingAReceiveReturnsPromptly() async throws {
        let (endpoint, port) = try await endpoint()
        let link = try await within { try await ProviderLinkFixture.link(port: port) }
        let terminal = try await within { try await link.open(.terminal) }
        _ = try await within { await endpoint.opened.take() }
        let reading = Task { try await terminal.receive() }
        reading.cancel()
        do {
            _ = try await within { try await reading.value }
            XCTFail("取消了")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await link.close()
    }
}

/// 可以拨的钟。
final class ProviderTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date()

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}
