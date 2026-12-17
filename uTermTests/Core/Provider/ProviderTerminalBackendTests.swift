import Foundation
import XCTest
@testable import uTerm

/// `terminal-v1`（协议第 10 节）的客户端：按协议喂消息，看发出去的字节、交给终端的输出、结束与重连。
final class ProviderTerminalBackendTests: XCTestCase {

    private func makeBackend(_ opener: ProviderChannelFakeOpener, terminal: String? = nil,
                             options: ProviderTerminalBackend.Options = .init()) -> ProviderTerminalBackend {
        ProviderTerminalBackend(opener: opener, terminal: terminal, options: options, sleep: providerTestSleep)
    }

    private func hello(_ socket: ProviderChannelFakeSocket, terminal: String = "t1", offset: Int = 0, end: Int = 0,
                       detachSeconds: Int = 60) {
        socket.feed(json: ["t": "hello", "terminal": terminal, "offset": offset, "end": end, "detachSeconds": detachSeconds])
    }

    /// 开一个新终端并接上。返回第一条连接。
    private func connected(_ backend: ProviderTerminalBackend, _ opener: ProviderChannelFakeOpener,
                           detachSeconds: Int = 60) async throws -> ProviderChannelFakeSocket {
        let socket = ProviderChannelFakeSocket()
        opener.provide(.socket(socket))
        async let connecting: Void = backend.connect()
        _ = await socket.expect("start")
        hello(socket, detachSeconds: detachSeconds)
        try await connecting
        return socket
    }

    // MARK: - 开与接

    func testNewTerminalStartCarriesSizeAndEnvironmentAndConnectReturnsOnHello() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener, options: .init(cwd: "/srv"))
        await backend.resize(cols: 100, rows: 30)
        let socket = ProviderChannelFakeSocket()
        opener.provide(.socket(socket))
        async let connecting: Void = backend.connect()
        let start = await socket.expect("start")
        XCTAssertEqual(start["protocol"] as? Int, 1)
        XCTAssertEqual(start["cols"] as? Int, 100)
        XCTAssertEqual(start["rows"] as? Int, 30)
        XCTAssertEqual(start["cwd"] as? String, "/srv")
        XCTAssertEqual((start["env"] as? [String: String])?["COLORTERM"], "truecolor")
        XCTAssertNil(start["terminal"])
        XCTAssertNil(start["from"])
        hello(socket, terminal: "term-7")
        try await connecting
        XCTAssertEqual(backend.terminal, "term-7")
        XCTAssertTrue(backend.hasAttachedToHostSession)

        let reader = ProviderOutputReader(backend.outputItems)
        socket.feed(Data("prompt$ ".utf8))
        let first = await reader.next()
        XCTAssertEqual(first, .bytes(Data("prompt$ ".utf8)))
    }

    func testReattachSendsTerminalWithoutFromAndReplayIsHistorySplitMidMessage() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener, terminal: "t1", options: .init(cwd: "/ignored", command: "top"))
        let socket = ProviderChannelFakeSocket()
        opener.provide(.socket(socket))
        async let connecting: Void = backend.connect()
        let start = await socket.expect("start")
        XCTAssertEqual(start["terminal"] as? String, "t1")
        XCTAssertNil(start["from"], "新后端接回时不带 from：从服务端最早还留着的字节开始")
        XCTAssertNil(start["cwd"])
        XCTAssertNil(start["command"])
        XCTAssertNil(start["env"])
        hello(socket, offset: 100, end: 105)
        try await connecting

        let reader = ProviderOutputReader(backend.outputItems)
        socket.feed(Data("HHHHHLLL".utf8))
        let history = await reader.next()
        let live = await reader.next()
        XCTAssertEqual(history, .history(Data("HHHHH".utf8)))
        XCTAssertEqual(live, .bytes(Data("LLL".utf8)))
    }

    // MARK: - 断开与接回

    func testDropReconnectsFromReceivedOffsetAndReplaysAsHistory() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        let reader = ProviderOutputReader(backend.outputItems)
        var states = backend.reconnecting.makeAsyncIterator()
        first.feed(Data("12345".utf8))
        _ = await reader.next()

        first.finish(code: nil)
        let reconnecting = await states.next()
        XCTAssertEqual(reconnecting, true)
        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        let start = await second.expect("start")
        XCTAssertEqual(start["terminal"] as? String, "t1")
        XCTAssertEqual(start["from"] as? Int, 5)
        hello(second, offset: 5, end: 8)
        second.feed(Data("xyzw".utf8))
        let history = await reader.next()
        let live = await reader.next()
        XCTAssertEqual(history, .history(Data("xyz".utf8)))
        XCTAssertEqual(live, .bytes(Data("w".utf8)))
        let back = await states.next()
        XCTAssertEqual(back, false)
    }

    func testGapAfterReconnectResetsScreenFirst() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        let reader = ProviderOutputReader(backend.outputItems)
        first.feed(Data("12345".utf8))
        _ = await reader.next()
        first.finish(code: nil)

        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        _ = await second.expect("start")
        hello(second, offset: 50, end: 50)
        guard case .history(let reset)? = await reader.next() else { return XCTFail("缺口之前没有复位") }
        XCTAssertTrue(reset.starts(with: TerminalReset.bytes))
        XCTAssertGreaterThan(reset.count, TerminalReset.bytes.count, "缺了一段要说一声")
        second.feed(Data("new".utf8))
        let live = await reader.next()
        XCTAssertEqual(live, .bytes(Data("new".utf8)))
    }

    func testRewoundOffsetResetsScreenAndShowsEverythingAgain() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        let reader = ProviderOutputReader(backend.outputItems)
        first.feed(Data("12345".utf8))
        _ = await reader.next()
        first.finish(code: nil)

        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        _ = await second.expect("start")
        hello(second, offset: 3, end: 5)
        let reset = await reader.next()
        XCTAssertEqual(reset, .history(TerminalReset.bytes))
        second.feed(Data("45".utf8))
        let replayed = await reader.next()
        XCTAssertEqual(replayed, .history(Data("45".utf8)))
    }

    func testTerminalFailedToStartIsReportedNotRetried() async throws {
        let socket = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.socket(socket)])
        let backend = makeBackend(opener)
        async let connecting: Void = backend.connect()
        _ = await socket.expect("start")
        socket.feed(json: ["t": "unavailable", "code": "terminal_failed", "message": "no pty"])
        socket.finish(code: 4500)
        do {
            try await connecting
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .startFailed(.terminal, detail: "no pty"))
        }
        XCTAssertEqual(opener.openCount, 1)
    }

    func testInputDuringDisconnectIsDroppedNotReplayed() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        var states = backend.reconnecting.makeAsyncIterator()
        first.finish(code: nil)
        _ = await states.next()
        await backend.write(Data("lost".utf8))

        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        _ = await second.expect("start")
        hello(second, offset: 0, end: 0)
        _ = await states.next()
        await backend.write(Data("kept".utf8))
        let sent = await second.next()
        XCTAssertEqual(sent.binary, Data("kept".utf8), "断开期间的输入不攒、不补发")
    }

    func testInputAndResizeKeepOrderAndLargeInputIsSplit() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        await backend.write(Data("a".utf8))
        await backend.resize(cols: 90, rows: 20)
        await backend.write(Data(repeating: 0x62, count: 70_000))
        let first = await socket.next()
        let resize = await socket.next()
        let big1 = await socket.next()
        let big2 = await socket.next()
        XCTAssertEqual(first.binary, Data("a".utf8))
        XCTAssertEqual(resize.textFields?.type, "resize")
        XCTAssertEqual(resize.textFields?["cols"] as? Int, 90)
        XCTAssertEqual(resize.textFields?["rows"] as? Int, 20)
        XCTAssertEqual(big1.binary?.count, 64 * 1024)
        XCTAssertEqual(big2.binary?.count, 70_000 - 64 * 1024)
    }

    func testLifetimeCloseRenewsAndReconnectsImmediately() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        first.feed(json: ["t": "unavailable", "code": "client_timeout", "cause": "lifetime"])
        first.finish(code: 4408)
        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        _ = await second.expect("start")
        XCTAssertEqual(opener.renewCount, 1)
    }

    func testCredentialRejectedTwiceStopsForAttentionAndRetryReattaches() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        var attention = backend.attention.makeAsyncIterator()
        first.finish(code: 4401)
        // 续一次再连，仍被拒：停下等用户。
        opener.provide(.refuse(401))
        let reason = await attention.next()
        XCTAssertEqual(reason ?? nil, ProviderChannelError.stopped(.credentialRejected, detail: nil).localizedDescription)
        XCTAssertEqual(opener.renewCount, 1)
        XCTAssertFalse(backend.hostSessionHasEnded)

        let third = ProviderChannelFakeSocket()
        opener.provide(.socket(third))
        await backend.retryAfterAttention()
        let start = await third.expect("start")
        XCTAssertEqual(start["terminal"] as? String, "t1")
    }

    func testDisconnectEndsTerminalWhenDetachSecondsIsZero() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener, detachSeconds: 0)
        socket.finish(code: nil)
        for await _ in backend.exitStream {}
        XCTAssertTrue(backend.hostSessionHasEnded)
        XCTAssertEqual(opener.openCount, 1, "断开即结束的终端不重连")
    }

    // MARK: - 结束

    func testExitEndsTheTerminal() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        socket.feed(json: ["t": "exit", "code": 0])
        socket.finish(code: 1000)
        for await _ in backend.exitStream {}
        XCTAssertTrue(backend.hostSessionHasEnded)
        XCTAssertEqual(opener.openCount, 1)
    }

    func testTerminalGoneEndsWithoutReconnect() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        socket.finish(code: nil)
        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        _ = await second.expect("start")
        second.feed(json: ["t": "unavailable", "code": "terminal_gone"])
        second.finish(code: 4404)
        for await _ in backend.exitStream {}
        XCTAssertTrue(backend.hostSessionHasEnded)
        XCTAssertEqual(opener.openCount, 2)
    }

    func testSupersededDisconnectsWithoutReconnectingOrEndingTerminal() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        socket.feed(json: ["t": "unavailable", "code": "superseded"])
        socket.finish(code: 4409)
        for await _ in backend.exitStream {}
        XCTAssertFalse(backend.hostSessionHasEnded, "终端还在，只是在别处接上了")
        XCTAssertEqual(opener.openCount, 1)
    }

    func testFirstConnectRefusedWith403Throws() async throws {
        let opener = ProviderChannelFakeOpener([.refuse(403)])
        let backend = makeBackend(opener)
        do {
            try await backend.connect()
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .stopped(.targetGone, detail: nil))
        }
        for await _ in backend.exitStream {}
    }

    func testReattachingAGoneTerminalThrowsAndMarksEnded() async throws {
        let socket = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.socket(socket)])
        let backend = makeBackend(opener, terminal: "old")
        async let connecting: Void = backend.connect()
        _ = await socket.expect("start")
        socket.feed(json: ["t": "unavailable", "code": "terminal_gone"])
        socket.finish(code: 4404)
        do {
            try await connecting
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .terminalGone)
        }
        XCTAssertTrue(backend.hostSessionHasEnded)
    }

    func testHandshake404IsTargetGoneNotTerminalGone() async throws {
        // 握手阶段还没发 `start`，服务端不知道要哪个终端：404 只能是目标没了。
        let opener = ProviderChannelFakeOpener([.refuse(404)])
        let backend = makeBackend(opener, terminal: "t1")
        do {
            try await backend.connect()
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .stopped(.targetGone, detail: nil))
        }
        XCTAssertFalse(backend.hostSessionHasEnded)
    }

    func testHandshake404WhileReconnectingStopsForAttentionWithoutEndingTerminal() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        var attention = backend.attention.makeAsyncIterator()
        first.finish(code: nil)
        opener.provide(.refuse(404))
        let reason = await attention.next()
        XCTAssertEqual(reason ?? nil, ProviderChannelError.stopped(.targetGone, detail: nil).localizedDescription)
        XCTAssertFalse(backend.hostSessionHasEnded)
        await backend.close()
    }

    func testFirstConnectRetriesTransientFailuresThenGivesUp() async throws {
        let opener = ProviderChannelFakeOpener([.refuse(503), .refuse(503), .refuse(503), .refuse(503), .refuse(503)])
        let backend = makeBackend(opener)
        do {
            try await backend.connect()
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .disconnected)
        }
        XCTAssertEqual(opener.openCount, ProviderTerminalBackend.firstAttachWaits + 1)
    }

    func testCloseSendsTerminate() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        async let closing: Void = backend.close()
        _ = await socket.expect("terminate")
        socket.feed(json: ["t": "exit", "code": 0])
        socket.finish(code: 1000)
        await closing
        for await _ in backend.exitStream {}
    }

    // MARK: - 探活与前台

    func testLostInterfaceDropsAndReconnects() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let first = try await connected(backend, opener)
        await backend.recheckAfterDisruption(lostInterface: true)
        await first.waitClosed()
        let second = ProviderChannelFakeSocket()
        opener.provide(.socket(second))
        let start = await second.expect("start")
        XCTAssertEqual(start["terminal"] as? String, "t1")
    }

    func testFailedPingClosesConnection() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        socket.failPings()
        let alive = await backend.verifyConnectionAlive()
        XCTAssertFalse(alive)
        XCTAssertTrue(socket.isClosed)
    }

    func testStateMessagesAnswerForegroundQueries() async throws {
        let opener = ProviderChannelFakeOpener()
        let backend = makeBackend(opener)
        let socket = try await connected(backend, opener)
        let unknown = await backend.foregroundActivity()
        XCTAssertEqual(unknown, .unknown)
        let reader = ProviderOutputReader(backend.outputItems)
        socket.feed(json: ["t": "state", "busy": true, "cwd": "/srv"])
        socket.feed(Data("x".utf8))
        _ = await reader.next()
        let busy = await backend.foregroundActivity()
        let dirs = await backend.foregroundDirectories()
        XCTAssertEqual(busy, .running(nil))
        XCTAssertEqual(dirs, RemoteForegroundDirectories(workingDirectory: "/srv", home: nil))
        socket.feed(json: ["t": "state", "busy": false, "home": "/home/u"])
        socket.feed(Data("y".utf8))
        _ = await reader.next()
        let idle = await backend.foregroundActivity()
        let both = await backend.foregroundDirectories()
        XCTAssertEqual(idle, .idle)
        XCTAssertEqual(both, RemoteForegroundDirectories(workingDirectory: "/srv", home: "/home/u"))
    }
}

/// 输出流的记账，单独核对各种边界。
final class ProviderTerminalStreamTests: XCTestCase {
    func testNewTerminalHasNoHistory() {
        var stream = ProviderTerminalStream()
        XCTAssertEqual(stream.begin(offset: 0, end: 0), .continuous)
        XCTAssertEqual(stream.take(Data("ab".utf8)), .init(history: Data(), live: Data("ab".utf8)))
        XCTAssertEqual(stream.from, 2)
    }

    func testHistoryEndInsideMessage() {
        var stream = ProviderTerminalStream()
        _ = stream.begin(offset: 10, end: 13)
        XCTAssertEqual(stream.take(Data("ab".utf8)), .init(history: Data("ab".utf8), live: Data()))
        XCTAssertEqual(stream.take(Data("cde".utf8)), .init(history: Data("c".utf8), live: Data("de".utf8)))
        XCTAssertEqual(stream.from, 15)
    }

    func testOffsetDifferentFromWantedNeedsReset() {
        var stream = ProviderTerminalStream()
        _ = stream.begin(offset: 0, end: 0)
        _ = stream.take(Data("abcde".utf8))
        XCTAssertEqual(stream.begin(offset: 5, end: 5), .continuous)
        XCTAssertEqual(stream.begin(offset: 9, end: 9), .gap)
        XCTAssertEqual(stream.from, 9)
        // 服务端按自己的 end 从前面一点给：整段重新显示（复位之后），不丢。
        XCTAssertEqual(stream.begin(offset: 7, end: 9), .rewound)
        XCTAssertEqual(stream.take(Data("hij".utf8)), .init(history: Data("hi".utf8), live: Data("j".utf8)))
        XCTAssertEqual(stream.from, 10)
    }
}
