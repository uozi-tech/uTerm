import Darwin
import XCTest
@testable import uTerm

/// `HolderConnection` 没调 `close()` 就被释放：不能让进程中断（libdispatch 不许释放没激活 / 挂起的 source），
/// fd 也要还掉。fd 还没还从另一头看：本端关了，对端才读得到 EOF。
final class HolderConnectionReleaseTests: XCTestCase {
    private var peerFDs: [Int32] = []

    override func tearDown() {
        peerFDs.forEach { Darwin.close($0) }
        peerFDs = []
        super.tearDown()
    }

    private func makeSocket() throws -> (handle: FileHandle, peer: Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        peerFDs.append(fds[1])
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return (FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), fds[1])
    }

    /// 从对端最多读 `limit` 字节。`closed` = 读到了 EOF；5 秒没动静就返回 false。
    private func read(_ peer: Int32, upTo limit: Int = .max) -> (count: Int, closed: Bool) {
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while total < limit {
            let count = Darwin.read(peer, &buffer, min(buffer.count, limit - total))
            if count == 0 { return (total, true) }
            if count < 0 {
                if errno == EINTR { continue }
                return (total, false)
            }
            total += count
        }
        return (total, false)
    }

    private func waitUntilReleased(_ connection: () -> HolderConnection?) {
        let deadline = Date().addingTimeInterval(5)
        while connection() != nil, Date() < deadline { usleep(1_000) }
        XCTAssertNil(connection(), "连接没有释放，用例前提不成立")
    }

    /// 写源从没激活过（一直写得动）。
    func testReleaseRightAfterStart() throws {
        let (handle, peer) = try makeSocket()
        var connection: HolderConnection? = HolderConnection(handle)
        weak let released = connection
        connection?.start()
        connection = nil
        waitUntilReleased { released }
        XCTAssertTrue(read(peer).closed, "fd 没还")
    }

    /// 写源激活过、写完又挂起了。
    func testReleaseAfterBlockedWriteDrained() throws {
        let (handle, peer) = try makeSocket()
        let frame = HolderFrame(.input, payload: [UInt8](repeating: 7, count: 1024 * 1024))
        var connection: HolderConnection? = HolderConnection(handle)
        weak let released = connection
        connection?.start()
        connection?.send(frame)
        // 缓冲区只有几 KB，1 MB 一次写不完，写源一定激活过；收齐了就是写完了。
        let size = frame.encoded().count
        XCTAssertEqual(read(peer, upTo: size).count, size)
        connection = nil
        waitUntilReleased { released }
        XCTAssertTrue(read(peer).closed, "fd 没还")
    }

    /// 写源正激活着（对端不收，还有字节没写出去）。这里最后一个引用在发送的那个块手里，释放发生在连接自己的队列上。
    func testReleaseWhileWriteIsBlocked() throws {
        let (handle, peer) = try makeSocket()
        let frame = HolderFrame(.input, payload: [UInt8](repeating: 7, count: 1024 * 1024))
        var connection: HolderConnection? = HolderConnection(handle)
        weak let released = connection
        connection?.start()
        connection?.send(frame)
        connection = nil
        waitUntilReleased { released }
        let rest = read(peer)
        XCTAssertTrue(rest.closed, "fd 没还")
        XCTAssertLessThan(rest.count, frame.encoded().count, "用例前提：释放时还有没写出去的")
    }

    /// 没 `start()` 过就释放，和关了之后再释放：都只还一次。
    func testReleaseWithoutStartAndAfterClose() throws {
        let (unstarted, unstartedPeer) = try makeSocket()
        _ = HolderConnection(unstarted)
        // `unstarted` 这个局部变量也攥着 fd，所以只核它没崩、对端还连着。
        XCTAssertEqual(withExtendedLifetime(unstarted) { Darwin.write(unstartedPeer, [1], 1) }, 1)

        let (handle, peer) = try makeSocket()
        var connection: HolderConnection? = HolderConnection(handle)
        weak let released = connection
        connection?.start()
        connection?.close()
        connection = nil
        waitUntilReleased { released }
        XCTAssertTrue(read(peer).closed, "fd 没还")
    }

    /// 接回一个已经退出的 shell：holder 紧跟着回放就说「退出了」。收尾可能跑在 `attach` 记下连接之前，
    /// 这时它手里还没有连接可关，`attach` 要自己关掉，不能留到会话对象释放。
    func testAttachClosesConnectionWhenSessionEndedFirst() async throws {
        let hello = HolderHelloReply(version: 1, shellPID: 1, createdAt: 0, cols: 80, rows: 24, exitStatus: 0, attributes: [])
        let checkpoint = HolderCheckpoint(offset: 0, cols: 80, rows: 24, hasGap: false, blob: [])
        var end = HolderByteWriter()
        end.u64(5)
        var status = HolderByteWriter()
        status.i32(0)
        let script = HolderFrame(.helloReply, payload: hello.encoded()).encoded()
            + HolderFrame(.replayCheckpoint, payload: checkpoint.encoded()).encoded()
            + HolderFrame(.output, payload: Array("final".utf8)).encoded()
            + HolderFrame(.replayEnd, payload: end.bytes).encoded()
            + HolderFrame(.exited, payload: status.bytes).encoded()

        // 谁先跑看调度，多来几次。真 holder 发完会断开，这里不断，漏关的才看得出来。
        for round in 0..<300 {
            let (handle, peer) = try makeSocket()
            XCTAssertEqual(Darwin.write(peer, script, script.count), script.count)
            let core = HeldSessionCore()
            let attached = try await core.attach(handle)
            XCTAssertTrue(attached)
            let replay = await core.takeReplay()
            XCTAssertEqual(replay?.output, Array("final".utf8), "最后一屏要交得出来")
            for await _ in core.exitStream { break }
            let closed = read(peer).closed
            let finished = await core.finished
            XCTAssertTrue(finished)
            guard closed else { return XCTFail("第 \(round) 轮：会话结束了，连接没关") }
        }
    }
}
