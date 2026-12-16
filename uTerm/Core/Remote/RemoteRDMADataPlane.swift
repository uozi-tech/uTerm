/// RDMA QP0 快道输入与 TCP 可靠兜底输入双路并行的去重窗口。
///
/// - 主控端同时经 RDMA QP0（微秒级直达）与 TCP（100% 不丢兜底）发送离散输入（按键/点击/滚轮），
///   使用同一套单调 `sequence`。
/// - RDMA QP0 先到时记录 `sequence` 并立即注入；后到的 TCP 副本命中去重表直接忽略。
/// - 若 UC QP 偶发丢包导致 RDMA 未到，TCP 兜底副本未命中去重表，照常注入，保证零丢键且零重击。
nonisolated struct RemoteRDMAInputDeduplicator: Sendable {
    private var appliedViaRDMA: Set<UInt32> = []
    private var highestRDMA: UInt32 = 0
    private var hasRDMA = false
    private let maxWindow = 256

    /// RDMA QP0 收到非 `.move` 离散输入时调用：若 TCP 尚未处理过且 RDMA 也未重复收到，返回 true 并记入去重窗。
    mutating func shouldApplyRDMA(sequence: UInt32, latestTCP: UInt32) -> Bool {
        if Int32(bitPattern: sequence &- latestTCP) <= 0 {
            return false
        }
        guard appliedViaRDMA.insert(sequence).inserted else { return false }
        if !hasRDMA || Int32(bitPattern: sequence &- highestRDMA) > 0 {
            highestRDMA = sequence
            hasRDMA = true
        }
        if appliedViaRDMA.count > maxWindow {
            let cutoff = highestRDMA &- UInt32(maxWindow)
            appliedViaRDMA = appliedViaRDMA.filter { Int32(bitPattern: $0 &- cutoff) > 0 }
        }
        return true
    }

    /// TCP 控制通道收到输入时调用：若该序号已由 RDMA QP0 提前注入，消费记录并返回 false。
    mutating func shouldApplyTCP(sequence: UInt32) -> Bool {
        appliedViaRDMA.remove(sequence) == nil
    }
}

#if os(macOS)
import CoreGraphics
import CoreVideo
import Foundation
import IOSurface

/// `LocalRDMASessionEndpoint` 与线上 `RemoteRDMAOffer` 的互转。
nonisolated extension LocalRDMASessionEndpoint {
    func toOffer(sessionID: UUID) -> RemoteRDMAOffer {
        RemoteRDMAOffer(
            sessionID: sessionID,
            deviceName: deviceName,
            portNum: portNum,
            gidHex: gidHex,
            gidIndex: gidIndex,
            controlQP: RemoteRDMAQPEndpoint(qpn: controlQPN, psn: controlPSN, mtu: mtu),
            pixelQP: RemoteRDMAQPEndpoint(qpn: pixelQPN, psn: pixelPSN, mtu: mtu),
            stripBytes: stripBytes,
            maxMRBytes: maxMRBytes,
            linkGbps: linkGbps,
            bulkQP: bulkQPN.flatMap { qpn in bulkPSN.map { RemoteRDMAQPEndpoint(qpn: qpn, psn: $0, mtu: mtu) } },
            bulkChunkBytes: bulkChunkBytes
        )
    }

    init(offer: RemoteRDMAOffer) {
        self.init(
            deviceName: offer.deviceName,
            portNum: offer.portNum,
            gidIndex: offer.gidIndex,
            gidHex: offer.gidHex,
            controlQPN: offer.controlQP.qpn,
            controlPSN: offer.controlQP.psn,
            pixelQPN: offer.pixelQP.qpn,
            pixelPSN: offer.pixelQP.psn,
            mtu: offer.pixelQP.mtu,
            stripBytes: offer.stripBytes,
            maxMRBytes: offer.maxMRBytes,
            linkGbps: offer.linkGbps,
            bulkQPN: offer.bulkQP?.qpn,
            bulkPSN: offer.bulkQP?.psn,
            bulkChunkBytes: offer.bulkChunkBytes
        )
    }
}

/// 被控端（Host）单条远控连接上的雷电 RDMA 零编码发送通道。
///
/// 同一条远控连接下的多路并发桌面流共用这一对 2-QP（QP0 控制 + QP1 像素条带）：
/// - 局域网认证完成后自动探活建链；若两端未经雷电直连（例如走 Wi-Fi），350 ms 内静默放弃、不干扰 HEVC。
/// - 帧传输中途任何 RDMA 错误都会原子切换至 `tornDown`、发送 `rdmaTeardown`（78）并触发 `onTeardown`，
///   各路 `RemoteDesktopStreamer` 在下一帧立即无缝热回退至 HEVC，不关闭任何桌面窗口。
nonisolated final class RemoteRDMASenderChannel: @unchecked Sendable {
    private enum State {
        case idle
        case negotiating(sessionID: UUID, local: LocalRDMASessionEndpoint)
        case active(sessionID: UUID, maxMRBytes: UInt64, stripBytes: Int, linkGbps: Int?, hasBulk: Bool)
        case tornDown
    }

    /// 超过该静默时长再出帧时，经 TCP 控制通道发一次 `rdmaWake`（77）辅助瞬时唤醒；
    /// 配合 C 端 250 ms 纯自旋 + 0.5 ms / 4 ms 分级微睡，不再依赖易抖动的 Wi-Fi TCP 唤醒。
    static let idleWakeThresholdNanos: UInt64 = 200_000_000
    /// Apple Silicon 雷电 5 RDMA 在 QP `RTR→RTS` 后硬件建链实测耗时可达 250–450 ms（尤其重连/采集并发时）；
    /// 仅当双端均有 `PORT_ACTIVE` 雷电 RDMA 端口才会进入探活，且桌面开流受 `waitForNegotiation(450 ms)` 上限保护并支持
    /// `rdmaDidActivate()` 热升级，拉宽到 1500 ms 可彻底避免探活误超时永久退回 HEVC。
    static let defaultProbeTimeoutMillis = 1500

    private let bridge: any LocalRDMABridgeClient
    private let probeTimeoutMillis: Int
    private let lock = NSLock()
    /// 专用高优先级串行发送队列：把 GPU 差分（`RemoteRDMAMetalDiff`）移出 `link.queue`，避免阻塞 120Hz 滚轮输入注入与新帧入队。
    private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.remote.rdma.send", qos: .userInteractive)
    private struct PendingSend {
        let channel: UInt32
        let sequence: UInt32
        let surfaceBox: LocalRDMASurfaceBox
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let totalBytes: Int
        let pixelFormat: OSType
        let dirtyRects: [CGRect]?
        let captureNanos: UInt64
        let link: RemoteLink
        let completion: @Sendable (Result<LocalRDMASendResult, Error>) -> Void
    }

    private var state: State = .idle
    private var slotTrackers: [UInt32: RemoteRDMASlotTracker] = [:]
    private var metalDiffs: [UInt32: RemoteRDMAMetalDiff] = [:]
    /// 单会话 RDMA 发送严格 1 帧在途 + 按通道 latest-wins 合并：
    /// 彻底避免多窗口并发推流时 XPC/RDMA 发送任务无限堆叠导致等待 credit/ACK 超时拆除并回退模糊 HEVC。
    private var sendInFlight = false
    private var pendingByChannel: [UInt32: PendingSend] = [:]
    private var pendingOrder: [UInt32] = []
    private var lastSendNanos: UInt64 = 0
    private var negotiationWaiters: [CheckedContinuation<Void, Never>] = []
    private var negotiationSettled = false
    private var inputReceiveTask: Task<Void, Never>?
    private var onInput: (@Sendable (_ channel: UInt32, _ sequence: UInt32, _ payload: Data) -> Void)?
    private var onActive: (@Sendable () -> Void)?
    private var onTeardown: (@Sendable () -> Void)?
    /// onTeardown 只回调一次：通道第一次转入 tornDown 时（不论原因）。
    private var teardownFired = false
    /// 正在跑的批量传输任务数（下载发送、上传预挂、上传收尾）。
    private var bulkTasksInFlight = 0
    /// 已经 uploadPrepare 成功、还没等到对应 uploadFinish 的令牌；也算在途（对端随时会开始发）。
    private var preparedUploadTokens: Set<UInt64> = []
    private var bulkIdleWaiters: [@Sendable () -> Void] = []
    /// uploadPrepare 之后这么久还没等到 uploadFinish 就撤销预挂（对端那边已经失败或消息丢了），免得 QP2 一直被占着。
    static let preparedUploadExpiry: Duration = .seconds(5)

    init(bridge: any LocalRDMABridgeClient, probeTimeoutMillis: Int = RemoteRDMASenderChannel.defaultProbeTimeoutMillis,
         onInput: (@Sendable (_ channel: UInt32, _ sequence: UInt32, _ payload: Data) -> Void)? = nil,
         onActive: (@Sendable () -> Void)? = nil,
         onTeardown: (@Sendable () -> Void)? = nil) {
        self.bridge = bridge
        self.probeTimeoutMillis = probeTimeoutMillis
        self.onInput = onInput
        self.onActive = onActive
        self.onTeardown = onTeardown
    }

    var isActive: Bool {
        lock.withLock {
            if case .active = state { return true }
            return false
        }
    }

    var activeLinkGbps: Int? {
        lock.withLock {
            if case .active(_, _, _, let gbps, _) = state { return gbps }
            return nil
        }
    }

    var activeMaxMRBytes: UInt64? {
        lock.withLock {
            if case .active(_, let maxMR, _, _, _) = state { return maxMR }
            return nil
        }
    }

    var isBulkActive: Bool {
        lock.withLock {
            if case .active(_, _, _, _, let hasBulk) = state { return hasBulk }
            return false
        }
    }

    /// 有 QP2 批量传输在途：下载正在发，或上传从 uploadPrepare 成功到对应的 uploadFinish 结束（预挂后
    /// `preparedUploadExpiry` 内没等到 finish 会自动撤销，算结束）。服务端据此决定能不能把 RDMA 让给别的连接。
    var isBulkTransferInFlight: Bool {
        lock.withLock { bulkTasksInFlight > 0 || !preparedUploadTokens.isEmpty }
    }

    /// 在途批量传输全部结束时回调一次（在任意线程）；调用时已经空闲就立即同步回调。
    func notifyWhenBulkIdle(_ handler: @escaping @Sendable () -> Void) {
        let idleNow = lock.withLock { () -> Bool in
            if bulkTasksInFlight == 0 && preparedUploadTokens.isEmpty { return true }
            bulkIdleWaiters.append(handler)
            return false
        }
        if idleNow { handler() }
    }

    /// 在锁里改完在途计数后调用：变成空闲就把等着的回调取出来（在锁外调用）。
    private func takeBulkIdleWaitersLocked() -> [@Sendable () -> Void] {
        guard bulkTasksInFlight == 0, preparedUploadTokens.isEmpty, !bulkIdleWaiters.isEmpty else { return [] }
        let waiters = bulkIdleWaiters
        bulkIdleWaiters.removeAll()
        return waiters
    }

    private func finishBulkTask(releasingToken token: UInt64? = nil, holdingToken newToken: UInt64? = nil) {
        let waiters = lock.withLock { () -> [@Sendable () -> Void] in
            bulkTasksInFlight -= 1
            if let token { preparedUploadTokens.remove(token) }
            if let newToken { preparedUploadTokens.insert(newToken) }
            return takeBulkIdleWaitersLocked()
        }
        for waiter in waiters { waiter() }
    }

    /// 判定这一帧 `CVPixelBuffer` 能否直接经零拷贝 RDMA 发出（无锁重开销，适合在 `link.queue` 每帧调用）。
    /// 支持原生 8-bit `32BGRA` 与 10-bit Display P3 `'l10r'`（同为 4 BPP，0 额外带宽）。
    func canSend(pixelBuffer: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard fmt == kCVPixelFormatType_32BGRA || fmt == kCVPixelFormatType_ARGB2101010LEPacked,
              let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
            return false
        }
        let allocSize = UInt64(IOSurfaceGetAllocSize(surfaceRef))
        guard allocSize > 0, allocSize <= RemoteRDMAGeometry.maxFrameBytesMultiMR else { return false }
        return lock.withLock {
            if case .active = state { return true }
            return false
        }
    }

    func resetChannel(_ channel: UInt32) {
        let dropped: PendingSend? = lock.withLock {
            _ = slotTrackers.removeValue(forKey: channel)
            _ = metalDiffs.removeValue(forKey: channel)
            pendingOrder.removeAll { $0 == channel }
            return pendingByChannel.removeValue(forKey: channel)
        }
        dropped?.completion(.success(LocalRDMASendResult(rxMicros: 0, transferredBytes: 0)))
    }

    /// 等正在进行的 RDMA 建链协商收尾（最多等 `limit`），避免刚连上马上开桌面流时错过 5 ms 内的 RDMA 激活窗口。
    func waitForNegotiation(limit: Duration) async {
        let alreadySettled = lock.withLock { negotiationSettled }
        guard !alreadySettled else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let done = self.lock.withLock { () -> Bool in
                        if self.negotiationSettled { return true }
                        self.negotiationWaiters.append(continuation)
                        return false
                    }
                    if done { continuation.resume() }
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func markNegotiationSettled() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            negotiationSettled = true
            let list = negotiationWaiters
            negotiationWaiters.removeAll()
            return list
        }
        for waiter in waiters { waiter.resume() }
    }

    /// 局域网认证完成后发起 RDMA 协商：探测本机活跃雷电 RDMA 端口 → 准备 2-QP → 发送 `rdmaOffer`（75）。
    func startNegotiation(link: RemoteLink) {
        Task { [weak self] in
            guard let self else { return }
            guard let diagnostics = await self.bridge.rdmaDiagnostics(),
                  diagnostics.enabled,
                  let activePort = diagnostics.activePorts.first else {
                self.markNegotiationSettled()
                return
            }
            let sessionID = UUID()
            do {
                let local = try await self.bridge.rdmaPrepareSession(
                    id: sessionID,
                    preferredDevice: activePort.deviceName,
                    isSender: true,
                    stripBytes: RemoteRDMAGeometry.defaultStripBytes
                )
                let shouldSend = self.lock.withLock { () -> Bool in
                    guard case .idle = self.state else { return false }
                    self.state = .negotiating(sessionID: sessionID, local: local)
                    return true
                }
                guard shouldSend else {
                    await self.bridge.rdmaCloseSession(id: sessionID)
                    self.markNegotiationSettled()
                    return
                }
                let offer = local.toOffer(sessionID: sessionID)
                link.send(RemoteMessage(.rdmaOffer, payload: RemoteJSON.encode(offer)))
            } catch {
                self.markNegotiationSettled()
                AppLogger.info("雷电 RDMA：本机准备会话失败，保持 HEVC（\(error.localizedDescription)）",
                               category: RemoteLog.category)
            }
        }
    }

    /// 收到主控端回发的 `rdmaOffer`（75）：将本地 2-QP 切到 RTR → RTS 并执行 QP0 PING/PONG 探活。
    func handlePeerOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        let localEndpoint: LocalRDMASessionEndpoint? = lock.withLock {
            guard case .negotiating(let sid, let local) = state, sid == offer.sessionID else { return nil }
            return local
        }
        guard let localEndpoint else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.bridge.rdmaConnectSession(
                    id: offer.sessionID,
                    peerEndpoint: LocalRDMASessionEndpoint(offer: offer),
                    probeTimeoutMillis: self.probeTimeoutMillis
                )
                let negotiatedMaxMR = min(localEndpoint.maxMRBytes, offer.maxMRBytes)
                let negotiatedStrip = min(localEndpoint.stripBytes, offer.stripBytes)
                let gbps = offer.linkGbps ?? localEndpoint.linkGbps
                let hasBulk = localEndpoint.bulkQPN != nil && offer.bulkQP != nil
                let activated = self.lock.withLock { () -> Bool in
                    guard case .negotiating(let sid, _) = self.state, sid == offer.sessionID else { return false }
                    self.state = .active(sessionID: offer.sessionID, maxMRBytes: negotiatedMaxMR,
                                         stripBytes: negotiatedStrip, linkGbps: gbps, hasBulk: hasBulk)
                    self.lastSendNanos = DispatchTime.now().uptimeNanoseconds
                    return true
                }
                guard activated else {
                    await self.bridge.rdmaCloseSession(id: offer.sessionID)
                    self.markNegotiationSettled()
                    return
                }
                self.markNegotiationSettled()
                self.startInputReceiveLoop(sessionID: offer.sessionID)
                self.onActive?()
                link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                    RemoteRDMAReady(sessionID: offer.sessionID, accepted: true))))
                AppLogger.notice("雷电 RDMA：数据面已连通（\(localEndpoint.deviceName) ↔ \(offer.deviceName)，"
                                 + "\(gbps.map { "\($0) Gbps" } ?? "活跃")，零编码原始像素就绪）",
                                 category: RemoteLog.category)
            } catch {
                link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                    RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: error.localizedDescription))))
                self.teardownInternal(expectedSessionID: offer.sessionID, notifyPeer: nil, reason: "probe_failed")
                AppLogger.info("雷电 RDMA：探活未通过，静默保持 HEVC（\(error.localizedDescription)）",
                               category: RemoteLog.category)
            }
        }
    }

    /// 主控端提前拒绝 RDMA（无活跃雷电端口等）。
    func handlePeerReady(_ ready: RemoteRDMAReady) {
        guard !ready.accepted else { return }
        teardownInternal(expectedSessionID: ready.sessionID, notifyPeer: nil, reason: ready.reason ?? "rejected")
    }

    /// 收到主控端发来的 `rdmaTeardown`（78）。
    func handlePeerTeardown(_ teardown: RemoteRDMATeardown) {
        teardownInternal(expectedSessionID: teardown.sessionID, notifyPeer: nil, reason: teardown.reason)
    }

    /// 零拷贝发送一帧 `CVPixelBuffer` 的脏条带；若 RDMA 出错立即拆除并回调 `.failure`，调用方立刻热回退 HEVC。
    func sendFrame(channel: UInt32, sequence: UInt32, image: CVPixelBuffer, dirtyRects: [CGRect]?,
                   captureNanos: UInt64, link: RemoteLink,
                   completion: @escaping @Sendable (Result<LocalRDMASendResult, Error>) -> Void) {
        guard let surfaceRef = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() else {
            completion(.failure(LocalRDMABridgeError.failed("CVPixelBuffer has no IOSurface")))
            return
        }
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surfaceRef)
        let totalBytes = min(IOSurfaceGetAllocSize(surfaceRef), bytesPerRow * height)
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        let surfaceObj: IOSurface = unsafeBitCast(surfaceRef, to: IOSurface.self)
        let surfaceBox = LocalRDMASurfaceBox(surface: surfaceObj)

        let item = PendingSend(
            channel: channel, sequence: sequence, surfaceBox: surfaceBox,
            width: width, height: height, bytesPerRow: bytesPerRow,
            totalBytes: totalBytes, pixelFormat: pixelFormat, dirtyRects: dirtyRects,
            captureNanos: captureNanos, link: link, completion: completion
        )

        let (accepted, superseded, shouldStart): (Bool, PendingSend?, Bool) = lock.withLock {
            guard case .active = state,
                  totalBytes > 0, UInt64(totalBytes) <= RemoteRDMAGeometry.maxFrameBytesMultiMR else {
                return (false, nil, false)
            }
            if !sendInFlight {
                sendInFlight = true
                return (true, nil, true)
            }
            let prev = pendingByChannel.updateValue(item, forKey: channel)
            if prev == nil { pendingOrder.append(channel) }
            return (true, prev, false)
        }

        if let superseded {
            // 同通道已有更新的一帧到达：直接无错结束被覆盖的旧帧，绝不拖死 XPC 队列。
            superseded.completion(.success(LocalRDMASendResult(rxMicros: 0, transferredBytes: 0)))
        }
        guard accepted else {
            completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel inactive")))
            return
        }
        if shouldStart {
            dispatchPendingSend(item)
        }
    }

    private func dispatchPendingSend(_ item: PendingSend) {
        // 把 GPU 差分（可能耗 1.5–2.5 ms）与槽位准备移出 link.queue，防止阻塞 120Hz 滚轮/鼠标输入注入。
        sendQueue.async { [weak self] in
            guard let self else {
                item.completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel deallocated")))
                return
            }
            let activeStripBytes: Int? = self.lock.withLock {
                guard case .active(_, _, let sb, _, _) = self.state,
                      item.totalBytes > 0, UInt64(item.totalBytes) <= RemoteRDMAGeometry.maxFrameBytesMultiMR else { return nil }
                return sb
            }
            guard let activeStripBytes else {
                item.completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel inactive")))
                self.finishInFlightAndPumpNext()
                return
            }

            let surfaceRef: IOSurfaceRef = unsafeBitCast(item.surfaceBox.surface, to: IOSurfaceRef.self)
            let stripCount = RemoteRDMAGeometry.stripCount(totalBytes: item.totalBytes, stripBytes: activeStripBytes)
            let sckMask: UInt64? = item.dirtyRects.map {
                RemoteRDMAGeometry.dirtyStripMask(
                    dirtyRects: $0, frameHeight: item.height, bytesPerRow: item.bytesPerRow,
                    totalBytes: item.totalBytes, stripBytes: activeStripBytes)
            }
            // 快速全屏滚动时 SCK 脏矩形已覆盖 >= 75% 条带：直接跳过 184 MB GPU 差分与整帧快照拷贝（省 1.5–2.5 ms/帧），
            // 并重置 diff 基准让滚动停下后下一帧干净重同步。
            let skipGPUDiff = sckMask.map { stripCount >= 8 && $0.nonzeroBitCount * 4 >= stripCount * 3 } ?? false

            let diffEngine: RemoteRDMAMetalDiff? = self.lock.withLock {
                if let existing = self.metalDiffs[item.channel] { return existing }
                guard !skipGPUDiff, let created = RemoteRDMAMetalDiff() else { return nil }
                self.metalDiffs[item.channel] = created
                return created
            }

            let rawMask: UInt64
            if skipGPUDiff, let sckMask {
                diffEngine?.reset()
                rawMask = sckMask
            } else if let gpuDiff = diffEngine?.diff(surface: surfaceRef, width: item.width, height: item.height,
                                                     bytesPerRow: item.bytesPerRow, pixelFormat: item.pixelFormat,
                                                     totalBytes: item.totalBytes, stripBytes: activeStripBytes) {
                if gpuDiff.dirtyStripMask == 0 {
                    item.completion(.success(LocalRDMASendResult(rxMicros: 0, transferredBytes: 0)))
                    self.finishInFlightAndPumpNext()
                    return
                }
                rawMask = gpuDiff.dirtyStripMask
            } else {
                rawMask = sckMask ?? RemoteRDMAGeometry.dirtyStripMask(
                    dirtyRects: item.dirtyRects, frameHeight: item.height, bytesPerRow: item.bytesPerRow,
                    totalBytes: item.totalBytes, stripBytes: activeStripBytes)
            }

            let prepared: (sessionID: UUID, header: LocalRDMAFrameHeader, needsWake: Bool)? = self.lock.withLock {
                guard case .active(let sid, _, let stripBytes, _, _) = self.state,
                      item.totalBytes > 0, UInt64(item.totalBytes) <= RemoteRDMAGeometry.maxFrameBytesMultiMR else { return nil }
                // 启用双缓冲 slot 0/1 乒乓交替（singleSlot: false）：
                // 接收端在 uTermShellAgent 发出 FRAME_ACK 后，uTerm 的 Metal 仍在异步读取上一帧 IOSurface；
                // 单槽覆写会在快速滚动时产生条带级读写竞态（重影/发糊），双槽乒乓彻底根治且全屏滚动零额外带宽。
                var tracker = self.slotTrackers[item.channel] ?? RemoteRDMASlotTracker(singleSlot: false)
                let (slot, sendMask) = tracker.nextSend(
                    width: item.width, height: item.height, bytesPerRow: item.bytesPerRow,
                    totalBytes: item.totalBytes, dirtyMask: rawMask, stripBytes: stripBytes)
                self.slotTrackers[item.channel] = tracker
                let now = DispatchTime.now().uptimeNanoseconds
                let needsWake = self.lastSendNanos == 0 || (now &- self.lastSendNanos) >= Self.idleWakeThresholdNanos
                self.lastSendNanos = now
                let header = LocalRDMAFrameHeader(
                    channel: item.channel, slot: slot, sequence: item.sequence,
                    width: item.width, height: item.height, bytesPerRow: item.bytesPerRow,
                    pixelFormat: item.pixelFormat, totalBytes: item.totalBytes,
                    dirtyStripMask: sendMask, captureNanos: item.captureNanos)
                return (sid, header, needsWake)
            }

            guard let prepared else {
                item.completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel inactive")))
                self.finishInFlightAndPumpNext()
                return
            }

            if prepared.needsWake {
                item.link.send(RemoteMessage(.rdmaWake, payload: RemoteJSON.encode(
                    RemoteRDMAWake(sessionID: prepared.sessionID, channel: item.channel))))
            }

            Task.detached(priority: .high) { [weak self] in
                guard let self else { return }
                do {
                    let result = try await self.bridge.rdmaSendFrame(
                        id: prepared.sessionID, surface: item.surfaceBox, header: prepared.header)
                    self.lock.withLock { self.lastSendNanos = DispatchTime.now().uptimeNanoseconds }
                    item.completion(.success(result))
                    self.finishInFlightAndPumpNext()
                } catch {
                    self.teardownInternal(expectedSessionID: prepared.sessionID, notifyPeer: item.link,
                                          reason: error.localizedDescription)
                    item.completion(.failure(error))
                    self.finishInFlightAndPumpNext()
                }
            }
        }
    }

    private func finishInFlightAndPumpNext() {
        let next: PendingSend? = lock.withLock {
            guard case .active = state else {
                sendInFlight = false
                return nil
            }
            while !pendingOrder.isEmpty {
                let ch = pendingOrder.removeFirst()
                if let queued = pendingByChannel.removeValue(forKey: ch) {
                    return queued
                }
            }
            sendInFlight = false
            return nil
        }
        if let next {
            dispatchPendingSend(next)
        }
    }

    /// 处理主控端发来的 QP2 大文件直传协调请求（`rdmaBulkRequest` = 79）。
    /// 失败或忙碌时仅通过 `rdmaBulkReply(ok: false)` 让客户端静默回退 TCP，不影响 QP0/QP1 桌面画面。
    func handleBulkRequest(_ request: RemoteRDMABulkRequest, link: RemoteLink) {
        let activeID: UUID? = lock.withLock {
            guard case .active(let sid, _, _, _, let hasBulk) = state, hasBulk, sid == request.sessionID else { return nil }
            return sid
        }
        guard let sessionID = activeID else {
            link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: "RDMA QP2 bulk unavailable"))))
            return
        }
        lock.withLock { bulkTasksInFlight += 1 }
        Task.detached(priority: .medium) { [weak self, bridge] in
            let reply: RemoteRDMABulkReply
            var heldToken: UInt64?
            var releasedToken: UInt64?
            switch request.direction {
            case .download:
                do {
                    let sent = try await bridge.rdmaBulkSend(
                        id: sessionID, handle: nil, path: request.path,
                        offset: request.offset, length: request.length, timeoutMillis: 10_000)
                    reply = RemoteRDMABulkReply(
                        requestID: request.requestID, ok: true,
                        bytesTransferred: sent.bytesTransferred, sha256: sent.sha256Hex)
                } catch {
                    reply = RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: error.localizedDescription)
                }
            case .uploadPrepare:
                do {
                    let token = try await bridge.rdmaBulkPrepareReceive(
                        id: sessionID, handle: nil, path: request.path,
                        offset: request.offset, length: request.length)
                    reply = RemoteRDMABulkReply(requestID: request.requestID, ok: true, transferToken: token)
                    heldToken = token
                } catch {
                    reply = RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: error.localizedDescription)
                }
            case .uploadFinish:
                guard let token = request.transferToken else {
                    reply = RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: "missing transferToken")
                    break
                }
                releasedToken = token
                do {
                    let received = try await bridge.rdmaBulkFinishReceive(
                        id: sessionID, token: token, timeoutMillis: 10_000)
                    let matches = request.sha256 == nil || request.sha256 == received.sha256Hex
                    reply = RemoteRDMABulkReply(
                        requestID: request.requestID, ok: matches,
                        bytesTransferred: received.bytesTransferred, sha256: received.sha256Hex,
                        error: matches ? nil : "SHA-256 mismatch")
                } catch {
                    reply = RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: error.localizedDescription)
                }
            }
            link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(reply)))
            guard let self else { return }
            self.finishBulkTask(releasingToken: releasedToken, holdingToken: heldToken)
            if let heldToken {
                self.expirePreparedUpload(token: heldToken, sessionID: sessionID)
            }
        }
    }

    /// 预挂的上传接收迟迟等不到 uploadFinish：撤销预挂、放掉在途计数。
    private func expirePreparedUpload(token: UInt64, sessionID: UUID) {
        Task.detached(priority: .utility) { [weak self, bridge] in
            try? await Task.sleep(for: Self.preparedUploadExpiry)
            guard let self else { return }
            let (expired, waiters) = self.lock.withLock { () -> (Bool, [@Sendable () -> Void]) in
                guard self.preparedUploadTokens.remove(token) != nil else { return (false, []) }
                return (true, self.takeBulkIdleWaitersLocked())
            }
            if expired { bridge.rdmaBulkCancelReceive(id: sessionID, token: token) }
            for waiter in waiters { waiter() }
        }
    }

    /// 普通断开：`close()`。让出给别的连接：`close(notifyPeer: link)`，给对端发 rdmaTeardown，对端立即转为非活跃。
    /// 两种都让 onTeardown 回调恰好一次（若之前没有回调过）。
    func close(notifyPeer link: RemoteLink?) {
        teardownInternal(expectedSessionID: nil, notifyPeer: link, reason: link == nil ? "connection_closed" : "yielded")
    }

    func close() {
        close(notifyPeer: nil)
    }

    private func startInputReceiveLoop(sessionID: UUID) {
        guard onInput != nil else { return }
        let task = Task.detached(priority: .high) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled && self.isActive {
                do {
                    guard let event = try await self.bridge.rdmaReceiveNextInput(id: sessionID, timeoutMillis: 1000) else {
                        continue
                    }
                    self.onInput?(event.channel, event.sequence, event.payload)
                } catch {
                    break
                }
            }
        }
        lock.withLock {
            inputReceiveTask?.cancel()
            inputReceiveTask = task
        }
    }

    private func teardownInternal(expectedSessionID: UUID?, notifyPeer link: RemoteLink?, reason: String) {
        let (closedID, callback, inputTask, dropped, idleWaiters): (UUID?, (@Sendable () -> Void)?, Task<Void, Never>?, [PendingSend], [@Sendable () -> Void]) = lock.withLock {
            let sid: UUID?
            switch state {
            case .negotiating(let id, _), .active(let id, _, _, _, _):
                if let expectedSessionID, id != expectedSessionID { return (nil, nil, nil, [], []) }
                sid = id
            case .idle, .tornDown:
                // 指名某个会话的拆除（对端消息、探活结果）碰到空闲 / 已拆的通道：是过时消息，不动。
                if expectedSessionID != nil { return (nil, nil, nil, [], []) }
                state = .tornDown
                let fire = teardownFired ? nil : onTeardown
                teardownFired = true
                return (nil, fire, nil, [], [])
            }
            state = .tornDown
            let fire = teardownFired ? nil : onTeardown
            teardownFired = true
            // 会话拆了，预挂的上传接收随之作废。
            preparedUploadTokens.removeAll()
            slotTrackers.removeAll()
            metalDiffs.removeAll()
            let drained = Array(pendingByChannel.values)
            pendingByChannel.removeAll()
            pendingOrder.removeAll()
            let t = inputReceiveTask
            inputReceiveTask = nil
            return (sid, fire, t, drained, takeBulkIdleWaitersLocked())
        }
        for waiter in idleWaiters { waiter() }
        for pending in dropped {
            pending.completion(.failure(LocalRDMABridgeError.unavailable("RDMA session torn down")))
        }
        inputTask?.cancel()
        guard let closedID else {
            markNegotiationSettled()
            callback?()
            return
        }
        markNegotiationSettled()
        if let link {
            link.send(RemoteMessage(.rdmaTeardown, payload: RemoteJSON.encode(
                RemoteRDMATeardown(sessionID: closedID, reason: reason))))
        }
        AppLogger.notice("雷电 RDMA：数据面已拆除并热回退 HEVC（\(reason)）", category: RemoteLog.category)
        Task { [bridge] in await bridge.rdmaCloseSession(id: closedID) }
        callback?()
    }
}

/// 主控端（Controller）单条远控连接上的雷电 RDMA 零编码接收通道。
///
/// 接收来自被控端的 `rdmaOffer`（75）后先在本地把 QP 迁至 RTR → RTS 并起混合唤醒接收线程，再回发主控端 `rdmaOffer`；
/// 收到 `rdmaReady(accepted: true)`（76）后启动零拷贝 `IOSurface` 接收循环，按 `channel` 直接投递至对应的 `RemoteDesktopReceiver`。
nonisolated final class RemoteRDMAReceiverChannel: @unchecked Sendable {
    private enum State {
        case idle
        case connecting(sessionID: UUID, linkGbps: Int?, hasBulk: Bool)
        case active(sessionID: UUID, linkGbps: Int?, hasBulk: Bool)
        case tornDown
    }

    private let bridge: any LocalRDMABridgeClient
    private let lock = NSLock()
    private var state: State = .idle
    private var receiveTask: Task<Void, Never>?
    private var rttTask: Task<Void, Never>?
    private let onRawFrame: @Sendable (UInt32, CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void
    private let onStateChange: @Sendable (Bool, Int?) -> Void
    private let onRTTMicros: (@Sendable (Int?) -> Void)?

    init(bridge: any LocalRDMABridgeClient,
         onRawFrame: @escaping @Sendable (UInt32, CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void,
         onStateChange: @escaping @Sendable (Bool, Int?) -> Void,
         onRTTMicros: (@Sendable (Int?) -> Void)? = nil) {
        self.bridge = bridge
        self.onRawFrame = onRawFrame
        self.onStateChange = onStateChange
        self.onRTTMicros = onRTTMicros
    }

    var isActive: Bool {
        lock.withLock {
            if case .active = state { return true }
            return false
        }
    }

    var isBulkActive: Bool {
        lock.withLock {
            if case .active(_, _, let hasBulk) = state { return hasBulk }
            return false
        }
    }

    var activeBulkSessionID: UUID? {
        lock.withLock {
            if case .active(let sid, _, let hasBulk) = state, hasBulk { return sid }
            return nil
        }
    }

    /// 收到被控端的 `rdmaOffer`（75）：准备本地 2-QP、迁至 RTR/RTS 启动接收线程、再回发本机 `rdmaOffer`。
    func handleHostOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        Task { [weak self] in
            guard let self else { return }
            guard let diagnostics = await self.bridge.rdmaDiagnostics(),
                  diagnostics.enabled,
                  let activePort = diagnostics.activePorts.first else {
                link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                    RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: "rdma_unavailable"))))
                return
            }
            do {
                let local = try await self.bridge.rdmaPrepareSession(
                    id: offer.sessionID,
                    preferredDevice: activePort.deviceName,
                    isSender: false,
                    stripBytes: offer.stripBytes
                )
                try await self.bridge.rdmaConnectSession(
                    id: offer.sessionID,
                    peerEndpoint: LocalRDMASessionEndpoint(offer: offer),
                    probeTimeoutMillis: 0
                )
                let gbps = local.linkGbps ?? offer.linkGbps
                let hasBulk = local.bulkQPN != nil && offer.bulkQP != nil
                let stored = self.lock.withLock { () -> Bool in
                    guard case .idle = self.state else { return false }
                    self.state = .connecting(sessionID: offer.sessionID, linkGbps: gbps, hasBulk: hasBulk)
                    return true
                }
                guard stored else {
                    await self.bridge.rdmaCloseSession(id: offer.sessionID)
                    return
                }
                let replyOffer = local.toOffer(sessionID: offer.sessionID)
                link.send(RemoteMessage(.rdmaOffer, payload: RemoteJSON.encode(replyOffer)))
            } catch {
                await self.bridge.rdmaCloseSession(id: offer.sessionID)
                link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                    RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: error.localizedDescription))))
                AppLogger.info("雷电 RDMA：主控端准备失败，保持 HEVC（\(error.localizedDescription)）",
                               category: RemoteLog.category)
            }
        }
    }

    /// 收到被控端的 `rdmaReady`（76）。
    func handleHostReady(_ ready: RemoteRDMAReady, link: RemoteLink) {
        guard ready.accepted else {
            teardown(expectedSessionID: ready.sessionID, notifyPeer: nil, reason: ready.reason ?? "rejected")
            return
        }
        let started: (UUID, Int?)? = lock.withLock {
            guard case .connecting(let sid, let gbps, let hasBulk) = state, sid == ready.sessionID else { return nil }
            state = .active(sessionID: sid, linkGbps: gbps, hasBulk: hasBulk)
            return (sid, gbps)
        }
        guard let (sid, gbps) = started else { return }
        onStateChange(true, gbps)
        AppLogger.notice("雷电 RDMA：主控端零编码数据面已激活（\(gbps.map { "\($0) Gbps" } ?? "活跃")）",
                         category: RemoteLog.category)
        let task = Task.detached(priority: .high) { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop(sessionID: sid, link: link)
        }
        let probeTask: Task<Void, Never>? = onRTTMicros == nil ? nil : Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runRTTLoop(sessionID: sid)
        }
        lock.withLock {
            receiveTask = task
            rttTask = probeTask
        }
    }

    /// 经 RDMA QP0 直发远程桌面输入事件（≤ 176 B），绕过 Wi-Fi TCP 抖动。
    @discardableResult
    func sendInput(channel: UInt32, sequence: UInt32, payload: Data) -> Bool {
        guard !payload.isEmpty, payload.count <= 176 else { return false }
        let sid: UUID? = lock.withLock {
            if case .active(let id, _, _) = state { return id }
            return nil
        }
        guard let sid else { return false }
        bridge.rdmaSendInput(id: sid, channel: channel, sequence: sequence, payload: payload)
        return true
    }

    /// 上报本地显示器 VBlank 目标时间戳与刷新周期，随 QP0 PING 同步至被控端。
    func updateVBlank(targetNanos: UInt64, periodNanos: UInt32) {
        let sid: UUID? = lock.withLock {
            if case .active(let id, _, _) = state { return id }
            return nil
        }
        guard let sid else { return }
        bridge.rdmaUpdateVBlank(id: sid, targetNanos: targetNanos, periodNanos: periodNanos)
    }

    /// 在连接队列上收到 `rdmaWake`（77）：直接跨 XPC 唤醒辅助进程里的 RDMA 接收轮询线程。
    func handleWake(_ wake: RemoteRDMAWake) {
        let matches = lock.withLock { () -> Bool in
            switch state {
            case .connecting(let sid, _, _), .active(let sid, _, _): return sid == wake.sessionID
            case .idle, .tornDown: return false
            }
        }
        guard matches else { return }
        bridge.rdmaWakeSession(id: wake.sessionID)
    }

    /// 收到被控端 `rdmaTeardown`（78）。
    func handleTeardown(_ teardown: RemoteRDMATeardown) {
        self.teardown(expectedSessionID: teardown.sessionID, notifyPeer: nil, reason: teardown.reason)
    }

    /// 主控端发起 QP2 大文件下载：预挂本地 RX → 通知被控端开始发送 → 并发收齐并校验 SHA-256。
    /// 任意环节失败返回 `false` 供调用方无缝回退 TCP。
    func downloadFile(remotePath: String, localFD: Int32, offset: UInt64, length: UInt64,
                      exchange: @escaping @Sendable (RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply) async -> Bool {
        guard length > 0, let sessionID = activeBulkSessionID else { return false }
        let handle = FileHandle(fileDescriptor: localFD, closeOnDealloc: false)
        let token: UInt64
        do {
            token = try await bridge.rdmaBulkPrepareReceive(
                id: sessionID, handle: handle, path: nil, offset: offset, length: length)
        } catch {
            return false
        }
        let req = RemoteRDMABulkRequest(
            requestID: UUID(), sessionID: sessionID, direction: .download,
            path: remotePath, offset: offset, length: length)
        let bridge = self.bridge
        let localRecvTask = Task { () -> LocalRDMABulkTransferResult? in
            try? await bridge.rdmaBulkFinishReceive(id: sessionID, token: token, timeoutMillis: 10_000)
        }
        let peerReply = try? await exchange(req)
        guard let peerReply, peerReply.ok else {
            bridge.rdmaBulkCancelReceive(id: sessionID, token: token)
            _ = await localRecvTask.value
            return false
        }
        guard let localRecv = await localRecvTask.value,
              localRecv.bytesTransferred == length,
              peerReply.bytesTransferred == length,
              peerReply.sha256 == localRecv.sha256Hex else {
            return false
        }
        AppLogger.info("雷电 RDMA QP2：下载 \(remotePath) 完成（\(length) B，SHA-256 校验通过）",
                       category: RemoteLog.category)
        return true
    }

    /// 主控端发起 QP2 大文件上传：先请被控端预挂 RX → 本地经 QP2 流水线发送 → 通知被控端完成并交叉校验 SHA-256。
    /// 任意环节失败返回 `false` 供调用方无缝回退 TCP。
    func uploadFile(localFD: Int32, remotePath: String, offset: UInt64, length: UInt64,
                    exchange: @escaping @Sendable (RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply) async -> Bool {
        guard length > 0, let sessionID = activeBulkSessionID else { return false }
        let prepReq = RemoteRDMABulkRequest(
            requestID: UUID(), sessionID: sessionID, direction: .uploadPrepare,
            path: remotePath, offset: offset, length: length)
        guard let prepReply = try? await exchange(prepReq), prepReply.ok, let token = prepReply.transferToken else {
            return false
        }
        let handle = FileHandle(fileDescriptor: localFD, closeOnDealloc: false)
        let finishReq = RemoteRDMABulkRequest(
            requestID: UUID(), sessionID: sessionID, direction: .uploadFinish,
            path: remotePath, offset: offset, length: length, sha256: nil, transferToken: token)
        async let hostFinishTask: RemoteRDMABulkReply? = try? await exchange(finishReq)
        async let localSendTask: LocalRDMABulkTransferResult? = try? await bridge.rdmaBulkSend(
            id: sessionID, handle: handle, path: nil, offset: offset, length: length, timeoutMillis: 10_000)
        let (hostFinish, localSend) = await (hostFinishTask, localSendTask)
        guard let hostFinish, hostFinish.ok, let localSend,
              localSend.bytesTransferred == length,
              hostFinish.bytesTransferred == length,
              hostFinish.sha256 == localSend.sha256Hex else {
            return false
        }
        AppLogger.info("雷电 RDMA QP2：上传 \(remotePath) 完成（\(length) B，SHA-256 校验通过）",
                       category: RemoteLog.category)
        return true
    }

    func close() {
        teardown(expectedSessionID: nil, notifyPeer: nil, reason: "connection_closed")
    }

    private func runReceiveLoop(sessionID: UUID, link: RemoteLink) async {
        while !Task.isCancelled && isActive {
            do {
                guard let received = try await bridge.rdmaReceiveNextFrame(id: sessionID, timeoutMillis: 1000) else {
                    continue
                }
                let surfaceRef: IOSurfaceRef = unsafeBitCast(received.surface.surface, to: IOSurfaceRef.self)
                var pixelBuffer: Unmanaged<CVPixelBuffer>?
                let status = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surfaceRef, nil, &pixelBuffer)
                guard status == kCVReturnSuccess, let pb = pixelBuffer?.takeRetainedValue() else {
                    continue
                }
                let h = received.header
                let meta = RemoteRDMAFrameMetadata(
                    channel: h.channel, slot: h.slot, sequence: h.sequence,
                    width: h.width, height: h.height, bytesPerRow: h.bytesPerRow,
                    pixelFormat: h.pixelFormat, totalBytes: h.totalBytes,
                    transferredBytes: h.transferredBytes, captureNanos: h.captureNanos, rxMicros: h.rxMicros
                )
                onRawFrame(h.channel, pb, meta)
            } catch {
                if !Task.isCancelled && isActive {
                    teardown(expectedSessionID: sessionID, notifyPeer: link, reason: error.localizedDescription)
                }
                break
            }
        }
    }

    private func runRTTLoop(sessionID: UUID) async {
        while !Task.isCancelled && isActive {
            if let micros = try? await bridge.rdmaMeasureRTT(id: sessionID, timeoutMillis: 150), micros > 0 {
                onRTTMicros?(Int(micros))
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func teardown(expectedSessionID: UUID?, notifyPeer link: RemoteLink?, reason: String) {
        let (closedID, wasActive, task, probeTask): (UUID?, Bool, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
            let sid: UUID?
            let active: Bool
            switch state {
            case .connecting(let id, _, _):
                if let expectedSessionID, id != expectedSessionID { return (nil, false, nil, nil) }
                sid = id
                active = false
            case .active(let id, _, _):
                if let expectedSessionID, id != expectedSessionID { return (nil, false, nil, nil) }
                sid = id
                active = true
            case .idle, .tornDown:
                state = .tornDown
                return (nil, false, nil, nil)
            }
            state = .tornDown
            let t = receiveTask
            receiveTask = nil
            let r = rttTask
            rttTask = nil
            return (sid, active, t, r)
        }
        task?.cancel()
        probeTask?.cancel()
        if wasActive {
            onRTTMicros?(nil)
            onStateChange(false, nil)
        }
        guard let closedID else { return }
        if let link {
            link.send(RemoteMessage(.rdmaTeardown, payload: RemoteJSON.encode(
                RemoteRDMATeardown(sessionID: closedID, reason: reason))))
        }
        Task { [bridge] in await bridge.rdmaCloseSession(id: closedID) }
    }
}
#endif
