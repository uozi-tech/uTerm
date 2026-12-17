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
nonisolated final class RDMASessionManager: @unchecked Sendable {
    static let shared = RDMASessionManager()

    /// 关闭时等资源真正释放（QP 名额回来）的上限。正常是毫秒级：阻塞中的调用被 shutdown 叫醒后马上返回。
    private static let releaseWaitSeconds: Double = 5

    nonisolated private final class RDMASessionHandle: @unchecked Sendable {
        let ref: UTermRDMASessionRef
        let deviceName: String
        let order: UInt64
        let ownerID: UUID?
        /// deinit（资源已释放）时 leave，关闭方据此等 QP 名额真的回来，不靠定时睡眠。
        let released = DispatchGroup()

        init(ref: UTermRDMASessionRef, deviceName: String, order: UInt64, ownerID: UUID?) {
            self.ref = ref
            self.deviceName = deviceName
            self.order = order
            self.ownerID = ownerID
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

    private init() {}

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
            // 只在「这个口的 QP 名额用完了（ENOMEM）」且本进程在同一个口上有旧会话时淘汰最旧的那条。
            // 被淘汰的会话 shutdown 后，它的持有者阻塞着的接收 / 输入监听立刻以 ECANCELED 返回，持有者据此拆除自己的通道。
            if created == nil, code == ENOMEM, let preferredDevice, !preferredDevice.isEmpty,
               let evicted = self.retireOldest(onDevice: preferredDevice) {
                self.log.notice("RDMA 端口 \(preferredDevice, privacy: .public) QP 满额，淘汰同口旧会话 \(evicted.prefix(8), privacy: .public) 后重试")
                created = attemptPrepare()
            }
            if created == nil, code == ENOMEM, !uterm_rdma_is_simulated() {
                // 名额被本机另一个进程（另一份辅助程序）占着：它的会话关掉时 QP 才回来，这里只再试一次。
                self.log.info("RDMA 端口 QP 暂被其他进程占满（ENOMEM），1.2 秒后重试一次")
                Thread.sleep(forTimeInterval: 1.2)
                created = attemptPrepare()
            }
            guard let session = created else {
                let message = Self.cString(errBuf)
                self.log.info("RDMA prepare 失败（\(code)）：\(message, privacy: .public)")
                reply(nil, message.isEmpty ? "RDMA prepare failed" : message)
                return
            }
            let deviceName = Self.fixedCString(local.device_name)
            self.storeSession(id: id, session: session, deviceName: deviceName, ownerID: ownerID)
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
            guard let handle = self.handle(id: id) else {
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
            guard let handle = self.handle(id: id) else {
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
                    reply(0, "open(\(resolved)) failed: \(String(cString: strerror(errno)))")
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
                reply(0, message.isEmpty ? "RDMA bulk prepare failed (\(rc))" : message)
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
                reply(nil, message.isEmpty ? "RDMA bulk receive failed (\(rc))" : message)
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

    func bulkSend(id: String, handle fileHandle: FileHandle?, path: String?, offset: UInt64, length: UInt64, timeoutMillis: Int,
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
                    reply(nil, "open(\(resolved)) failed: \(String(cString: strerror(errno)))")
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
                uterm_rdma_bulk_send_fd(handle.ref, openedFD, offset, length, Self.millis(timeoutMillis, min: 500),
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
                reply(nil, message.isEmpty ? "RDMA bulk send failed (\(rc))" : message)
            }
        }
    }

    /// 当某个 XPC 客户端连接中断（例如主 App 崩溃或强杀）时，立刻关闭该客户端持有的全部 RDMA 会话，
    /// 防止残留 QP 占满 Apple Silicon `max_qp = 3` 硬上限导致重启重连 ENOMEM。
    func closeSessions(ownedBy ownerID: UUID) {
        controlQueue.async {
            let ids: [String] = self.lock.withLock {
                self.sessions.filter { $0.value.ownerID == ownerID }.map(\.key)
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

    private func storeSession(id: String, session: UTermRDMASessionRef, deviceName: String, ownerID: UUID?) {
        let replaced: RDMASessionHandle? = lock.withLock {
            nextOrder &+= 1
            let handle = RDMASessionHandle(ref: session, deviceName: deviceName, order: nextOrder, ownerID: ownerID)
            return sessions.updateValue(handle, forKey: id)
        }
        if let replaced { uterm_rdma_session_shutdown(replaced.ref) }
    }

    /// 从表里拿掉并 shutdown（唤醒它所有阻塞中的调用）。只返回「资源释放」的信号：句柄引用随本函数返回而放掉，
    /// 等别的线程上在途的调用也返回后，句柄 deinit 才真正释放 QP / MR。
    private func retire(id: String) -> DispatchGroup? {
        guard let handle = lock.withLock({ sessions.removeValue(forKey: id) }) else { return nil }
        uterm_rdma_session_shutdown(handle.ref)
        return handle.released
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

    /// 同一口上最旧的会话：淘汰并等它释放，返回被淘汰的会话 ID。别的口上的会话一律不动。
    private func retireOldest(onDevice deviceName: String) -> String? {
        let oldest: String? = lock.withLock {
            sessions.filter { $0.value.deviceName == deviceName }.min { $0.value.order < $1.value.order }?.key
        }
        guard let oldest else { return nil }
        retireAndWait(id: oldest)
        return oldest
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
