import XCTest
@testable import uTerm

/// 记下画面通道交出来的事件与帧；`decodes` 决定每一帧算不算解出来了。
private final class RecordingSink: ProviderStreamSink, @unchecked Sendable {
    let events = ProviderTestMailbox<ProviderStreamEvent>()
    let frames = ProviderTestMailbox<ProviderVideoFrame>()
    private let lock = NSLock()
    private var failing: Set<UInt32> = []

    func fail(_ seq: UInt32) { lock.withLock { _ = failing.insert(seq) } }

    func stream(_ event: ProviderStreamEvent) async { events.put(event) }

    func stream(frame: ProviderVideoFrame) async -> Bool {
        frames.put(frame)
        return !lock.withLock { failing.contains(frame.seq) }
    }

    /// 跳过中间的事件，等到满足条件的那个。
    func wait(for match: @escaping @Sendable (ProviderStreamEvent) -> Bool) async -> ProviderStreamEvent {
        while true {
            let event = await events.take()
            if match(event) { return event }
        }
    }
}

final class ProviderScreenStreamTests: XCTestCase {
    /// 一份只有 SPS / PPS 各一个字节的 avcC，够让客户端取出参数集。
    private let record = Data([1, 100, 0, 32, 0xFF, 0xE1, 0, 1, 0x67, 1, 0, 1, 0x68]).base64EncodedString()

    private func config(epoch: UInt16, codec: String = "h264") -> Data {
        ProviderTestFixture.jsonFrame(type: 2, epoch: epoch, [
            "codec": codec, "description": record, "codedWidth": 640, "codedHeight": 400,
        ])
    }

    private func video(seq: UInt32, epoch: UInt16 = 1, key: Bool = false) -> Data {
        ProviderTestFixture.frame(type: 3, flags: key ? 1 : 0, epoch: epoch, seq: seq, capture: 1000, payload: Data([1, 2, 3]))
    }

    private struct Harness {
        var stream: ProviderScreenStream
        var sink: RecordingSink
        var broker: ProviderFakeBroker
        var connector: ProviderFakeConnector
        var task: Task<Void, Never>
    }

    private func start(_ steps: [ProviderFakeConnector.Step], broker: ProviderFakeBroker = ProviderFakeBroker(),
                       options: ProviderStreamOptions = .init()) -> Harness {
        let sink = RecordingSink()
        let connector = ProviderFakeConnector(steps)
        let lease = ProviderSessionLease(broker: broker, targetID: "mac_1", channels: [.screen, .input])
        let stream = ProviderScreenStream(lease: lease, opener: ProviderRouter(lease: lease, connector: connector), options: options, sink: sink, sleep: providerTestSleep)
        let task = Task { await stream.run() }
        addTeardownBlock {
            await stream.shutdown()
            task.cancel()
            await lease.end()
        }
        return Harness(stream: stream, sink: sink, broker: broker, connector: connector, task: task)
    }

    func testHandshakeThenFramesAreAcknowledgedAfterTheyAreHandled() async throws {
        let socket = ProviderFakeSocket()
        let harness = start([.socket(socket)], options: .init(box: .init(width: 1280, height: 800), maxFps: 30))

        let start = try await within { await socket.expect("start") }
        XCTAssertEqual(start["protocol"] as? Int, 1)
        XCTAssertEqual(start["codecs"] as? [String], ["hevc", "h264"], "不列 jpeg：这个客户端不解它")
        XCTAssertEqual(start["maxFps"] as? Int, 30)
        XCTAssertEqual(start["box"] as? [String: Int], ["w": 1280, "h": 800])
        XCTAssertEqual(harness.connector.subprotocols, [["uterm.ticket", "ticket-1"]], "凭据原样作为子协议提出")
        XCTAssertEqual(harness.connector.connected.map(\.absoluteString), ["wss://console.example.com/screen"])

        socket.feed(ProviderTestFixture.jsonFrame(type: 1, ["codecs": ["h264"]]))
        socket.feed(config(epoch: 1))
        socket.feed(video(seq: 1, key: true))
        let frame = try await within { await harness.sink.frames.take() }
        XCTAssertEqual(frame.seq, 1)
        XCTAssertTrue(frame.isKeyframe)
        XCTAssertEqual(frame.codec, .h264)
        XCTAssertEqual(frame.parameterSets, [Data([0x67]), Data([0x68])])
        XCTAssertEqual([frame.codedWidth, frame.codedHeight], [640, 400])
        let ack = try await within { await socket.expect("ack") }
        XCTAssertEqual(ack["seq"] as? Int, 1)
        _ = try await within { await harness.sink.wait { $0 == .streaming } }
    }

    func testAFrameThatDoesNotDecodeIsStillAcknowledgedAndAKeyframeIsAskedForOnce() async throws {
        let socket = ProviderFakeSocket()
        let harness = start([.socket(socket)])
        _ = try await within { await socket.expect("start") }
        harness.sink.fail(2)
        socket.feed(config(epoch: 1))
        socket.feed(video(seq: 1, key: true))
        socket.feed(video(seq: 2))
        socket.feed(video(seq: 3))
        socket.feed(video(seq: 4, key: true))
        socket.feed(ProviderTestFixture.jsonFrame(type: 5, [:]))

        var acks: [Int] = []
        var keys = 0
        while acks.count < 4 {
            let object = ProviderTestMessage(try await within { await socket.sent.take() })
            if object["t"] as? String == "ack" { acks.append(object["seq"] as? Int ?? 0) }
            if object["t"] as? String == "key" { keys += 1 }
        }
        XCTAssertEqual(acks, [1, 2, 3, 4], "丢掉的帧同样要确认，否则确认窗口被它们占着")
        XCTAssertEqual(keys, 1)
        // 等关键帧期间的增量帧不交给解码器：参考链已经断了。
        var seen: [UInt32] = []
        for _ in 0..<3 { seen.append(try await within { await harness.sink.frames.take() }.seq) }
        XCTAssertEqual(seen, [1, 2, 4])
    }

    func testFramesOfAnOlderConfigAreAcknowledgedButNotDecoded() async throws {
        let socket = ProviderFakeSocket()
        let harness = start([.socket(socket)])
        _ = try await within { await socket.expect("start") }
        socket.feed(config(epoch: 1))
        socket.feed(video(seq: 1, epoch: 1, key: true))
        socket.feed(config(epoch: 2))
        socket.feed(video(seq: 2, epoch: 1))
        socket.feed(video(seq: 3, epoch: 2, key: true))

        var acks: [Int] = []
        while acks.count < 3 {
            let object = ProviderTestMessage(try await within { await socket.sent.take() })
            XCTAssertNotEqual(object["t"] as? String, "key", "旧编码会话的帧不值得要一个关键帧")
            if object["t"] as? String == "ack" { acks.append(object["seq"] as? Int ?? 0) }
        }
        XCTAssertEqual(acks, [1, 2, 3])
        var seen: [UInt16] = []
        for _ in 0..<2 { seen.append(try await within { await harness.sink.frames.take() }.epoch) }
        XCTAssertEqual(seen, [1, 2])
    }

    func testLifetimeCloseRenewsAndReconnectsWithTheNewCredential() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let harness = start([.socket(first), .socket(second)])
        _ = try await within { await first.expect("start") }
        first.feed(.text(#"{"t":"unavailable","code":"client_timeout","cause":"lifetime","message":"bye"}"#))
        first.finish(code: 4408)

        _ = try await within { await second.expect("start") }
        XCTAssertEqual(harness.broker.calls, ["open", "renew"])
        XCTAssertEqual(harness.connector.subprotocols.map(\.last), ["ticket-1", "ticket-2"])
    }

    func testRejectedCredentialIsRenewedOnceThenGivenUp() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let harness = start([.socket(first), .socket(second)])
        _ = try await within { await first.expect("start") }
        first.finish(code: 4401)
        _ = try await within { await second.expect("start") }
        second.finish(code: 4401)

        let stopped = try await within { await harness.sink.wait { if case .stopped = $0 { return true } else { return false } } }
        XCTAssertEqual(stopped, .stopped(.credentialRejected, notice: nil))
        XCTAssertEqual(harness.broker.calls, ["open", "renew"])
        await harness.task.value
    }

    func testBusyAndGoneStopWithoutReconnecting() async throws {
        for (code, reason) in [(4429, ProviderStopReason.busy), (4404, .targetGone), (4409, .targetGone),
                               (4510, .needsAdmin), (4511, .captureUnavailable), (4400, .failed)] {
            let socket = ProviderFakeSocket()
            let harness = start([.socket(socket)])
            _ = try await within { await socket.expect("start") }
            socket.feed(.text(#"{"t":"unavailable","code":"x","message":"why"}"#))
            socket.finish(code: code)
            let stopped = try await within { await harness.sink.wait { if case .stopped = $0 { return true } else { return false } } }
            XCTAssertEqual(stopped, .stopped(reason, notice: ProviderStreamNotice(code: "x", message: "why")), "\(code)")
            await harness.task.value
            XCTAssertEqual(harness.connector.subprotocols.count, 1, "\(code) 不重连")
        }
    }

    func testEncoderUnavailableDropsThatCodecAndStopsWhenNoneIsLeft() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let harness = start([.socket(first), .socket(second)])
        _ = try await within { await first.expect("start") }
        first.feed(config(epoch: 1, codec: "hevc"))
        first.feed(.text(#"{"t":"unavailable","code":"helper_failed","helperCode":"encoder_unavailable"}"#))
        first.finish(code: 4500)

        let restart = try await within { await second.expect("start") }
        XCTAssertEqual(restart["codecs"] as? [String], ["h264"])
        second.feed(config(epoch: 1, codec: "h264"))
        second.feed(.text(#"{"t":"unavailable","code":"helper_failed","helperCode":"encoder_unavailable"}"#))
        second.finish(code: 4500)
        let stopped = try await within { await harness.sink.wait { if case .stopped = $0 { return true } else { return false } } }
        XCTAssertEqual(stopped, .stopped(.noCodec, notice: nil))
    }

    func testAbnormalCloseBacksOffAndReconnects() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let harness = start([.socket(first), .refuse(nil), .socket(second)])
        _ = try await within { await first.expect("start") }
        first.finish(code: nil)
        _ = try await within { await second.expect("start") }
        XCTAssertEqual(harness.broker.calls, ["open"], "凭据还没到期，重连不必续")
        XCTAssertEqual(harness.connector.subprotocols.count, 3)
    }

    func testPauseIsRepeatedOnTheNextConnectionAndAPausedCloseWaitsForTheUser() async throws {
        let first = ProviderFakeSocket(), second = ProviderFakeSocket()
        let harness = start([.socket(first), .socket(second)])
        _ = try await within { await first.expect("start") }
        await harness.stream.setPaused(true)
        _ = try await within { await first.expect("pause") }
        first.feed(.text(#"{"t":"unavailable","code":"client_timeout","cause":"paused"}"#))
        first.finish(code: 4408)
        _ = try await within { await harness.sink.wait { $0 == .waitingForResume } }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.connector.subprotocols.count, 1, "暂停着就不重连")

        await harness.stream.setPaused(false)
        _ = try await within { await second.expect("start") }
    }

    func testControlMessagesAndRefreshCoalescing() async throws {
        let socket = ProviderFakeSocket()
        let harness = start([.socket(socket)])
        _ = try await within { await socket.expect("start") }
        await harness.stream.resize(.init(width: 800, height: 600))
        await harness.stream.resize(.init(width: 800, height: 600))
        await harness.stream.setFrameRate(120)
        await harness.stream.noteInput()
        await harness.stream.noteInput()
        await harness.stream.noteInput()
        await harness.stream.setPaused(true)

        var sent: [String] = []
        while true {
            let object = ProviderTestMessage(try await within { await socket.sent.take() })
            sent.append(object["t"] as? String ?? "")
            if sent.last == "pause" { break }
        }
        XCTAssertEqual(sent, ["resize", "fps", "refresh", "pause"], "尺寸没变不重发；连着的输入只发一条 refresh")
    }

    func testLatencyMeterUsesTheShortestRoundTripForTheClockOffset() {
        var meter = ProviderLatencyMeter()
        XCTAssertEqual(meter.pingIfDue(now: 100), 1)
        XCTAssertNil(meter.pingIfDue(now: 101), "两秒一次")
        meter.frameShown(captureMicros: 600_000_000, now: 100.2)
        XCTAssertNil(meter.reportIfDue(now: 102), "时钟差还没估出来：不报")

        // 对方的时钟比本机快 500 秒。第一次往返 200 ms，其中回程多堵了 100 ms：估出来的差偏了 50 ms。
        meter.pong(id: 1, serverMicros: 600_050_000, now: 100.2)
        // 第二次往返 20 ms，两程对称：估得准，之后以它为准。
        XCTAssertEqual(meter.pingIfDue(now: 102), 2)
        meter.pong(id: 2, serverMicros: 602_010_000, now: 102.02)
        meter.pong(id: 2, serverMicros: 999, now: 103)
        meter.pong(id: 9, serverMicros: 999, now: 103)

        // 在对方的 602.5 秒取的帧，本机 102.56 秒解出来：60 ms。
        meter.frameShown(captureMicros: 602_500_000, now: 102.56)
        meter.frameShown(captureMicros: 602_600_000, now: 102.64)
        meter.frameShown(captureMicros: 602_700_000, now: 102.90)
        meter.frameShown(captureMicros: 0, now: 103)
        meter.frameShown(captureMicros: 1, now: 103)
        let measure = meter.reportIfDue(now: 103.1)
        XCTAssertEqual(measure?.latency, RemoteDesktopLatency(p50Millis: 60, p95Millis: 200))
        XCTAssertEqual(measure?.roundTripMillis, 20)
        XCTAssertNil(meter.reportIfDue(now: 105), "报过就清空，没有新帧不再报")

        // 本机时钟比估的快了一点：算出负数当 0。
        meter.frameShown(captureMicros: 604_000_000, now: 103.99)
        XCTAssertEqual(meter.reportIfDue(now: 105)?.latency?.p50Millis, 0)
    }

    func testPingFollowsTheFirstFrameAndThePongTurnsCaptureTimesIntoLatency() async throws {
        let socket = ProviderFakeSocket()
        let harness = start([.socket(socket)])
        _ = try await within { await socket.expect("start") }
        socket.feed(config(epoch: 1))
        socket.feed(video(seq: 1, key: true))
        let ping = try await within { await socket.expect("ping") }
        let id = try XCTUnwrap(ping["id"] as? Int)
        let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        socket.feed(ProviderTestFixture.jsonFrame(type: 7, ["id": id, "us": now]))
        socket.feed(ProviderTestFixture.frame(type: 3, epoch: 1, seq: 2, capture: now - 40_000, payload: Data([1, 2, 3])))
        let event = try await within { await harness.sink.wait { if case .measured = $0 { return true } else { return false } } }
        guard case .measured(let measure) = event, let latency = measure.latency else { return XCTFail("\(event)") }
        XCTAssertGreaterThanOrEqual(latency.p50Millis, 35)
        XCTAssertLessThan(latency.p50Millis, 2000, "40 ms 之前取的帧，加上这台机器跑测试的耗时")
        XCTAssertNotNil(measure.roundTripMillis)
    }

    func testErrorsOpeningTheSessionAreSortedIntoStopOrRetry() async throws {
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .needsAuthorization), .needsAuthorization)
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .needsNewerApp), .needsNewerApp)
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .rejected(status: 400, code: "UNSUPPORTED_TRANSPORT", message: "", retryAfter: nil)), .needsNewerApp)
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .rejected(status: 429, code: "SESSION_LIMIT_REACHED", message: "", retryAfter: nil)), .busy)
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .rejected(status: 404, code: "TARGET_NOT_FOUND", message: "", retryAfter: nil)), .targetGone)
        XCTAssertEqual(ProviderScreenStream.stopReason(for: .rejected(status: 403, code: "FORBIDDEN", message: "", retryAfter: nil)), .targetGone)
        XCTAssertNil(ProviderScreenStream.stopReason(for: .rejected(status: 503, code: "TARGET_UNAVAILABLE", message: "", retryAfter: nil)))
        XCTAssertNil(ProviderScreenStream.stopReason(for: .rejected(status: 429, code: "RATE_LIMITED", message: "", retryAfter: 3)))
        XCTAssertNil(ProviderScreenStream.stopReason(for: .unreachable("offline")))
        XCTAssertNil(ProviderScreenStream.stopReason(for: .deviceLocked), "本机锁着：退避着等解锁，不停下要人重新授权")

        let broker = ProviderFakeBroker()
        broker.openError = .rejected(status: 429, code: "SESSION_LIMIT_REACHED", message: "", retryAfter: nil)
        let harness = start([], broker: broker)
        let stopped = try await within { await harness.sink.wait { if case .stopped = $0 { return true } else { return false } } }
        XCTAssertEqual(stopped, .stopped(.busy, notice: nil))
        XCTAssertTrue(harness.connector.subprotocols.isEmpty)
    }

    func testReconnectTableAndBackoff() {
        func after(_ code: Int?, cause: String? = nil, helper: String? = nil, retried: Bool = false) -> ProviderReconnect {
            ProviderReconnect.after(closeCode: code, notice: ProviderStreamNotice(cause: cause, helperCode: helper), credentialRetried: retried)
        }
        XCTAssertEqual(after(4401), .afterRenew)
        XCTAssertEqual(after(4401, retried: true), .stop(.credentialRejected))
        XCTAssertEqual(after(4408, cause: "lifetime"), .afterRenew)
        XCTAssertEqual(after(4408, cause: "paused"), .whenResumed)
        XCTAssertEqual(after(4408), .backoff)
        XCTAssertEqual(after(4500), .backoff)
        XCTAssertEqual(after(4500, helper: "encoder_unavailable"), .withoutCurrentCodec)
        XCTAssertEqual(after(4502), .backoff)
        XCTAssertEqual(after(4503), .backoff)
        XCTAssertEqual(after(1011), .backoffLimited)
        XCTAssertEqual(after(1001), .now)
        XCTAssertEqual(after(1000), .backoff)
        XCTAssertEqual(after(nil), .backoff, "没有关闭码就断了")
        XCTAssertEqual(after(4999), .backoff, "不认识的关闭码")

        var backoff = ProviderBackoff()
        XCTAssertEqual((0..<8).map { _ in backoff.next() }, [1, 2, 4, 8, 16, 30, 30, 30])
        backoff.reset()
        XCTAssertEqual(backoff.next(), 1)
    }
}

final class ProviderSessionLeaseTests: XCTestCase {
    func testGrantIsReusedUntilItIsAboutToExpireAndConcurrentCallersShareOneRequest() async throws {
        let broker = ProviderFakeBroker()
        let lease = ProviderSessionLease(broker: broker, targetID: "mac_1", channels: [.screen, .input])
        async let a = lease.grant()
        async let b = lease.grant()
        let (first, second) = try await (a, b)
        XCTAssertEqual(first, second)
        _ = try await lease.grant()
        XCTAssertEqual(broker.calls, ["open"])

        try await lease.renew()
        XCTAssertEqual(broker.calls, ["open", "renew"])
        await lease.end()
        XCTAssertEqual(broker.calls.last, "end")
        do {
            _ = try await lease.grant()
            XCTFail("结束之后不再发凭据")
        } catch {
            XCTAssertEqual(error as? ProviderError, .canceled)
        }
    }

    func testAlmostExpiredGrantIsRenewedAndAVanishedSessionIsReopened() async throws {
        let broker = ProviderFakeBroker()
        broker.grantLifetime = 10
        let lease = ProviderSessionLease(broker: broker, targetID: "mac_1", channels: [.screen, .input])
        let opened = try await lease.grant()
        _ = try await lease.grant()
        XCTAssertEqual(broker.calls, ["open", "renew"], "所剩不足 30 秒就先续")

        broker.renewError = .rejected(status: 404, code: "SESSION_NOT_FOUND", message: "", retryAfter: nil)
        let reopened = try await lease.grant()
        XCTAssertEqual(broker.calls, ["open", "renew", "renew!", "open"])
        XCTAssertNotEqual(reopened.session, opened.session, "续不上（会话已因没有续而结束）就重新打开一个")
    }

    func testKeepAliveRenewsAtTwoThirdsOfTheValidity() async throws {
        let broker = ProviderFakeBroker()
        broker.grantLifetime = 300
        let slept = ProviderTestMailbox<TimeInterval>()
        let lease = ProviderSessionLease(broker: broker, targetID: "mac_1", channels: [.screen, .input], sleep: { delay in
            slept.put(delay)
            try await Task.sleep(for: .milliseconds(5))
        })
        _ = try await lease.grant()
        await lease.setKeepingAlive(true)
        let delay = try await within { await slept.take() }
        XCTAssertEqual(delay, 200, accuracy: 2)
        _ = try await within { await slept.take() }
        XCTAssertEqual(broker.calls.prefix(2), ["open", "renew"])
        await lease.setKeepingAlive(false)
        await lease.end()
    }
}
