import Darwin
import Foundation
import IOSurface
import os

/// 管理 `uTermShellAgent` 进程内活跃的雷电 RDMA 零编码会话（3 条 UC QP：QP0 控制 256 B、QP1 像素条带 1 MiB、QP2 大文件）。
///
/// 所有底层 verbs 调用都在无沙盒的辅助进程内完成，通过 XPC 传递 `IOSurface` 实现跨沙盒零拷贝。
///
/// 生命周期：每条会话由一个 `RDMASessionHandle` 拥有。每个调用都先拿到句柄的强引用、在整个 C 调用期间保持它
/// （`withExtendedLifetime`）；关闭 = 从表里拿掉 + `shutdown`（唤醒所有阻塞中的调用，让它们以 ECANCELED 返回），
/// 最后一个引用放掉时句柄的 deinit 才调 `uterm_rdma_session_close` 释放 QP / MR。所以不会有调用拿着已经释放的指针。
///
/// 一条硬件会话可以被几个逻辑会话 ID 共用（两台 Mac 互相投屏时两个方向各一个）。哪个先走、走几个都不影响剩下的：
/// 会话在两台 Mac 之间的名字是 `sharedID`，从建成到拆掉不变，与现在谁挂在上面无关；全部走光才关。
/// 这里从不替新来的淘汰一条活着的会话：名额被占时把占着的是谁回给调用方（`LocalRDMABridgeError.portBusy`）。
nonisolated final class RDMASessionManager: @unchecked Sendable {
    static let shared = RDMASessionManager()

    /// 关闭时等资源真正释放（QP 名额回来）的上限。正常是毫秒级：阻塞中的调用被 shutdown 叫醒后马上返回。
    private static let releaseWaitSeconds: Double = 5
    /// 协商超过这么久还没连通的会话算死的：两端都早就放弃了（被控端 10 秒收尾，见 `rdmaNegotiationLimit`）。
    private static let staleNegotiationSeconds: Double = 15

    nonisolated private final class RDMASessionHandle: @unchecked Sendable {
        /// 这条硬件会话的名字：建它时的会话 ID，两台 Mac 都用它认这条会话。
        let sharedID: String
        let isSender: Bool
        let createdAt = ContinuousClock.now
        let ref: UTermRDMASessionRef
        let deviceName: String
        let localEndpoint: LocalRDMASessionEndpoint
        let order: UInt64
        /// 挂在这条会话上的逻辑会话 ID → 所属 XPC 连接 ID。空了 = 已经在关，不能再挂。以下都由 manager 的锁保护。
        var attachedOwners: [String: UUID?]
        var peerDeviceID: String?
        /// 收帧、收输入的是哪几个 ID：它们走的时候要把还等着的调用叫回来。
        var frameReaders: Set<String> = []
        var inputReaders: Set<String> = []
        /// deinit（资源已释放）时 leave，关闭方据此等 QP 名额真的回来，不靠定时睡眠。
        let released = DispatchGroup()

        init(sharedID: String, isSender: Bool, ref: UTermRDMASessionRef, deviceName: String,
             localEndpoint: LocalRDMASessionEndpoint, order: UInt64, ownerID: UUID?) {
            self.sharedID = sharedID
            self.isSender = isSender
            self.ref = ref
            self.deviceName = deviceName
            self.localEndpoint = localEndpoint
            self.order = order
            self.attachedOwners = [sharedID: ownerID]
            released.enter()
        }

        deinit {
            uterm_rdma_session_close(ref)
            released.leave()
        }
    }

    private let lock = NSLock()
    private var sessions: [String: RDMASessionHandle] = [:]
    private var nextOrder: UInt64 = 0
    private let sendQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.send", qos: .userInteractive,
                                          attributes: .concurrent)
    private let receiveQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.recv", qos: .userInteractive,
                                             attributes: .concurrent)
    private let controlQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.ctrl", qos: .userInitiated)
    private let inputSendQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.input.tx", qos: .userInteractive)
    private let inputReceiveQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.input.rx", qos: .userInteractive,
                                                  attributes: .concurrent)
    private let rttQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.rtt", qos: .userInitiated,
                                         attributes: .concurrent)
    private let bulkQueue = DispatchQueue(label: "com.uozi.uTerm.ShellAgent.rdma.bulk", qos: .userInitiated,
                                          attributes: .concurrent)
    private let log = Logger(subsystem: "com.uozi.uTerm", category: "shell-agent-rdma")

    /// 正式环境只用 `shared`；测试在一个进程里建两个，各当一台 Mac。
    init() {}

    func prepare(id: String, preferredDevice: String?, isSender: Bool, stripBytes: Int,
                 ownerID: UUID? = nil,
                 reply: @escaping @Sendable (Data?, String?) -> Void) {
        controlQueue.async {
            guard uterm_rdma_is_runtime_available() else {
                reply(nil, "librdma unavailable")
                return
            }
            // 若同 ID 已有残留会话，先关闭释放 QP 名额。
            self.retireAndWait(id: id)
            var local = UTermRDMALocalEndpoint()
            var errBuf = [CChar](repeating: 0, count: 256)
            var code: Int32 = 0
            let strip = UInt32(clamping: max(0, stripBytes))
            func attemptPrepare() -> UTermRDMASessionRef? {
                local = UTermRDMALocalEndpoint()
                errBuf = [CChar](repeating: 0, count: 256)
                code = 0
                if let preferredDevice, !preferredDevice.isEmpty {
                    return preferredDevice.withCString { cName in
                        uterm_rdma_session_prepare(cName, isSender, strip, &local, &code, &errBuf, errBuf.count)
                    }
                }
                return uterm_rdma_session_prepare(nil, isSender, strip, &local, &code, &errBuf, errBuf.count)
            }
            var created = attemptPrepare()
            if created == nil, code == ENOMEM, let preferredDevice, !preferredDevice.isEmpty {
                switch self.portOccupancy(onDevice: preferredDevice) {
                case .live(let holder):
                    self.log.info("RDMA 端口 \(preferredDevice, privacy: .public) 被会话 \(holder.sharedID.uuidString.prefix(8), privacy: .public) 占着，不淘汰")
                    reply(nil, LocalRDMABridgeError.portBusy(holder).wire)
                    return
                case .dead(let ids):
                    self.log.notice("RDMA 端口 \(preferredDevice, privacy: .public) 上的旧会话已经断了，收拾掉再试")
                    for id in ids { self.retireAndWait(id: id) }
                    created = attemptPrepare()
                case .free:
                    guard !uterm_rdma_is_simulated() else { break }
                    // 名额被本机另一个进程（另一份辅助程序）占着：它的会话关掉时 QP 才回来，这里只再试一次。
                    self.log.info("RDMA 端口 QP 暂被其他进程占满（ENOMEM），1.2 秒后重试一次")
                    Thread.sleep(forTimeInterval: 1.2)
                    created = attemptPrepare()
                }
            }
            guard let session = created else {
                let message = Self.cString(errBuf)
                self.log.info("RDMA prepare 失败（\(code)）：\(message, privacy: .public)")
                reply(nil, message.isEmpty ? "RDMA prepare failed" : message)
                return
            }
            let deviceName = Self.fixedCString(local.device_name)
            let endpoint = LocalRDMASessionEndpoint(
                deviceName: deviceName,
                portNum: local.port_num,
                gidIndex: local.gid_index,
                gidHex: Self.fixedCString(local.gid_hex),
                controlQPN: local.control_qpn,
                controlPSN: local.control_psn,
                pixelQPN: local.pixel_qpn,
                pixelPSN: local.pixel_psn,
                mtu: Int(local.mtu),
                stripBytes: Int(local.strip_bytes),
                maxMRBytes: local.max_mr_bytes,
                linkGbps: local.link_gbps > 0 ? Int(local.link_gbps) : nil,
                bulkQPN: local.bulk_qpn > 0 ? local.bulk_qpn : nil,
                bulkPSN: local.bulk_qpn > 0 ? local.bulk_psn : nil,
                bulkChunkBytes: local.bulk_chunk_bytes > 0 ? Int(local.bulk_chunk_bytes) : nil
            )
            self.storeSession(id: id, isSender: isSender, session: session, deviceName: deviceName, localEndpoint: endpoint,
                              ownerID: ownerID)
            do {
                let data = try JSONEncoder().encode(endpoint)
                reply(data, nil)
            } catch {
                self.retireAndWait(id: id)
                reply(nil, error.localizedDescription)
            }
        }
    }

    func connect(id: String, peerEndpointData: Data, probeTimeoutMillis: Int,
                 reply: @escaping @Sendable (String?) -> Void) {
        controlQueue.async {
            guard let handle = self.handle(id: id) else {
                reply("RDMA session not found")
                return
            }
            guard let endpoint = try? JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: peerEndpointData) else {
                reply("invalid peer RDMA endpoint")
                return
            }
            // 主程序已经按 `RemoteRDMAPeerCheck` 校验过对端；这里只防类型转换越界（越界的值交给 C 层拒绝）。
            var peer = UTermRDMAPeerEndpoint()
            peer.port_num = endpoint.portNum
            peer.gid_index = endpoint.gidIndex
            peer.control_qpn = endpoint.controlQPN
            peer.control_psn = endpoint.controlPSN
            peer.pixel_qpn = endpoint.pixelQPN
            peer.pixel_psn = endpoint.pixelPSN
            peer.mtu = UInt32(clamping: endpoint.mtu)
            peer.bulk_qpn = endpoint.bulkQPN ?? 0
            peer.bulk_psn = endpoint.bulkPSN ?? 0
            Self.writeFixedCString(endpoint.gidHex, into: &peer.gid_hex)

            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime(handle) {
                uterm_rdma_session_connect(handle.ref, &peer, Self.millis(probeTimeoutMillis, min: 50), &errBuf, errBuf.count)
            }
            if rc == 0 {
                self.log.notice("RDMA 会话 \(id.prefix(8), privacy: .public) 已连通（\(endpoint.deviceName, privacy: .public)）")
                reply(nil)
            } else {
                let message = Self.cString(errBuf)
                self.log.info("RDMA connect 失败（\(rc)）：\(message, privacy: .public)")
                reply(message.isEmpty ? "RDMA connect failed (\(rc))" : message)
            }
        }
    }

    func sendFrame(id: String, surface: IOSurface, headerData: Data,
                   reply: @escaping @Sendable (Data?, String?) -> Void) {
        sendQueue.async {
            guard let handle = self.handle(id: id) else {
                reply(nil, "RDMA session not found")
                return
            }
            guard let header = try? LocalRDMAFrameHeader.decodeWire(headerData) else {
                reply(nil, "invalid RDMA frame header")
                return
            }
            let surfaceRef: IOSurfaceRef = unsafeBitCast(surface, to: IOSurfaceRef.self)
            var params = UTermRDMAFrameSendParams(
                channel: header.channel,
                slot: header.slot,
                sequence: header.sequence,
                width: UInt32(clamping: header.width),
                height: UInt32(clamping: header.height),
                bytes_per_row: UInt32(clamping: header.bytesPerRow),
                pixel_format: header.pixelFormat,
                total_bytes: UInt32(clamping: header.totalBytes),
                dirty_strip_mask: header.dirtyStripMask,
                capture_nanos: header.captureNanos
            )
            var result = UTermRDMAFrameSendResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime((handle, surface)) {
                uterm_rdma_session_send_surface(handle.ref, surfaceRef, &params, &result, &errBuf, errBuf.count)
            }
            if rc == 0 {
                let encoded = LocalRDMASendResult(
                    rxMicros: result.rx_micros, transferredBytes: Int(result.transferred_bytes),
                    needsFullFrame: result.flags & UInt32(UTERM_RDMA_SEND_NEEDS_FULL_FRAME) != 0
                ).encodeWire()
                reply(encoded, nil)
            } else {
                let message = Self.cString(errBuf)
                reply(nil, message.isEmpty ? "RDMA send failed (\(rc))" : message)
            }
        }
    }

    func receiveNextFrame(id: String, timeoutMillis: Int,
                          reply: @escaping @Sendable (IOSurface?, Data?, String?) -> Void) {
        receiveQueue.async {
            guard let handle = self.handle(id: id, reading: \.frameReaders) else {
                reply(nil, nil, "RDMA session not found")
                return
            }
            var received = UTermRDMAFrameReceiveResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime(handle) {
                uterm_rdma_session_receive_frame(handle.ref, Self.millis(timeoutMillis, min: 10), &received, &errBuf, errBuf.count)
            }
            if rc == 1, let surfRef = received.surface {
                // Transfer ownership of the retained IOSurfaceRef to Swift ARC `IOSurface`.
                let retained: IOSurfaceRef = surfRef.takeRetainedValue()
                let surface: IOSurface = unsafeBitCast(retained, to: IOSurface.self)
                let header = LocalRDMAFrameHeader(
                    channel: received.channel,
                    slot: received.slot,
                    sequence: received.sequence,
                    width: Int(received.width),
                    height: Int(received.height),
                    bytesPerRow: Int(received.bytes_per_row),
                    pixelFormat: received.pixel_format,
                    totalBytes: Int(received.total_bytes),
                    dirtyStripMask: 0,
                    captureNanos: received.capture_nanos,
                    rxMicros: received.rx_micros,
                    transferredBytes: Int(received.transferred_bytes)
                )
                reply(surface, header.encodeWire(), nil)
            } else if rc == 0 {
                // 超时但会话仍健康（静默期），返回 (nil, nil, nil) 供接收循环继续等待。
                reply(nil, nil, nil)
            } else {
                received.surface?.release()
                let message = Self.cString(errBuf)
                reply(nil, nil, message.isEmpty ? "RDMA receive failed (\(rc))" : message)
            }
        }
    }

    func wake(id: String) {
        if let handle = handle(id: id) {
            withExtendedLifetime(handle) { uterm_rdma_session_wake(handle.ref) }
        }
    }

    func sendInput(id: String, channel: UInt32, sequence: UInt32, payload: Data) {
        guard !payload.isEmpty, payload.count <= Int(UTERM_RDMA_INPUT_MAX_BYTES) else { return }
        inputSendQueue.async {
            guard let handle = self.handle(id: id) else { return }
            var errBuf = [CChar](repeating: 0, count: 128)
            withExtendedLifetime(handle) {
                _ = payload.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
                    return uterm_rdma_session_send_input(handle.ref, channel, sequence, base, payload.count, &errBuf, errBuf.count)
                }
            }
        }
    }

    func receiveNextInput(id: String, timeoutMillis: Int,
                          reply: @escaping @Sendable (UInt32, UInt32, Data?, String?) -> Void) {
        inputReceiveQueue.async {
            guard let handle = self.handle(id: id, reading: \.inputReaders) else {
                reply(0, 0, nil, "RDMA session not found")
                return
            }
            var event = UTermRDMAInputEvent()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime(handle) {
                uterm_rdma_session_receive_input(handle.ref, Self.millis(timeoutMillis, min: 10), &event, &errBuf, errBuf.count)
            }
            if rc == 1 {
                let len = min(Int(event.length), Int(UTERM_RDMA_INPUT_MAX_BYTES))
                let data = withUnsafeBytes(of: &event.payload) { Data($0.prefix(len)) }
                reply(event.channel, event.sequence, data, nil)
            } else if rc == 0 {
                reply(0, 0, nil, nil)
            } else {
                let message = Self.cString(errBuf)
                reply(0, 0, nil, message.isEmpty ? "RDMA input receive failed (\(rc))" : message)
            }
        }
    }

    func measureRTT(id: String, timeoutMillis: Int,
                    reply: @escaping @Sendable (UInt32, String?) -> Void) {
        rttQueue.async {
            guard let handle = self.handle(id: id) else {
                reply(0, "RDMA session not found")
                return
            }
            var rttMicros: UInt32 = 0
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime(handle) {
                uterm_rdma_session_measure_rtt(handle.ref, Self.millis(timeoutMillis, min: 10), &rttMicros, &errBuf, errBuf.count)
            }
            if rc == 0 {
                reply(rttMicros, nil)
            } else {
                let message = Self.cString(errBuf)
                reply(0, message.isEmpty ? "RDMA RTT failed (\(rc))" : message)
            }
        }
    }

    func updateVBlank(id: String, targetNanos: UInt64, periodNanos: UInt32) {
        if let handle = handle(id: id) {
            withExtendedLifetime(handle) { uterm_rdma_session_set_vblank(handle.ref, targetNanos, periodNanos) }
        }
    }

    /// 关闭并等资源真正释放后再回复：调用方据此可以马上在同一个口上建新会话。
    func close(id: String, reply: @escaping @Sendable () -> Void) {
        controlQueue.async {
            if self.retireAndWait(id: id) {
                self.log.info("RDMA 会话 \(id.prefix(8), privacy: .public) 已关闭")
            }
            reply()
        }
    }

    /// 传大文件期间别让本进程跟着后台的 App 被压到节能核上（原因与实测见 `WorkActivity`）。
    private static func beginBulkActivity() -> any NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "uTerm 雷电直连传文件")
    }

    func bulkPrepareReceive(id: String, handle fileHandle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                            reply: @escaping @Sendable (UInt64, String?) -> Void) {
        bulkQueue.async {
            guard let handle = self.handle(id: id) else {
                reply(0, "RDMA session not found")
                return
            }
            let openedFD: Int32
            let shouldClose: Bool
            if let fileHandle {
                openedFD = fileHandle.fileDescriptor
                shouldClose = false
            } else if let path, !path.isEmpty {
                let resolved = Self.resolvePath(path)
                openedFD = Darwin.open(resolved, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
                guard openedFD >= 0 else {
                    let reason = String(cString: strerror(errno))
                    reply(0, Self.bulkFailure("open(\(resolved)) failed: \(reason)", on: handle))
                    return
                }
                shouldClose = true
            } else {
                reply(0, "missing file handle or path")
                return
            }
            defer { if shouldClose { Darwin.close(openedFD) } }
            var token: UInt64 = 0
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = withExtendedLifetime((handle, fileHandle)) {
                uterm_rdma_bulk_prepare_receive(handle.ref, openedFD, offset, length, &token, &errBuf, errBuf.count)
            }
            if rc == 0 {
                reply(token, nil)
            } else {
                let message = Self.cString(errBuf)
                reply(0, Self.bulkFailure(message.isEmpty ? "RDMA bulk prepare failed (\(rc))" : message, on: handle))
            }
        }
    }

    func bulkFinishReceive(id: String, token: UInt64, timeoutMillis: Int,
                           reply: @escaping @Sendable (Data?, String?) -> Void) {
        bulkQueue.async {
            guard let handle = self.handle(id: id) else {
                reply(nil, "RDMA session not found")
                return
            }
            var result = UTermRDMABulkResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let activity = Self.beginBulkActivity()
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let rc = withExtendedLifetime(handle) {
                uterm_rdma_bulk_finish_receive(handle.ref, token, Self.millis(timeoutMillis, min: 500),
                                               &result, &errBuf, errBuf.count)
            }
            if rc == 0 {
                let dto = LocalRDMABulkTransferResult(
                    bytesTransferred: result.bytes_transferred,
                    sha256Hex: Self.fixedCString(result.sha256_hex)
                )
                reply(try? JSONEncoder().encode(dto), nil)
            } else {
                let message = Self.cString(errBuf)
                reply(nil, Self.bulkFailure(message.isEmpty ? "RDMA bulk receive failed (\(rc))" : message, on: handle))
            }
        }
    }

    func bulkCancelReceive(id: String, token: UInt64) {
        bulkQueue.async {
            if let handle = self.handle(id: id) {
                withExtendedLifetime(handle) { uterm_rdma_bulk_cancel_receive(handle.ref, token) }
            }
        }
    }

    func bulkSend(id: String, handle fileHandle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                  transferToken: UInt64, timeoutMillis: Int,
                  reply: @escaping @Sendable (Data?, String?) -> Void) {
        bulkQueue.async {
            guard let handle = self.handle(id: id) else {
                reply(nil, "RDMA session not found")
                return
            }
            let openedFD: Int32
            let shouldClose: Bool
            if let fileHandle {
                openedFD = fileHandle.fileDescriptor
                shouldClose = false
            } else if let path, !path.isEmpty {
                let resolved = Self.resolvePath(path)
                openedFD = Darwin.open(resolved, O_RDONLY | O_CLOEXEC)
                guard openedFD >= 0 else {
                    let reason = String(cString: strerror(errno))
                    reply(nil, Self.bulkFailure("open(\(resolved)) failed: \(reason)", on: handle))
                    return
                }
                shouldClose = true
            } else {
                reply(nil, "missing file handle or path")
                return
            }
            defer { if shouldClose { Darwin.close(openedFD) } }
            var result = UTermRDMABulkResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let activity = Self.beginBulkActivity()
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let rc = withExtendedLifetime((handle, fileHandle)) {
                uterm_rdma_bulk_send_fd(handle.ref, openedFD, offset, length, transferToken, Self.millis(timeoutMillis, min: 500),
                                        &result, &errBuf, errBuf.count)
            }
            if rc == 0 {
                let dto = LocalRDMABulkTransferResult(
                    bytesTransferred: result.bytes_transferred,
                    sha256Hex: Self.fixedCString(result.sha256_hex)
                )
                reply(try? JSONEncoder().encode(dto), nil)
            } else {
                let message = Self.cString(errBuf)
                reply(nil, Self.bulkFailure(message.isEmpty ? "RDMA bulk send failed (\(rc))" : message, on: handle))
            }
        }
    }

    func bindPeerDevice(id: String, peerDeviceID: String, reply: @escaping @Sendable (Bool) -> Void) {
        controlQueue.async {
            let handle: RDMASessionHandle? = self.lock.withLock {
                guard let h = self.sessions[id] else { return nil }
                h.peerDeviceID = peerDeviceID
                return h
            }
            guard let handle else {
                reply(false)
                return
            }
            let duplex = withExtendedLifetime(handle) {
                uterm_rdma_session_supports_full_duplex(handle.ref)
            }
            reply(duplex)
        }
    }

    func attachDuplexSession(aliasID: String, peerDeviceID: String, reuseSessionID: String?,
                             ownerID: UUID?,
                             reply: @escaping @Sendable (String?, Data?, String?) -> Void) {
        controlQueue.async {
            // 对端指名了哪一条就只认那一条：两台 Mac 之间可能不止一根线，挑错了两头就接到不同的硬件会话上。
            let candidates: [RDMASessionHandle] = self.lock.withLock {
                let live = Dictionary(self.sessions.values.map { ($0.sharedID, $0) }, uniquingKeysWith: { first, _ in first }).values
                if let reuseSessionID, !reuseSessionID.isEmpty { return live.filter { $0.sharedID == reuseSessionID } }
                return live.filter { $0.peerDeviceID == peerDeviceID }.sorted { $0.order > $1.order }
            }
            let usable = candidates.first { handle in
                withExtendedLifetime(handle) {
                    uterm_rdma_session_state(handle.ref) == UTERM_RDMA_SESSION_CONNECTED
                        && uterm_rdma_session_supports_full_duplex(handle.ref)
                }
            }
            guard let handle = usable else {
                reply(nil, nil, "no active duplex RDMA session for peer")
                return
            }
            guard let encoded = try? JSONEncoder().encode(handle.localEndpoint) else {
                reply(nil, nil, "failed to encode local RDMA endpoint")
                return
            }
            let attached: Bool = self.lock.withLock {
                guard !handle.attachedOwners.isEmpty else { return false }
                handle.attachedOwners[aliasID] = ownerID
                self.sessions[aliasID] = handle
                return true
            }
            guard attached else {
                reply(nil, nil, "RDMA session closed during duplex attach")
                return
            }
            self.log.notice("RDMA 全双工复用：别名 \(aliasID.prefix(8), privacy: .public) 挂载至既有 3-QP 会话 \(handle.sharedID.prefix(8), privacy: .public)（\(handle.deviceName, privacy: .public)）")
            reply(handle.sharedID, encoded, nil)
        }
    }

    /// 当某个 XPC 客户端连接中断（例如主 App 崩溃或强杀）时，立刻摘除该客户端持有的全部 RDMA 会话/别名，
    /// 防止残留 QP 占满 Apple Silicon `max_qp = 3` 硬上限导致重启重连 ENOMEM。
    func closeSessions(ownedBy ownerID: UUID) {
        controlQueue.async {
            let ids: [String] = self.lock.withLock {
                self.sessions.compactMap { key, handle in
                    handle.attachedOwners[key] == ownerID ? key : nil
                }
            }
            for id in ids {
                self.log.notice("XPC 客户端断开，立即回收 RDMA 会话 \(id.prefix(8), privacy: .public)")
                self.retireAndWait(id: id)
            }
        }
    }

    // MARK: - Session table

    private static func resolvePath(_ raw: String) -> String {
        if raw == "~" { return NSHomeDirectory() }
        if raw.hasPrefix("~/") { return NSHomeDirectory() + String(raw.dropFirst()) }
        return raw
    }

    private func handle(id: String) -> RDMASessionHandle? {
        lock.withLock { sessions[id] }
    }

    /// 同上，并记下这个 ID 在收帧（或收输入）。
    private func handle(id: String, reading readers: ReferenceWritableKeyPath<RDMASessionHandle, Set<String>>) -> RDMASessionHandle? {
        lock.withLock {
            guard let handle = sessions[id] else { return nil }
            handle[keyPath: readers].insert(id)
            return handle
        }
    }

    /// QP2 传输失败回给调用方的错误：通道还好的话标成 `bulkSkipped`。
    private static func bulkFailure(_ message: String, on handle: RDMASessionHandle) -> String {
        let usable = withExtendedLifetime(handle) { uterm_rdma_bulk_is_usable(handle.ref) }
        return usable ? LocalRDMABridgeError.bulkSkipped(message).wire : message
    }

    private func storeSession(id: String, isSender: Bool, session: UTermRDMASessionRef, deviceName: String,
                              localEndpoint: LocalRDMASessionEndpoint, ownerID: UUID?) {
        lock.withLock {
            nextOrder &+= 1
            sessions[id] = RDMASessionHandle(sharedID: id, isSender: isSender, ref: session, deviceName: deviceName,
                                             localEndpoint: localEndpoint, order: nextOrder, ownerID: ownerID)
        }
    }

    /// 从表里摘除指定 ID；这条硬件会话上不再有任何人时才 shutdown，返回等它释放用的组。
    private func retire(id: String) -> DispatchGroup? {
        struct Departure {
            let handle: RDMASessionHandle
            let isLast: Bool
            let readFrames: Bool
            let readInputs: Bool
        }
        let departure: Departure? = lock.withLock {
            guard let handle = sessions.removeValue(forKey: id) else { return nil }
            handle.attachedOwners.removeValue(forKey: id)
            return Departure(handle: handle, isLast: handle.attachedOwners.isEmpty,
                             readFrames: handle.frameReaders.remove(id) != nil,
                             readInputs: handle.inputReaders.remove(id) != nil)
        }
        guard let departure else { return nil }
        let handle = departure.handle
        return withExtendedLifetime(handle) {
            if departure.isLast {
                uterm_rdma_session_shutdown(handle.ref)
                return handle.released
            }
            // 另一个方向还在用：只把走的这位还等着的调用叫回来，别让它拿走下一位的帧。
            if departure.readFrames { uterm_rdma_session_reset_frame_reader(handle.ref) }
            if departure.readInputs { uterm_rdma_session_reset_input_reader(handle.ref) }
            return nil
        }
    }

    /// 关掉并等到资源真正释放（有上限）。只在 controlQueue 上调用。
    @discardableResult
    private func retireAndWait(id: String) -> Bool {
        guard let released = retire(id: id) else { return false }
        if released.wait(timeout: .now() + Self.releaseWaitSeconds) == .timedOut {
            log.error("RDMA 会话 \(id.prefix(8), privacy: .public) 关闭后 \(Self.releaseWaitSeconds) 秒仍有调用未返回")
        }
        return true
    }

    private enum PortOccupancy {
        /// 本进程没有会话占着它。
        case free
        /// 活着（或正在协商）的会话：谁也不能替它做主。
        case live(LocalRDMAPortHolder)
        /// 控制线程已经报过错（对端消失、拔线），或协商早就没人管了：挂在上面的这些 ID 可以收拾掉。
        case dead([String])
    }

    /// 本进程里谁占着这个口。每口 3 条 QP 只够一条会话，所以最多一条。
    /// 只返回值，不返回句柄：调用方接着要等句柄释放，自己手里还攥着一份就永远等不到。
    private func portOccupancy(onDevice deviceName: String) -> PortOccupancy {
        guard let handle = lock.withLock({ sessions.values.first { $0.deviceName == deviceName } }) else { return .free }
        let state = withExtendedLifetime(handle) { uterm_rdma_session_state(handle.ref) }
        let isAbandoned = state == UTERM_RDMA_SESSION_NEGOTIATING
            && ContinuousClock.now - handle.createdAt > .seconds(Self.staleNegotiationSeconds)
        if state == UTERM_RDMA_SESSION_DEAD || isAbandoned {
            return .dead(lock.withLock { Array(handle.attachedOwners.keys) })
        }
        return .live(LocalRDMAPortHolder(
            sharedID: UUID(uuidString: handle.sharedID) ?? UUID(), gidHex: handle.localEndpoint.gidHex,
            isNegotiating: state != UTERM_RDMA_SESSION_CONNECTED, startedByLocalHost: handle.isSender))
    }

    private static func millis(_ value: Int, min lower: Int) -> UInt32 {
        UInt32(clamping: max(lower, value))
    }

    private static func cString(_ buf: [CChar]) -> String {
        buf.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
    }

    private static func fixedCString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            let len = strnlen(base, raw.count)
            return String(decoding: raw.prefix(len), as: UTF8.self)
        }
    }

    private static func writeFixedCString<T>(_ value: String, into tuple: inout T) {
        withUnsafeMutableBytes(of: &tuple) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            let utf8 = Array(value.utf8)
            let count = min(utf8.count, max(0, raw.count - 1))
            for i in 0..<count {
                raw[i] = utf8[i]
            }
        }
    }
}
