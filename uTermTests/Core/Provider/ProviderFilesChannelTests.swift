import CryptoKit
import Foundation
import NIOCore
import XCTest
import USSHTestServer
@testable import uTerm
@testable import USSHKit

/// `files-v1`（协议第 11 节）端到端：客户端的 `SFTPSession` 经桥接（socketpair + NIO）走一条内存里的「通道」，
/// 另一头同样经桥接接到 uAppKit 的进程内 SFTP 服务端（`SFTPServer`，背后是内存文件表）。中间那条「通道」的队列有上限，
/// 发得快的一方要等，像真的 WebSocket 一样有背压。
final class ProviderFilesChannelTests: XCTestCase {

    private var fs: SFTPMemoryFileSystem!
    private var server: SFTPServer?
    private var pair: ProviderSocketPair!

    override func setUp() async throws {
        try await super.setUp()
        fs = SFTPMemoryFileSystem()
        pair = ProviderSocketPair(capacity: 4)
        let channel = try await ProviderSocketBridge.channel(over: pair.server)
        server = try await SFTPServer.start(on: channel, fileSystem: fs)
    }

    override func tearDown() async throws {
        await server?.close()
        server = nil
        try await super.tearDown()
    }

    private func open(commands: ProviderExec? = nil) async throws -> SFTPSession {
        try await SFTPSession.open(provider: ProviderChannelFakeOpener([.socket(pair.client)]), commands: commands)
    }

    func testRoundTripListAndRename() async throws {
        let session = try await open()
        try await session.createDirectory("/docs")
        try await session.upload(data: Data("hello".utf8), toRemotePath: "/docs/a.txt")
        let listed = try await session.list(path: "/docs")
        XCTAssertEqual(listed.map(\.name), ["a.txt"])
        try await session.rename("/docs/a.txt", to: "/docs/b.txt")
        let read = try await session.download(remotePath: "/docs/b.txt")
        XCTAssertEqual(read, Data("hello".utf8))
        await session.close()
    }

    func testLargeFileRoundTripThroughBoundedChannel() async throws {
        let session = try await open()
        var payload = Data(count: 20 * 1024 * 1024)
        payload.withUnsafeMutableBytes { raw in
            for index in stride(from: 0, to: raw.count, by: 4096) { raw[index] = UInt8(truncatingIfNeeded: index / 4096) }
        }
        try await session.upload(data: payload, toRemotePath: "/big.bin")
        XCTAssertEqual(fs.contents("/big.bin").map { Data($0) }, payload)
        let back = try await session.download(remotePath: "/big.bin")
        XCTAssertEqual(SHA256.hash(data: back), SHA256.hash(data: payload))
        // 两个方向排着的消息从来没超过通道的上限：桥接不往内存里攒。
        XCTAssertLessThanOrEqual(pair.peakQueued, 4)
        XCTAssertLessThanOrEqual(pair.largestMessage, ProviderSocketBridge.maxMessageBytes)
        await session.close()
    }

    func testCancelledDownloadStopsAndSessionStaysUsable() async throws {
        let session = try await open()
        try await session.createDirectory("/data")
        try await session.upload(data: Data(count: 32 * 1024 * 1024), toRemotePath: "/data/huge.bin")
        let downloading = Task { try await session.download(remotePath: "/data/huge.bin") }
        downloading.cancel()
        do {
            _ = try await downloading.value
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? SFTPError) != nil, "\(error)")
        }
        let listed = try await session.list(path: "/data")
        XCTAssertEqual(listed.map(\.name), ["huge.bin"])
        await session.close()
    }

    func testChannelLossFailsRequestsAsTransportFailure() async throws {
        let session = try await open()
        try await session.upload(data: Data("x".utf8), toRemotePath: "/x")
        pair.server.close()
        do {
            _ = try await session.list(path: "/home/test")
            XCTFail("通道断了应当失败")
        } catch {
            XCTAssertTrue(SSHTransportFailure.isTransportFailure(error), "\(error)")
        }
        let alive = await session.verifyConnectionAlive()
        XCTAssertFalse(alive)
        await session.close()
    }

    func testClosingSessionClosesTheChannel() async throws {
        let session = try await open()
        await session.close()
        await pair.waitClientClosed()
    }

    func testExecWithoutCommandChannelThrows() async throws {
        let session = try await open()
        do {
            _ = try await session.exec("uname")
            XCTFail("没有命令通道应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .execUnavailable)
        }
        await session.close()
    }

    func testExecUsesCommandChannelWhenAvailable() async throws {
        let commandSocket = ProviderChannelFakeSocket()
        let session = try await open(commands: ProviderExec(opener: ProviderChannelFakeOpener([.socket(commandSocket)])))
        async let output = session.exec("uname")
        let start = await commandSocket.expect("start")
        XCTAssertEqual(start["command"] as? String, "uname")
        commandSocket.feed(json: ["t": "hello"])
        commandSocket.feed(Data([1]) + Data("Linux\n".utf8))
        commandSocket.feed(json: ["t": "exit", "code": 0])
        let text = try await output
        XCTAssertEqual(text, "Linux\n")
        await session.close()
    }

    func testBridgeDoesNotLeakDescriptors() async throws {
        let before = Self.openDescriptors()
        for _ in 0..<5 {
            let pair = ProviderSocketPair(capacity: 4)
            let serverChannel = try await ProviderSocketBridge.channel(over: pair.server)
            let server = try await SFTPServer.start(on: serverChannel, fileSystem: fs)
            let session = try await SFTPSession.open(provider: ProviderChannelFakeOpener([.socket(pair.client)]), commands: nil)
            _ = try await session.list(path: "/home/test")
            await session.close()
            await server.close()
            await pair.waitClientClosed()
        }
        // 关闭在 NIO 的事件循环上收尾：等它们关完（至多 5 秒），数目必须回到原来的。
        let deadline = Date().addingTimeInterval(5)
        while Self.openDescriptors() > before, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(Self.openDescriptors(), before)
    }

    private static func openDescriptors() -> Int {
        (0..<Int32(getdtablesize())).filter { fcntl($0, F_GETFD) != -1 }.count
    }
}

/// 一对内存里连着的通道：一头发的二进制消息另一头收。每个方向至多排 `capacity` 条，满了发的一方等。
/// 任一头 `close()`，两头的 `receive` 都结束（对方收到没有关闭码的断开）。
final class ProviderSocketPair: @unchecked Sendable {
    let client: End
    let server: End
    private let stats = Stats()

    init(capacity: Int) {
        let toServer = Queue(capacity: capacity, stats: stats)
        let toClient = Queue(capacity: capacity, stats: stats)
        client = End(outgoing: toServer, incoming: toClient)
        server = End(outgoing: toClient, incoming: toServer)
    }

    var peakQueued: Int { stats.lock.withLock { stats.peak } }
    var largestMessage: Int { stats.lock.withLock { stats.largest } }

    func waitClientClosed() async { await client.closedSignal.take() }

    final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var peak = 0
        var largest = 0
    }

    final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private let capacity: Int
        private let stats: Stats
        private var items: [Data] = []
        private var closed = false
        private var readers: [CheckedContinuation<Data?, Never>] = []
        private var writers: [CheckedContinuation<Void, Never>] = []

        init(capacity: Int, stats: Stats) {
            self.capacity = capacity
            self.stats = stats
        }

        func put(_ data: Data) async throws {
            while true {
                let state = lock.withLock { () -> (accepted: Bool, closed: Bool, reader: CheckedContinuation<Data?, Never>?) in
                    if closed { return (false, true, nil) }
                    if !readers.isEmpty { return (true, false, readers.removeFirst()) }
                    guard items.count < capacity else { return (false, false, nil) }
                    items.append(data)
                    stats.lock.withLock {
                        stats.peak = max(stats.peak, items.count)
                        stats.largest = max(stats.largest, data.count)
                    }
                    return (true, false, nil)
                }
                if state.closed { throw ProviderSocketError.closed(code: nil) }
                if state.accepted {
                    stats.lock.withLock { stats.largest = max(stats.largest, data.count) }
                    state.reader?.resume(returning: data)
                    return
                }
                await withCheckedContinuation { continuation in
                    let resumeNow = lock.withLock { () -> Bool in
                        if closed || items.count < capacity { return true }
                        writers.append(continuation)
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            }
        }

        func take() async -> Data? {
            await withCheckedContinuation { continuation in
                let (ready, writer) = lock.withLock { () -> (Data??, CheckedContinuation<Void, Never>?) in
                    if !items.isEmpty {
                        let item = items.removeFirst()
                        return (.some(item), writers.isEmpty ? nil : writers.removeFirst())
                    }
                    if closed { return (.some(nil), nil) }
                    readers.append(continuation)
                    return (nil, nil)
                }
                writer?.resume()
                if let ready { continuation.resume(returning: ready) }
            }
        }

        func close() {
            let (waitingReaders, waitingWriters) = lock.withLock { () -> ([CheckedContinuation<Data?, Never>], [CheckedContinuation<Void, Never>]) in
                closed = true
                defer { readers = []; writers = [] }
                return (readers, writers)
            }
            waitingReaders.forEach { $0.resume(returning: nil) }
            waitingWriters.forEach { $0.resume() }
        }
    }

    final class End: ProviderSocket, @unchecked Sendable {
        private let outgoing: Queue
        private let incoming: Queue
        let closedSignal = ProviderTestMailbox<Void>()
        private let lock = NSLock()
        private var closed = false

        init(outgoing: Queue, incoming: Queue) {
            self.outgoing = outgoing
            self.incoming = incoming
        }

        /// 文件通道上只有二进制消息（第 11 节）。
        func send(_ text: String) async throws {}

        func send(_ data: Data) async throws {
            try await outgoing.put(data)
        }

        func receive() async throws -> ProviderSocketMessage {
            guard let data = await incoming.take() else { throw ProviderSocketError.closed(code: nil) }
            return .binary(data)
        }

        func ping() async throws {}

        func close() {
            let already = lock.withLock { () -> Bool in
                defer { closed = true }
                return closed
            }
            guard !already else { return }
            outgoing.close()
            incoming.close()
            closedSignal.put(())
        }
    }
}
