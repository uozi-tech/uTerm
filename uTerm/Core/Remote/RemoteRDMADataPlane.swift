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

/// 对端（经 TCP 控制通道）发来的 RDMA 数值一处校验全：`rdmaOffer` 与 `rdmaBulkRequest` 先过这里再用。
/// C 层对 QP0 上的帧头、LZ4 条目、端点还有自己的一道校验（`RDMABridgeCore.c` 的 `frame_begin_is_valid` 等）。
nonisolated enum RemoteRDMAPeerCheck {
    static let validMTUs: Set<Int> = [256, 512, 1024, 2048, 4096]
    /// 硬件单 MR 上限 0xfa0000（16,384,000 B），给一点余量。
    static let maxMRBytesRange: ClosedRange<UInt64> = (1024 * 1024)...16_384_000
    /// 单次批量传输的上限（1 TiB）：只是防止数值溢出与荒谬的预分配，不是业务限制。
    static let maxBulkLength: UInt64 = 1 << 40

    /// 返回 nil = 可以用；否则是拒绝原因（发回对端的 `rdmaReady.reason`，不显示给用户）。
    static func problem(in offer: RemoteRDMAOffer) -> String? {
        let name = offer.deviceName.utf8
        guard (1...63).contains(name.count),
              name.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F })
        else { return "invalid_device_name" }
        guard offer.portNum == 1, offer.gidIndex == 0 else { return "invalid_port" }
        guard offer.gidHex.utf8.count == 32, offer.gidHex.utf8.allSatisfy({ isHexDigit($0) }) else { return "invalid_gid" }
        guard isValid(offer.controlQP), isValid(offer.pixelQP) else { return "invalid_qp" }
        guard offer.stripBytes == RemoteRDMAGeometry.defaultStripBytes else { return "invalid_strip_bytes" }
        guard maxMRBytesRange.contains(offer.maxMRBytes) else { return "invalid_max_mr" }
        if let gbps = offer.linkGbps, !(1...1000).contains(gbps) { return "invalid_link_speed" }
        switch (offer.bulkQP, offer.bulkChunkBytes) {
        case (nil, nil):
            break
        case (let qp?, let chunk?):
            guard isValid(qp), chunk == 1024 * 1024 else { return "invalid_bulk_qp" }
        default:
            return "invalid_bulk_qp"
        }
        return nil
    }

    static func problem(in request: RemoteRDMABulkRequest) -> String? {
        guard !request.path.isEmpty, !request.path.utf8.contains(0) else { return "invalid_path" }
        guard request.length > 0, request.length <= maxBulkLength,
              request.offset <= UInt64(Int64.max) - request.length else { return "invalid_range" }
        if let sha = request.sha256, !(sha.utf8.count == 64 && sha.utf8.allSatisfy({ isHexDigit($0) })) {
            return "invalid_sha256"
        }
        return nil
    }

    private static func isValid(_ qp: RemoteRDMAQPEndpoint) -> Bool {
        (1...0xFF_FFFF).contains(qp.qpn) && qp.psn <= 0xFF_FFFF && validMTUs.contains(qp.mtu)
    }

    private static func isHexDigit(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46)
    }
}

/// 主控端记住：对某台被控端（按它那一端的 GID 认）该用本机哪个雷电端口。
///
/// GID[0] 是各自一侧的 Thunderbolt Domain UUID，两端的值没有对应关系，查不出「哪个口接着哪台 Mac」，
/// 所以端口靠试：被控端探活失败（rdmaReady(false)）就换下一个口，通了就一直用它。被控端那边对自己的口
/// 也轮换（`RemoteRDMASenderChannel` 的尝试计划），两边合起来会把所有组合各试一遍。
nonisolated final class RemoteRDMAPortMemory: @unchecked Sendable {
    static let shared = RemoteRDMAPortMemory()

    private let lock = NSLock()
    private var nextIndex: [String: Int] = [:]

    /// 这台被控端（`hostGID`）这次该用的本机端口。`ports` 按名字排好序。
    func port(forHost hostGID: String, among ports: [String]) -> String? {
        guard !ports.isEmpty else { return nil }
        let index = lock.withLock { nextIndex[hostGID] ?? 0 }
        return ports[index % ports.count]
    }

    /// 被控端拒绝了这一次（探活不通、换口）：下次用下一个口。
    func advance(forHost hostGID: String) {
        lock.withLock { nextIndex[hostGID, default: 0] &+= 1 }
    }
}

/// 两台 Mac 互相投屏时，两边的被控端可能同时各开一条会话，而一个口的 QP 名额只够一条：两边的主控端都会发现
/// 自己的口被本机被控端占着。规则：被控端那一侧 GID 字典序较小的那条留下，另一条让掉，让掉的那边等它连通后复用。
/// 两台 Mac 拿到的是同一对 GID，各自判断，结论一定一致。
nonisolated enum RemoteRDMAPortTie {
    /// 让掉的那条被拒绝时的 `rdmaReady.reason`：对方的会话马上就好，等着复用它，别急着另开。
    static let yieldReason = "rdma_duplex_yield"
    /// 主控端的口被别的会话占着、等不到它放出来。
    static let portInUseReason = "rdma_port_in_use"

    static func offerWins(offerGID: String, heldGID: String) -> Bool {
        offerGID.lowercased() < heldGID.lowercased()
    }
}

/// `LocalRDMASessionEndpoint` 与线上 `RemoteRDMAOffer` 的互转。
nonisolated extension LocalRDMASessionEndpoint {
    func toOffer(sessionID: UUID, reuseSessionID: UUID? = nil) -> RemoteRDMAOffer {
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
            bulkChunkBytes: bulkChunkBytes,
            bulkLanes: bulkQPN == nil ? nil : true,
            reuseSessionID: reuseSessionID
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
/// 同一条远控连接下的多路并发桌面流共用这一组 QP（QP0 控制 + QP1 像素条带 + QP2 大文件）：
/// - 局域网认证完成后自动协商：本机每个活跃雷电口轮流准备会话、发 `rdmaOffer`，主控端每次换它自己的口，
///   直到探活通过或所有组合都试过（单口对单口只探活一次）。
/// - 激活后常驻一个活性监听（C 层心跳：对端消失 / 拔线时秒级报错），帧传输中途任何 RDMA 错误同样
///   原子切换至 `tornDown`、发 `rdmaTeardown`（78），各路 `RemoteDesktopStreamer` 下一帧热回退 HEVC。
/// - `onTeardown`：通道第一次转入 `tornDown` 时回调恰好一次，不论原因（close、探活失败、对端拒绝 / 拆除、
///   发送或心跳出错、会话在辅助进程里被关掉）。
nonisolated final class RemoteRDMASenderChannel: @unchecked Sendable {
    private enum State {
        case idle
        case negotiating(sessionID: UUID, local: LocalRDMASessionEndpoint, reusedPrimary: UUID?)
        case active(sessionID: UUID, maxMRBytes: UInt64, stripBytes: Int, linkGbps: Int?, hasBulk: Bool)
        case tornDown
    }

    /// 超过该静默时长再出帧时，经 TCP 控制通道发一次 `rdmaWake`（77）辅助瞬时唤醒主控端的轮询线程。
    static let idleWakeThresholdNanos: UInt64 = 200_000_000
    /// Apple Silicon 雷电 5 RDMA 在 QP `RTR→RTS` 后硬件建链实测耗时可达 250–450 ms（尤其重连/采集并发时）。
    static let defaultProbeTimeoutMillis = 1500
    /// 端口组合最多试几次（含换口时不探活的那一轮）。
    static let maxNegotiationAttempts = 8
    /// 口被一条活着的会话占着时（多半是对端那个方向刚建的）等它连通再复用，或等它放掉；超过就换口。
    static let portBusyWait: Duration = .seconds(3)
    /// 刚给对方让了路：这么久之内只等着复用，不去重新占口。
    static let yieldWait: Duration = .seconds(2)
    private static let portBusyPoll: Duration = .milliseconds(100)

    private let bridge: any LocalRDMABridgeClient
    private let probeTimeoutMillis: Int
    private let peerDeviceID: UUID?
    private let peerSupportsFullDuplex: Bool
    private let lock = NSLock()
    /// 专用高优先级串行发送队列：把 GPU 差分（`RemoteRDMAMetalDiff`）移出 `link.queue`，避免阻塞 120Hz 滚轮输入注入与新帧入队。
    private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.remote.rdma.send", qos: .userInteractive)
    private struct PendingSend: @unchecked Sendable {
        let channel: UInt32
        let sequence: UInt32
        /// 强持有 `CVPixelBuffer` 直至 GPU 差分与 RDMA DMA 发送完毕，防止 `SCStream` 缓冲池提前回收并覆写像素。
        let pixelBuffer: CVPixelBuffer
        let surfaceBox: LocalRDMASurfaceBox
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let totalBytes: Int
        let pixelFormat: OSType
        let dirtyRects: [CGRect]?
        let forceFullFrame: Bool
        let captureNanos: UInt64
        let link: RemoteLink
        let completion: @Sendable (Result<LocalRDMASendResult, Error>) -> Void

        /// 被新的一帧顶替时，把被顶掉那帧的脏区与强制全帧标记并进新帧：nil 表示「整帧都可能变了」。
        func merging(dirtyRectsOf older: PendingSend) -> PendingSend {
            let mergedForceFull = forceFullFrame || older.forceFullFrame
            let merged: [CGRect]? = if mergedForceFull {
                nil
            } else if let mine = dirtyRects, let theirs = older.dirtyRects {
                theirs + mine
            } else {
                nil
            }
            return PendingSend(channel: channel, sequence: sequence, pixelBuffer: pixelBuffer, surfaceBox: surfaceBox,
                               width: width, height: height, bytesPerRow: bytesPerRow, totalBytes: totalBytes,
                               pixelFormat: pixelFormat, dirtyRects: merged, forceFullFrame: mergedForceFull,
                               captureNanos: captureNanos, link: link, completion: completion)
        }
    }

    private var state: State = .idle
    private var slotTrackers: [UInt32: RemoteRDMASlotTracker] = [:]
    private var metalDiffs: [UInt32: RemoteRDMAMetalDiff] = [:]
    /// 单会话 RDMA 发送严格 1 帧在途 + 按通道 latest-wins 合并（被顶掉那帧的脏区并入新帧）。
    private var sendInFlight = false
    private var pendingByChannel: [UInt32: PendingSend] = [:]
    private var pendingOrder: [UInt32] = []
    private var lastSendNanos: UInt64 = 0
    private var negotiationSettled = false
    private var negotiationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var liveTask: Task<Void, Never>?
    private var link: RemoteLink?
    // 端口尝试计划（见类注释）。
    private var hostPorts: [String] = []
    private var hostPortIndex = 0
    private var triedPairs: Set<String> = []
    private var attempts = 0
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
    /// 一旦收到对应的 uploadFinish 就会原子摘除预挂令牌，不会打断正在进行中的大文件上传。
    nonisolated(unsafe) static var preparedUploadExpiry: Duration = .seconds(5)

    init(bridge: any LocalRDMABridgeClient, probeTimeoutMillis: Int = RemoteRDMASenderChannel.defaultProbeTimeoutMillis,
         peerDeviceID: UUID? = nil,
         peerSupportsFullDuplex: Bool = false,
         onInput: (@Sendable (_ channel: UInt32, _ sequence: UInt32, _ payload: Data) -> Void)? = nil,
         onActive: (@Sendable () -> Void)? = nil,
         onTeardown: (@Sendable () -> Void)? = nil) {
        self.bridge = bridge
        self.probeTimeoutMillis = probeTimeoutMillis
        self.peerDeviceID = peerDeviceID
        self.peerSupportsFullDuplex = peerSupportsFullDuplex
        self.onInput = onInput
        self.onActive = onActive
        self.onTeardown = onTeardown
    }

    deinit {
        for waiter in negotiationWaiters.values { waiter.resume() }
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

    private func finishBulkTask(holdingToken newToken: UInt64? = nil) {
        let waiters = lock.withLock { () -> [@Sendable () -> Void] in
            bulkTasksInFlight -= 1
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

    /// 等正在进行的 RDMA 建链协商收尾，最多等 `limit`：到点一定返回（不论协商有没有结束）。
    func waitForNegotiation(limit: Duration) async {
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let settled = lock.withLock { () -> Bool in
                if negotiationSettled { return true }
                negotiationWaiters[id] = continuation
                return false
            }
            if settled {
                continuation.resume()
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.resumeNegotiationWaiter(id)
            }
        }
    }

    private func resumeNegotiationWaiter(_ id: UUID) {
        let waiter = lock.withLock { negotiationWaiters.removeValue(forKey: id) }
        waiter?.resume()
    }

    private func markNegotiationSettled() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            negotiationSettled = true
            let list = Array(negotiationWaiters.values)
            negotiationWaiters.removeAll()
            return list
        }
        for waiter in waiters { waiter.resume() }
    }

    // MARK: - Negotiation

    /// 局域网认证完成后发起 RDMA 协商：探测本机活跃雷电 RDMA 端口 → 若同机已与对端建立全双工 3-QP 会话则零 QP 直接复用 →
    /// 否则按尝试计划准备会话、发送 `rdmaOffer`（75）。
    func startNegotiation(link: RemoteLink) {
        lock.withLock { self.link = link }
        Task { [weak self] in
            guard let self else { return }
            if await self.tryAttachDuplexReuse(link: link) {
                return
            }
            await self.renegotiate(link: link)
        }
    }

    /// 查一遍本机活跃的口，按尝试计划开始协商。
    private func renegotiate(link: RemoteLink, yielded: Bool = false) async {
        let diagnostics = await bridge.rdmaDiagnostics()
        let ports = diagnostics?.enabled == true ? diagnostics?.activePorts.map(\.deviceName).sorted() ?? [] : []
        guard !ports.isEmpty else {
            teardownInternal(expectedSessionID: nil, notifyPeer: nil, reason: "rdma_unavailable")
            return
        }
        lock.withLock { hostPorts = ports }
        await startAttempt(link: link, yielded: yielded)
    }

    private func tryAttachDuplexReuse(link: RemoteLink) async -> Bool {
        guard peerSupportsFullDuplex, let peerDeviceID else { return false }
        guard isIdle else { return false }
        let aliasID = UUID()
        guard let attachment = await bridge.rdmaAttachDuplexSession(
            aliasID: aliasID, peerDeviceID: peerDeviceID.uuidString, reuseSessionID: nil) else {
            return false
        }
        let stored = lock.withLock { () -> Bool in
            guard case .idle = state else { return false }
            state = .negotiating(sessionID: aliasID, local: attachment.localEndpoint, reusedPrimary: attachment.primarySessionID)
            return true
        }
        guard stored else {
            await bridge.rdmaCloseSession(id: aliasID)
            return false
        }
        let offer = attachment.localEndpoint.toOffer(sessionID: aliasID, reuseSessionID: attachment.primarySessionID)
        link.send(RemoteMessage(.rdmaOffer, payload: RemoteJSON.encode(offer)))
        return true
    }

    /// 按尝试计划在下一个口上准备会话并发 offer；口用完或次数到顶就收尾（onTeardown）。
    /// `yielded`：刚在同时协商里让给了对方那条，先等它连通来复用。
    private func startAttempt(link: RemoteLink, yielded: Bool = false) async {
        if yielded, await waitForDuplexReuse(link: link, limit: Self.yieldWait) { return }
        while true {
            let next: String? = lock.withLock {
                guard case .idle = state, hostPortIndex < hostPorts.count, attempts < Self.maxNegotiationAttempts else { return nil }
                attempts += 1
                return hostPorts[hostPortIndex]
            }
            guard let port = next else {
                teardownInternal(expectedSessionID: nil, notifyPeer: nil, reason: "rdma_no_working_port")
                return
            }
            let sessionID = UUID()
            do {
                guard let local = try await prepareOrReuse(sessionID: sessionID, port: port, link: link) else { return }
                let stored = lock.withLock { () -> Bool in
                    guard case .idle = state else { return false }
                    state = .negotiating(sessionID: sessionID, local: local, reusedPrimary: nil)
                    return true
                }
                guard stored else {
                    await bridge.rdmaCloseSession(id: sessionID)
                    return
                }
                link.send(RemoteMessage(.rdmaOffer, payload: RemoteJSON.encode(local.toOffer(sessionID: sessionID))))
                return
            } catch {
                // 这个口准备不了（不活跃、一直被占着）：换下一个口。
                AppLogger.info("雷电 RDMA：\(port) 准备会话失败（\(error.localizedDescription)），换下一个口",
                               category: RemoteLog.category)
                lock.withLock { hostPortIndex += 1 }
            }
        }
    }

    /// 在这个口上准备会话。口被活着的会话占着时：对端那个方向的会话连通了就复用它（返回 nil，offer 已经发出），
    /// 它放掉了就照常准备；都等不到就把错误抛出去。
    private func prepareOrReuse(sessionID: UUID, port: String, link: RemoteLink) async throws -> LocalRDMASessionEndpoint? {
        let deadline = ContinuousClock.now + Self.portBusyWait
        while true {
            do {
                return try await bridge.rdmaPrepareSession(
                    id: sessionID, preferredDevice: port, isSender: true, stripBytes: RemoteRDMAGeometry.defaultStripBytes)
            } catch let error as LocalRDMABridgeError {
                // 对端不会全双工：占着口的那条没法共用，等也没用。
                guard case .portBusy = error, peerSupportsFullDuplex, peerDeviceID != nil, isIdle,
                      ContinuousClock.now < deadline else { throw error }
                if await tryAttachDuplexReuse(link: link) { return nil }
                try? await Task.sleep(for: Self.portBusyPoll)
            }
        }
    }

    private func waitForDuplexReuse(link: RemoteLink, limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline, isIdle {
            if await tryAttachDuplexReuse(link: link) { return true }
            try? await Task.sleep(for: Self.portBusyPoll)
        }
        return false
    }

    private var isIdle: Bool {
        lock.withLock {
            if case .idle = state { return true }
            return false
        }
    }

    /// 放弃当前这一次尝试（会话关掉、告诉主控端换口），回到 idle 准备下一次。
    private func abandonAttempt(sessionID: UUID, reason: String, advanceHostPort: Bool, link: RemoteLink) async {
        let reverted = lock.withLock { () -> Bool in
            guard case .negotiating(let sid, _, _) = state, sid == sessionID else { return false }
            state = .idle
            if advanceHostPort { hostPortIndex += 1 }
            return true
        }
        guard reverted else { return }
        link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
            RemoteRDMAReady(sessionID: sessionID, accepted: false, reason: reason))))
        await bridge.rdmaCloseSession(id: sessionID)
        await startAttempt(link: link)
    }

    /// 收到主控端回发的 `rdmaOffer`（75）：校验 → 将本地 QP 切到 RTR → RTS 并执行 QP0 PING/PONG 探活。
    func handlePeerOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        let current: (local: LocalRDMASessionEndpoint, pair: String, alreadyTried: Bool)? = lock.withLock {
            guard case .negotiating(let sid, let local, let reusedPrimary) = state,
                  reusedPrimary == nil, sid == offer.sessionID else { return nil }
            let pair = "\(local.deviceName)|\(offer.deviceName)"
            return (local, pair, !triedPairs.insert(pair).inserted)
        }
        guard let current else { return }
        if let problem = RemoteRDMAPeerCheck.problem(in: offer) {
            link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: problem))))
            teardownInternal(expectedSessionID: offer.sessionID, notifyPeer: nil, reason: problem)
            return
        }
        let localEndpoint = current.local
        Task { [weak self] in
            guard let self else { return }
            if current.alreadyTried {
                // 主控端把它的口轮完了一圈：换本机下一个口。
                await self.abandonAttempt(sessionID: offer.sessionID, reason: "port_rotate", advanceHostPort: true, link: link)
                return
            }
            do {
                try await self.bridge.rdmaConnectSession(
                    id: offer.sessionID,
                    peerEndpoint: LocalRDMASessionEndpoint(offer: offer),
                    probeTimeoutMillis: self.probeTimeoutMillis
                )
            } catch {
                AppLogger.info("雷电 RDMA：\(localEndpoint.deviceName) ↔ \(offer.deviceName) 探活未通过（\(error.localizedDescription)）",
                               category: RemoteLog.category)
                await self.abandonAttempt(sessionID: offer.sessionID, reason: "probe_failed", advanceHostPort: false, link: link)
                return
            }
            if let peerDeviceID = self.peerDeviceID {
                _ = await self.bridge.rdmaBindPeerDevice(id: offer.sessionID, peerDeviceID: peerDeviceID.uuidString)
            }
            let negotiatedMaxMR = min(localEndpoint.maxMRBytes, offer.maxMRBytes)
            let negotiatedStrip = min(localEndpoint.stripBytes, offer.stripBytes)
            let gbps = offer.linkGbps ?? localEndpoint.linkGbps
            let hasBulk = localEndpoint.bulkQPN != nil && offer.supportsBulk
            let activated = self.lock.withLock { () -> Bool in
                guard case .negotiating(let sid, _, _) = self.state, sid == offer.sessionID else { return false }
                self.state = .active(sessionID: offer.sessionID, maxMRBytes: negotiatedMaxMR,
                                     stripBytes: negotiatedStrip, linkGbps: gbps, hasBulk: hasBulk)
                self.lastSendNanos = DispatchTime.now().uptimeNanoseconds
                return true
            }
            guard activated else {
                // 探活期间通道已经被关掉 / 拆掉：会话归 teardownInternal 收拾过了，这里只确认关掉。
                await self.bridge.rdmaCloseSession(id: offer.sessionID)
                return
            }
            self.markNegotiationSettled()
            self.startLivenessLoop(sessionID: offer.sessionID, link: link)
            self.onActive?()
            link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                RemoteRDMAReady(sessionID: offer.sessionID, accepted: true))))
            AppLogger.notice("雷电 RDMA：数据面已连通（\(localEndpoint.deviceName) ↔ \(offer.deviceName)，"
                             + "\(gbps.map { "\($0) Gbps" } ?? "活跃")，零编码原始像素就绪）",
                             category: RemoteLog.category)
        }
    }

    /// 主控端回复 `rdmaReady`（76）：全双工复用被接受时立刻激活；被拒时若属于全双工复用失败则回退到常规新建会话，否则拆除。
    func handlePeerReady(_ ready: RemoteRDMAReady) {
        if ready.accepted {
            let activated: (local: LocalRDMASessionEndpoint, link: RemoteLink)? = lock.withLock {
                guard case .negotiating(let sid, let local, let reusedPrimary) = state,
                      reusedPrimary != nil, sid == ready.sessionID, let link else { return nil }
                let hasBulk = local.bulkQPN != nil
                state = .active(sessionID: sid, maxMRBytes: local.maxMRBytes, stripBytes: local.stripBytes,
                                linkGbps: local.linkGbps, hasBulk: hasBulk)
                lastSendNanos = DispatchTime.now().uptimeNanoseconds
                return (local, link)
            }
            guard let (local, link) = activated else { return }
            markNegotiationSettled()
            startLivenessLoop(sessionID: ready.sessionID, link: link)
            onActive?()
            AppLogger.notice("雷电 RDMA：全双工数据面已复用连通（\(local.deviceName)，"
                             + "\(local.linkGbps.map { "\($0) Gbps" } ?? "活跃")，零额外硬件 QP）",
                             category: RemoteLog.category)
            return
        }
        // 复用没成（那条会话刚好没了）或在同时协商里让了路：通道不拆，回头再协商。
        let yielded = ready.reason == RemoteRDMAPortTie.yieldReason
        let retryLink: RemoteLink? = lock.withLock {
            guard case .negotiating(let sid, _, let reusedPrimary) = state, sid == ready.sessionID,
                  reusedPrimary != nil || (yielded && peerSupportsFullDuplex) else { return nil }
            state = .idle
            return link
        }
        if let retryLink {
            Task { [weak self] in
                guard let self else { return }
                await self.bridge.rdmaCloseSession(id: ready.sessionID)
                await self.renegotiate(link: retryLink, yielded: yielded)
            }
            return
        }
        teardownInternal(expectedSessionID: ready.sessionID, notifyPeer: nil, reason: ready.reason ?? "rejected")
    }

    /// 收到主控端发来的 `rdmaTeardown`（78）。
    func handlePeerTeardown(_ teardown: RemoteRDMATeardown) {
        teardownInternal(expectedSessionID: teardown.sessionID, notifyPeer: nil, reason: teardown.reason)
    }

    // MARK: - Frames

    /// 零拷贝发送一帧 `CVPixelBuffer` 的脏条带；若 RDMA 出错立即拆除并回调 `.failure`，调用方立刻热回退 HEVC。
    func sendFrame(channel: UInt32, sequence: UInt32, image: CVPixelBuffer, dirtyRects: [CGRect]?,
                   forceFullFrame: Bool = false, captureNanos: UInt64, link: RemoteLink,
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
            channel: channel, sequence: sequence, pixelBuffer: image, surfaceBox: surfaceBox,
            width: width, height: height, bytesPerRow: bytesPerRow,
            totalBytes: totalBytes, pixelFormat: pixelFormat, dirtyRects: dirtyRects,
            forceFullFrame: forceFullFrame, captureNanos: captureNanos, link: link, completion: completion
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
            let prev = pendingByChannel[channel]
            pendingByChannel[channel] = prev.map { item.merging(dirtyRectsOf: $0) } ?? item
            if prev == nil { pendingOrder.append(channel) }
            return (true, prev, false)
        }

        if let superseded {
            // 同通道已有更新的一帧到达：被顶掉的旧帧无错结束（它的脏区已并进新帧），绝不拖死 XPC 队列。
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

    private struct PreparedFrame {
        let sessionID: UUID
        let header: LocalRDMAFrameHeader
        let needsWake: Bool
    }

    /// 在锁里推进槽位记账、拼帧头。`forceFull` 时先重置该通道的记账（接收端换了新 surface）。
    private func prepareFrame(_ item: PendingSend, rawMask: UInt64, forceFull: Bool) -> PreparedFrame? {
        lock.withLock {
            guard case .active(let sid, _, let stripBytes, _, _) = state,
                  item.totalBytes > 0, UInt64(item.totalBytes) <= RemoteRDMAGeometry.maxFrameBytesMultiMR else { return nil }
            // 4 个槽位轮转（0…RDMA_MAX_SLOT=3）：留足正显示 + 上一帧扫描输出 + 代理在途 + 本次 DMA 写入的完整隔离窗口。
            var tracker = slotTrackers[item.channel] ?? RemoteRDMASlotTracker(slotCount: 4)
            if forceFull { tracker.reset() }
            let (slot, sendMask) = tracker.nextSend(
                width: item.width, height: item.height, bytesPerRow: item.bytesPerRow,
                totalBytes: item.totalBytes, dirtyMask: rawMask, stripBytes: stripBytes)
            slotTrackers[item.channel] = tracker
            let now = DispatchTime.now().uptimeNanoseconds
            let needsWake = lastSendNanos == 0 || (now &- lastSendNanos) >= Self.idleWakeThresholdNanos
            lastSendNanos = now
            let header = LocalRDMAFrameHeader(
                channel: item.channel, slot: slot, sequence: item.sequence,
                width: item.width, height: item.height, bytesPerRow: item.bytesPerRow,
                pixelFormat: item.pixelFormat, totalBytes: item.totalBytes,
                dirtyStripMask: sendMask, captureNanos: item.captureNanos)
            return PreparedFrame(sessionID: sid, header: header, needsWake: needsWake)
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
            let sckMask: UInt64? = item.dirtyRects.map {
                RemoteRDMAGeometry.dirtyStripMask(
                    dirtyRects: $0, frameHeight: item.height, bytesPerRow: item.bytesPerRow,
                    totalBytes: item.totalBytes, stripBytes: activeStripBytes)
            }

            let diffEngine: RemoteRDMAMetalDiff? = self.lock.withLock {
                if let existing = self.metalDiffs[item.channel] { return existing }
                guard let created = RemoteRDMAMetalDiff() else { return nil }
                self.metalDiffs[item.channel] = created
                return created
            }

            // 始终以 GPU 逐像素差分（~0.1 ms）为唯一真值，不再按 `sckMask >= 75%` 跳过并重置 `prevTexture`：
            // 彻底消除中间丢帧导致 `SCStream` 单帧 `dirtyRects` 漏发脏条带而出现水平黑块/残影与纹理反复重建抖动。
            // 若上层显式要求 `forceFullFrame`（例如暂停恢复 / 改尺寸 retarget / 关键帧恢复 / HEVC→RDMA 切换），
            // 仍先刷新 `prevTexture` 快照、绝不因像素未变而跳过，并重置 4 槽记账强发全帧，防止接收端残留黑块。
            let rawMask: UInt64
            let forceFull = item.forceFullFrame
            if let gpuDiff = diffEngine?.diff(surface: surfaceRef, width: item.width, height: item.height,
                                              bytesPerRow: item.bytesPerRow, pixelFormat: item.pixelFormat,
                                              totalBytes: item.totalBytes, stripBytes: activeStripBytes) {
                if !forceFull && gpuDiff.dirtyStripMask == 0 {
                    item.completion(.success(LocalRDMASendResult(rxMicros: 0, transferredBytes: 0)))
                    self.finishInFlightAndPumpNext()
                    return
                }
                rawMask = forceFull ? 0 : gpuDiff.dirtyStripMask
            } else {
                rawMask = forceFull ? 0 : (sckMask ?? RemoteRDMAGeometry.dirtyStripMask(
                    dirtyRects: item.dirtyRects, frameHeight: item.height, bytesPerRow: item.bytesPerRow,
                    totalBytes: item.totalBytes, stripBytes: activeStripBytes))
            }

            guard let prepared = self.prepareFrame(item, rawMask: rawMask, forceFull: forceFull) else {
                item.completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel inactive")))
                self.finishInFlightAndPumpNext()
                return
            }

            if prepared.needsWake {
                item.link.send(RemoteMessage(.rdmaWake, payload: RemoteJSON.encode(
                    RemoteRDMAWake(sessionID: prepared.sessionID, channel: item.channel))))
            }

            Task.detached(priority: .high) { [weak self] in
                guard let self else {
                    item.completion(.failure(LocalRDMABridgeError.unavailable("RDMA channel deallocated")))
                    return
                }
                do {
                    var result = try await self.bridge.rdmaSendFrame(
                        id: prepared.sessionID, surface: item.surfaceBox, header: prepared.header)
                    if result.needsFullFrame, let full = self.prepareFrame(item, rawMask: 0, forceFull: true) {
                        // 接收端给这一槽建了新 surface、没交出这帧：同一张画面立刻按全帧补发一次。
                        // 记账已重置，各槽位下一次用到时都会发全帧。
                        result = try await self.bridge.rdmaSendFrame(
                            id: full.sessionID, surface: item.surfaceBox, header: full.header)
                    }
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

    // MARK: - Bulk

    /// 处理主控端发来的 QP2 大文件直传协调请求（`rdmaBulkRequest` = 79）。
    /// 失败或忙碌时仅通过 `rdmaBulkReply(ok: false)` 让客户端静默回退 TCP，不影响 QP0/QP1 桌面画面；
    /// QP2 真坏了才带 `laneBroken`。
    /// - Parameter file: 已经替对端打开好的文件（互传剪贴板时按令牌打开，见 `RemoteShareHost`）；nil = 按请求里的路径开。
    func handleBulkRequest(_ request: RemoteRDMABulkRequest, link: RemoteLink, file: FileHandle? = nil) {
        if let problem = RemoteRDMAPeerCheck.problem(in: request) {
            link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: problem))))
            return
        }
        let claim: (sessionID: UUID?, error: String?) = lock.withLock {
            guard case .active(let sid, _, _, _, let hasBulk) = state, hasBulk, sid == request.sessionID else {
                return (nil, "RDMA QP2 bulk unavailable")
            }
            if request.direction != .uploadPrepare {
                guard let token = request.transferToken else {
                    return (nil, "missing transferToken")
                }
                // 进入 uploadFinish 立刻把令牌从预挂表摘除（同时 bulkTasksInFlight += 1 保持在途计数不断档），
                // 防止超过 `preparedUploadExpiry`（5 s）的大文件上传被过期定时器误调 `rdmaBulkCancelReceive` 腰斩。
                // uploadCancel 时它可能已经在收了（令牌早就摘走），照样要叫停。
                let wasPrepared = preparedUploadTokens.remove(token) != nil
                guard wasPrepared || request.direction != .uploadFinish else {
                    return (nil, "upload token expired")
                }
            }
            bulkTasksInFlight += 1
            return (sid, nil)
        }
        guard let sessionID = claim.sessionID else {
            link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(
                RemoteRDMABulkReply(requestID: request.requestID, ok: false, error: claim.error ?? "RDMA QP2 bulk unavailable"))))
            return
        }
        Task.detached(priority: .userInitiated) { [weak self, bridge] in
            var reply = RemoteRDMABulkReply(requestID: request.requestID, ok: true)
            var heldToken: UInt64?
            let token = request.transferToken ?? 0
            do {
                switch request.direction {
                case .download:
                    let sent = try await bridge.rdmaBulkSend(
                        id: sessionID, handle: file, path: file == nil ? request.path : nil, offset: request.offset, length: request.length,
                        transferToken: token, timeoutMillis: 10_000)
                    reply.bytesTransferred = sent.bytesTransferred
                    reply.sha256 = sent.sha256Hex
                case .uploadPrepare:
                    let prepared = try await bridge.rdmaBulkPrepareReceive(
                        id: sessionID, handle: file, path: file == nil ? request.path : nil, offset: request.offset, length: request.length)
                    reply.transferToken = prepared
                    heldToken = prepared
                case .uploadFinish:
                    let received = try await bridge.rdmaBulkFinishReceive(id: sessionID, token: token, timeoutMillis: 10_000)
                    let matches = request.sha256 == nil || request.sha256 == received.sha256Hex
                    reply.ok = matches
                    reply.bytesTransferred = received.bytesTransferred
                    reply.sha256 = received.sha256Hex
                    reply.error = matches ? nil : "SHA-256 mismatch"
                case .uploadCancel:
                    bridge.rdmaBulkCancelReceive(id: sessionID, token: token)
                }
            } catch {
                reply.ok = false
                reply.error = error.localizedDescription
                reply.laneBroken = (error as? LocalRDMABridgeError)?.isBulkSkipped == true ? nil : true
            }
            if let heldToken {
                // 先登记预挂令牌再回发 prepReply，避免本地极快环回下对端先发到 uploadFinish 时令牌还没入表。
                self?.finishBulkTask(holdingToken: heldToken)
                self?.expirePreparedUpload(token: heldToken, sessionID: sessionID)
                link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(reply)))
            } else {
                link.send(RemoteMessage(.rdmaBulkReply, payload: RemoteJSON.encode(reply)))
                self?.finishBulkTask()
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

    // MARK: - Lifetime

    /// 普通断开：`close()`。让出给别的连接：`close(notifyPeer: link)`，给对端发 rdmaTeardown，对端立即转为非活跃。
    /// 两种都让 onTeardown 回调恰好一次（若之前没有回调过）。
    func close(notifyPeer link: RemoteLink?) {
        teardownInternal(expectedSessionID: nil, notifyPeer: link, reason: link == nil ? "connection_closed" : "yielded")
    }

    func close() {
        close(notifyPeer: nil)
    }

    /// 激活后常驻：等主控端经 QP0 发来的输入，同时它就是活性监听——C 层心跳判定对端消失、会话在辅助进程里
    /// 被关闭 / 淘汰时，这个调用以错误返回，通道随即拆除并通知对端。
    private func startLivenessLoop(sessionID: UUID, link: RemoteLink) {
        let task = Task.detached(priority: .high) { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }
                do {
                    guard let event = try await self.bridge.rdmaReceiveNextInput(id: sessionID, timeoutMillis: 1000) else {
                        continue
                    }
                    self.onInput?(event.channel, event.sequence, event.payload)
                } catch {
                    if !Task.isCancelled {
                        self.teardownInternal(expectedSessionID: sessionID, notifyPeer: link,
                                              reason: "liveness: \(error.localizedDescription)")
                    }
                    return
                }
            }
        }
        lock.withLock {
            liveTask?.cancel()
            liveTask = task
        }
    }

    private func teardownInternal(expectedSessionID: UUID?, notifyPeer link: RemoteLink?, reason: String) {
        let (closedID, callback, liveness, dropped, idleWaiters): (UUID?, (@Sendable () -> Void)?, Task<Void, Never>?, [PendingSend], [@Sendable () -> Void]) = lock.withLock {
            let sid: UUID?
            switch state {
            case .negotiating(let id, _, _), .active(let id, _, _, _, _):
                if let expectedSessionID, id != expectedSessionID { return (nil, nil, nil, [], []) }
                sid = id
            case .idle, .tornDown:
                // 指名某个会话的拆除（对端消息、探活结果）碰到空闲 / 已拆的通道：是过时消息，不动。
                if expectedSessionID != nil { return (nil, nil, nil, [], []) }
                sid = nil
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
            let t = liveTask
            liveTask = nil
            return (sid, fire, t, drained, takeBulkIdleWaitersLocked())
        }
        for waiter in idleWaiters { waiter() }
        for pending in dropped {
            pending.completion(.failure(LocalRDMABridgeError.unavailable("RDMA session torn down")))
        }
        liveness?.cancel()
        markNegotiationSettled()
        if let closedID {
            if let link {
                link.send(RemoteMessage(.rdmaTeardown, payload: RemoteJSON.encode(
                    RemoteRDMATeardown(sessionID: closedID, reason: reason))))
            }
            AppLogger.notice("雷电 RDMA：数据面已拆除，走 HEVC（\(reason)）", category: RemoteLog.category)
            Task { [bridge] in await bridge.rdmaCloseSession(id: closedID) }
        }
        callback?()
    }
}

/// 主控端（Controller）单条远控连接上的雷电 RDMA 零编码接收通道。
///
/// 接收来自被控端的 `rdmaOffer`（75）后先在本地把 QP 迁至 RTR → RTS 并起控制线程，再回发主控端 `rdmaOffer`；
/// 收到 `rdmaReady(accepted: true)`（76）后启动零拷贝 `IOSurface` 接收循环，按 `channel` 直接投递至对应的 `RemoteDesktopReceiver`。
/// `onStateChange(false, nil)` 在曾经报过 `true` 的前提下，拆除时回调恰好一次。
nonisolated final class RemoteRDMAReceiverChannel: @unchecked Sendable {
    private enum State {
        case idle
        case connecting(sessionID: UUID, hostGID: String, linkGbps: Int?, hasBulk: Bool)
        case active(sessionID: UUID, linkGbps: Int?, hasBulk: Bool)
        case tornDown
    }

    /// 有画面时 RTT 每秒测一次；超过这么久没有新帧就不测（测量会让两端控制线程各自旋 10 ms）。
    static let rttActiveWindowNanos: UInt64 = 2_000_000_000
    /// 本机的口被别的会话占着时最多等这么久：够 C 层心跳（3 s）判出一条断了的会话，又在被控端的协商时限之内。
    static let portBusyWait: Duration = .seconds(4)

    private let bridge: any LocalRDMABridgeClient
    private let portMemory: RemoteRDMAPortMemory
    private let peerDeviceID: UUID?
    private let lock = NSLock()
    private var state: State = .idle
    private var receiveTask: Task<Void, Never>?
    private var rttTask: Task<Void, Never>?
    private var reportedActive = false
    private var lastFrameNanos: UInt64 = 0
    /// QP2 坏了（某一端的 C 层说不能再用，或对端版本不支持）：之后直接走 TCP。
    /// 只是这一次没走成（正忙、文件打不开、取消）不算，下一个文件照样先试 QP2。
    private var bulkDisabled = false
    private let onRawFrame: @Sendable (UInt32, CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void
    private let onStateChange: @Sendable (Bool, Int?) -> Void
    private let onRTTMicros: (@Sendable (Int?) -> Void)?

    init(bridge: any LocalRDMABridgeClient,
         portMemory: RemoteRDMAPortMemory = .shared,
         peerDeviceID: UUID? = nil,
         onRawFrame: @escaping @Sendable (UInt32, CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void,
         onStateChange: @escaping @Sendable (Bool, Int?) -> Void,
         onRTTMicros: (@Sendable (Int?) -> Void)? = nil) {
        self.bridge = bridge
        self.portMemory = portMemory
        self.peerDeviceID = peerDeviceID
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
            if case .active(_, _, let hasBulk) = state { return hasBulk && !bulkDisabled }
            return false
        }
    }

    var activeBulkSessionID: UUID? {
        lock.withLock {
            if case .active(let sid, _, let hasBulk) = state, hasBulk, !bulkDisabled { return sid }
            return nil
        }
    }

    /// 收到被控端的 `rdmaOffer`（75）：校验 → 选本机端口 → 准备、迁至 RTR/RTS、再回发本机 `rdmaOffer`。
    /// 每个失败分支都回 `rdmaReady(accepted: false)`，被控端不会干等。
    func handleHostOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        let reject: @Sendable (String) -> Void = { reason in
            link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: reason))))
        }
        if let problem = RemoteRDMAPeerCheck.problem(in: offer) {
            reject(problem)
            return
        }
        Task { [weak self] in
            guard let self else {
                reject("rdma_receiver_gone")
                return
            }
            if let reuseID = offer.reuseSessionID {
                guard let attachment = await self.bridge.rdmaAttachDuplexSession(
                    aliasID: offer.sessionID, peerDeviceID: self.peerDeviceID?.uuidString ?? "",
                    reuseSessionID: reuseID) else {
                    reject("rdma_duplex_reuse_unavailable")
                    return
                }
                let gbps = attachment.localEndpoint.linkGbps ?? offer.linkGbps
                let hasBulk = attachment.localEndpoint.bulkQPN != nil && offer.supportsBulk
                let activated = self.lock.withLock { () -> Bool in
                    guard case .idle = self.state else { return false }
                    self.state = .active(sessionID: offer.sessionID, linkGbps: gbps, hasBulk: hasBulk)
                    self.reportedActive = true
                    self.lastFrameNanos = 0
                    return true
                }
                guard activated else {
                    await self.bridge.rdmaCloseSession(id: offer.sessionID)
                    reject("rdma_receiver_closed")
                    return
                }
                self.onStateChange(true, gbps)
                link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                    RemoteRDMAReady(sessionID: offer.sessionID, accepted: true))))
                AppLogger.notice("雷电 RDMA：主控端全双工数据面已复用激活（\(gbps.map { "\($0) Gbps" } ?? "活跃")，零额外硬件 QP）",
                                 category: RemoteLog.category)
                let task = Task.detached(priority: .high) { [weak self] in
                    guard let self else { return }
                    await self.runReceiveLoop(sessionID: offer.sessionID, link: link)
                }
                let probeTask: Task<Void, Never>? = self.onRTTMicros == nil ? nil : Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    await self.runRTTLoop(sessionID: offer.sessionID)
                }
                self.lock.withLock {
                    self.receiveTask = task
                    self.rttTask = probeTask
                }
                return
            }
            guard let diagnostics = await self.bridge.rdmaDiagnostics(), diagnostics.enabled else {
                reject("rdma_unavailable")
                return
            }
            // 本机仿真回环时两端看到同一组虚拟端口：直接避开被控端那一侧正在用的 GID，首轮即配对成功。
            let nonSelfPorts = diagnostics.activePorts
                .filter {
                    guard let gid = $0.domainGID else { return true }
                    return gid.replacingOccurrences(of: ":", with: "")
                        .caseInsensitiveCompare(offer.gidHex) != .orderedSame
                }
                .map(\.deviceName)
                .sorted()
            let candidatePorts = nonSelfPorts.isEmpty ? diagnostics.activePorts.map(\.deviceName).sorted() : nonSelfPorts
            guard let port = self.portMemory.port(forHost: offer.gidHex, among: candidatePorts) else {
                reject("rdma_unavailable")
                return
            }
            do {
                guard let local = try await self.prepareForHost(offer, port: port) else {
                    reject(RemoteRDMAPortTie.yieldReason)
                    return
                }
                try await self.bridge.rdmaConnectSession(
                    id: offer.sessionID, peerEndpoint: LocalRDMASessionEndpoint(offer: offer), probeTimeoutMillis: 0)
                let gbps = local.linkGbps ?? offer.linkGbps
                let hasBulk = local.bulkQPN != nil && offer.supportsBulk
                let stored = self.lock.withLock { () -> Bool in
                    guard case .idle = self.state else { return false }
                    self.state = .connecting(sessionID: offer.sessionID, hostGID: offer.gidHex, linkGbps: gbps, hasBulk: hasBulk)
                    return true
                }
                guard stored else {
                    await self.bridge.rdmaCloseSession(id: offer.sessionID)
                    reject("rdma_receiver_closed")
                    return
                }
                link.send(RemoteMessage(.rdmaOffer, payload: RemoteJSON.encode(local.toOffer(sessionID: offer.sessionID))))
            } catch {
                self.portMemory.advance(forHost: offer.gidHex)
                await self.bridge.rdmaCloseSession(id: offer.sessionID)
                if case .portBusy? = error as? LocalRDMABridgeError {
                    reject(RemoteRDMAPortTie.portInUseReason)
                } else {
                    reject(error.localizedDescription)
                }
                AppLogger.info("雷电 RDMA：主控端准备失败，保持 HEVC（\(error.localizedDescription)）",
                               category: RemoteLog.category)
            }
        }
    }

    /// 应被控端的 offer 在本机 `port` 上准备会话。口被占着时：
    /// - 占着的是本机被控端正在协商的那条（两边同时开始）：按 `RemoteRDMAPortTie` 只留一条，该让的是对方就返回 nil；
    /// - 别的活会话：对端都来开新的了，它多半已经断了、心跳还没判出来，等一会儿它自己让出来。
    private func prepareForHost(_ offer: RemoteRDMAOffer, port: String) async throws -> LocalRDMASessionEndpoint? {
        let deadline = ContinuousClock.now + Self.portBusyWait
        while true {
            do {
                return try await bridge.rdmaPrepareSession(
                    id: offer.sessionID, preferredDevice: port, isSender: false, stripBytes: offer.stripBytes)
            } catch let error as LocalRDMABridgeError {
                guard case .portBusy(let holder) = error else { throw error }
                if holder.isNegotiating, holder.startedByLocalHost {
                    guard RemoteRDMAPortTie.offerWins(offerGID: offer.gidHex, heldGID: holder.gidHex) else { return nil }
                    AppLogger.info("雷电 RDMA：两边同时协商，本机让出 \(port)，用对方那条", category: RemoteLog.category)
                    await bridge.rdmaCloseSession(id: holder.sharedID)
                }
                guard ContinuousClock.now < deadline else { throw error }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// 收到被控端的 `rdmaReady`（76）。
    func handleHostReady(_ ready: RemoteRDMAReady, link: RemoteLink) {
        guard ready.accepted else {
            // 被控端探活不通 / 要换口：下次对这台被控端换本机下一个口。
            let hostGID: String? = lock.withLock {
                if case .connecting(let sid, let gid, _, _) = state, sid == ready.sessionID { return gid }
                return nil
            }
            if let hostGID { portMemory.advance(forHost: hostGID) }
            teardown(expectedSessionID: ready.sessionID, notifyPeer: nil, reason: ready.reason ?? "rejected")
            return
        }
        let started: (UUID, Int?)? = lock.withLock {
            guard case .connecting(let sid, _, let gbps, let hasBulk) = state, sid == ready.sessionID else { return nil }
            state = .active(sessionID: sid, linkGbps: gbps, hasBulk: hasBulk)
            reportedActive = true
            lastFrameNanos = 0
            return (sid, gbps)
        }
        guard let (sid, gbps) = started else { return }
        if let peerDeviceID {
            Task { [bridge] in
                _ = await bridge.rdmaBindPeerDevice(id: sid, peerDeviceID: peerDeviceID.uuidString)
            }
        }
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
            case .connecting(let sid, _, _, _), .active(let sid, _, _): return sid == wake.sessionID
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

    /// 一次 QP2 传输失败后决定要不要停用它：见 `bulkDisabled`。
    private func noteBulkFailure(_ error: (any Error)?, peer: RemoteRDMABulkReply?, sessionID: UUID) {
        let isLocallyBroken = error.map { ($0 as? LocalRDMABridgeError)?.isBulkSkipped != true } ?? false
        guard isLocallyBroken || peer?.laneBroken == true else { return }
        lock.withLock {
            // 会话已经拆了的话，这次失败说明不了 QP2 的好坏。
            guard case .active(let sid, _, _) = state, sid == sessionID else { return }
            bulkDisabled = true
        }
        AppLogger.notice("雷电 RDMA QP2：不能再用，这条连接上的文件改走 TCP（\(error?.localizedDescription ?? peer?.error ?? "?")）",
                         category: RemoteLog.category)
    }

    /// 主控端发起 QP2 大文件下载：预挂本地 RX → 通知被控端开始发送 → 并发收齐并校验 SHA-256。
    /// 任意环节失败返回 `false` 供调用方无缝回退 TCP。同方向的几个文件在 C 层排队，两个方向同时跑。
    /// 任务被取消时两端都停下来，QP2 留给下一个文件。
    func downloadFile(remotePath: String, localFD: Int32, offset: UInt64, length: UInt64,
                      exchange: @escaping @Sendable (RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply) async -> Bool {
        guard length > 0, let sessionID = activeBulkSessionID else { return false }
        let bridge = self.bridge
        let handle = FileHandle(fileDescriptor: localFD, closeOnDealloc: false)
        let token: UInt64
        do {
            token = try await bridge.rdmaBulkPrepareReceive(
                id: sessionID, handle: handle, path: nil, offset: offset, length: length)
        } catch {
            noteBulkFailure(error, peer: nil, sessionID: sessionID)
            return false
        }
        let request = RemoteRDMABulkRequest(
            requestID: UUID(), sessionID: sessionID, direction: .download,
            path: remotePath, offset: offset, length: length, transferToken: token)
        let receiving = Task(priority: .userInitiated) {
            await Self.bulkResult { try await bridge.rdmaBulkFinishReceive(id: sessionID, token: token, timeoutMillis: 10_000) }
        }
        let (reply, received) = await withTaskCancellationHandler {
            let reply = try? await exchange(request)
            if reply?.ok != true { bridge.rdmaBulkCancelReceive(id: sessionID, token: token) }
            return (reply, await receiving.value)
        } onCancel: {
            bridge.rdmaBulkCancelReceive(id: sessionID, token: token)
        }
        return finishBulk("下载", path: remotePath, length: length, local: received, reply: reply, sessionID: sessionID)
    }

    /// 主控端发起 QP2 大文件上传：先请被控端预挂 RX → 本地经 QP2 流水线发送 → 通知被控端完成并交叉校验 SHA-256。
    /// 本地发不出去或任务被取消时告诉被控端撤掉接收，它不用干等。
    func uploadFile(localFD: Int32, remotePath: String, offset: UInt64, length: UInt64,
                    exchange: @escaping @Sendable (RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply) async -> Bool {
        guard length > 0, let sessionID = activeBulkSessionID else { return false }
        let request: @Sendable (RemoteRDMABulkRequest.Direction, UInt64?) -> RemoteRDMABulkRequest = { direction, token in
            RemoteRDMABulkRequest(requestID: UUID(), sessionID: sessionID, direction: direction,
                                  path: remotePath, offset: offset, length: length, transferToken: token)
        }
        let prepared = try? await exchange(request(.uploadPrepare, nil))
        guard let prepared, prepared.ok, let token = prepared.transferToken else {
            noteBulkFailure(nil, peer: prepared, sessionID: sessionID)
            return false
        }
        let bridge = self.bridge
        let handle = FileHandle(fileDescriptor: localFD, closeOnDealloc: false)
        // 不挂在当前任务下：任务被取消时，这两条消息仍要送到被控端。
        let finishing = Task(priority: .userInitiated) { try? await exchange(request(.uploadFinish, token)) }
        let cancelPeer: @Sendable () -> Void = {
            Task(priority: .userInitiated) { _ = try? await exchange(request(.uploadCancel, token)) }
        }
        let sent = await withTaskCancellationHandler {
            await Self.bulkResult {
                try await bridge.rdmaBulkSend(id: sessionID, handle: handle, path: nil, offset: offset, length: length,
                                              transferToken: token, timeoutMillis: 10_000)
            }
        } onCancel: {
            cancelPeer()
        }
        if case .failure = sent { cancelPeer() }
        return finishBulk("上传", path: remotePath, length: length, local: sent, reply: await finishing.value, sessionID: sessionID)
    }

    private static func bulkResult(_ body: () async throws -> LocalRDMABulkTransferResult)
        async -> Result<LocalRDMABulkTransferResult, any Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// 两端都说收发完整且 SHA-256 一致才算成。
    private func finishBulk(_ verb: String, path: String, length: UInt64, local: Result<LocalRDMABulkTransferResult, any Error>,
                            reply: RemoteRDMABulkReply?, sessionID: UUID) -> Bool {
        let result: LocalRDMABulkTransferResult
        switch local {
        case .failure(let error):
            noteBulkFailure(error, peer: reply, sessionID: sessionID)
            return false
        case .success(let value):
            result = value
        }
        guard let reply, reply.ok else {
            noteBulkFailure(nil, peer: reply, sessionID: sessionID)
            return false
        }
        guard result.bytesTransferred == length, reply.bytesTransferred == length, reply.sha256 == result.sha256Hex else {
            noteBulkFailure(LocalRDMABridgeError.failed("SHA-256 mismatch"), peer: nil, sessionID: sessionID)
            return false
        }
        AppLogger.info("雷电 RDMA QP2：\(verb) \(path) 完成（\(length) B，两端分块 SHA-256 一致）", category: RemoteLog.category)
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
                lock.withLock { lastFrameNanos = DispatchTime.now().uptimeNanoseconds }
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
                // 接收报错（含 C 层心跳判定被控端消失）：拆除并告诉被控端。
                if !Task.isCancelled && isActive {
                    teardown(expectedSessionID: sessionID, notifyPeer: link, reason: error.localizedDescription)
                }
                break
            }
        }
    }

    /// 激活时测一次；之后只在最近 2 s 有画面时每秒测一次。空闲不测：测量会让两端控制线程各自旋 10 ms。
    private func runRTTLoop(sessionID: UUID) async {
        var first = true
        while !Task.isCancelled && isActive {
            let recentFrame = lock.withLock {
                lastFrameNanos != 0 && DispatchTime.now().uptimeNanoseconds &- lastFrameNanos < Self.rttActiveWindowNanos
            }
            if first || recentFrame {
                first = false
                if let micros = try? await bridge.rdmaMeasureRTT(id: sessionID, timeoutMillis: 150), micros > 0 {
                    onRTTMicros?(Int(micros))
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func teardown(expectedSessionID: UUID?, notifyPeer link: RemoteLink?, reason: String) {
        let (closedID, reportInactive, task, probeTask): (UUID?, Bool, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
            let sid: UUID?
            switch state {
            case .connecting(let id, _, _, _), .active(let id, _, _):
                if let expectedSessionID, id != expectedSessionID { return (nil, false, nil, nil) }
                sid = id
            case .idle, .tornDown:
                if expectedSessionID != nil { return (nil, false, nil, nil) }
                sid = nil
            }
            state = .tornDown
            let report = reportedActive
            reportedActive = false
            let t = receiveTask
            receiveTask = nil
            let r = rttTask
            rttTask = nil
            return (sid, report, t, r)
        }
        task?.cancel()
        probeTask?.cancel()
        if reportInactive {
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
