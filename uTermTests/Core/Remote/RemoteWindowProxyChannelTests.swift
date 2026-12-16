import Darwin
import XCTest
@testable import uTerm

/// 融合模式主程序 ↔ 窗口代理进程之间的通道：fd 归属、拉起去重、出帧流控。
final class RemoteWindowProxyChannelTests: XCTestCase {

    private func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        var one: Int32 = 1
        _ = setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return (fds[0], fds[1])
    }

    private func pendingBytes(_ fd: Int32) -> Int {
        var count: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(fd, SOL_SOCKET, SO_NREAD, &count, &length), 0)
        return Int(count)
    }

    /// 关通道之后排队的写不能落到这个 fd 号被复用后的新描述符上。
    ///
    /// 改动前是主线程同步 `close`、写还排在发送队列里：紧接着新开的 socketpair 拿到同一个 fd 号，
    /// 排队的帧写进了这个不相干的连接（`probeRead` 里读得到字节），这条会红。
    func test_queued_writes_never_land_on_a_reused_descriptor() throws {
        for _ in 0..<20 {
            let (mine, peer) = try socketPair()
            let channel = WindowProxyChannel(handle: FileHandle(fileDescriptor: mine, closeOnDealloc: true))
            channel.startReading(onFrame: { _, _, _ in }, onEnd: {})
            for _ in 0..<8 {
                channel.send(kind: .metadata, windowID: 1, payload: Data(repeating: 0xAB, count: 512))
            }
            channel.shutdown()
            let (probeWrite, probeRead) = try socketPair()
            Thread.sleep(forTimeInterval: 0.05)
            XCTAssertEqual(pendingBytes(probeRead), 0, "排队的帧写进了新开的描述符（fd \(probeWrite)）")
            close(probeWrite)
            close(probeRead)
            close(peer)
        }
    }

    /// 关通道后对端读到 EOF（代理进程靠它退出），之后再发的帧不会写出去。
    func test_shutdown_delivers_eof_and_drops_later_sends() throws {
        let (mine, peer) = try socketPair()
        let channel = WindowProxyChannel(handle: FileHandle(fileDescriptor: mine, closeOnDealloc: true))
        let ended = expectation(description: "读循环收尾")
        channel.startReading(onFrame: { _, _, _ in }, onEnd: { ended.fulfill() })

        let sent = expectation(description: "第一帧写出")
        channel.send(kind: .focusWindow, windowID: 7) { ok in
            XCTAssertTrue(ok)
            sent.fulfill()
        }
        wait(for: [sent], timeout: 2)
        let frame = try XCTUnwrap(WindowProxyWire.readFrame(fd: peer))
        XCTAssertEqual(frame.kind, .focusWindow)
        XCTAssertEqual(frame.windowID, 7)

        channel.shutdown()
        XCTAssertFalse(channel.isOpen)
        let dropped = expectation(description: "关后的帧被丢弃")
        channel.send(kind: .focusWindow, windowID: 8) { ok in
            XCTAssertFalse(ok)
            dropped.fulfill()
        }
        wait(for: [ended, dropped], timeout: 2)
        XCTAssertNil(WindowProxyWire.readFrame(fd: peer), "对端应读到 EOF")
        close(peer)
    }

    /// 代理进程先退出（对端关闭）：读循环自己收尾，通道随之关闭，之后的写不会卡住也不会发出去。
    func test_peer_exit_ends_reader_and_closes_channel() throws {
        let (mine, peer) = try socketPair()
        let channel = WindowProxyChannel(handle: FileHandle(fileDescriptor: mine, closeOnDealloc: true))
        let ended = expectation(description: "读循环收尾")
        channel.startReading(onFrame: { _, _, _ in }, onEnd: { ended.fulfill() })
        close(peer)
        wait(for: [ended], timeout: 2)
        XCTAssertFalse(channel.isOpen)
        let dropped = expectation(description: "写被丢弃")
        channel.send(kind: .focusWindow) { ok in
            XCTAssertFalse(ok)
            dropped.fulfill()
        }
        wait(for: [dropped], timeout: 2)
    }

    /// 代理进程卡住不读、socket 写满：关通道能让卡在 `write` 里的发送马上返回，不会永远等。
    func test_shutdown_unblocks_a_writer_stuck_on_a_full_socket() throws {
        let (mine, peer) = try socketPair()
        let channel = WindowProxyChannel(handle: FileHandle(fileDescriptor: mine, closeOnDealloc: true))
        let big = Data(repeating: 0x11, count: 8 * 1024 * 1024)
        let finished = expectation(description: "卡住的写返回")
        channel.send(kind: .frameBGRA, windowID: 1, payload: big) { _ in finished.fulfill() }
        Thread.sleep(forTimeInterval: 0.1)
        channel.shutdown()
        wait(for: [finished], timeout: 2)
        close(peer)
    }

    // MARK: - 拉起去重

    /// 同一个 App 同时来两次打开请求只拉起一个代理进程，两边拿到同一个结果。
    /// 改动前 `openProxy` 先查后 `await` 拉起，两次调用都看不到对方，会拉起两次。
    @MainActor
    private final class Counter {
        var runs = 0
        func next() -> Int {
            runs += 1
            return runs
        }
    }

    @MainActor
    func test_single_flight_coalesces_concurrent_calls_for_the_same_key() async {
        let flight = RemoteSingleFlight<String, Int>()
        let counter = Counter()
        async let first = flight.run("Safari") {
            let value = counter.next()
            try? await Task.sleep(for: .milliseconds(50))
            return value
        }
        async let second = flight.run("Safari") { counter.next() }
        let results = await [first, second]
        XCTAssertEqual(counter.runs, 1)
        XCTAssertEqual(results, [1, 1])

        // 不同的 App 各拉各的；上一次结束后再来的调用重新执行。
        let other = await flight.run("Xcode") { counter.next() }
        XCTAssertEqual(other, 2)
        let again = await flight.run("Safari") { counter.next() }
        XCTAssertEqual(again, 3)
    }

    // MARK: - 出帧流控

    /// 在途帧数按代理的回执算：回执前最多两帧，回执后放行；回执的那块表面可以再写。
    func test_frame_flow_admits_until_acknowledged() {
        let flow = WindowProxyFrameFlow()
        let first = flow.admit()
        let second = flow.admit()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNil(flow.admit(), "两帧在途时不再放行")

        flow.assign(slot: 0, to: first!)
        flow.assign(slot: 1, to: second!)
        XCTAssertEqual(flow.busySlots(), [0, 1])

        flow.acknowledge(first!)
        XCTAssertEqual(flow.busySlots(), [1])
        XCTAssertNotNil(flow.admit())
    }

    /// 代理卡住、一直不回执：在途记录超时作废，主程序不会永远停在「没有名额」。
    func test_frame_flow_recovers_when_proxy_never_acknowledges() {
        let flow = WindowProxyFrameFlow()
        XCTAssertNotNil(flow.admit())
        XCTAssertNotNil(flow.admit())
        XCTAssertNil(flow.admit())
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNotNil(flow.admit())
    }

    func test_frame_done_generation_round_trips() {
        XCTAssertEqual(WindowProxyWire.decodeGeneration(WindowProxyWire.encodeGeneration(0xDEAD_BEEF)), 0xDEAD_BEEF)
        XCTAssertNil(WindowProxyWire.decodeGeneration(Data([1, 2])))
    }
}
