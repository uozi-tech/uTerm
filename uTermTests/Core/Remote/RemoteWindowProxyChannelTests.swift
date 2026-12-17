import Darwin
import CoreImage
import CoreVideo
import IOSurface
import os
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

    private func surfaceImage() throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        return try XCTUnwrap(image)
    }

    private final class SentFrames: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(generation: UInt32, surface: IOSurfaceID)] = []
        func append(_ generation: UInt32, _ image: CVPixelBuffer) {
            let id = CVPixelBufferGetIOSurface(image).map { IOSurfaceGetID($0.takeUnretainedValue()) } ?? 0
            lock.withLock { values.append((generation, id)) }
        }
        var items: [(generation: UInt32, surface: IOSurfaceID)] { lock.withLock { values } }
    }

    private func waitForFrames(_ count: Int, in sent: SentFrames, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while sent.items.count < count, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
    }

    /// 两帧在途时来的帧不发；一有回执就补发，而且只补最新的那一帧。滚动停下后不会再有「下一帧」，丢了最后一帧
    /// 画面就停在滚动到一半的样子（2026-12-17 真机）。
    func test_last_frame_is_sent_once_the_proxy_catches_up() throws {
        let sent = SentFrames()
        let flow = WindowProxyFrameFlow { _, generation, image in sent.append(generation, image) }
        let last = try surfaceImage()
        for _ in 0..<4 { flow.offer(try surfaceImage()) }
        flow.offer(last)
        waitForFrames(2, in: sent)
        XCTAssertEqual(sent.items.count, 2, "两帧在途时不再放行")

        flow.acknowledge(sent.items[0].generation)
        waitForFrames(3, in: sent)
        XCTAssertEqual(sent.items.count, 3)
        XCTAssertEqual(sent.items.last?.surface, CVPixelBufferGetIOSurface(last).map { IOSurfaceGetID($0.takeUnretainedValue()) })
    }

    /// 在途的表面一直算「在用」，收画面的那头不会往上写；回执之后由代理自己记着，这边放开。
    func test_surface_stays_in_use_until_the_proxy_takes_over() throws {
        let sent = SentFrames()
        nonisolated(unsafe) let surface = try XCTUnwrap(IOSurfaceCreate([kIOSurfaceWidth: 64, kIOSurfaceHeight: 64, kIOSurfaceBytesPerElement: 4] as CFDictionary))
        let flow = WindowProxyFrameFlow { flow, generation, image in
            flow.hold(surface, for: generation)
            sent.append(generation, image)
        }
        XCTAssertFalse(IOSurfaceIsInUse(surface))
        flow.offer(try surfaceImage())
        waitForFrames(1, in: sent)
        XCTAssertTrue(IOSurfaceIsInUse(surface))
        flow.acknowledge(1)
        XCTAssertFalse(IOSurfaceIsInUse(surface))
    }

    /// 代理说手里没有那块表面：重发同一帧；已经有更新的就发更新的。
    func test_frame_is_sent_again_when_the_proxy_lacks_its_surface() throws {
        let sent = SentFrames()
        let flow = WindowProxyFrameFlow { _, generation, image in sent.append(generation, image) }
        flow.offer(try surfaceImage())
        waitForFrames(1, in: sent)
        flow.resend(1)
        waitForFrames(2, in: sent)
        XCTAssertEqual(sent.items.map(\.generation), [1, 2])
        XCTAssertEqual(sent.items[0].surface, sent.items[1].surface)
    }

    /// 一块表面只投一次；代理说没有就重投，连着几次都没有就不再走这条路。
    func test_ledger_delivers_each_surface_once_and_gives_up_after_repeated_misses() throws {
        let delivered = OSAllocatedUnfairLock(initialState: 0)
        let ledger = WindowProxySurfaceLedger { _ in delivered.withLock { $0 += 1 }; return true }
        let surface = try XCTUnwrap(IOSurfaceCreate([kIOSurfaceWidth: 64, kIOSurfaceHeight: 64, kIOSurfaceBytesPerElement: 4] as CFDictionary))
        for _ in 0..<5 { XCTAssertTrue(ledger.share(surface)) }
        XCTAssertEqual(delivered.withLock { $0 }, 1)
        ledger.proxyMissedSurface()
        XCTAssertTrue(ledger.share(surface))
        XCTAssertEqual(delivered.withLock { $0 }, 2)
        ledger.proxyMissedSurface()
        ledger.proxyMissedSurface()
        XCTAssertFalse(ledger.share(surface))
        XCTAssertLessThan(WindowProxySurfaceLedger.remember, WindowProxySurfaceInbox.keep, "主程序以为代理有的，代理必须还留着")
    }

    /// 表面经 mach port 交到收件箱后按编号取得到，是同一块内存；没设全局属性，别的进程按编号查不到。
    func test_surface_reaches_the_inbox_through_its_port() throws {
        let rendezvous = try XCTUnwrap(WindowProxySurfacePort.makePort())
        defer { WindowProxySurfacePort.destroyPort(rendezvous) }
        let inbox = WindowProxySurfaceInbox()
        XCTAssertTrue(inbox.start(parent: rendezvous))
        let proxyPort = try XCTUnwrap(WindowProxySurfacePort.receive(on: rendezvous, timeoutMillis: 1000))
        defer { mach_port_deallocate(mach_task_self_, proxyPort) }
        let surface = try XCTUnwrap(IOSurfaceCreate([kIOSurfaceWidth: 64, kIOSurfaceHeight: 64, kIOSurfaceBytesPerElement: 4] as CFDictionary))
        XCTAssertNil(inbox.surface(id: IOSurfaceGetID(surface)), "没投过就没有")
        XCTAssertTrue(WindowProxySurfacePort.send(surface, to: proxyPort, timeoutMillis: 1000))
        IOSurfaceGetBaseAddress(surface).storeBytes(of: 0xABCD_1234, as: UInt32.self)
        let received = try XCTUnwrap(inbox.surface(id: IOSurfaceGetID(surface)))
        XCTAssertEqual(IOSurfaceGetBaseAddress(received).load(as: UInt32.self), 0xABCD_1234)
        XCTAssertNil(IOSurfaceCopyValue(surface, "IOSurfaceIsGlobal" as CFString))
    }

    /// 原始 RGB 帧直接交出收画面的那块表面；YUV 转进自己的表面，在用的不覆盖。
    func test_raw_frames_are_shown_in_place_and_decoded_frames_are_converted() throws {
        func image(_ format: OSType) throws -> CVPixelBuffer {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 480, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
            return try XCTUnwrap(made)
        }
        for format in [kCVPixelFormatType_32BGRA, kCVPixelFormatType_ARGB2101010LEPacked] {
            let raw = try image(format)
            XCTAssertEqual(RemoteWindowProxyHub.displayableSurface(of: raw).map(IOSurfaceGetID),
                           CVPixelBufferGetIOSurface(raw).map { IOSurfaceGetID($0.takeUnretainedValue()) })
        }
        let decoded = try image(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertNil(RemoteWindowProxyHub.displayableSurface(of: decoded))
        let converter = RemoteWindowProxyHub.SurfaceConverter()
        let context = CIContext()
        var holds: [WindowProxySurfaceHold] = []
        for _ in 0..<RemoteWindowProxyHub.SurfaceConverter.maxSurfaces {
            holds.append(WindowProxySurfaceHold(try XCTUnwrap(converter.convert(decoded, context: context))))
        }
        XCTAssertEqual(Set(holds.map { IOSurfaceGetID($0.surface) }).count, holds.count)
        XCTAssertNil(converter.convert(decoded, context: context), "都在用")
        let freed = IOSurfaceGetID(holds.removeFirst().surface)
        XCTAssertEqual(converter.convert(decoded, context: context).map(IOSurfaceGetID), freed)
    }

    /// 代理卡住、一直不回执：在途记录超时作废，主程序不会永远停在「没有名额」。
    func test_frame_flow_recovers_when_proxy_never_acknowledges() throws {
        let sent = SentFrames()
        let flow = WindowProxyFrameFlow { _, generation, image in sent.append(generation, image) }
        for _ in 0..<3 { flow.offer(try surfaceImage()) }
        waitForFrames(2, in: sent)
        XCTAssertEqual(sent.items.count, 2)
        Thread.sleep(forTimeInterval: 0.3)
        flow.offer(try surfaceImage())
        waitForFrames(3, in: sent)
        XCTAssertEqual(sent.items.count, 3)
    }

    func test_frame_done_generation_round_trips() {
        XCTAssertEqual(WindowProxyWire.decodeGeneration(WindowProxyWire.encodeGeneration(0xDEAD_BEEF)), 0xDEAD_BEEF)
        XCTAssertNil(WindowProxyWire.decodeGeneration(Data([1, 2])))
    }
}
