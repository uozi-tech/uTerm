import CoreVideo
import IOSurface
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 被控端怎么分配本机唯一一路雷电 RDMA、开流时怎么等它，以及通道重建后已经在推的流跟不跟得上。
/// 只看两端能观察到的结果（主控端的 RDMA 状态、桥上收到的帧、桌面流状态），不看连接内部的字段。
@MainActor
final class RemoteHostRDMAArbitrationTests: XCTestCase {

    // MARK: - 开流等 RDMA

    /// 主控端声明了 RDMA 却一直不回话：开流最多等一小会儿就用 HEVC 开，不能跟着协商一直等下去。
    func test_desktop_start_does_not_wait_on_a_peer_that_never_answers_rdma() async throws {
        let rig = try await Rig.make(controllerBridge: StubRDMABridge(answers: false))
        defer { rig.tearDown() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 640, maxHeight: 360, autoRestoreAudio: false)
        defer { session.stop() }
        let started = ContinuousClock.now
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertNil(session.info?.rdmaRaw)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "开流不该被一直没结果的 RDMA 协商拖住")
    }

    /// 开流等 RDMA 的时候主控端断了：这次开流到此为止。不能把桌面占到一条已经关掉的连接上（指示条常驻、
    /// 显示器不熄），建好的虚拟扩展屏也要还回去，别留孤儿屏。
    func test_connection_closing_while_desktop_start_waits_for_rdma_leaves_nothing_behind() async throws {
        let acquired = LockedList<UUID>()
        let released = LockedList<UUID>()
        let virtualID: CGDirectDisplayID = 9_901
        let rig = try await Rig.make(controllerBridge: StubRDMABridge(answers: false)) { env, mac in
            env.acquireVirtualDisplay = { owner, _, _, _ in
                acquired.append(owner)
                return virtualID
            }
            env.releaseVirtualDisplay = { owner in released.append(owner) }
            let base = env.display
            env.display = { requested in
                requested == virtualID
                    ? RemoteDesktopDisplay(id: virtualID, bounds: CGRect(x: 3000, y: 0, width: 1512, height: 982),
                                           pixelWidth: 3024, pixelHeight: 1964)
                    : base(requested)
            }
            _ = mac
        }
        defer { rig.tearDown() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 3024, maxHeight: 1964, pointScale: 2,
                                           virtualDisplay: true, autoRestoreAudio: false)
        defer { session.stop() }
        let starting = Task { await session.start() }
        let gotDisplay = await waitUntil { acquired.count == 1 }
        XCTAssertTrue(gotDisplay)
        // 被控端这时停在等 RDMA 协商上（主控端不回话）：断开连接。同时关掉这扇屏幕：不然它会按网络失败自动重连、
        // 在新连接上再开一次（那是正常的新流，不是这里要查的这条）。
        rig.client.disconnect()
        session.stop()
        await starting.value

        XCTAssertEqual(acquired.count, 1, "关掉之后不该再开第二次")
        let cleaned = await waitUntil { released.values == acquired.values }
        XCTAssertTrue(cleaned, "虚拟扩展屏没有还回去：建了 \(acquired.values)，还了 \(released.values)")
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(rig.server.desktopViewer, "桌面不能占到一条已经关掉的连接上")
        XCTAssertFalse(rig.mac.displayUse.contains(true), "没开成的流不该报「有人在看」：\(rig.mac.displayUse)")
    }

    // MARK: - 拔线、插回

    /// 拔线后通道拆掉、几次重试因为端口断着都作废；插回来时系统只报网卡链路变化（不报路径变化）。
    /// 正开着的远程桌面要在几秒内回到 RDMA，不能等一分钟一次的兜底检查（2026-12-17 真机）。
    func test_replugging_the_cable_returns_an_open_desktop_to_rdma_within_seconds() async throws {
        let hostBridge = StubRDMABridge()
        let link = ManualLinkWatcher()
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: StubRDMABridge(), link: link)
        defer { rig.tearDown() }
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 640, maxHeight: 360, autoRestoreAudio: false)
        defer { session.stop() }
        await session.start()
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)

        hostBridge.isPlugged = false
        link.fire()
        let dropped = await waitUntil { !rig.client.isRDMAActive && rig.server.localRDMAPortActive == false }
        XCTAssertTrue(dropped, "拔线后通道要拆掉，端口要记成断开")
        XCTAssertEqual(session.state, .streaming, "拔线后画面继续走 HEVC")
        // 等前几次退避重试（2 s、6 s）都作废。
        try? await Task.sleep(for: .seconds(9))
        XCTAssertFalse(rig.client.isRDMAActive)

        hostBridge.isPlugged = true
        link.fire()
        let back = await waitUntil(5) { rig.client.isRDMAActive }
        XCTAssertTrue(back, "插回后应当自己回到 RDMA")
        XCTAssertEqual(session.state, .streaming)
    }

    /// 真的链路监视器在沙盒里能用（测试宿主和远控进程一样带沙盒）：建得起来、读得到本机网卡的通断。
    func test_link_state_watcher_works_inside_the_sandbox() throws {
        let watcher = try XCTUnwrap(RemoteLinkStateWatcher(queue: .main) {})
        XCTAssertFalse(watcher.interfaces.isEmpty)
    }

    func test_fallback_port_check_is_frequent_while_a_desktop_is_open() {
        XCTAssertLessThanOrEqual(RemoteHostServer.rdmaSlowPortCheck(streaming: true), .seconds(10))
    }

    // MARK: - 本机那一路给谁

    /// 主控端 App 重启：新连接先认证，旧连接（对端已经没了）还占着 RDMA。同一台设备、旧连接没在推流时，
    /// 新连接直接接手，不等旧连接十几秒后判死（2026-12-16 真机日志：文件一直走 TCP）。
    func test_new_connection_from_same_device_takes_over_rdma_from_its_stale_connection() async throws {
        let rig = try await Rig.make(controllerBridge: StubRDMABridge())
        defer { rig.tearDown() }
        let firstActive = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(firstActive)

        // 同一台设备再连一条（App 重启后的新连接）；旧的那条不断开，模拟对端已死、这边还没判出来。
        let second = rig.makeClient(identity: rig.clientIdentity, bridge: StubRDMABridge())
        defer { second.disconnect() }
        await second.connect()
        XCTAssertEqual(second.state, .connected)
        let secondActive = await waitUntil(8) { second.isRDMAActive }
        XCTAssertTrue(secondActive, "同一台设备的新连接应当接手 RDMA")
        let oldReleased = await waitUntil { !rig.client.isRDMAActive }
        XCTAssertTrue(oldReleased, "让出时要通知旧连接那头，它马上转非活跃")
    }

    /// 两台不同的设备：空闲的连接不抢别人占着的；占着的那条走了，空闲的接上，不用等它开桌面或重连。
    func test_idle_connection_gets_rdma_once_the_holder_leaves_but_never_steals_it() async throws {
        let rig = try await Rig.make(controllerBridge: StubRDMABridge())
        defer { rig.tearDown() }
        let firstActive = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(firstActive)

        let otherIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let otherID = UUID()
        try rig.server.trust(RemotePeer(id: otherID, name: "另一台 Mac",
                                        publicKey: try otherIdentity.localIdentity().publicKey.rawRepresentation,
                                        pairedAt: Date()))
        let other = rig.makeClient(identity: otherIdentity, bridge: StubRDMABridge())
        other.localDeviceOverride = (otherID, "另一台 Mac")
        defer { other.disconnect() }
        await other.connect()
        XCTAssertEqual(other.state, .connected)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(other.isRDMAActive, "空闲连接不该抢别的设备占着的 RDMA")
        XCTAssertTrue(rig.client.isRDMAActive)

        rig.client.disconnect()
        let handedOver = await waitUntil(8) { other.isRDMAActive }
        XCTAssertTrue(handedOver, "占着的连接走了，空闲连接应当接上 RDMA")
    }

    /// 网络诊断临时连一条（同一台设备）：不该把正式连接的 RDMA 接走。临时连接握手里不声明 RDMA，被控端不算它。
    func test_network_diagnostics_probe_does_not_take_rdma_from_the_main_connection() async throws {
        let hostBridge = StubRDMABridge()
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: StubRDMABridge())
        defer { rig.tearDown() }
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)
        XCTAssertEqual(hostBridge.senderPrepares, 1)

        let target = RemoteLANTarget(macName: "测试 Mac Studio",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: rig.server.port!)!),
                                     expectedPeer: nil)
        let result = await RemoteLANProbe(identity: rig.clientIdentity).run(target, pings: 3)
        XCTAssertTrue(result.connected, "诊断连接应当连得上：\(result.failure ?? "")")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(hostBridge.senderPrepares, 1, "诊断连接不该触发新的 RDMA 协商")
        XCTAssertTrue(rig.client.isRDMAActive, "正式连接的 RDMA 不该被诊断连接接走")
    }

    /// 同一台设备的新连接接手，但旧连接上正在经 QP2 传文件：等传完再交，不打断它；传完后新连接接上。
    func test_same_device_takeover_waits_for_inflight_bulk_transfer() async throws {
        let hostBridge = StubRDMABridge(bulk: true)
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: StubRDMABridge(bulk: true))
        defer { rig.tearDown() }
        rig.server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)

        let sink = Darwin.open("/dev/null", O_RDWR)
        XCTAssertGreaterThanOrEqual(sink, 0)
        defer { Darwin.close(sink) }
        let client = rig.client
        let download = Task { await client.rdmaDownloadFile(remotePath: "/tmp/big.bin", localFD: sink, offset: 0,
                                                             length: 8 * 1024 * 1024) }
        let sending = await waitUntil { hostBridge.bulkSendsStarted == 1 }
        XCTAssertTrue(sending)

        let second = rig.makeClient(identity: rig.clientIdentity, bridge: StubRDMABridge(bulk: true))
        defer { second.disconnect() }
        await second.connect()
        XCTAssertEqual(second.state, .connected)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(hostBridge.senderPrepares, 1, "文件还在传，不该交接")
        XCTAssertTrue(rig.client.isRDMAActive)
        XCTAssertFalse(second.isRDMAActive)

        hostBridge.openBulkGate()
        let finished = await download.value
        XCTAssertTrue(finished, "传输不该被打断")
        let handedOver = await waitUntil(8) { second.isRDMAActive }
        XCTAssertTrue(handedOver, "传完之后新连接应当接上 RDMA")
        let oldReleased = await waitUntil { !rig.client.isRDMAActive }
        XCTAssertTrue(oldReleased, "让出时要通知旧连接那头，它马上转非活跃")
    }

    /// 同一台设备的被动系统监控连接（`connect(quietly: true)`，例如正式版与开发版并存）不能抢活跃非 quiet 连接的 RDMA；
    /// 等活跃连接真的断开后，再由 `rebalanceRDMA` 自动交接过去。
    func test_quiet_background_connection_from_same_device_does_not_steal_rdma_until_active_closes() async throws {
        let hostBridge = StubRDMABridge()
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: StubRDMABridge())
        defer { rig.tearDown() }
        let firstActive = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(firstActive)
        XCTAssertEqual(hostBridge.senderPrepares, 1)

        let quiet = rig.makeClient(identity: rig.clientIdentity, bridge: StubRDMABridge())
        defer { quiet.disconnect() }
        await quiet.connect(quietly: true)
        XCTAssertEqual(quiet.state, .connected)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(hostBridge.senderPrepares, 1, "被动 quiet 连接不该触发新的 RDMA 协商")
        XCTAssertTrue(rig.client.isRDMAActive, "活跃非 quiet 连接的 RDMA 不该被被动连接抢走")
        XCTAssertFalse(quiet.isRDMAActive)

        rig.client.disconnect()
        let handedOver = await waitUntil(8) { quiet.isRDMAActive }
        XCTAssertTrue(handedOver, "活跃连接断开后，rebalanceRDMA 应把 RDMA 交给剩余连接")
    }

    /// 大文件经 QP2 上传耗时超过 `preparedUploadExpiry`（如 > 25 GB 耗 > 5 s）时，
    /// 已进入 `uploadFinish` 的令牌不该被预挂过期定时器误调 `rdmaBulkCancelReceive` 腰斩，且后续传输仍可用 QP2。
    func test_long_running_bulk_upload_exceeding_prepare_expiry_is_not_cancelled() async throws {
        let previousExpiry = RemoteRDMASenderChannel.preparedUploadExpiry
        RemoteRDMASenderChannel.preparedUploadExpiry = .milliseconds(120)
        defer { RemoteRDMASenderChannel.preparedUploadExpiry = previousExpiry }

        let hostBridge = StubRDMABridge(bulk: true, gateFinishReceive: true)
        let controllerBridge = StubRDMABridge(bulk: true, bulkGateInitiallyOpen: true)
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: controllerBridge)
        defer { rig.tearDown() }
        rig.server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)

        let src = Darwin.open("/dev/zero", O_RDONLY)
        XCTAssertGreaterThanOrEqual(src, 0)
        defer { Darwin.close(src) }

        let client = rig.client
        let upload1 = Task {
            await client.rdmaUploadFile(localFD: src, remotePath: "/tmp/disk_m3.spk", offset: 0, length: 8 * 1024 * 1024)
        }
        let receiving = await waitUntil { hostBridge.bulkFinishReceivesStarted == 1 }
        XCTAssertTrue(receiving)

        // 模拟大文件传输耗时远超 `preparedUploadExpiry`（120 ms）。
        try? await Task.sleep(for: .milliseconds(300))
        hostBridge.openFinishReceiveGate()

        let firstOK = await upload1.value
        XCTAssertEqual(hostBridge.bulkCancelCount, 0, "已进入 uploadFinish 的大文件上传不该被预挂过期定时器取消")
        XCTAssertTrue(firstOK, "超过 preparedUploadExpiry 的大文件上传应当成功走完 RDMA QP2")

        let secondOK = await client.rdmaUploadFile(localFD: src, remotePath: "/tmp/disk_m3_2.spk", offset: 0, length: 4 * 1024 * 1024)
        XCTAssertTrue(secondOK, "首次大文件上传完成后 QP2 仍应保持可用")
    }

    /// 协商一直失败、退避已经拉长时换了会话池（主程序交来端点）：不等退避，马上重新协商。
    func test_changing_the_session_pool_retries_at_once() async throws {
        let controllerBridge = StubRDMABridge()
        controllerBridge.isPlugged = false
        let rig = try await Rig.make(controllerBridge: controllerBridge)
        defer { rig.tearDown() }
        // 0.5 s、2 s 两次重试用掉，下一次要等 6 s。
        try? await Task.sleep(for: .seconds(4))
        XCTAssertFalse(rig.client.isRDMAActive)
        controllerBridge.isPlugged = true
        rig.server.rdmaSessionPoolChanged()
        let active = await waitUntil(1.5) { rig.client.isRDMAActive }
        XCTAssertTrue(active)
    }

    // MARK: - QP2：忙和坏分开，几个文件一起传，取消

    /// 这一次没走成（对端打不开文件、正忙）只影响这个文件；对端说 QP2 坏了，之后才不再试。
    func test_a_skipped_bulk_transfer_keeps_qp2_and_a_broken_lane_disables_it() async throws {
        let hostBridge = StubRDMABridge(bulk: true, bulkGateInitiallyOpen: true)
        let rig = try await makeBulkRig(host: hostBridge)
        defer { rig.tearDown() }
        let sink = try openDevNull()
        defer { Darwin.close(sink) }

        hostBridge.nextBulkSendError = .bulkSkipped("open(/tmp/gone) failed")
        let skipped = await rig.client.rdmaDownloadFile(remotePath: "/tmp/gone", localFD: sink, offset: 0, length: 4 << 20)
        XCTAssertFalse(skipped)
        let next = await rig.client.rdmaDownloadFile(remotePath: "/tmp/big.bin", localFD: sink, offset: 0, length: 4 << 20)
        XCTAssertTrue(next, "上一个文件打不开，不该让后面的都走慢路")

        hostBridge.nextBulkSendError = .failed("QP2 error")
        let broken = await rig.client.rdmaDownloadFile(remotePath: "/tmp/big.bin", localFD: sink, offset: 0, length: 4 << 20)
        XCTAssertFalse(broken)
        let sends = hostBridge.bulkSendsStarted
        let after = await rig.client.rdmaDownloadFile(remotePath: "/tmp/big.bin", localFD: sink, offset: 0, length: 4 << 20)
        XCTAssertFalse(after)
        XCTAssertEqual(hostBridge.bulkSendsStarted, sends, "QP2 坏了就直接走 TCP，不再白试")
    }

    /// 上传和下载、几个下载同时来：都交给 QP2（排队与并行归 C 层），不因为「已经有一个在传」退回 TCP。
    func test_simultaneous_bulk_transfers_all_go_to_qp2() async throws {
        let hostBridge = StubRDMABridge(bulk: true)
        let controllerBridge = StubRDMABridge(bulk: true, bulkGateInitiallyOpen: true)
        let rig = try await makeBulkRig(host: hostBridge, controller: controllerBridge)
        defer { rig.tearDown() }
        let sink = try openDevNull()
        defer { Darwin.close(sink) }
        let client = rig.client
        let download = Task { await client.rdmaDownloadFile(remotePath: "/tmp/a", localFD: sink, offset: 0, length: 4 << 20) }
        let sending = await waitUntil { hostBridge.bulkSendsStarted == 1 }
        XCTAssertTrue(sending)

        let uploaded = await client.rdmaUploadFile(localFD: sink, remotePath: "/tmp/b", offset: 0, length: 4 << 20)
        XCTAssertTrue(uploaded, "下载进行中，上传照样走 QP2")
        hostBridge.openBulkGate()
        let downloaded = await download.value
        XCTAssertTrue(downloaded)
    }

    /// 用户取消：两端都停下，下一个文件还能走 QP2。
    func test_cancelling_bulk_transfers_stops_both_ends_and_keeps_qp2() async throws {
        let hostBridge = StubRDMABridge(bulk: true, bulkGateInitiallyOpen: true, gateFinishReceive: true)
        let controllerBridge = StubRDMABridge(bulk: true, gateFinishReceive: true)
        let rig = try await makeBulkRig(host: hostBridge, controller: controllerBridge)
        defer { rig.tearDown() }
        let sink = try openDevNull()
        defer { Darwin.close(sink) }
        let client = rig.client

        let download = Task { await client.rdmaDownloadFile(remotePath: "/tmp/a", localFD: sink, offset: 0, length: 4 << 20) }
        let receiving = await waitUntil { controllerBridge.bulkFinishReceivesStarted == 1 }
        XCTAssertTrue(receiving)
        download.cancel()
        let downloaded = await download.value
        XCTAssertFalse(downloaded)
        XCTAssertGreaterThanOrEqual(controllerBridge.bulkCancelCount, 1)

        let upload = Task { await client.rdmaUploadFile(localFD: sink, remotePath: "/tmp/b", offset: 0, length: 4 << 20) }
        let sending = await waitUntil { controllerBridge.bulkSendsStarted == 1 }
        XCTAssertTrue(sending)
        upload.cancel()
        let hostStopped = await waitUntil { hostBridge.bulkCancelCount >= 1 }
        XCTAssertTrue(hostStopped, "取消要送到被控端，它不用等到超时")
        controllerBridge.openBulkGate()
        let uploaded = await upload.value
        XCTAssertFalse(uploaded)

        controllerBridge.openFinishReceiveGate()
        let next = await client.rdmaDownloadFile(remotePath: "/tmp/c", localFD: sink, offset: 0, length: 4 << 20)
        XCTAssertTrue(next, "取消之后 QP2 照常可用")
    }

    private func makeBulkRig(host: StubRDMABridge, controller: StubRDMABridge = StubRDMABridge(bulk: true)) async throws -> Rig {
        let rig = try await Rig.make(hostBridge: host, controllerBridge: controller)
        rig.server.fileAccess = RemoteFileAccess(refusal: { _ in nil }, perform: { _ in Data() })
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)
        return rig
    }

    private func openDevNull() throws -> Int32 {
        let fd = Darwin.open("/dev/null", O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        return fd
    }

    // MARK: - 通道重建后已经在推的流

    /// RDMA 中途拆了：流热回退 HEVC、采集切回编码格式；之后重新连通，已经在推的这条流下一帧就走新通道，
    /// 而不是攥着开流时那个已经拆掉的通道、一直 HEVC。
    func test_stream_follows_rebuilt_rdma_channel_and_capture_reverts_while_it_is_down() async throws {
        let hostBridge = StubRDMABridge()
        let source = RawFrameSource()
        let rig = try await Rig.make(hostBridge: hostBridge, controllerBridge: StubRDMABridge()) { env, _ in
            env.makeSource = { _, _, _, _ in source }
            env.makeStreamSource = nil
        }
        defer { rig.tearDown() }
        let active = await waitUntil { rig.client.isRDMAActive }
        XCTAssertTrue(active)

        let session = RemoteDesktopSession(client: rig.client, maxWidth: 640, maxHeight: 360,
                                           outputPixelFormat: kCVPixelFormatType_32BGRA, autoRestoreAudio: false)
        defer { session.stop() }
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        XCTAssertEqual(session.info?.rdmaRaw, true)
        let width = try XCTUnwrap(session.info?.streamWidth)
        let height = try XCTUnwrap(session.info?.streamHeight)

        source.emit(try makeIOSurfaceFrame(width: width, height: height, seed: 0x11))
        let firstSent = await waitUntil { hostBridge.sentSessions.count == 1 }
        XCTAssertTrue(firstSent)
        let firstSession = try XCTUnwrap(hostBridge.sentSessions.first)

        // 拔线：下一帧发不出去，通道拆除。
        hostBridge.failNextSend = true
        source.emit(try makeIOSurfaceFrame(width: width, height: height, seed: 0x22))
        let down = await waitUntil { !rig.client.isRDMAActive }
        XCTAssertTrue(down)
        let reverted = await waitUntil { source.rawToggles.last == false }
        XCTAssertTrue(reverted, "RDMA 拆了，采集要切回编码格式：\(source.rawToggles)")

        // 被控端按退避重试，重新连通。
        let back = await waitUntil(12) { rig.client.isRDMAActive }
        XCTAssertTrue(back, "RDMA 拆除后应当按退避自动重建")
        let rawAgain = await waitUntil { source.rawToggles.last == true }
        XCTAssertTrue(rawAgain)

        var seed: UInt8 = 0x33
        let followed = await waitUntil(5) {
            if hostBridge.sentSessions.contains(where: { $0 != firstSession }) { return true }
            source.emit((try? self.makeIOSurfaceFrame(width: width, height: height, seed: seed))!)
            seed &+= 1
            try? await Task.sleep(for: .milliseconds(100))
            return false
        }
        XCTAssertTrue(followed, "已经在推的流应当走重建后的新通道")
        XCTAssertEqual(session.state, .streaming)
    }

    /// RDMA 在途时来的帧只留最新一张，但被替掉那张变过的地方要并进来：那块在新帧里可能没变，
    /// 对端还是更早的画面，屏幕静止后就再没有帧来补。
    func test_coalesced_pending_frame_keeps_dirty_regions_of_replaced_frames() throws {
        let image = try makeIOSurfaceFrame(width: 64, height: 64, seed: 0)
        let first = RemoteCapturedFrame(image: image, captureNanos: 1,
                                        dirtyRects: [CGRect(x: 0, y: 0, width: 8, height: 8)])
        let second = RemoteCapturedFrame(image: image, captureNanos: 2,
                                         dirtyRects: [CGRect(x: 40, y: 40, width: 8, height: 8)])
        let merged = RemoteDesktopStreamer.coalesced(first, with: second)
        XCTAssertEqual(merged.captureNanos, 2, "留的是最新那张")
        let rects = merged.dirtyRects ?? []
        XCTAssertTrue(first.dirtyRects!.allSatisfy { rects.contains($0) }, "被替掉那张的脏区丢了：\(rects)")
        XCTAssertTrue(second.dirtyRects!.allSatisfy { rects.contains($0) })

        // 任一张是整帧（不带脏区），合起来就是整帧。
        let whole = RemoteCapturedFrame(image: image, captureNanos: 3)
        XCTAssertNil(RemoteDesktopStreamer.coalesced(whole, with: second).dirtyRects)
        XCTAssertNil(RemoteDesktopStreamer.coalesced(second, with: whole).dirtyRects)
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

    private func makeIOSurfaceFrame(width: Int, height: Int, seed: UInt8) throws -> CVPixelBuffer {
        let bytesPerRow = ((width * 4) + 63) & ~63
        let properties: [IOSurfacePropertyKey: Any] = [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: bytesPerRow,
            .pixelFormat: Int(kCVPixelFormatType_32BGRA),
        ]
        let surface = try XCTUnwrap(IOSurface(properties: properties))
        surface.lock(options: [], seed: nil)
        memset(surface.baseAddress, Int32(seed), bytesPerRow * height)
        surface.unlock(options: [], seed: nil)
        var buffer: Unmanaged<CVPixelBuffer>?
        XCTAssertEqual(CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer?.takeRetainedValue())
    }

    @MainActor
    private final class Rig {
        let mac: FakeDesktopMac
        let server: RemoteHostServer
        let clientIdentity: RemoteIdentityStore
        let client: RemoteMacClient

        private init(mac: FakeDesktopMac, server: RemoteHostServer, clientIdentity: RemoteIdentityStore,
                     client: RemoteMacClient) {
            self.mac = mac
            self.server = server
            self.clientIdentity = clientIdentity
            self.client = client
        }

        static func make(hostBridge: StubRDMABridge = StubRDMABridge(), controllerBridge: StubRDMABridge,
                         link: ManualLinkWatcher? = nil,
                         configure: (inout RemoteDesktopEnvironment, FakeDesktopMac) -> Void = { _, _ in })
            async throws -> Rig {
            let mac = FakeDesktopMac()
            var environment = mac.environment()
            configure(&environment, mac)
            let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                          identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                          localName: "测试 Mac Studio", localID: UUID(), advertises: false,
                                          desktopEnvironment: environment)
            server.rdmaBridge = hostBridge
            if let link { server.makeRDMALinkWatcher = { link.arm($0) } }
            server.start()
            let deadline = Date().addingTimeInterval(5)
            while server.port == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            let port = try XCTUnwrap(server.port)
            let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
            try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 MacBook",
                                        publicKey: try identity.localIdentity().publicKey.rawRepresentation,
                                        pairedAt: Date()))
            let client = RemoteMacClient(macName: "测试 Mac Studio",
                                         endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                         identity: identity)
            client.rdmaBridge = controllerBridge
            await client.connect()
            XCTAssertEqual(client.state, .connected)
            return Rig(mac: mac, server: server, clientIdentity: identity, client: client)
        }

        func makeClient(identity: RemoteIdentityStore, bridge: StubRDMABridge) -> RemoteMacClient {
            let client = RemoteMacClient(macName: "测试 Mac Studio",
                                         endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!),
                                         identity: identity)
            client.rdmaBridge = bridge
            return client
        }

        func tearDown() {
            client.disconnect()
            server.stop()
        }
    }
}

/// 只够走通 RDMA 协商的假桥：端口、建 QP、连通都直接成功；收帧、收输入按超时空等。
/// `answers == false` 时查端口一直不回（模拟主控端那头卡住、不回要约）。
private final class StubRDMABridge: LocalRDMABridgeClient, @unchecked Sendable {
    private let lock = NSLock()
    private let answers: Bool
    private let bulk: Bool
    private var _failNextSend = false
    private var _sentSessions: [UUID] = []
    private var _senderPrepares = 0
    private var _isPlugged = true
    private var _bulkSendsStarted = 0
    private var _nextBulkSendError: LocalRDMABridgeError?
    private var _bulkFinishReceivesStarted = 0
    private var _bulkCancelCount = 0
    private var bulkGate: CheckedContinuation<Void, Never>?
    private var bulkGateOpen = false
    private let gateFinishReceive: Bool
    private var finishReceiveGate: CheckedContinuation<Void, Never>?
    private var finishReceiveGateOpen = false
    private var cancelledTokens: Set<UInt64> = []
    private var preparedLengths: [UInt64: UInt64] = [:]
    private var nextToken: UInt64 = 1

    /// `bulk`：两端都带 QP2，能走批量传输。被控端的批量发送默认卡在 `openBulkGate()` 之前（模拟大文件正在传）；
    /// `gateFinishReceive` 为 true 时 `rdmaBulkFinishReceive` 也会等 `openFinishReceiveGate()` 才结束。
    init(answers: Bool = true, bulk: Bool = false, bulkGateInitiallyOpen: Bool = false, gateFinishReceive: Bool = false) {
        self.answers = answers
        self.bulk = bulk
        self.bulkGateOpen = bulkGateInitiallyOpen
        self.gateFinishReceive = gateFinishReceive
        self.finishReceiveGateOpen = !gateFinishReceive
    }

    /// 雷电线插着没有：拔掉时端口断开、建不起会话、已有会话的活性监听报错。
    var isPlugged: Bool {
        get { lock.withLock { _isPlugged } }
        set { lock.withLock { _isPlugged = newValue } }
    }

    /// 被控端（发送方）准备过几次会话：每次协商一次。
    var senderPrepares: Int { lock.withLock { _senderPrepares } }
    var bulkSendsStarted: Int { lock.withLock { _bulkSendsStarted } }
    var bulkFinishReceivesStarted: Int { lock.withLock { _bulkFinishReceivesStarted } }
    var bulkCancelCount: Int { lock.withLock { _bulkCancelCount } }

    func openBulkGate() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            bulkGateOpen = true
            defer { bulkGate = nil }
            return bulkGate
        }
        waiter?.resume()
    }

    func openFinishReceiveGate() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            finishReceiveGateOpen = true
            defer { finishReceiveGate = nil }
            return finishReceiveGate
        }
        waiter?.resume()
    }

    var failNextSend: Bool {
        get { lock.withLock { _failNextSend } }
        set { lock.withLock { _failNextSend = newValue } }
    }

    /// 下一次批量发送以它失败。
    var nextBulkSendError: LocalRDMABridgeError? {
        get { lock.withLock { _nextBulkSendError } }
        set { lock.withLock { _nextBulkSendError = newValue } }
    }

    /// 每发出一帧记一次所在的会话。
    var sentSessions: [UUID] { lock.withLock { _sentSessions } }

    func rdmaDiagnostics() async -> LocalRDMADiagnostics? {
        guard answers else {
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        return LocalRDMADiagnostics(supported: true, enabled: true,
                                    ports: [LocalRDMAPortInfo(deviceName: "rdma_en2", isActive: isPlugged, linkGbps: 80)])
    }

    func rdmaPrepareSession(id: UUID, preferredDevice: String?, isSender: Bool,
                            stripBytes: Int) async throws -> LocalRDMASessionEndpoint {
        guard isPlugged else { throw LocalRDMABridgeError.failed("no active port") }
        if isSender { lock.withLock { _senderPrepares += 1 } }
        return LocalRDMASessionEndpoint(deviceName: preferredDevice ?? "rdma_en2", gidHex: "c86b86136aaa482ba37d414ab734eb46",
                                        controlQPN: isSender ? 10 : 20, controlPSN: isSender ? 100 : 200,
                                        pixelQPN: isSender ? 11 : 21, pixelPSN: isSender ? 101 : 201,
                                        stripBytes: stripBytes, maxMRBytes: RemoteRDMAGeometry.maxMRBytesSafe, linkGbps: 80,
                                        bulkQPN: bulk ? (isSender ? 12 : 22) : nil, bulkPSN: bulk ? (isSender ? 102 : 202) : nil,
                                        bulkChunkBytes: bulk ? 1024 * 1024 : nil)
    }

    func rdmaBulkPrepareReceive(id: UUID, handle: FileHandle?, path: String?, offset: UInt64,
                                length: UInt64) async throws -> UInt64 {
        lock.withLock {
            let token = nextToken
            nextToken += 1
            preparedLengths[token] = length
            return token
        }
    }

    func rdmaBulkFinishReceive(id: UUID, token: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        guard let length = lock.withLock({ () -> UInt64? in
            _bulkFinishReceivesStarted += 1
            return preparedLengths.removeValue(forKey: token)
        }) else {
            throw LocalRDMABridgeError.bulkSkipped("missing token")
        }
        if gateFinishReceive {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let open = lock.withLock { () -> Bool in
                    if finishReceiveGateOpen || cancelledTokens.contains(token) { return true }
                    finishReceiveGate = continuation
                    return false
                }
                if open { continuation.resume() }
            }
        }
        let cancelled = lock.withLock { cancelledTokens.contains(token) }
        if cancelled {
            throw LocalRDMABridgeError.bulkSkipped("RDMA bulk receive cancelled")
        }
        return LocalRDMABulkTransferResult(bytesTransferred: length, sha256Hex: "stub-\(length)")
    }

    func rdmaBulkCancelReceive(id: UUID, token: UInt64) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            _bulkCancelCount += 1
            cancelledTokens.insert(token)
            preparedLengths.removeValue(forKey: token)
            defer { finishReceiveGate = nil }
            return finishReceiveGate
        }
        waiter?.resume()
    }

    func rdmaBulkSend(id: UUID, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                      transferToken: UInt64, timeoutMillis: Int) async throws -> LocalRDMABulkTransferResult {
        let failure = lock.withLock { () -> LocalRDMABridgeError? in
            _bulkSendsStarted += 1
            defer { _nextBulkSendError = nil }
            return _nextBulkSendError
        }
        if let failure { throw failure }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let open = lock.withLock { () -> Bool in
                if bulkGateOpen { return true }
                bulkGate = continuation
                return false
            }
            if open { continuation.resume() }
        }
        return LocalRDMABulkTransferResult(bytesTransferred: length, sha256Hex: "stub-\(length)")
    }

    func rdmaConnectSession(id: UUID, peerEndpoint: LocalRDMASessionEndpoint, probeTimeoutMillis: Int) async throws {}

    func rdmaSendFrame(id: UUID, surface: LocalRDMASurfaceBox,
                       header: LocalRDMAFrameHeader) async throws -> LocalRDMASendResult {
        let fail = lock.withLock { () -> Bool in
            if _failNextSend {
                _failNextSend = false
                return true
            }
            _sentSessions.append(id)
            return false
        }
        if fail { throw LocalRDMABridgeError.failed("simulated_cable_unplug") }
        return LocalRDMASendResult(rxMicros: 100, transferredBytes: header.totalBytes)
    }

    func rdmaReceiveNextFrame(id: UUID,
                              timeoutMillis: Int) async throws -> (surface: LocalRDMASurfaceBox, header: LocalRDMAFrameHeader)? {
        try? await Task.sleep(for: .milliseconds(max(50, min(timeoutMillis, 200))))
        return nil
    }

    func rdmaWakeSession(id: UUID) {}

    func rdmaReceiveNextInput(id: UUID, timeoutMillis: Int) async throws -> LocalRDMAInputEvent? {
        guard isPlugged else { throw LocalRDMABridgeError.failed("RDMA device removed") }
        try? await Task.sleep(for: .milliseconds(max(50, min(timeoutMillis, 200))))
        return nil
    }

    func rdmaMeasureRTT(id: UUID, timeoutMillis: Int) async throws -> UInt32 {
        try? await Task.sleep(for: .milliseconds(50))
        return 10
    }

    func rdmaCloseSession(id: UUID) async {}
}

/// 手动出帧的采集源，记下被要求切到 / 切回 RDMA 原始像素的次序。
private final class RawFrameSource: RemoteDesktopFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
    private var toggles: [Bool] = []

    var rawToggles: [Bool] { lock.withLock { toggles } }

    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws {
        lock.withLock { self.onFrame = onFrame }
    }

    func stop() {
        lock.withLock { onFrame = nil }
    }

    func enableRawRDMA() {
        lock.withLock { toggles.append(true) }
    }

    func disableRawRDMA() {
        lock.withLock { toggles.append(false) }
    }

    func emit(_ buffer: CVPixelBuffer) {
        let handler = lock.withLock { onFrame }
        handler?(buffer, DispatchTime.now().uptimeNanoseconds)
    }
}

private final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) { lock.withLock { items.append(item) } }
    var values: [Element] { lock.withLock { items } }
    var count: Int { values.count }
}

/// 手动触发的链路监视器。
private final class ManualLinkWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?

    func arm(_ onChange: @escaping @Sendable () -> Void) -> AnyObject {
        lock.withLock { self.onChange = onChange }
        return self
    }

    func fire() { lock.withLock { onChange }?() }
}
