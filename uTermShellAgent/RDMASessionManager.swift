import Darwin
import Foundation
import IOSurface
import os

/// 管理 `uTermShellAgent` 进程内活跃的雷电 RDMA 零编码会话（2-QP UC）。
///
/// 每一条远控连接最多持有一个 RDMA 会话（占用 2 个 QP：QP0 控制 256 B + QP1 像素条带 1 MiB）。
/// 所有底层 verbs 调用都在无沙盒的辅助进程内完成，通过 XPC 传递 `IOSurface` 实现跨沙盒零拷贝。
nonisolated final class RDMASessionManager: @unchecked Sendable {
    static let shared = RDMASessionManager()

    private struct SessionEntry {
        let ref: UTermRDMASessionRef
        let deviceName: String
        let order: UInt64
        let ownerID: UUID?
    }

    private let lock = NSLock()
    private var sessions: [String: SessionEntry] = [:]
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
            if let old = self.removeSession(id: id) {
                uterm_rdma_session_close(old)
            }
            var local = UTermRDMALocalEndpoint()
            var errBuf = [CChar](repeating: 0, count: 256)
            func attemptPrepare() -> UTermRDMASessionRef? {
                local = UTermRDMALocalEndpoint()
                errBuf = [CChar](repeating: 0, count: 256)
                if let preferredDevice, !preferredDevice.isEmpty {
                    return preferredDevice.withCString { cName in
                        uterm_rdma_session_prepare(cName, isSender, UInt32(max(0, stripBytes)), &local, &errBuf, errBuf.count)
                    }
                }
                return uterm_rdma_session_prepare(nil, isSender, UInt32(max(0, stripBytes)), &local, &errBuf, errBuf.count)
            }
            var created = attemptPrepare()
            if created == nil, let evicted = self.evictOldestSession(matchingDevice: preferredDevice) {
                self.log.notice("RDMA 端口 QP 满额（max_qp=3），释放旧会话 \(evicted.id.prefix(8), privacy: .public)（\(evicted.deviceName, privacy: .public)）后重试")
                uterm_rdma_session_close(evicted.ref)
                created = attemptPrepare()
            }
            if created == nil, Self.cString(errBuf).contains("errno=12") {
                self.log.info("RDMA 端口 QP 暂被其他进程占满（errno=12），1.2 秒后重试一次")
                Thread.sleep(forTimeInterval: 1.2)
                created = attemptPrepare()
            }
            guard let session = created else {
                let message = Self.cString(errBuf)
                self.log.info("RDMA prepare 失败：\(message, privacy: .public)")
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
                if let removed = self.removeSession(id: id) { uterm_rdma_session_close(removed) }
                reply(nil, error.localizedDescription)
            }
        }
    }

    func connect(id: String, peerEndpointData: Data, probeTimeoutMillis: Int,
                 reply: @escaping @Sendable (String?) -> Void) {
        controlQueue.async {
            guard let session = self.session(id: id) else {
                reply("RDMA session not found")
                return
            }
            guard let endpoint = try? JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: peerEndpointData) else {
                reply("invalid peer RDMA endpoint")
                return
            }
            var peer = UTermRDMAPeerEndpoint()
            peer.port_num = endpoint.portNum
            peer.gid_index = endpoint.gidIndex
            peer.control_qpn = endpoint.controlQPN
            peer.control_psn = endpoint.controlPSN
            peer.pixel_qpn = endpoint.pixelQPN
            peer.pixel_psn = endpoint.pixelPSN
            peer.mtu = UInt32(max(256, endpoint.mtu))
            peer.bulk_qpn = endpoint.bulkQPN ?? 0
            peer.bulk_psn = endpoint.bulkPSN ?? 0
            Self.writeFixedCString(endpoint.gidHex, into: &peer.gid_hex)

            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_session_connect(session, &peer, UInt32(max(50, probeTimeoutMillis)), &errBuf, errBuf.count)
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
            guard let session = self.session(id: id) else {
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
                width: UInt32(max(0, header.width)),
                height: UInt32(max(0, header.height)),
                bytes_per_row: UInt32(max(0, header.bytesPerRow)),
                pixel_format: header.pixelFormat,
                total_bytes: UInt32(max(0, header.totalBytes)),
                dirty_strip_mask: header.dirtyStripMask,
                capture_nanos: header.captureNanos
            )
            var result = UTermRDMAFrameSendResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_session_send_surface(session, surfaceRef, &params, &result, &errBuf, errBuf.count)
            if rc == 0 {
                let encoded = LocalRDMASendResult(
                    rxMicros: result.rx_micros, transferredBytes: Int(result.transferred_bytes)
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
            guard let session = self.session(id: id) else {
                reply(nil, nil, "RDMA session not found")
                return
            }
            var received = UTermRDMAFrameReceiveResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_session_receive_frame(session, UInt32(max(10, timeoutMillis)), &received, &errBuf, errBuf.count)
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
        if let session = session(id: id) {
            uterm_rdma_session_wake(session)
        }
    }

    func sendInput(id: String, channel: UInt32, sequence: UInt32, payload: Data) {
        guard !payload.isEmpty, payload.count <= Int(UTERM_RDMA_INPUT_MAX_BYTES) else { return }
        inputSendQueue.async {
            guard let session = self.session(id: id) else { return }
            var errBuf = [CChar](repeating: 0, count: 128)
            _ = payload.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return Int32(-1) }
                return uterm_rdma_session_send_input(session, channel, sequence, base, payload.count, &errBuf, errBuf.count)
            }
        }
    }

    func receiveNextInput(id: String, timeoutMillis: Int,
                          reply: @escaping @Sendable (UInt32, UInt32, Data?, String?) -> Void) {
        inputReceiveQueue.async {
            guard let session = self.session(id: id) else {
                reply(0, 0, nil, "RDMA session not found")
                return
            }
            var event = UTermRDMAInputEvent()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_session_receive_input(session, UInt32(max(10, timeoutMillis)), &event, &errBuf, errBuf.count)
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
            guard let session = self.session(id: id) else {
                reply(0, "RDMA session not found")
                return
            }
            var rttMicros: UInt32 = 0
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_session_measure_rtt(session, UInt32(max(10, timeoutMillis)), &rttMicros, &errBuf, errBuf.count)
            if rc == 0 {
                reply(rttMicros, nil)
            } else {
                let message = Self.cString(errBuf)
                reply(0, message.isEmpty ? "RDMA RTT failed (\(rc))" : message)
            }
        }
    }

    func updateVBlank(id: String, targetNanos: UInt64, periodNanos: UInt32) {
        if let session = session(id: id) {
            uterm_rdma_session_set_vblank(session, targetNanos, periodNanos)
        }
    }

    func close(id: String, reply: @escaping @Sendable () -> Void) {
        controlQueue.async {
            if let removed = self.removeSession(id: id) {
                uterm_rdma_session_close(removed)
                self.log.info("RDMA 会话 \(id.prefix(8), privacy: .public) 已关闭")
            }
            reply()
        }
    }

    func bulkPrepareReceive(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64,
                            reply: @escaping @Sendable (UInt64, String?) -> Void) {
        bulkQueue.async {
            guard let session = self.session(id: id) else {
                reply(0, "RDMA session not found")
                return
            }
            let openedFD: Int32
            let shouldClose: Bool
            if let handle {
                openedFD = handle.fileDescriptor
                shouldClose = false
            } else if let path, !path.isEmpty {
                let resolved = Self.resolvePath(path)
                openedFD = Darwin.open(resolved, O_RDWR | O_CREAT, 0o644)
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
            let rc = uterm_rdma_bulk_prepare_receive(session, openedFD, offset, length, &token, &errBuf, errBuf.count)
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
            guard let session = self.session(id: id) else {
                reply(nil, "RDMA session not found")
                return
            }
            var result = UTermRDMABulkResult()
            var errBuf = [CChar](repeating: 0, count: 256)
            let rc = uterm_rdma_bulk_finish_receive(session, token, UInt32(max(500, timeoutMillis)),
                                                    &result, &errBuf, errBuf.count)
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
            if let session = self.session(id: id) {
                uterm_rdma_bulk_cancel_receive(session, token)
            }
        }
    }

    func bulkSend(id: String, handle: FileHandle?, path: String?, offset: UInt64, length: UInt64, timeoutMillis: Int,
                  reply: @escaping @Sendable (Data?, String?) -> Void) {
        bulkQueue.async {
            guard let session = self.session(id: id) else {
                reply(nil, "RDMA session not found")
                return
            }
            let openedFD: Int32
            let shouldClose: Bool
            if let handle {
                openedFD = handle.fileDescriptor
                shouldClose = false
            } else if let path, !path.isEmpty {
                let resolved = Self.resolvePath(path)
                openedFD = Darwin.open(resolved, O_RDONLY)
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
            let rc = uterm_rdma_bulk_send_fd(session, openedFD, offset, length, UInt32(max(500, timeoutMillis)),
                                             &result, &errBuf, errBuf.count)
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

    private static func resolvePath(_ raw: String) -> String {
        if raw == "~" { return NSHomeDirectory() }
        if raw.hasPrefix("~/") { return NSHomeDirectory() + String(raw.dropFirst()) }
        return raw
    }

    private func session(id: String) -> UTermRDMASessionRef? {
        lock.withLock { sessions[id]?.ref }
    }

    private func storeSession(id: String, session: UTermRDMASessionRef, deviceName: String, ownerID: UUID?) {
        lock.withLock {
            nextOrder &+= 1
            sessions[id] = SessionEntry(ref: session, deviceName: deviceName, order: nextOrder, ownerID: ownerID)
        }
    }

    /// 当某个 XPC 客户端连接中断（例如主 App 崩溃或强杀）时，立刻关闭该客户端持有的全部 RDMA 会话，
    /// 防止残留 QP 占满 Apple Silicon `max_qp = 3` 硬上限导致重启重连 `errno=12`。
    func closeSessions(ownedBy ownerID: UUID) {
        controlQueue.async {
            let removed: [(id: String, ref: UTermRDMASessionRef)] = self.lock.withLock {
                let matching = self.sessions.filter { $0.value.ownerID == ownerID }
                for key in matching.keys {
                    self.sessions.removeValue(forKey: key)
                }
                return matching.map { ($0.key, $0.value.ref) }
            }
            for item in removed {
                self.log.notice("XPC 客户端断开，立即回收 RDMA 会话 \(item.id.prefix(8), privacy: .public)")
                uterm_rdma_session_close(item.ref)
            }
        }
    }

    private func removeSession(id: String) -> UTermRDMASessionRef? {
        lock.withLock { sessions.removeValue(forKey: id)?.ref }
    }

    /// 当单端口 `max_qp = 3` 被重连前尚未断开的旧会话占满时，淘汰同端口（或全局最旧）会话以回收 QP 名额。
    private func evictOldestSession(matchingDevice deviceName: String?) -> (id: String, ref: UTermRDMASessionRef, deviceName: String)? {
        lock.withLock {
            let candidates = sessions.filter { _, entry in
                guard let deviceName, !deviceName.isEmpty else { return true }
                return entry.deviceName == deviceName
            }
            let pool = candidates.isEmpty ? sessions : candidates
            guard let oldest = pool.min(by: { $0.value.order < $1.value.order }) else { return nil }
            sessions.removeValue(forKey: oldest.key)
            return (oldest.key, oldest.value.ref, oldest.value.deviceName)
        }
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
