import CoreGraphics
import CoreVideo
import IOSurface
import XCTest
@preconcurrency import Network
@testable import uTerm

/// Phase 2 雷电 RDMA 零编码数据面：协议消息 75–78、条带与脏区掩码几何、双缓冲追踪器，
/// 以及端到端建链、零拷贝 `IOSurface` 原始帧直传、探测失败回退与中途出错热回退 HEVC。
@MainActor
final class RemoteRDMAProtocolTests: XCTestCase {

    func test_rdma_message_wire_numbers_and_feature_flag() throws {
        XCTAssertEqual(RemoteMessage.Kind.rdmaOffer.rawValue, 75)
        XCTAssertEqual(RemoteMessage.Kind.rdmaReady.rawValue, 76)
        XCTAssertEqual(RemoteMessage.Kind.rdmaWake.rawValue, 77)
        XCTAssertEqual(RemoteMessage.Kind.rdmaTeardown.rawValue, 78)
        XCTAssertEqual(RemoteMessage.Kind.rdmaBulkRequest.rawValue, 79)
        XCTAssertEqual(RemoteMessage.Kind.rdmaBulkReply.rawValue, 80)
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.rdmaRaw))

        let sessionID = UUID()
        let offer = RemoteRDMAOffer(
            sessionID: sessionID,
            deviceName: "rdma_en4",
            portNum: 1,
            gidHex: "c86b86136aaa482ba37d414ab734eb46",
            gidIndex: 0,
            controlQP: RemoteRDMAQPEndpoint(qpn: 17, psn: 12345, mtu: 4096),
            pixelQP: RemoteRDMAQPEndpoint(qpn: 18, psn: 54321, mtu: 4096),
            stripBytes: RemoteRDMAGeometry.defaultStripBytes,
            maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe,
            linkGbps: 80
        )
        let decodedOffer = try RemoteJSON.decode(RemoteRDMAOffer.self, from: RemoteJSON.encode(offer))
        XCTAssertEqual(decodedOffer, offer)

        let ready = RemoteRDMAReady(sessionID: sessionID, accepted: true, reason: nil)
        XCTAssertEqual(try RemoteJSON.decode(RemoteRDMAReady.self, from: RemoteJSON.encode(ready)), ready)

        let wake = RemoteRDMAWake(sessionID: sessionID, channel: 9)
        XCTAssertEqual(try RemoteJSON.decode(RemoteRDMAWake.self, from: RemoteJSON.encode(wake)), wake)

        let teardown = RemoteRDMATeardown(sessionID: sessionID, reason: "cable_unplugged")
        XCTAssertEqual(try RemoteJSON.decode(RemoteRDMATeardown.self, from: RemoteJSON.encode(teardown)), teardown)
    }

    func test_rdma_geometry_strip_offsets_and_dirty_mask() {
        // 2400×1600 BGRA8 (15.36 MB) 与 5120×2880 5K BGRA8 (58.98 MB ≤ 64 MiB 多段 MR 上限) 均允许零编码直传
        XCTAssertTrue(RemoteRDMAGeometry.supportsZeroCodec(width: 2400, height: 1600))
        XCTAssertTrue(RemoteRDMAGeometry.supportsZeroCodec(width: 5120, height: 2880))
        // 7680×4320 8K BGRA8 ≈ 132.7 MB > 64 MiB -> 不允许零编码，自动走 HEVC
        XCTAssertFalse(RemoteRDMAGeometry.supportsZeroCodec(width: 7680, height: 4320))

        // 非 1 MiB 整倍数：最后一条条带向前滑动对齐 totalBytes - stripBytes，保持等长零拷贝
        let strip = 1_048_576
        let total = 2_500_000
        XCTAssertEqual(RemoteRDMAGeometry.stripCount(totalBytes: total, stripBytes: strip), 3)
        XCTAssertEqual(RemoteRDMAGeometry.stripOffset(index: 0, totalBytes: total, stripBytes: strip), 0)
        XCTAssertEqual(RemoteRDMAGeometry.stripOffset(index: 1, totalBytes: total, stripBytes: strip), strip)
        XCTAssertEqual(RemoteRDMAGeometry.stripOffset(index: 2, totalBytes: total, stripBytes: strip), total - strip)

        // 小窗口 < 1 MiB：仅 1 条且偏移 0（由底层 staging 补齐 1 MiB）
        XCTAssertEqual(RemoteRDMAGeometry.stripCount(totalBytes: 400_000, stripBytes: strip), 1)
        XCTAssertEqual(RemoteRDMAGeometry.stripOffset(index: 0, totalBytes: 400_000, stripBytes: strip), 0)

        // 脏区掩码：2400×1600，每行 9600 B，每条 1 MiB ≈ 109.2 行
        let bpr = 2400 * 4
        let frameTotal = bpr * 1600
        let topMask = RemoteRDMAGeometry.dirtyStripMask(
            dirtyRects: [CGRect(x: 0, y: 10, width: 200, height: 20)],
            frameHeight: 1600, bytesPerRow: bpr, totalBytes: frameTotal, stripBytes: strip)
        XCTAssertEqual(topMask, 0b1)

        let bottomMask = RemoteRDMAGeometry.dirtyStripMask(
            dirtyRects: [CGRect(x: 0, y: 1580, width: 200, height: 20)],
            frameHeight: 1600, bytesPerRow: bpr, totalBytes: frameTotal, stripBytes: strip)
        let lastBit = UInt64(1) << UInt64(RemoteRDMAGeometry.stripCount(totalBytes: frameTotal, stripBytes: strip) - 1)
        XCTAssertEqual(bottomMask, lastBit)

        let fullMask = RemoteRDMAGeometry.dirtyStripMask(
            dirtyRects: nil, frameHeight: 1600, bytesPerRow: bpr, totalBytes: frameTotal, stripBytes: strip)
        XCTAssertEqual(fullMask, RemoteRDMAGeometry.fullMask(stripCount: 15))
    }

    /// 三个槽位轮着写：每个槽位轮到时要带上它错过的那两帧的脏条带，不然画面里留着旧内容。
    func test_slot_tracker_resends_what_each_slot_missed() {
        var tracker = RemoteRDMASlotTracker()
        let strip = 1_048_576, bpr = 2400 * 4
        let full = RemoteRDMAGeometry.fullMask(stripCount: 15)
        func next(_ dirty: UInt64) -> (slot: UInt32, mask: UInt64) {
            tracker.nextSend(width: 2400, height: 1600, bytesPerRow: bpr, totalBytes: bpr * 1600, dirtyMask: dirty, stripBytes: strip)
        }
        for slot in 0..<3 {
            let first = next(1 << 2)
            XCTAssertEqual(first.slot, UInt32(slot))
            XCTAssertEqual(first.mask, full, "每个槽位第一次写必须全帧")
        }
        let fourth = next(1 << 5)
        XCTAssertEqual(fourth.slot, 0)
        XCTAssertEqual(fourth.mask, (1 << 2) | (1 << 5))
        let fifth = next(1 << 7)
        XCTAssertEqual(fifth.slot, 1)
        XCTAssertEqual(fifth.mask, (1 << 2) | (1 << 5) | (1 << 7))
        // 尺寸变化：所有槽位重新发全帧，掩码不带旧尺寸的位。
        let small = RemoteRDMAGeometry.fullMask(stripCount: 4)
        for _ in 0..<3 {
            XCTAssertEqual(tracker.nextSend(width: 1200, height: 800, bytesPerRow: 1200 * 4, totalBytes: 1200 * 800 * 4,
                                            dirtyMask: 1, stripBytes: strip).mask, small)
        }
    }

    func test_end_to_end_rdma_negotiation_zero_codec_delivery_and_hevc_hot_fallback() async throws {
        let pipe = MockRDMAPipe()
        let hostBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: pipe)
        let controllerBridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 80, pipe: pipe)

        let mac = FakeDesktopMac()
        let manualSource = ManualRDMAFrameSource()
        var env = mac.environment()
        env.makeSource = { _, _, _, _ in manualSource }
        env.makeStreamSource = nil
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac Studio", localID: UUID(), advertises: false,
                                      desktopEnvironment: env)
        server.rdmaBridge = hostBridge
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: clientIdentity)
        client.rdmaBridge = controllerBridge
        defer { client.disconnect() }

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(client.supportsRDMARaw)

        // 等待 75/76 号 RDMA 协商完成。
        let rdmaActive = await waitUntil { client.isRDMAActive }
        XCTAssertTrue(rdmaActive)
        XCTAssertEqual(client.rdmaLinkGbps, 80)

        let session = RemoteDesktopSession(client: client, maxWidth: 640, maxHeight: 360,
                                           outputPixelFormat: kCVPixelFormatType_32BGRA)
        defer { session.stop() }

        let received = RDMATestLockedBox<[(width: Int, height: Int, rdma: Bool)]>([])
        let receiverRef = session.receiver
        session.receiver.setHandlers(onImage: { image, _ in
            received.withLock {
                $0.append((CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image), receiverRef.isReceivingRDMA))
            }
        }, onCursor: nil)

        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.rdmaRaw, true)

        // 1) 送一张 IOSurface 支持的 BGRA 帧 -> 应绕过 HEVC 经 RDMA 零拷贝到达主控端！
        let streamW = try XCTUnwrap(session.info?.streamWidth)
        let streamH = try XCTUnwrap(session.info?.streamHeight)
        let rawFrame = try makeIOSurfacePixelBuffer(width: streamW, height: streamH, seed: 0x33)
        manualSource.emit(rawFrame)
        let gotRaw = await waitUntil { received.withLock { $0.contains(where: { $0.rdma }) } }
        XCTAssertTrue(gotRaw)
        XCTAssertEqual(hostBridge.sentFramesCount, 1)
        XCTAssertTrue(session.receiver.isReceivingRDMA)

        // 2) 模拟拔线 / RDMA 发送失败 -> Host 发送 rdmaTeardown，热回退至 HEVC，窗口不断开且后续帧照常到达！
        hostBridge.failNextSend = true
        let fallbackFrame = try makeIOSurfacePixelBuffer(width: streamW, height: streamH, seed: 0x77)
        manualSource.emit(fallbackFrame)

        let tornDown = await waitUntil { !client.isRDMAActive }
        XCTAssertTrue(tornDown)
        let gotHEVC = await waitUntil { received.withLock { $0.contains(where: { !$0.rdma }) } }
        XCTAssertTrue(gotHEVC, "RDMA 拆除后应自动热回退 HEVC 并送出关键帧")
        XCTAssertEqual(session.state, .streaming)
        XCTAssertFalse(session.receiver.isReceivingRDMA)
    }

    func test_rdma_probe_timeout_falls_back_silently_to_hevc() async throws {
        let pipe = MockRDMAPipe()
        let hostBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 40, pipe: pipe)
        hostBridge.failConnect = true
        let controllerBridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 40, pipe: pipe)

        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "Wi-Fi Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.rdmaBridge = hostBridge
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "Wi-Fi Mac",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: clientIdentity)
        client.rdmaBridge = controllerBridge
        defer { client.disconnect() }

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        // 给协商一小段收尾时间：探活失败后不应激活 RDMA。
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(client.isRDMAActive)

        let session = RemoteDesktopSession(client: client, maxWidth: 640, maxHeight: 360,
                                           outputPixelFormat: kCVPixelFormatType_32BGRA)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertNil(session.info?.rdmaRaw)
    }

    func test_qp2_bulk_download_and_upload_verify_sha256_and_fallback_when_denied() async throws {
        let pipe = MockRDMAPipe()
        let bulkPipe = MockRDMABulkPipe()
        let hostBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)
        let controllerBridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)

        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac Studio", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        server.rdmaBridge = hostBridge
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: clientIdentity)
        client.rdmaBridge = controllerBridge
        defer { client.disconnect() }

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        let active = await waitUntil { client.isRDMAActive }
        XCTAssertTrue(active)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("rdma-bulk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcURL = tmpDir.appendingPathComponent("src.bin")
        let dstURL = tmpDir.appendingPathComponent("dst.bin")
        let payload = Data(repeating: 0xAB, count: 2 * 1024 * 1024 + 777)
        try payload.write(to: srcURL)
        FileManager.default.createFile(atPath: dstURL.path, contents: nil)

        // 1) QP2 下载验证
        let dlFD = Darwin.open(dstURL.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(dlFD, 0)
        let dlOK = await client.rdmaDownloadFile(remotePath: srcURL.path, localFD: dlFD, offset: 0, length: UInt64(payload.count))
        Darwin.close(dlFD)
        XCTAssertTrue(dlOK)
        XCTAssertEqual(try Data(contentsOf: dstURL), payload)

        // 2) QP2 上传验证
        let upDstURL = tmpDir.appendingPathComponent("up.bin")
        FileManager.default.createFile(atPath: upDstURL.path, contents: nil)
        let ulFD = Darwin.open(srcURL.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(ulFD, 0)
        let ulOK = await client.rdmaUploadFile(localFD: ulFD, remotePath: upDstURL.path, offset: 0, length: UInt64(payload.count))
        Darwin.close(ulFD)
        XCTAssertTrue(ulOK)
        XCTAssertEqual(try Data(contentsOf: upDstURL), payload)

        // 3) 文件门禁关闭时应立即拒绝并返回 false 供调用方回退
        server.fileAccess = .unavailable
        let deniedFD = Darwin.open(dstURL.path, O_RDWR)
        let denied = await client.rdmaDownloadFile(remotePath: srcURL.path, localFD: deniedFD, offset: 0, length: UInt64(payload.count))
        Darwin.close(deniedFD)
        XCTAssertFalse(denied)
    }

    /// 互传剪贴板的大文件走 QP2：文件由被控端按令牌打开；没发过的令牌拒绝，绝不当成普通路径去开。
    func test_qp2_bulk_upload_into_a_share_token() async throws {
        let pipe = MockRDMAPipe(), bulkPipe = MockRDMABulkPipe()
        let mac = FakeDesktopMac()
        let board = PutOnlyShareBoard()
        var environment = mac.environment()
        environment.shareBoard = board
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac Studio", localID: UUID(), advertises: false, desktopEnvironment: environment)
        server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        server.rdmaBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!), identity: identity)
        client.rdmaBridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)
        defer { client.disconnect() }
        await client.connect()
        let active = await waitUntil { client.isRDMAActive }
        XCTAssertTrue(active)
        let session = RemoteDesktopSession(client: client, maxWidth: 640, maxHeight: 360)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rdma-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("big.bin")
        let payload = Data((0..<(6 * 1024 * 1024 + 11)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: file)
        let share = RemoteShareController(client: client, board: board,
                                          pasteboard: NSPasteboard(name: NSPasteboard.Name("rdma-share-\(UUID().uuidString)")),
                                          folder: folder.appendingPathComponent("in"), status: RemoteShareStatus())
        share.drop([file], at: CGPoint(x: 0.5, y: 0.5), session: session)
        let landed = await waitUntil { board.files.count == 1 }
        XCTAssertTrue(landed)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(board.files.first)), payload)
        XCTAssertEqual(bulkPipe.sentCount, 1, "大文件应当走 QP2")

        let fd = Darwin.open(file.path, O_RDWR)
        let stray = await client.rdmaDownloadFile(remotePath: RemoteSharePath(token: UUID(), entry: "0").encoded,
                                                  localFD: fd, offset: 0, length: 16)
        Darwin.close(fd)
        XCTAssertFalse(stray)
    }

    /// QP2 没走成（坏了、正忙、被取消）之后同一个文件改走 TCP：预挂时占的额度不能再算一遍，内容逐字节一致。
    func test_share_upload_falls_back_to_tcp_without_double_charging() async throws {
        let pipe = MockRDMAPipe(), bulkPipe = MockRDMABulkPipe()
        let mac = FakeDesktopMac()
        let board = PutOnlyShareBoard()
        var environment = mac.environment()
        environment.shareBoard = board
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac Studio", localID: UUID(), advertises: false, desktopEnvironment: environment)
        server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        server.rdmaBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!), identity: identity)
        let bridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 80, pipe: pipe, bulkPipe: bulkPipe)
        client.rdmaBridge = bridge
        defer { client.disconnect() }
        await client.connect()
        let active = await waitUntil { client.isRDMAActive }
        XCTAssertTrue(active)
        let session = RemoteDesktopSession(client: client, maxWidth: 640, maxHeight: 360)
        defer { session.stop() }
        await session.start()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rdma-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // 要比额度的余量（一成 + 64 MB）大，重复记账才会露出来。
        let file = folder.appendingPathComponent("big.bin")
        let payload = Data((0..<4_194_304).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let writer = try FileHandle(forWritingTo: file)
        for _ in 0..<25 { try writer.write(contentsOf: payload) }
        try writer.write(contentsOf: Data([1, 2, 3]))
        try writer.close()
        let source = try XCTUnwrap(RemoteShareSource(urls: [file]))
        let items = source.items

        // 取消那次放前面：没有它的错误码会把 QP2 停用，后面就走不到了；真坏了放最后。
        for mode in ["取消", "正忙", "坏了"] {
            let attempts = RDMATestLockedBox(0)
            bridge.onBulkSend = {
                attempts.withLock { $0 += 1 }
                try? await Task.sleep(for: .milliseconds(150))
                if mode == "坏了" { throw LocalRDMABridgeError.failed("qp error") }
                throw LocalRDMABridgeError.bulkSkipped("busy")
            }
            let request = UUID()
            var token: UUID?
            var refusal: String?
            client.onShare = { if case .prepared(request, let value, let error) = $0 { (token, refusal) = (value, error) } }
            var wire = try RemoteShareWire(client: client)
            if mode == "取消" {
                wire.bulkUpload = { [weak client] fd, path, offset, length in
                    let work = Task { await client?.rdmaUploadFile(localFD: fd, remotePath: path, offset: offset, length: length) ?? false }
                    try? await Task.sleep(for: .milliseconds(50))
                    work.cancel()
                    return await work.value
                }
            }
            let done = try await RemoteShareTransfer.upload(source, wire: wire, progress: RemoteShareProgress()) { total in
                await MainActor.run {
                    client.link?.send(RemoteMessage(.desktopShare, payload: RemoteShareMessage.prepare(
                        RemoteSharePrepare(requestID: request, items: items, totalBytes: total)).encoded()))
                }
                for _ in 0..<2_000 {
                    if let value = await MainActor.run(body: { token }) { return value }
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw RemoteFileError(.timeout, "\(mode)：\(await MainActor.run { refusal ?? "没有回应" })")
            }
            XCTAssertGreaterThan(attempts.withLock { $0 }, 0, "\(mode)：该先试 QP2")
            let count = board.files.count
            client.link?.send(RemoteMessage(.desktopShare, channel: try XCTUnwrap(session.attachment?.channel),
                                            payload: RemoteShareMessage.commit(RemoteShareCommit(token: done, action: .paste)).encoded()))
            let landed = await waitUntil { board.files.count == count + 1 }
            XCTAssertTrue(landed, mode)
            XCTAssertTrue(FileManager.default.contentsEqual(atPath: file.path, andPath: board.files.last?.path ?? ""), mode)
        }
    }

    /// 对端发来的 offer / 批量请求一处校验：正常的放行，每一种越界值都拒绝（越界的 Int 曾让辅助进程在 UInt32 转换处 trap）。
    func test_peer_check_rejects_every_out_of_range_offer_field() {
        let good = RemoteRDMAOffer(
            sessionID: UUID(), deviceName: "rdma_en4", gidHex: "c86b86136aaa482ba37d414ab734eb46",
            controlQP: RemoteRDMAQPEndpoint(qpn: 10, psn: 100), pixelQP: RemoteRDMAQPEndpoint(qpn: 11, psn: 101),
            linkGbps: 80, bulkQP: RemoteRDMAQPEndpoint(qpn: 12, psn: 102), bulkChunkBytes: 1024 * 1024)
        XCTAssertNil(RemoteRDMAPeerCheck.problem(in: good))

        var bad: [(String, (inout RemoteRDMAOffer) -> Void)] = []
        bad.append(("strip", { $0.stripBytes = 1 << 33 }))
        bad.append(("strip-small", { $0.stripBytes = 4096 }))
        bad.append(("mtu", { $0.pixelQP.mtu = 1 << 40 }))
        bad.append(("mtu-odd", { $0.controlQP.mtu = 3000 }))
        bad.append(("qpn-zero", { $0.controlQP.qpn = 0 }))
        bad.append(("qpn-24bit", { $0.pixelQP.qpn = 0x100_0000 }))
        bad.append(("psn-24bit", { $0.pixelQP.psn = 0x100_0000 }))
        bad.append(("gid-short", { $0.gidHex = "abcd" }))
        bad.append(("gid-nonhex", { $0.gidHex = String(repeating: "z", count: 32) }))
        bad.append(("gid-index", { $0.gidIndex = 1 }))
        bad.append(("port", { $0.portNum = 2 }))
        bad.append(("device-empty", { $0.deviceName = "" }))
        bad.append(("device-path", { $0.deviceName = "../rdma" }))
        bad.append(("max-mr", { $0.maxMRBytes = 1 << 40 }))
        bad.append(("gbps", { $0.linkGbps = -1 }))
        bad.append(("bulk-half", { $0.bulkChunkBytes = nil }))
        bad.append(("bulk-chunk", { $0.bulkChunkBytes = 4096 }))
        for (name, mutate) in bad {
            var offer = good
            mutate(&offer)
            XCTAssertNotNil(RemoteRDMAPeerCheck.problem(in: offer), name)
        }

        let request = RemoteRDMABulkRequest(requestID: UUID(), sessionID: UUID(), direction: .download,
                                            path: "/tmp/a", offset: 0, length: 1 << 20)
        XCTAssertNil(RemoteRDMAPeerCheck.problem(in: request))
        var overflow = request
        overflow.offset = UInt64.max - 10
        XCTAssertNotNil(RemoteRDMAPeerCheck.problem(in: overflow))
        var empty = request
        empty.length = 0
        XCTAssertNotNil(RemoteRDMAPeerCheck.problem(in: empty))
        var noPath = request
        noPath.path = ""
        XCTAssertNotNil(RemoteRDMAPeerCheck.problem(in: noPath))
        var badSHA = request
        badSHA.sha256 = "nope"
        XCTAssertNotNil(RemoteRDMAPeerCheck.problem(in: badSHA))
    }

    /// 主控端按被控端的 GID 记端口：被拒一次换下一个口，口转一圈回到第一个；别的被控端不受影响。
    func test_port_memory_rotates_per_host() {
        let memory = RemoteRDMAPortMemory()
        let ports = ["rdma_en2", "rdma_en4"]
        XCTAssertEqual(memory.port(forHost: "A", among: ports), "rdma_en2")
        memory.advance(forHost: "A")
        XCTAssertEqual(memory.port(forHost: "A", among: ports), "rdma_en4")
        XCTAssertEqual(memory.port(forHost: "B", among: ports), "rdma_en2")
        memory.advance(forHost: "A")
        XCTAssertEqual(memory.port(forHost: "A", among: ports), "rdma_en2")
        XCTAssertNil(memory.port(forHost: "A", among: []))
    }

    /// 协商一直不收尾时 waitForNegotiation 也必须按 limit 返回（旧实现用 TaskGroup，会一直等到协商结束）。
    func test_wait_for_negotiation_honours_limit_when_never_settled() async {
        let sender = RemoteRDMASenderChannel(bridge: MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: MockRDMAPipe()))
        let start = ContinuousClock.now
        await sender.waitForNegotiation(limit: .milliseconds(80))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        sender.close()
    }

    /// onTeardown 恰好一次：重复 close、过时的对端拆除消息都不再回调；指名会话的过时消息不把空闲通道拆掉。
    func test_sender_on_teardown_fires_exactly_once() {
        let count = RDMATestLockedBox(0)
        let sender = RemoteRDMASenderChannel(
            bridge: MockRDMABridge(deviceName: "rdma_en4", linkGbps: 80, pipe: MockRDMAPipe()),
            onTeardown: { count.withLock { $0 += 1 } })
        sender.handlePeerTeardown(RemoteRDMATeardown(sessionID: UUID(), reason: "stale"))
        XCTAssertEqual(count.withLock { $0 }, 0, "指名别的会话的拆除消息是过时的")
        sender.close()
        sender.close()
        sender.close(notifyPeer: nil)
        XCTAssertEqual(count.withLock { $0 }, 1)
        XCTAssertFalse(sender.isActive)
        XCTAssertFalse(sender.isBulkTransferInFlight)
    }

    func test_rdma_input_deduplicator_handles_fast_rdma_loss_and_stale_order() {
        var dedup = RemoteRDMAInputDeduplicator()

        // RDMA 先到（seq 1）→ 注入；随后 TCP 兜底副本到达（seq 1）→ 丢弃，不重复触发。
        XCTAssertTrue(dedup.shouldApplyRDMA(sequence: 1, latestTCP: 0))
        XCTAssertFalse(dedup.shouldApplyRDMA(sequence: 1, latestTCP: 0), "重复 RDMA 包不二次注入")
        XCTAssertFalse(dedup.shouldApplyTCP(sequence: 1), "已由 RDMA 注入，TCP 兜底副本应去重")

        // UC 偶发丢包（seq 2 未走 RDMA）→ TCP 到达时照常注入，不丢按键。
        XCTAssertTrue(dedup.shouldApplyTCP(sequence: 2))
        // 若迟到的 seq 2 RDMA 包晚于 TCP 才到，直接忽略。
        XCTAssertFalse(dedup.shouldApplyRDMA(sequence: 2, latestTCP: 2))

        // 窗口超过 256 自动裁剪，不无限增长。
        for seq in UInt32(10)...UInt32(400) {
            XCTAssertTrue(dedup.shouldApplyRDMA(sequence: seq, latestTCP: 2))
        }
        XCTAssertFalse(dedup.shouldApplyTCP(sequence: 400))
    }

    func test_rdma_qp0_fast_input_deduplicates_with_tcp_and_measures_rtt() async throws {
        let pipe = MockRDMAPipe()
        let hostBridge = MockRDMABridge(deviceName: "rdma_en4", linkGbps: 40, pipe: pipe, rttMicros: 12)
        let controllerBridge = MockRDMABridge(deviceName: "rdma_en2", linkGbps: 40, pipe: pipe, rttMicros: 12)

        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac Studio", localID: UUID(), advertises: false,
                                      desktopEnvironment: mac.environment())
        server.rdmaBridge = hostBridge
        server.start()
        defer { server.stop() }
        let serverReady = await waitUntil { server.port != nil }
        XCTAssertTrue(serverReady)

        let clientIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                    publicKey: try clientIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(
            macName: "测试 Mac Studio",
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
            identity: clientIdentity)
        client.rdmaBridge = controllerBridge
        defer { client.disconnect() }

        await client.connect()
        XCTAssertEqual(client.state, .connected)
        let rttReady = await waitUntil { client.isRDMAActive && client.rdmaRoundTripMicros == 12 }
        XCTAssertTrue(rttReady, "RDMA 激活后应通过 QP0 实测出微秒级 RTT")

        let session = RemoteDesktopSession(client: client, maxWidth: 1920, maxHeight: 1200, autoRestoreAudio: false)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertTrue(session.isUsingRDMA)

        let keyDown = RemoteDesktopInput.key(code: 36, down: true, modifiers: [])
        let keyUp = RemoteDesktopInput.key(code: 36, down: false, modifiers: [])
        session.send(.move(x: 0.25, y: 0.5))
        session.send(keyDown)
        session.send(keyUp)

        let receivedAll = await waitUntil {
            mac.injector.all.filter { $0 == keyDown }.count == 1 && mac.injector.all.filter { $0 == keyUp }.count == 1
        }
        XCTAssertTrue(receivedAll)
        // 留出时间让 TCP 兜底副本也抵达，确认去重不会导致按键被双击。
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(mac.injector.all.filter { $0 == keyDown }.count, 1, "QP0 与 TCP 双发不应重复注入按键")
        XCTAssertEqual(mac.injector.all.filter { $0 == keyUp }.count, 1, "QP0 与 TCP 双发不应重复注入抬键")
    }

    func test_rdma_binary_wire_header_single_slot_tracker_and_metal_10bit_formats() throws {
        // 1) 64B 定长二进制头往返编码 + 旧 JSON 向后兼容
        let hdr = LocalRDMAFrameHeader(
            channel: 3, slot: 0, sequence: 42,
            width: 5120, height: 2880, bytesPerRow: 20480,
            pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
            totalBytes: 58_982_400, dirtyStripMask: 0x0000_0000_0000_00A5,
            captureNanos: 123_456_789_012, rxMicros: 3400, transferredBytes: 4 * 1024 * 1024
        )
        let bin = hdr.encodeWire()
        XCTAssertEqual(bin.count, 64)
        XCTAssertEqual(try LocalRDMAFrameHeader.decodeWire(bin), hdr)
        let legacyJSON = try JSONEncoder().encode(hdr)
        XCTAssertEqual(try LocalRDMAFrameHeader.decodeWire(legacyJSON), hdr)

        let res = LocalRDMASendResult(rxMicros: 420, transferredBytes: 2 * 1024 * 1024)
        let resBin = res.encodeWire()
        XCTAssertEqual(resBin.count, 16)
        XCTAssertEqual(try LocalRDMASendResult.decodeWire(resBin), res)
        XCTAssertEqual(try LocalRDMASendResult.decodeWire(try JSONEncoder().encode(res)), res)
        // 「新 surface 要全帧」这一位要能穿过 XPC；旧的 12 字节格式照样认（当作没有这一位）。
        let needsFull = LocalRDMASendResult(rxMicros: 1, transferredBytes: 3, needsFullFrame: true)
        XCTAssertEqual(try LocalRDMASendResult.decodeWire(needsFull.encodeWire()), needsFull)
        XCTAssertEqual(try LocalRDMASendResult.decodeWire(resBin.prefix(12)), res)

        // 2) CAMetalLayer 原生支持 8-bit BGRA 与 10-bit Display P3 'l10r'，拒绝 4:2:0 以便回退 AVSampleBufferDisplayLayer
        XCTAssertEqual(RemoteDesktopMetalPresenter.metalPixelFormat(for: kCVPixelFormatType_32BGRA), .bgra8Unorm)
        XCTAssertEqual(RemoteDesktopMetalPresenter.metalPixelFormat(for: kCVPixelFormatType_ARGB2101010LEPacked), .bgr10a2Unorm)
        XCTAssertNil(RemoteDesktopMetalPresenter.metalPixelFormat(for: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
    }

    func test_metal_64x64_tile_diff_detects_unchanged_and_single_pixel_cursor_blink() throws {
        guard let diff = RemoteRDMAMetalDiff() else {
            throw XCTSkip("Metal unavailable in test environment")
        }
        let width = 1280, height = 1024
        let bpr = ((width * 4) + 63) & ~63
        let totalBytes = bpr * height
        let stripBytes = RemoteRDMAGeometry.defaultStripBytes
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bpr,
            .pixelFormat: Int(kCVPixelFormatType_ARGB2101010LEPacked),
        ]
        let surface = try XCTUnwrap(IOSurface(properties: props))
        let surfaceRef: IOSurfaceRef = unsafeBitCast(surface, to: IOSurfaceRef.self)

        surface.lock(options: [], seed: nil)
        memset(surface.baseAddress, 0x22, totalBytes)
        surface.unlock(options: [], seed: nil)

        // 首帧：返回全屏脏掩码。
        let r1 = try XCTUnwrap(diff.diff(surface: surfaceRef, width: width, height: height, bytesPerRow: bpr,
                                         pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
                                         totalBytes: totalBytes, stripBytes: stripBytes))
        let expectedFull = RemoteRDMAGeometry.fullMask(
            stripCount: RemoteRDMAGeometry.stripCount(totalBytes: totalBytes, stripBytes: stripBytes))
        XCTAssertEqual(r1.dirtyStripMask, expectedFull)
        XCTAssertEqual(r1.dirtyTileCount, r1.totalTileCount)

        // 逐像素未变：必须返回 0 掩码、0 脏块（0 字节跳过）。
        let r2 = try XCTUnwrap(diff.diff(surface: surfaceRef, width: width, height: height, bytesPerRow: bpr,
                                         pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
                                         totalBytes: totalBytes, stripBytes: stripBytes))
        XCTAssertEqual(r2.dirtyStripMask, 0)
        XCTAssertEqual(r2.dirtyTileCount, 0)

        // 模拟单像素光标闪烁（第 700 行，仅落入单个 64×64 tile 与 1 条 1 MiB strip）。
        surface.lock(options: [], seed: nil)
        let rowPtr = surface.baseAddress.advanced(by: 700 * bpr + 500 * 4).assumingMemoryBound(to: UInt32.self)
        rowPtr.pointee = 0x3FFF_FFFF
        surface.unlock(options: [], seed: nil)

        let r3 = try XCTUnwrap(diff.diff(surface: surfaceRef, width: width, height: height, bytesPerRow: bpr,
                                         pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
                                         totalBytes: totalBytes, stripBytes: stripBytes))
        XCTAssertEqual(r3.dirtyTileCount, 1, "只改 1 个像素时应精确标出 1 个 64×64 tile")
        XCTAssertEqual(r3.dirtyStripMask.nonzeroBitCount, 1, "应仅传 1 条 1 MiB strip 而不是整屏")
        let expectedStrip = (700 * bpr) / stripBytes
        XCTAssertEqual(r3.dirtyStripMask, UInt64(1) << expectedStrip)
    }

    // MARK: - 夹具

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeIOSurfacePixelBuffer(width: Int, height: Int, seed: UInt8) throws -> CVPixelBuffer {
        let bpr = ((width * 4) + 63) & ~63
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bpr,
            .pixelFormat: Int(kCVPixelFormatType_32BGRA),
        ]
        let surface = try XCTUnwrap(IOSurface(properties: props))
        surface.lock(options: [], seed: nil)
        memset(surface.baseAddress, Int32(seed), bpr * height)
        surface.unlock(options: [], seed: nil)

        var pb: Unmanaged<CVPixelBuffer>?
        let status = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &pb)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(pb?.takeRetainedValue())
    }

    func test_receiver_stats_captures_rdma_percentiles_savings_and_pixel_format() throws {
        let stats = RemoteDesktopReceiverStats()
        stats.setMetalDirect(true)
        stats.setPresentSkipped(2)
        // 模拟 20 帧 4608×2592 10-bit P3 ('l10r') 原始 45 MiB、差分+LZ4 实传 3 MiB、传输 1..20 ms
        let raw = 45 * 1024 * 1024
        let wire = 3 * 1024 * 1024
        for ms in 1...20 {
            stats.record(bytes: wire,
                         decodeNanos: UInt64(ms) * 1_000_000,
                         failed: false,
                         rawBytes: raw,
                         pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
                         width: 4608,
                         height: 2592)
        }
        let snap = stats.snapshot()
        XCTAssertEqual(snap.totalFrames, 20)
        XCTAssertEqual(snap.pixelWidth, 4608)
        XCTAssertEqual(snap.pixelHeight, 2592)
        XCTAssertEqual(snap.pixelFormatLabel, "10-bit P3")
        XCTAssertTrue(snap.usingMetalDirect)
        XCTAssertEqual(snap.presentSkippedFrames, 2)
        XCTAssertEqual(snap.decodeMillis, 10.5, accuracy: 0.01)
        XCTAssertEqual(snap.decodeP95Millis, 19.0, accuracy: 0.01)
        XCTAssertEqual(snap.decodeMaxMillis, 20.0, accuracy: 0.01)
        XCTAssertEqual(snap.avgRawBytesPerFrame, raw)
        XCTAssertEqual(snap.avgWireBytesPerFrame, wire)
        XCTAssertEqual(snap.wireSavingsRatio ?? 0, 1.0 - (3.0 / 45.0), accuracy: 0.001)
        XCTAssertEqual(snap.effectiveReductionMultiple ?? 0, 15.0, accuracy: 0.01)

        // 验证 Metal 呈现分辨率规划：1:1 点对点直出 vs 窗口缩小启用线性光 Lanczos-3
        let exact = RemoteDesktopMetalPresenter.resolveOutputSize(
            srcWidth: 4608, srcHeight: 2592, targetPixels: CGSize(width: 4608, height: 2592), canLanczos: true)
        XCTAssertEqual(exact.width, 4608)
        XCTAssertEqual(exact.height, 2592)
        XCTAssertFalse(exact.usesLanczos)

        let down = RemoteDesktopMetalPresenter.resolveOutputSize(
            srcWidth: 4608, srcHeight: 2592, targetPixels: CGSize(width: 3072, height: 1728), canLanczos: true)
        XCTAssertEqual(down.width, 3072)
        XCTAssertEqual(down.height, 1728)
        XCTAssertTrue(down.usesLanczos)

        // 确认真机 Metal Lanczos-3 管线编译成功（BGRA8 & 10-bit P3 'l10r' 双管线就绪）
        let presenter = try XCTUnwrap(RemoteDesktopMetalPresenter())
        XCTAssertEqual(presenter.currentPresentMode, .none)
    }
}

private final class ManualRDMAFrameSource: RemoteDesktopFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?

    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws {
        lock.withLock { self.onFrame = onFrame }
    }

    func stop() {
        lock.withLock { self.onFrame = nil }
    }

    func emit(_ buffer: CVPixelBuffer) {
        let handler = lock.withLock { onFrame }
        handler?(buffer, DispatchTime.now().uptimeNanoseconds)
    }
}

private final class RDMATestLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// 内存内双向 RDMA 帧 + QP0 输入管道，把 Host 的 `rdmaSendFrame` 零拷贝投递给 Controller，并把 Controller 的 `rdmaSendInput` 投给 Host。
private final class MockRDMAPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(LocalRDMASurfaceBox, LocalRDMAFrameHeader)] = []
    private var waiters: [CheckedContinuation<(LocalRDMASurfaceBox, LocalRDMAFrameHeader)?, Error>] = []
    private var inputQueue: [LocalRDMAInputEvent] = []
    private var inputWaiters: [CheckedContinuation<LocalRDMAInputEvent?, Error>] = []
    private var closed = false

    func pushInput(_ event: LocalRDMAInputEvent) {
        let waiter: CheckedContinuation<LocalRDMAInputEvent?, Error>? = lock.withLock {
            if !inputWaiters.isEmpty {
                return inputWaiters.removeFirst()
            }
            inputQueue.append(event)
            return nil
        }
        waiter?.resume(returning: event)
    }

    func popInput(timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        if let immediate = lock.withLock({ () -> LocalRDMAInputEvent? in
            guard !inputQueue.isEmpty else { return nil }
            return inputQueue.removeFirst()
        }) {
            return immediate
        }
        let isClosed = lock.withLock { closed }
        if isClosed { throw LocalRDMABridgeError.unavailable("closed") }
        return try await withCheckedThrowingContinuation { continuation in
            let immediateClosed = lock.withLock { () -> Bool in
                if closed { return true }
                inputWaiters.append(continuation)
                return false
            }
            if immediateClosed {
                continuation.resume(throwing: LocalRDMABridgeError.unavailable("closed"))
            }
        }
    }

    func push(surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader) {
        let waiter: CheckedContinuation<(LocalRDMASurfaceBox, LocalRDMAFrameHeader)?, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            queue.append((surface, header))
            return nil
        }
        waiter?.resume(returning: (surface, header))
    }

    func pop(timeoutMillis: Int) async throws -> (LocalRDMASurfaceBox, LocalRDMAFrameHeader)? {
        if let immediate = lock.withLock({ () -> (LocalRDMASurfaceBox, LocalRDMAFrameHeader)? in
            guard !queue.isEmpty else { return nil }
            return queue.removeFirst()
        }) {
            return immediate
        }
        let isClosed = lock.withLock { closed }
        if isClosed { throw LocalRDMABridgeError.unavailable("closed") }
        return try await withCheckedThrowingContinuation { continuation in
            let immediateClosed = lock.withLock { () -> Bool in
                if closed { return true }
                waiters.append(continuation)
                return false
            }
            if immediateClosed {
                continuation.resume(throwing: LocalRDMABridgeError.unavailable("closed"))
            }
        }
    }

    func close() {
        let (pending, pendingInputs) = lock.withLock {
            () -> ([CheckedContinuation<(LocalRDMASurfaceBox, LocalRDMAFrameHeader)?, Error>],
                   [CheckedContinuation<LocalRDMAInputEvent?, Error>]) in
            closed = true
            let list = waiters
            waiters.removeAll()
            queue.removeAll()
            let inList = inputWaiters
            inputWaiters.removeAll()
            inputQueue.removeAll()
            return (list, inList)
        }
        for w in pending {
            w.resume(throwing: LocalRDMABridgeError.unavailable("closed"))
        }
        for w in pendingInputs {
            w.resume(throwing: LocalRDMABridgeError.unavailable("closed"))
        }
    }
}

private final class MockRDMABulkPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingData: Data?
    private var waiter: CheckedContinuation<Data, Error>?
    private var sent = 0
    var sentCount: Int { lock.withLock { sent } }

    func send(_ data: Data) {
        lock.withLock { sent += 1 }
        let w = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            if let existing = waiter {
                waiter = nil
                return existing
            }
            pendingData = data
            return nil
        }
        w?.resume(returning: data)
    }

    func receive() async throws -> Data {
        if let existing = lock.withLock({ () -> Data? in
            let d = pendingData
            pendingData = nil
            return d
        }) {
            return existing
        }
        return try await withCheckedThrowingContinuation { cont in
            let immediate = lock.withLock { () -> Data? in
                if let d = pendingData {
                    pendingData = nil
                    return d
                }
                waiter = cont
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }
    }

    func cancel() {
        let w = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            let existing = waiter
            waiter = nil
            return existing
        }
        w?.resume(throwing: LocalRDMABridgeError.bulkSkipped("cancelled"))
    }
}

private final class MockRDMABridge: LocalRDMABridgeClient, @unchecked Sendable {
    let deviceName: String
    let linkGbps: Int
    let pipe: MockRDMAPipe
    let bulkPipe: MockRDMABulkPipe?
    let rttMicros: UInt32
    private let lock = NSLock()
    private var _failConnect = false
    private var _failNextSend = false
    private var _onBulkSend: (@Sendable () async throws -> Void)?
    /// 每次 QP2 发送之前调：抛错 = 这一次没走成。
    var onBulkSend: (@Sendable () async throws -> Void)? {
        get { lock.withLock { _onBulkSend } }
        set { lock.withLock { _onBulkSend = newValue } }
    }
    private var _sentFramesCount = 0
    private var preparedBulk: [UInt64: (fd: Int32, offset: UInt64, length: UInt64)] = [:]
    private var nextToken: UInt64 = 1

    var failConnect: Bool {
        get { lock.withLock { _failConnect } }
        set { lock.withLock { _failConnect = newValue } }
    }
    var failNextSend: Bool {
        get { lock.withLock { _failNextSend } }
        set { lock.withLock { _failNextSend = newValue } }
    }
    var sentFramesCount: Int { lock.withLock { _sentFramesCount } }

    init(deviceName: String, linkGbps: Int, pipe: MockRDMAPipe, bulkPipe: MockRDMABulkPipe? = nil, rttMicros: UInt32 = 15) {
        self.deviceName = deviceName
        self.linkGbps = linkGbps
        self.pipe = pipe
        self.bulkPipe = bulkPipe
        self.rttMicros = rttMicros
    }

    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        LocalRDMADiagnostics(
            supported: true,
            enabled: true,
            ports: [
                LocalRDMAPortInfo(deviceName: deviceName, isActive: true, linkGbps: linkGbps,
                                  width: "8X", speedPerLaneGbps: 10.0, maxQP: 3,
                                  maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe,
                                  domainGID: "c86b:8613:6aaa:482b:a37d:414a:b734:eb46"),
            ]
        )
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        LocalRDMASessionEndpoint(
            deviceName: preferredDevice ?? deviceName,
            portNum: 1,
            gidIndex: 0,
            gidHex: "c86b86136aaa482ba37d414ab734eb46",
            controlQPN: isSender ? 10 : 20,
            controlPSN: isSender ? 100 : 200,
            pixelQPN: isSender ? 11 : 21,
            pixelPSN: isSender ? 101 : 201,
            mtu: 4096,
            stripBytes: stripBytes,
            maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe,
            linkGbps: linkGbps,
            bulkQPN: bulkPipe != nil ? (isSender ? 12 : 22) : nil,
            bulkPSN: bulkPipe != nil ? (isSender ? 102 : 202) : nil,
            bulkChunkBytes: bulkPipe != nil ? 1024 * 1024 : nil
        )
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint,
                            probeTimeoutMillis: Int) async throws {
        if failConnect {
            throw LocalRDMABridgeError.failed("probe_timeout")
        }
    }

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        let shouldFail = lock.withLock { () -> Bool in
            if _failNextSend {
                _failNextSend = false
                return true
            }
            _sentFramesCount += 1
            return false
        }
        if shouldFail {
            throw LocalRDMABridgeError.failed("simulated_cable_unplug")
        }
        var delivered = header
        delivered.rxMicros = 250
        delivered.transferredBytes = header.totalBytes
        pipe.push(surface: surface, header: delivered)
        return LocalRDMASendResult(rxMicros: 250, transferredBytes: header.totalBytes)
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        try await pipe.pop(timeoutMillis: timeoutMillis)
    }

    func rdmaWakeSession(id: UUID) {}

    func rdmaSendInput(id: UUID, channel: UInt32, sequence: UInt32, payload: Data) {
        pipe.pushInput(LocalRDMAInputEvent(channel: channel, sequence: sequence, payload: payload))
    }

    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        try await pipe.popInput(timeoutMillis: timeoutMillis)
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        rttMicros
    }

    func rdmaCloseSession(id: UUID) async {
        pipe.close()
    }

    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64) async throws -> UInt64 {
        guard bulkPipe != nil else { throw LocalRDMABridgeError.unavailable("no bulk pipe") }
        let fd: Int32
        if let handle {
            fd = Darwin.dup(handle.fileDescriptor)
        } else if let path {
            fd = Darwin.open(path, O_RDWR | O_CREAT, 0o644)
        } else {
            throw LocalRDMABridgeError.failed("no fd/path")
        }
        guard fd >= 0 else { throw LocalRDMABridgeError.failed("open failed") }
        return lock.withLock {
            let tok = nextToken
            nextToken += 1
            preparedBulk[tok] = (fd, offset, length)
            return tok
        }
    }

    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        guard let bulkPipe, let entry = lock.withLock({ preparedBulk.removeValue(forKey: token) }) else {
            throw LocalRDMABridgeError.bulkSkipped("missing token")
        }
        defer { Darwin.close(entry.fd) }
        let data = try await bulkPipe.receive()
        _ = data.withUnsafeBytes { raw in
            Darwin.pwrite(entry.fd, raw.baseAddress, data.count, off_t(entry.offset))
        }
        return LocalRDMABulkTransferResult(bytesTransferred: UInt64(data.count), sha256Hex: Self.sha256Hex(data))
    }

    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {
        if let entry = lock.withLock({ preparedBulk.removeValue(forKey: token) }) {
            Darwin.close(entry.fd)
        }
        bulkPipe?.cancel()
    }

    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      transferToken: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        guard let bulkPipe else { throw LocalRDMABridgeError.unavailable("no bulk pipe") }
        try await onBulkSend?()
        let data: Data
        if let handle {
            var buf = Data(count: Int(length))
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.pread(handle.fileDescriptor, raw.baseAddress, Int(length), off_t(offset))
            }
            data = buf.prefix(max(0, n))
        } else if let path {
            let full = try Data(contentsOf: URL(fileURLWithPath: path))
            data = full.subdata(in: Int(offset)..<Int(offset + length))
        } else {
            throw LocalRDMABridgeError.failed("no fd/path")
        }
        bulkPipe.send(data)
        return LocalRDMABulkTransferResult(bytesTransferred: UInt64(data.count), sha256Hex: Self.sha256Hex(data))
    }

    private static func sha256Hex(_ data: Data) -> String {
        "\(data.count)-\(data.first ?? 0)-\(data.last ?? 0)"
    }
}

@MainActor
private final class PutOnlyShareBoard: RemoteShareBoard {
    private(set) var files: [URL] = []
    func promise(_ offer: RemoteShareOffer, provide: @escaping @MainActor () async -> [URL]?,
                 finished: @escaping @MainActor (Bool) -> Void) {}
    func withdraw(_ token: UUID) {}
    func put(_ items: [RemoteShareItem], files: [URL], token: UUID) { self.files += files }
    func put(_ contents: RemoteClipboardContents, token: UUID) {}
    var changeCount: Int { 0 }
    var types: [String] { [] }
}
