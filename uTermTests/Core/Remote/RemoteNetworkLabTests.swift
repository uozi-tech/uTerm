import CoreVideo
import CryptoKit
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 蜂窝 + Wi-Fi（正常 / 弱网）单机网络仿真实验台。
///
/// 覆盖 4 大真实网络画像 × 2 种底层路径（直连 UDP / 中继 TCP）× 4 类核心交互负载：
/// 1. 交互打字回显（端到端按键发送 → 画面呈现 P50 / P95 / Max，精修帧/大帧队头阻塞检测）
/// 2. 快速滚动 / 窗口拖拽（高熵内容下的有效帧率、排队延迟、防 Bufferbloat、码率响应与拥塞丢帧）
/// 3. 动静交替精修与突发打字打断（停手→清晰度收敛耗时 vs 突然继续打字的打断延迟成本）
/// 4. 突发丢包 / 450 ms 短暂黑洞恢复（UDP 恢复与关键帧/刷新帧风暴控制；中继 TCP 队头阻塞恢复）
///
/// 默认跳过（不进 test-fast）。一键运行：`scripts/test-network-lab.sh`
@MainActor
final class RemoteNetworkLabTests: XCTestCase {

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_NETWORK_LAB"] == "1" else {
            throw XCTSkip("网络实验台默认不跑：scripts/test-network-lab.sh")
        }
    }

    // MARK: - 网络画像定义

    nonisolated struct Phase: Sendable {
        let at: TimeInterval
        let link: RemoteLinkImpairment
    }

    nonisolated struct LabProfile: Sendable {
        let id: String
        let name: String
        let summary: String
        let base: RemoteLinkImpairment
        let phases: [Phase]
    }

    nonisolated enum Transport: String, CaseIterable, Sendable {
        case direct = "直连 UDP"
        case relay = "中继 TCP"

        var slug: String { self == .direct ? "direct" : "relay" }
    }

    nonisolated enum Workload: String, CaseIterable, Sendable {
        case typing = "typing"
        case scroll = "scroll"
        case refine = "refine"
        case blackout = "blackout"

        var name: String {
            switch self {
            case .typing: "交互打字回显"
            case .scroll: "快速滚动/拖拽"
            case .refine: "动静交替精修"
            case .blackout: "黑洞/突发丢包恢复"
            }
        }
    }

    private static func link(rttMillis: Double, jitterMillis: Double = 0, loss: Double = 0,
                             burstLength: Double = 1, mbps: Double?,
                             spikePeriod: TimeInterval = 0, spikeDuration: TimeInterval = 0,
                             spikeDelayMillis: Double = 0, retransmitMillis: Double = 200) -> RemoteLinkImpairment {
        RemoteLinkImpairment(
            delay: rttMillis / 2000.0,
            jitter: jitterMillis / 1000.0,
            lossRate: loss,
            reorderRate: 0,
            bytesPerSecond: mbps.map { Int($0 * 1_000_000 / 8) },
            retransmitPenalty: retransmitMillis / 1000.0,
            lossBurstLength: burstLength,
            spikePeriod: spikePeriod,
            spikeDuration: spikeDuration,
            spikeDelay: spikeDelayMillis / 1000.0,
            blackout: false
        )
    }

    /// 1. Wi-Fi 正常：低 RTT 10 ms（5–15 ms）、高带宽 50 Mbps、偶发微抖动、0 丢包。
    static let wifiNormal = LabProfile(
        id: "wifi_normal",
        name: "Wi-Fi 正常",
        summary: "50 Mbps · RTT 10±3 ms · 0% 丢包",
        base: link(rttMillis: 10, jitterMillis: 3, loss: 0, mbps: 50,
                   spikePeriod: 4.0, spikeDuration: 0.02, spikeDelayMillis: 8, retransmitMillis: 60),
        phases: [
            Phase(at: 4.0, link: link(rttMillis: 12, jitterMillis: 3, loss: 0, mbps: 40,
                                      spikePeriod: 4.0, spikeDuration: 0.02, spikeDelayMillis: 8, retransmitMillis: 60)),
            Phase(at: 8.0, link: link(rttMillis: 10, jitterMillis: 2, loss: 0, mbps: 65,
                                      spikePeriod: 4.0, spikeDuration: 0.02, spikeDelayMillis: 8, retransmitMillis: 60)),
        ]
    )

    /// 2. Wi-Fi 弱网/拥塞（隔墙/信道争抢）：RTT 30 ms + 周期性 120–220 ms 尖峰、2% 突发丢包、带宽 4–15 Mbps 波动。
    static let wifiWeak = LabProfile(
        id: "wifi_weak",
        name: "Wi-Fi 弱网/拥塞",
        summary: "4–15 Mbps 波动 · RTT 30 ms + 160 ms 尖峰 · 2% 突发丢包",
        base: link(rttMillis: 30, jitterMillis: 6, loss: 0.02, burstLength: 2.5, mbps: 12,
                   spikePeriod: 1.8, spikeDuration: 0.22, spikeDelayMillis: 100, retransmitMillis: 160),
        phases: [
            Phase(at: 3.0, link: link(rttMillis: 36, jitterMillis: 8, loss: 0.025, burstLength: 2.5, mbps: 5,
                                      spikePeriod: 1.8, spikeDuration: 0.24, spikeDelayMillis: 120, retransmitMillis: 180)),
            Phase(at: 6.5, link: link(rttMillis: 26, jitterMillis: 5, loss: 0.015, burstLength: 2.0, mbps: 15,
                                      spikePeriod: 2.0, spikeDuration: 0.18, spikeDelayMillis: 85, retransmitMillis: 150)),
            Phase(at: 9.5, link: link(rttMillis: 38, jitterMillis: 8, loss: 0.03, burstLength: 2.5, mbps: 4.5,
                                      spikePeriod: 1.6, spikeDuration: 0.24, spikeDelayMillis: 125, retransmitMillis: 180)),
        ]
    )

    /// 3. 蜂窝 5G/4G 正常：RTT 46 ms ± 14 ms、带宽 12–22 Mbps、0.4% 丢包。
    static let cellularNormal = LabProfile(
        id: "cell_normal",
        name: "蜂窝 5G/4G 正常",
        summary: "12–22 Mbps · RTT 46±14 ms · 0.4% 丢包",
        base: link(rttMillis: 46, jitterMillis: 14, loss: 0.004, burstLength: 1.5, mbps: 18,
                   spikePeriod: 3.0, spikeDuration: 0.05, spikeDelayMillis: 25, retransmitMillis: 150),
        phases: [
            Phase(at: 3.5, link: link(rttMillis: 54, jitterMillis: 16, loss: 0.005, burstLength: 1.5, mbps: 12,
                                      spikePeriod: 3.0, spikeDuration: 0.06, spikeDelayMillis: 30, retransmitMillis: 160)),
            Phase(at: 7.5, link: link(rttMillis: 42, jitterMillis: 12, loss: 0.003, burstLength: 1.5, mbps: 22,
                                      spikePeriod: 3.0, spikeDuration: 0.04, spikeDelayMillis: 20, retransmitMillis: 140)),
        ]
    )

    /// 4. 蜂窝 4G 弱网/移动切换（高铁/地下车库）：RTT 120 ms + 280 ms 尖峰、带宽 1.2–2.8 Mbps 骤降/回升、3% 突发丢包。
    static let cellularWeak = LabProfile(
        id: "cell_weak",
        name: "蜂窝 4G 弱网/切换",
        summary: "1.2–2.8 Mbps 波动 · RTT 120 ms + 280 ms 尖峰 · 3% 突发丢包",
        base: link(rttMillis: 115, jitterMillis: 18, loss: 0.025, burstLength: 2.5, mbps: 2.8,
                   spikePeriod: 2.4, spikeDuration: 0.30, spikeDelayMillis: 140, retransmitMillis: 240),
        phases: [
            Phase(at: 3.0, link: link(rttMillis: 145, jitterMillis: 24, loss: 0.04, burstLength: 3.0, mbps: 1.2,
                                      spikePeriod: 2.2, spikeDuration: 0.34, spikeDelayMillis: 165, retransmitMillis: 280)),
            Phase(at: 6.5, link: link(rttMillis: 105, jitterMillis: 16, loss: 0.02, burstLength: 2.0, mbps: 2.6,
                                      spikePeriod: 2.5, spikeDuration: 0.26, spikeDelayMillis: 120, retransmitMillis: 220)),
            Phase(at: 9.5, link: link(rttMillis: 135, jitterMillis: 22, loss: 0.035, burstLength: 3.0, mbps: 1.5,
                                      spikePeriod: 2.2, spikeDuration: 0.32, spikeDelayMillis: 150, retransmitMillis: 260)),
        ]
    )

    // MARK: - 环境过滤开关

    nonisolated static var rounds: Int {
        max(1, Int(ProcessInfo.processInfo.environment["UTERM_LAB_ROUNDS"] ?? "") ?? 1)
    }

    nonisolated static var transports: [Transport] {
        switch ProcessInfo.processInfo.environment["UTERM_LAB_TRANSPORT"] {
        case "direct": return [.direct]
        case "relay": return [.relay]
        default: return Transport.allCases
        }
    }

    nonisolated static var workloads: [Workload] {
        let raw = ProcessInfo.processInfo.environment["UTERM_LAB_WORKLOADS"] ?? ""
        let picked = raw.split(separator: ",").compactMap { Workload(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
        return picked.isEmpty ? Workload.allCases : picked
    }

    nonisolated static func allowsProfile(_ id: String) -> Bool {
        let raw = ProcessInfo.processInfo.environment["UTERM_LAB_PROFILES"] ?? ""
        let picked = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return picked.isEmpty || picked.contains(id)
    }

    // MARK: - 用例入口

    func test_lab_1_wifi_normal() async throws {
        guard Self.allowsProfile(Self.wifiNormal.id) else { throw XCTSkip("过滤跳过") }
        try await runProfile(Self.wifiNormal)
    }

    func test_lab_2_wifi_weak() async throws {
        guard Self.allowsProfile(Self.wifiWeak.id) else { throw XCTSkip("过滤跳过") }
        try await runProfile(Self.wifiWeak)
    }

    func test_lab_3_cellular_normal() async throws {
        guard Self.allowsProfile(Self.cellularNormal.id) else { throw XCTSkip("过滤跳过") }
        try await runProfile(Self.cellularNormal)
    }

    func test_lab_4_cellular_weak() async throws {
        guard Self.allowsProfile(Self.cellularWeak.id) else { throw XCTSkip("过滤跳过") }
        try await runProfile(Self.cellularWeak)
    }

    private func runProfile(_ profile: LabProfile) async throws {
        for _ in 0..<Self.rounds {
            for workload in Self.workloads {
                for transport in Self.transports {
                    switch workload {
                    case .typing:
                        let row = try await runTypingWorkload(profile, transport: transport)
                        Self.report.addTyping(row)
                        print("[网络实验台] \(row.consoleLine)")
                    case .scroll:
                        let row = try await runScrollWorkload(profile, transport: transport)
                        Self.report.addScroll(row)
                        print("[网络实验台] \(row.consoleLine)")
                    case .refine:
                        let row = try await runRefineWorkload(profile, transport: transport)
                        Self.report.addRefine(row)
                        print("[网络实验台] \(row.consoleLine)")
                    case .blackout:
                        let row = try await runBlackoutWorkload(profile, transport: transport)
                        Self.report.addBlackout(row)
                        print("[网络实验台] \(row.consoleLine)")
                    }
                }
            }
        }
    }

    // MARK: - 渲染器（交互打字 + 光标闪烁；高熵滚动/拖拽）

    /// 交互打字渲染器：深色终端区逐字追加 + 独立光标闪烁开关（变化面积 ~0.04%–0.2%，贴近真实终端）。
    private final class TypingRenderer: @unchecked Sendable {
        let width: Int
        let height: Int
        private let base: CVPixelBuffer
        private let cellWidth: Int
        private let cellHeight: Int
        private let columns = 60
        private let lines = 10
        private let origin: (x: Int, y: Int)

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            cellWidth = max(4, width / 160) / 2 * 2
            cellHeight = cellWidth * 2
            origin = (width / 10 / 2 * 2, height / 5 / 2 * 2)
            base = RemoteDesktopFixture.makeFrame(width: width, height: height, seed: 2026, detail: true)
            CVPixelBufferLockBaseAddress(base, [])
            defer { CVPixelBufferUnlockBaseAddress(base, []) }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(base, 0)
            let luma = CVPixelBufferGetBaseAddressOfPlane(base, 0)!.assumingMemoryBound(to: UInt8.self)
            let x0 = max(0, origin.x - cellWidth)
            let y0 = max(0, origin.y - cellHeight / 2)
            let x1 = min(width, x0 + (columns + 2) * cellWidth)
            let y1 = min(height, y0 + lines * cellHeight * 3 / 2 + cellHeight)
            for row in y0..<y1 {
                (luma + row * stride + x0).update(repeating: 24, count: x1 - x0)
            }
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(base, 1)
            let chroma = CVPixelBufferGetBaseAddressOfPlane(base, 1)!.assumingMemoryBound(to: UInt8.self)
            for row in (y0 / 2)..<(y1 / 2) {
                (chroma + row * cStride + (x0 / 2) * 2).update(repeating: 128, count: ((x1 - x0) / 2) * 2)
            }
        }

        func frame(typedCount: Int, cursorOn: Bool) -> CVPixelBuffer {
            let image = copy(base)
            CVPixelBufferLockBaseAddress(image, [])
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
            let count = typedCount % (columns * lines)
            for i in 0..<count {
                drawGlyph(i, luma: luma, stride: stride)
            }
            if cursorOn {
                let (cx, cy) = cellOrigin(count)
                for y in cy..<min(height, cy + cellHeight) {
                    for x in cx..<min(width, cx + cellWidth) {
                        luma[y * stride + x] = 195
                    }
                }
            }
            return image
        }

        private func cellOrigin(_ i: Int) -> (Int, Int) {
            let idx = i % (columns * lines)
            return (origin.x + (idx % columns) * cellWidth, origin.y + (idx / columns) * cellHeight * 3 / 2)
        }

        private func drawGlyph(_ i: Int, luma: UnsafeMutablePointer<UInt8>, stride: Int) {
            let hash = (UInt64(i) &+ 1) &* 0x9E37_79B9_7F4A_7C15
            if hash >> 59 % 7 == 0 { return }
            let bits = Int(truncatingIfNeeded: hash >> 20) & 0x7FFF | 0x2
            let (ox, oy) = cellOrigin(i)
            for gy in 1..<(cellHeight - 1) {
                for gx in 1..<(cellWidth - 1) where bits >> ((gy * 5 / cellHeight) * 3 + gx * 3 / cellWidth) & 1 == 1 {
                    luma[(oy + gy) * stride + ox + gx] = 220
                }
            }
        }

        private func copy(_ source: CVPixelBuffer) -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                             attrs as CFDictionary, &buffer)
            precondition(status == kCVReturnSuccess)
            let image = buffer!
            CVPixelBufferLockBaseAddress(source, .readOnly)
            CVPixelBufferLockBaseAddress(image, [])
            defer {
                CVPixelBufferUnlockBaseAddress(image, [])
                CVPixelBufferUnlockBaseAddress(source, .readOnly)
            }
            for plane in 0..<2 {
                let rows = CVPixelBufferGetHeightOfPlane(source, plane)
                let from = CVPixelBufferGetBaseAddressOfPlane(source, plane)!
                let to = CVPixelBufferGetBaseAddressOfPlane(image, plane)!
                let fs = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let ts = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let bytes = min(fs, ts)
                for row in 0..<rows { (to + row * ts).copyMemory(from: from + row * fs, byteCount: bytes) }
            }
            return image
        }
    }

    /// 预建一组高熵彩色窗口滚动/拖拽帧（占屏幕约 58% 面积，自由码率需求 ~10–20 Mbps，真实考验弱网码控与防 Bufferbloat）。
    private static func makeRichScrollCycle(width: Int, height: Int, count: Int = 16) -> [CVPixelBuffer] {
        let window = CGRect(x: 0.10, y: 0.08, width: 0.74, height: 0.78)
        return (0..<count).map { index in
            RemoteDesktopFixture.makeFrame(width: width, height: height, seed: 3000 + index, detail: true,
                                           window: window, background: 77)
        }
    }

    // MARK: - 帧观测器与按键回显追踪器

    nonisolated struct ObservedFrame: Sendable {
        let presentedAt: UInt64
        let captureNanos: UInt64
        let sequence: UInt32
        let isRefine: Bool
        let isSidecar: Bool
        let isKeyframe: Bool
    }

    private final class FrameObserver: @unchecked Sendable {
        private let lock = NSLock()
        private var allFrames: [ObservedFrame] = []
        private var mainFrames: [ObservedFrame] = []
        private var lastMainCapture: UInt64 = 0
        private var onPresented: (@Sendable (ObservedFrame) -> Void)?

        func setCallback(_ cb: (@Sendable (ObservedFrame) -> Void)?) {
            lock.lock(); onPresented = cb; lock.unlock()
        }

        func record(_ frame: RemoteDesktopFrame) {
            let now = DispatchTime.now().uptimeNanoseconds
            let isRefine = frame.flags.contains(.refine)
            let observed = ObservedFrame(
                presentedAt: now,
                captureNanos: frame.captureNanos,
                sequence: frame.sequence,
                isRefine: isRefine,
                isSidecar: frame.flags.contains(.sidecar),
                isKeyframe: frame.isKeyframe
            )
            lock.lock()
            allFrames.append(observed)
            if !isRefine, frame.captureNanos > lastMainCapture {
                lastMainCapture = frame.captureNanos
                mainFrames.append(observed)
            }
            let cb = onPresented
            lock.unlock()
            cb?(observed)
        }

        var all: [ObservedFrame] { lock.lock(); defer { lock.unlock() }; return allFrames }
        var main: [ObservedFrame] { lock.lock(); defer { lock.unlock() }; return mainFrames }
    }

    /// 精确追踪端到端击键回显：手机发按键 → Mac 注入并触发渲染采集 → 手机解码呈现。
    private final class KeyEchoTracker: @unchecked Sendable {
        struct PendingKey {
            let id: Int
            let sentAt: UInt64
            var capturedAt: UInt64?
            var presentedAt: UInt64?
        }

        private let lock = NSLock()
        private var keys: [PendingKey] = []
        private var nextID = 0
        private var nextUnmapped = 0

        @discardableResult
        func recordSent(at nanos: UInt64) -> Int {
            lock.lock(); defer { lock.unlock() }
            let id = nextID
            nextID += 1
            keys.append(PendingKey(id: id, sentAt: nanos, capturedAt: nil, presentedAt: nil))
            return id
        }

        /// Mac 侧收到一次键盘注入并采集出对应画面时记录其 `captureNanos`。
        func recordCaptured(captureNanos: UInt64) {
            lock.lock(); defer { lock.unlock() }
            if nextUnmapped < keys.count {
                keys[nextUnmapped].capturedAt = captureNanos
                nextUnmapped += 1
            }
        }

        /// 手机侧渲染了一帧非精修主流画面：所有已采集且 `captureNanos <= frame.captureNanos` 的按键此刻均已上屏。
        func recordFramePresented(_ frame: ObservedFrame) {
            guard !frame.isRefine else { return }
            lock.lock(); defer { lock.unlock() }
            for i in keys.indices where keys[i].presentedAt == nil {
                if let cap = keys[i].capturedAt, frame.captureNanos >= cap {
                    keys[i].presentedAt = frame.presentedAt
                }
            }
        }

        func snapshot() -> [PendingKey] {
            lock.lock(); defer { lock.unlock() }
            return keys
        }
    }

    // MARK: - 测试夹具

    private struct Rig {
        let server: RemoteHostServer
        let client: RemoteMacClient
        let mac: FakeDesktopMac
        let setLink: (RemoteLinkImpairment) -> Void
        let teardown: () -> Void
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private struct Trusted {
        let server: RemoteHostServer
        let phoneIdentity: RemoteIdentityStore
        let phoneID: UUID
    }

    private func makeServer(desktop: RemoteDesktopEnvironment) throws -> Trusted {
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let phoneID = RemoteLocalDevice.id()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "实验台 Mac", localID: UUID(), advertises: false,
                                      desktopEnvironment: desktop)
        server.internetAccessPolicy = { $0 == phoneID }
        try server.trust(RemotePeer(id: phoneID, name: "实验台 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        return Trusted(server: server, phoneIdentity: phoneIdentity, phoneID: phoneID)
    }

    private nonisolated static func handshakeKeys() -> (mac: RemoteHandshakeKeys, phone: RemoteHandshakeKeys) {
        let a = SymmetricKey(size: .bits256), b = SymmetricKey(size: .bits256)
        return (RemoteHandshakeKeys(send: b, receive: a), RemoteHandshakeKeys(send: a, receive: b))
    }

    private final class DirectPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var link: RemoteLinkImpairment
        private var current: (mac: RemoteMemoryDatagramPath, phone: RemoteMemoryDatagramPath)?
        init(link: RemoteLinkImpairment) { self.link = link }
        func make() -> (mac: RemoteMemoryDatagramPath, phone: RemoteMemoryDatagramPath) {
            lock.lock(); defer { lock.unlock() }
            let pair = RemoteMemoryDatagramPath.pair(impairment: link, seed: 73)
            current = pair
            return pair
        }
        func setLink(_ value: RemoteLinkImpairment) {
            lock.lock(); defer { lock.unlock() }
            link = value
            current?.mac.setImpairment(value)
            current?.phone.setImpairment(value)
        }
    }

    private func makeRig(link: RemoteLinkImpairment, transport: Transport) async throws -> Rig {
        let mac = FakeDesktopMac()
        mac.detail = true
        let trusted = try makeServer(desktop: mac.environment())
        if transport == .direct {
            let paths = DirectPaths(link: link)
            let server = trusted.server
            let phoneID = trusted.phoneID
            let client = RemoteMacClient(macName: "实验台 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                         identity: trusted.phoneIdentity)
            client.updateRoutes(endpoint: nil, internetDialer: { [weak server] _ in
                let (macPath, phonePath) = paths.make()
                let keys = Self.handshakeKeys()
                let dKeys = makeDatagramKeys()
                await MainActor.run {
                    server?.accept(transport: RemoteP2PTransport(path: macPath, keys: dKeys.first),
                                   origin: .internet(peerID: phoneID, keys: keys.mac, path: .direct))
                }
                return RemoteDialedPath(transport: RemoteP2PTransport(path: phonePath, keys: dKeys.second),
                                        handshakeKeys: keys.phone, path: .direct)
            })
            return Rig(server: trusted.server, client: client, mac: mac,
                       setLink: { paths.setLink($0) },
                       teardown: { client.disconnect(); trusted.server.stop() })
        } else {
            let keys = Self.handshakeKeys()
            let listener = try NWListener(using: RemoteLink.parameters(), on: .any)
            let ready = AsyncStream<UInt16>.makeStream()
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { ready.continuation.yield(port) }
            }
            let server = trusted.server
            let phoneID = trusted.phoneID
            listener.newConnectionHandler = { [weak server] connection in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        server?.accept(transport: RemoteNWTransport(connection: connection),
                                       origin: .internet(peerID: phoneID, keys: keys.mac, path: .relay))
                    }
                }
            }
            listener.start(queue: DispatchQueue(label: "test.lab.listener"))
            var ports = ready.stream.makeAsyncIterator()
            let readyPort = await ports.next()
            let port = try XCTUnwrap(readyPort)
            let proxy = try RemoteFaultProxy(targetPort: port, impairment: link, seed: 73)
            let proxyReady = await waitUntil { proxy.port != nil }
            XCTAssertTrue(proxyReady)
            let proxyPort = try XCTUnwrap(proxy.port)
            let client = RemoteMacClient(macName: "实验台 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                         identity: trusted.phoneIdentity)
            client.updateRoutes(endpoint: nil, internetDialer: { _ in
                let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort)!,
                                        using: RemoteLink.parameters())
                return RemoteDialedPath(transport: RemoteNWTransport(connection: conn), handshakeKeys: keys.phone, path: .relay)
            })
            return Rig(server: trusted.server, client: client, mac: mac,
                       setLink: { proxy.setImpairment($0) },
                       teardown: { client.disconnect(); trusted.server.stop(); proxy.stop(); listener.cancel() })
        }
    }

    private struct ActiveSession {
        let session: RemoteDesktopSession
        let observer: FrameObserver
        let source: SyntheticFrameSource
    }

    private func startSession(_ rig: Rig) async throws -> ActiveSession {
        await rig.client.connect()
        XCTAssertEqual(rig.client.state, .connected)
        let session = RemoteDesktopSession(client: rig.client, maxWidth: 1206, maxHeight: 2622, codec: .hevc)
        let observer = FrameObserver()
        session.receiver.setHandlers(onImage: { _, frame in observer.record(frame) }, onCursor: { _ in })
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let gotFirst = await waitUntil(15) { !observer.main.isEmpty }
        XCTAssertTrue(gotFirst, "开流后应该收到首帧")
        let source = try XCTUnwrap(rig.mac.latestSource)
        return ActiveSession(session: session, observer: observer, source: source)
    }

    /// 按相位表驱动网络波动（在主循环里每 50 ms 检查一次）。
    private func applyDuePhases(elapsed: TimeInterval, pending: inout [Phase], rig: Rig) {
        while let next = pending.first, elapsed >= next.at {
            rig.setLink(next.link)
            pending.removeFirst()
        }
    }

    // MARK: - 负载 1：交互打字回显

    private func runTypingWorkload(_ profile: LabProfile, transport: Transport) async throws -> TypingRow {
        let rig = try await makeRig(link: profile.base, transport: transport)
        defer { rig.teardown() }
        let active = try await startSession(rig)
        defer { active.session.stop() }

        let renderer = TypingRenderer(width: active.source.width, height: active.source.height)
        let tracker = KeyEchoTracker()
        active.observer.setCallback { tracker.recordFramePresented($0) }

        let stateQueue = DispatchQueue(label: "test.lab.typing-state")
        let typedCounter = CounterBox()
        let source = active.source

        // 发出初始终端底图，稳定 400 ms。
        source.emitFrame(renderer.frame(typedCount: 0, cursorOn: true))
        try await Task.sleep(for: .milliseconds(400))

        rig.mac.injector.onInject = { input in
            guard case .text = input else { return }
            stateQueue.asyncAfter(deadline: .now() + .milliseconds(4)) {
                let count = typedCounter.increment()
                let img = renderer.frame(typedCount: count, cursorOn: true)
                let cap = DispatchTime.now().uptimeNanoseconds
                tracker.recordCaptured(captureNanos: cap)
                source.emitFrame(img, captureNanos: cap)
            }
        }

        // 后台模拟真实终端 500 ms 光标闪烁（空闲停顿期也会出微帧）。
        let cursorOn = BoolBox(true)
        let blinkTask = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { break }
                stateQueue.async {
                    let on = cursorOn.toggle()
                    let count = typedCounter.value
                    source.emitFrame(renderer.frame(typedCount: count, cursorOn: on))
                }
            }
        }
        defer { blinkTask.cancel() }

        let statsBefore = rig.server.desktopStats?.snapshot()
        let startNanos = DispatchTime.now().uptimeNanoseconds
        var pendingPhases = profile.phases
        var inBurstWindows: [(UInt64, UInt64)] = []

        // 3 轮打字（~6.5 键/秒）+ 2 次真实停顿（1.4 s 临界停顿 + 1.8 s 触发精修后突击续打）。
        let schedule: [(burstKeys: Int, intervalMs: Int, pauseMs: Int)] = [
            (13, 150, 1400),
            (14, 140, 1800),
            (13, 150, 500),
        ]

        for stage in schedule {
            let bStart = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<stage.burstKeys {
                let now = DispatchTime.now().uptimeNanoseconds
                applyDuePhases(elapsed: Double(now - startNanos) / 1e9, pending: &pendingPhases, rig: rig)
                tracker.recordSent(at: now)
                active.session.send(.text("a"))
                try await Task.sleep(for: .milliseconds(stage.intervalMs))
            }
            let bEnd = DispatchTime.now().uptimeNanoseconds
            inBurstWindows.append((bStart, bEnd))

            let pauseEnd = Date().addingTimeInterval(Double(stage.pauseMs) / 1000.0)
            while Date() < pauseEnd {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1e9
                applyDuePhases(elapsed: elapsed, pending: &pendingPhases, rig: rig)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        // 留 400 ms 收尾等最后几键回显落盘。
        try await Task.sleep(for: .milliseconds(400))
        let endNanos = DispatchTime.now().uptimeNanoseconds
        let statsAfter = rig.server.desktopStats?.snapshot()
        XCTAssertEqual(rig.client.state, .connected, "\(profile.name)·typing·\(transport.rawValue) 应保持连接")

        let keys = tracker.snapshot()
        let echoes = keys.compactMap { k -> Double? in
            guard let presented = k.presentedAt, presented >= k.sentAt else { return nil }
            return Double(presented - k.sentAt) / 1e6
        }
        let mainWindow = active.observer.main.filter { $0.presentedAt >= startNanos && $0.presentedAt <= endNanos }
        let frameLatencies = mainWindow.map { Double($0.presentedAt &- $0.captureNanos) / 1e6 }
        let refinesWindow = active.observer.all.filter { $0.isRefine && $0.presentedAt >= startNanos && $0.presentedAt <= endNanos }
        let refinesInBurst = refinesWindow.filter { r in
            inBurstWindows.contains { r.presentedAt >= $0.0 && r.presentedAt <= $0.1 }
        }.count
        let seconds = Double(endNanos - startNanos) / 1e9
        let sentBytes = (statsAfter?.bytes ?? 0) - (statsBefore?.bytes ?? 0)

        return TypingRow(
            profile: profile,
            transport: transport,
            totalKeys: keys.count,
            deliveredKeys: echoes.count,
            keyEchoP50: pctValue(echoes, 0.50),
            keyEchoP95: pctValue(echoes, 0.95),
            keyEchoMax: echoes.max() ?? 0,
            frameLatP50: pctValue(frameLatencies, 0.50),
            frameLatP95: pctValue(frameLatencies, 0.95),
            refinesTotal: refinesWindow.count,
            refinesDuringBurst: refinesInBurst,
            congestionDrops: (statsAfter?.congestionDrops ?? 0) - (statsBefore?.congestionDrops ?? 0),
            lostFrames: (statsAfter?.lostFrames ?? 0) - (statsBefore?.lostFrames ?? 0),
            targetEndMbps: Double(statsAfter?.bitrate ?? 0) / 1e6,
            sentMbps: Double(sentBytes) * 8 / max(0.1, seconds) / 1e6
        )
    }

    // MARK: - 负载 2：快速滚动 / 窗口拖拽

    private func runScrollWorkload(_ profile: LabProfile, transport: Transport) async throws -> ScrollRow {
        let rig = try await makeRig(link: profile.base, transport: transport)
        defer { rig.teardown() }
        let active = try await startSession(rig)
        defer { active.session.stop() }

        let framesCycle = Self.makeRichScrollCycle(width: active.source.width, height: active.source.height)
        let source = active.source
        let statsBefore = rig.server.desktopStats?.snapshot()
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let duration: TimeInterval = 11.0
        var pendingPhases = profile.phases
        var produced = 0
        var bitrates: [Int] = []
        var cycleIdx = 0

        let frameIntervalNs: UInt64 = 1_000_000_000 / 30
        var nextFrameAt = startNanos
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = Double(now - startNanos) / 1e9
            if elapsed >= duration { break }
            applyDuePhases(elapsed: elapsed, pending: &pendingPhases, rig: rig)
            if now >= nextFrameAt {
                active.session.send(.scroll(dx: 0, dy: -28, phase: .changed))
                source.emitFrame(framesCycle[cycleIdx % framesCycle.count], captureNanos: now)
                cycleIdx += 1
                produced += 1
                nextFrameAt = now &+ frameIntervalNs
                if produced % 8 == 0, let b = rig.server.desktopStats?.snapshot().bitrate {
                    bitrates.append(b)
                }
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        let endNanos = DispatchTime.now().uptimeNanoseconds
        let statsAfter = rig.server.desktopStats?.snapshot()
        XCTAssertEqual(rig.client.state, .connected, "\(profile.name)·scroll·\(transport.rawValue) 应保持连接")

        let shown = active.observer.main.filter { $0.presentedAt >= startNanos && $0.presentedAt <= endNanos }
        let seconds = Double(endNanos - startNanos) / 1e9
        let latencies = shown.map { Double($0.presentedAt &- $0.captureNanos) / 1e6 }
        let points = [startNanos] + shown.map(\.presentedAt) + [endNanos]
        let gaps = zip(points.dropFirst(), points).map { Double($0.0 - $0.1) / 1e9 }
        let stallGaps = gaps.filter { $0 > 0.2 }
        let trips = (statsAfter?.roundTripNanos.suffix(120) ?? []).map { Double($0) / 1e6 }
        let sentBytes = (statsAfter?.bytes ?? 0) - (statsBefore?.bytes ?? 0)

        return ScrollRow(
            profile: profile,
            transport: transport,
            fps: Double(shown.count) / max(0.1, seconds),
            delivered: produced > 0 ? min(1, Double(shown.count) / Double(produced)) : 0,
            latP50: pctValue(latencies, 0.50),
            latP95: pctValue(latencies, 0.95),
            latMax: latencies.max() ?? 0,
            stalls: stallGaps.count,
            stallSeconds: stallGaps.reduce(0, +),
            longestGap: gaps.max() ?? 0,
            rtP50: pctValue(trips, 0.50),
            rtP95: pctValue(trips, 0.95),
            targetMinMbps: Double(bitrates.min() ?? (statsAfter?.bitrate ?? 0)) / 1e6,
            targetEndMbps: Double(statsAfter?.bitrate ?? 0) / 1e6,
            sentMbps: Double(sentBytes) * 8 / max(0.1, seconds) / 1e6,
            congestionDrops: (statsAfter?.congestionDrops ?? 0) - (statsBefore?.congestionDrops ?? 0),
            encoderDrops: (statsAfter?.encoderDrops ?? 0) - (statsBefore?.encoderDrops ?? 0),
            lostFrames: (statsAfter?.lostFrames ?? 0) - (statsBefore?.lostFrames ?? 0)
        )
    }

    // MARK: - 负载 3：动静交替精修与突发打字打断

    private func runRefineWorkload(_ profile: LabProfile, transport: Transport) async throws -> RefineRow {
        let rig = try await makeRig(link: profile.base, transport: transport)
        defer { rig.teardown() }
        let active = try await startSession(rig)
        defer { active.session.stop() }

        let scrollCycle = Self.makeRichScrollCycle(width: active.source.width, height: active.source.height, count: 12)
        let typingRenderer = TypingRenderer(width: active.source.width, height: active.source.height)
        let tracker = KeyEchoTracker()
        active.observer.setCallback { tracker.recordFramePresented($0) }

        let stateQueue = DispatchQueue(label: "test.lab.refine-state")
        let typedCounter = CounterBox()
        let source = active.source

        rig.mac.injector.onInject = { input in
            guard case .text = input else { return }
            stateQueue.asyncAfter(deadline: .now() + .milliseconds(4)) {
                let count = typedCounter.increment()
                let img = typingRenderer.frame(typedCount: count, cursorOn: true)
                let cap = DispatchTime.now().uptimeNanoseconds
                tracker.recordCaptured(captureNanos: cap)
                source.emitFrame(img, captureNanos: cap)
            }
        }

        let startNanos = DispatchTime.now().uptimeNanoseconds
        var pendingPhases = profile.phases
        var refineConvergeSamples: [Double] = []
        var firstKeySamples: [Double] = []
        var motionShown = 0
        var motionSeconds = 0.0
        var motionLatencies: [Double] = []
        var cycleIdx = 0

        // 两轮动静交替：第 1 轮静止 2.5 s（测清晰度收敛耗时），第 2 轮静止 1.35 s（在公网精修 1.2 s 触发边缘突击打字，测打断成本）。
        let stillDurationsMs = [2500, 1350]

        for stillMs in stillDurationsMs {
            // 阶段 A：快速滚动 1.8 s
            let mStart = DispatchTime.now().uptimeNanoseconds
            let mEndTarget = mStart &+ 1_800_000_000
            var nextFrame = mStart
            while DispatchTime.now().uptimeNanoseconds < mEndTarget {
                let now = DispatchTime.now().uptimeNanoseconds
                applyDuePhases(elapsed: Double(now - startNanos) / 1e9, pending: &pendingPhases, rig: rig)
                if now >= nextFrame {
                    active.session.send(.scroll(dx: 0, dy: -24, phase: .changed))
                    source.emitFrame(scrollCycle[cycleIdx % scrollCycle.count], captureNanos: now)
                    cycleIdx += 1
                    nextFrame = now &+ 33_333_333
                }
                try await Task.sleep(for: .milliseconds(8))
            }
            let mEnd = DispatchTime.now().uptimeNanoseconds
            let mFrames = active.observer.main.filter { $0.presentedAt >= mStart && $0.presentedAt <= mEnd }
            motionShown += mFrames.count
            motionSeconds += Double(mEnd - mStart) / 1e9
            motionLatencies.append(contentsOf: mFrames.map { Double($0.presentedAt &- $0.captureNanos) / 1e6 })

            // 阶段 B：停手静止（伴随 500 ms 终端光标微闪）
            let stillStart = DispatchTime.now().uptimeNanoseconds
            var cursorVisible = true
            source.emitFrame(typingRenderer.frame(typedCount: typedCounter.value, cursorOn: cursorVisible), captureNanos: stillStart)
            let stillEndTarget = stillStart &+ UInt64(stillMs) * 1_000_000
            var nextBlink = stillStart &+ 500_000_000
            while DispatchTime.now().uptimeNanoseconds < stillEndTarget {
                let now = DispatchTime.now().uptimeNanoseconds
                applyDuePhases(elapsed: Double(now - startNanos) / 1e9, pending: &pendingPhases, rig: rig)
                if now >= nextBlink {
                    cursorVisible.toggle()
                    source.emitFrame(typingRenderer.frame(typedCount: typedCounter.value, cursorOn: cursorVisible), captureNanos: now)
                    nextBlink = now &+ 500_000_000
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let stillEnd = DispatchTime.now().uptimeNanoseconds
            if let firstRefine = active.observer.all.first(where: { $0.isRefine && $0.presentedAt > stillStart && $0.presentedAt <= stillEnd }) {
                refineConvergeSamples.append(Double(firstRefine.presentedAt - stillStart) / 1e6)
            }

            // 阶段 C：突然开始打字（9 键 × 150 ms）
            var firstKeyID: Int?
            for k in 0..<9 {
                let now = DispatchTime.now().uptimeNanoseconds
                applyDuePhases(elapsed: Double(now - startNanos) / 1e9, pending: &pendingPhases, rig: rig)
                let id = tracker.recordSent(at: now)
                if k == 0 { firstKeyID = id }
                active.session.send(.text("x"))
                try await Task.sleep(for: .milliseconds(150))
            }
            try await Task.sleep(for: .milliseconds(350))
            if let fk = firstKeyID,
               let rec = tracker.snapshot().first(where: { $0.id == fk }),
               let pres = rec.presentedAt, pres >= rec.sentAt {
                firstKeySamples.append(Double(pres - rec.sentAt) / 1e6)
            }
        }

        let endNanos = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(rig.client.state, .connected, "\(profile.name)·refine·\(transport.rawValue) 应保持连接")

        let allEchoes = tracker.snapshot().compactMap { k -> Double? in
            guard let pres = k.presentedAt, pres >= k.sentAt else { return nil }
            return Double(pres - k.sentAt) / 1e6
        }
        let refinesCount = active.observer.all.filter { $0.isRefine && $0.presentedAt >= startNanos && $0.presentedAt <= endNanos }.count

        return RefineRow(
            profile: profile,
            transport: transport,
            refineCount: refinesCount,
            refineConvergeMillis: refineConvergeSamples.first,
            interruptFirstKeyMillis: firstKeySamples.max(),
            interruptKeyP50: pctValue(allEchoes, 0.50),
            interruptKeyP95: pctValue(allEchoes, 0.95),
            interruptKeyMax: allEchoes.max() ?? 0,
            motionFps: Double(motionShown) / max(0.1, motionSeconds),
            motionLatP95: pctValue(motionLatencies, 0.95)
        )
    }

    // MARK: - 负载 4：突发丢包 / 450 ms 黑洞恢复

    private func runBlackoutWorkload(_ profile: LabProfile, transport: Transport) async throws -> BlackoutRow {
        let rig = try await makeRig(link: profile.base, transport: transport)
        defer { rig.teardown() }
        let active = try await startSession(rig)
        defer { active.session.stop() }

        let cycle = Self.makeRichScrollCycle(width: active.source.width, height: active.source.height, count: 16)
        let source = active.source
        let statsBefore = rig.server.desktopStats?.snapshot()
        let startNanos = DispatchTime.now().uptimeNanoseconds

        var blackoutLink = profile.base
        blackoutLink.blackout = true

        var stormLink = profile.base
        stormLink.lossRate = 0.25
        stormLink.lossBurstLength = 4.0

        let blackoutAt: TimeInterval = 3.2
        let blackoutLiftAt: TimeInterval = 3.65   // 450 ms 完全黑洞
        let stormAt: TimeInterval = 7.2
        let stormLiftAt: TimeInterval = 7.65      // 450 ms 25% 突发丢包风暴
        let duration: TimeInterval = 10.8

        var stage = 0
        var blackoutStartNanos: UInt64 = 0
        var blackoutLiftNanos: UInt64 = 0
        var stormLiftNanos: UInt64 = 0
        var cycleIdx = 0
        var nextFrame = startNanos
        let frameIntervalNs: UInt64 = 1_000_000_000 / 20

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = Double(now - startNanos) / 1e9
            if elapsed >= duration { break }
            if stage == 0, elapsed >= blackoutAt {
                stage = 1
                blackoutStartNanos = now
                rig.setLink(blackoutLink)
            } else if stage == 1, elapsed >= blackoutLiftAt {
                stage = 2
                blackoutLiftNanos = now
                rig.setLink(profile.base)
            } else if stage == 2, elapsed >= stormAt {
                stage = 3
                rig.setLink(stormLink)
            } else if stage == 3, elapsed >= stormLiftAt {
                stage = 4
                stormLiftNanos = now
                rig.setLink(profile.base)
            }
            if now >= nextFrame {
                source.emitFrame(cycle[cycleIdx % cycle.count], captureNanos: now)
                cycleIdx += 1
                nextFrame = now &+ frameIntervalNs
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let endNanos = DispatchTime.now().uptimeNanoseconds
        let statsAfter = rig.server.desktopStats?.snapshot()
        let alive = rig.client.state == .connected

        let mainFrames = active.observer.main.filter { $0.presentedAt >= startNanos && $0.presentedAt <= endNanos }
        // 黑洞解除后：第一帧「采集于黑洞解除之后」的新画面上屏耗时。
        let blackoutRecoveredFrame = mainFrames.first { $0.captureNanos >= blackoutLiftNanos && $0.presentedAt >= blackoutLiftNanos }
        let blackoutRecoverMillis = blackoutRecoveredFrame.map { Double($0.presentedAt - blackoutLiftNanos) / 1e6 }

        // 横跨黑洞窗口的最大呈现空白间隔。
        let nearBlackout = mainFrames.filter { $0.presentedAt >= blackoutStartNanos &- 500_000_000 && $0.presentedAt <= blackoutLiftNanos &+ 3_000_000_000 }.map(\.presentedAt)
        let blackoutFreezeGap = zip(nearBlackout.dropFirst(), nearBlackout).map { Double($0.0 - $0.1) / 1e6 }.max()

        // 突发丢包风暴解除后首帧新画面恢复耗时。
        let stormRecoveredFrame = mainFrames.first { $0.captureNanos >= stormLiftNanos && $0.presentedAt >= stormLiftNanos }
        let stormRecoverMillis = stormRecoveredFrame.map { Double($0.presentedAt - stormLiftNanos) / 1e6 }

        // 恢复后 2 秒内画面延迟 p95（检查队头积压/重传队列是否迅速排空）。
        let postFrames = mainFrames.filter {
            ($0.presentedAt >= blackoutLiftNanos &+ 200_000_000 && $0.presentedAt <= blackoutLiftNanos &+ 2_200_000_000)
            || ($0.presentedAt >= stormLiftNanos &+ 200_000_000 && $0.presentedAt <= stormLiftNanos &+ 2_200_000_000)
        }
        let postLatencies = postFrames.map { Double($0.presentedAt &- $0.captureNanos) / 1e6 }

        return BlackoutRow(
            profile: profile,
            transport: transport,
            blackoutRecoverMillis: blackoutRecoverMillis,
            blackoutFreezeMillis: blackoutFreezeGap,
            stormRecoverMillis: stormRecoverMillis,
            postRecoveryP95: pctValue(postLatencies, 0.95),
            keyframes: (statsAfter?.keyframes ?? 0) - (statsBefore?.keyframes ?? 0),
            lostFrames: (statsAfter?.lostFrames ?? 0) - (statsBefore?.lostFrames ?? 0),
            alive: alive
        )
    }

    // MARK: - 指标行结构与报告生成

    nonisolated struct TypingRow: Sendable {
        let profile: LabProfile
        let transport: Transport
        let totalKeys: Int
        let deliveredKeys: Int
        let keyEchoP50: Double
        let keyEchoP95: Double
        let keyEchoMax: Double
        let frameLatP50: Double
        let frameLatP95: Double
        let refinesTotal: Int
        let refinesDuringBurst: Int
        let congestionDrops: Int
        let lostFrames: Int
        let targetEndMbps: Double
        let sentMbps: Double

        var deliveryRatio: Double { totalKeys > 0 ? Double(deliveredKeys) / Double(totalKeys) : 0 }
        var consoleLine: String {
            "[打字回显] \(profile.name) · \(transport.rawValue)：按键 p50 \(fmtMs(keyEchoP50)) / p95 \(fmtMs(keyEchoP95)) / max \(fmtMs(keyEchoMax))"
            + "，帧延迟 \(fmtMs(frameLatP50))/\(fmtMs(frameLatP95))，达标 \(deliveredKeys)/\(totalKeys)，精修 \(refinesTotal)(打字期 \(refinesDuringBurst))，"
            + "目标 \(fmt1(targetEndMbps)) / 实发 \(fmt1(sentMbps)) Mbps"
        }
    }

    nonisolated struct ScrollRow: Sendable {
        let profile: LabProfile
        let transport: Transport
        let fps: Double
        let delivered: Double
        let latP50: Double
        let latP95: Double
        let latMax: Double
        let stalls: Int
        let stallSeconds: Double
        let longestGap: Double
        let rtP50: Double
        let rtP95: Double
        let targetMinMbps: Double
        let targetEndMbps: Double
        let sentMbps: Double
        let congestionDrops: Int
        let encoderDrops: Int
        let lostFrames: Int

        var consoleLine: String {
            "[滚动拖拽] \(profile.name) · \(transport.rawValue)：\(fmt1(fps)) fps（交付 \(fmtPct(delivered))），"
            + "延迟 p50 \(fmtMs(latP50)) / p95 \(fmtMs(latP95)) / max \(fmtMs(latMax))，"
            + "卡顿 \(stalls) 次 \(fmt1(stallSeconds)) s（最长 \(fmt2(longestGap)) s），"
            + "目标 \(fmt1(targetMinMbps))/\(fmt1(targetEndMbps)) / 实发 \(fmt1(sentMbps)) Mbps，"
            + "丢帧(在途/码控/网丢) \(congestionDrops)/\(encoderDrops)/\(lostFrames)"
        }
    }

    nonisolated struct RefineRow: Sendable {
        let profile: LabProfile
        let transport: Transport
        let refineCount: Int
        let refineConvergeMillis: Double?
        let interruptFirstKeyMillis: Double?
        let interruptKeyP50: Double
        let interruptKeyP95: Double
        let interruptKeyMax: Double
        let motionFps: Double
        let motionLatP95: Double

        var consoleLine: String {
            "[动静精修] \(profile.name) · \(transport.rawValue)：精修 \(refineCount) 帧，收敛 \(fmtMsOpt(refineConvergeMillis))，"
            + "突击首键 \(fmtMsOpt(interruptFirstKeyMillis))，打断打字 p50 \(fmtMs(interruptKeyP50)) / p95 \(fmtMs(interruptKeyP95)) / max \(fmtMs(interruptKeyMax))，"
            + "运动 \(fmt1(motionFps)) fps（p95 \(fmtMs(motionLatP95))）"
        }
    }

    nonisolated struct BlackoutRow: Sendable {
        let profile: LabProfile
        let transport: Transport
        let blackoutRecoverMillis: Double?
        let blackoutFreezeMillis: Double?
        let stormRecoverMillis: Double?
        let postRecoveryP95: Double
        let keyframes: Int
        let lostFrames: Int
        let alive: Bool

        var consoleLine: String {
            "[黑洞恢复] \(profile.name) · \(transport.rawValue)：黑洞恢复 \(fmtMsOpt(blackoutRecoverMillis))（冻结 \(fmtMsOpt(blackoutFreezeMillis))），"
            + "丢包风暴恢复 \(fmtMsOpt(stormRecoverMillis))，恢复后2s p95 \(fmtMs(postRecoveryP95))，"
            + "关键帧 \(keyframes) / 丢帧 \(lostFrames)，存活 \(alive ? "是" : "否")"
        }
    }

    nonisolated final class LabReport: @unchecked Sendable {
        private let lock = NSLock()
        private var typing: [TypingRow] = []
        private var scroll: [ScrollRow] = []
        private var refine: [RefineRow] = []
        private var blackout: [BlackoutRow] = []

        func addTyping(_ r: TypingRow) { lock.lock(); typing.append(r); lock.unlock() }
        func addScroll(_ r: ScrollRow) { lock.lock(); scroll.append(r); lock.unlock() }
        func addRefine(_ r: RefineRow) { lock.lock(); refine.append(r); lock.unlock() }
        func addBlackout(_ r: BlackoutRow) { lock.lock(); blackout.append(r); lock.unlock() }
        var isEmpty: Bool {
            lock.lock(); defer { lock.unlock() }
            return typing.isEmpty && scroll.isEmpty && refine.isEmpty && blackout.isEmpty
        }

        func markdown() -> String {
            lock.lock(); defer { lock.unlock() }
            var out: [String] = []

            if !typing.isEmpty {
                out.append("### 1. 交互打字回显（6–7 键/秒 + 1.4s / 1.8s 停顿 + 光标闪烁）")
                out.append("")
                out.append("按键回显 = 手机发出 `.text` 到对应新画面上屏的真实端到端耗时（含上行、注入渲染、硬编、下行、硬解）。")
                out.append("")
                out.append("| 网络画像 | 路径 | 按键回显 p50 | 按键回显 p95 | 按键回显 Max | 帧延迟 p50 / p95 | 回显达标 | 精修帧(总/打字期) | 在途丢 / 网丢 | 末目标 / 实发 |")
                out.append("|---|---|---|---|---|---|---|---|---|---|")
                for group in grouped(typing, by: { "\($0.profile.id)|\($0.transport.rawValue)" }) {
                    let r = group[0]
                    out.append("| \(r.profile.name)<br><sub>\(r.profile.summary)</sub> | \(r.transport.rawValue) | "
                               + "\(fmtMs(med(group.map(\.keyEchoP50)))) | \(fmtMs(med(group.map(\.keyEchoP95)))) | "
                               + "\(fmtMs(med(group.map(\.keyEchoMax)))) | "
                               + "\(fmtMs(med(group.map(\.frameLatP50)))) / \(fmtMs(med(group.map(\.frameLatP95)))) | "
                               + "\(fmtPct(med(group.map(\.deliveryRatio)))) | "
                               + "\(Int(med(group.map { Double($0.refinesTotal) }))) / \(Int(med(group.map { Double($0.refinesDuringBurst) }))) | "
                               + "\(Int(med(group.map { Double($0.congestionDrops) }))) / \(Int(med(group.map { Double($0.lostFrames) }))) | "
                               + "\(fmt1(med(group.map(\.targetEndMbps)))) / \(fmt1(med(group.map(\.sentMbps)))) Mbps |")
                }
                out.append("")
            }

            if !scroll.isEmpty {
                out.append("### 2. 快速滚动 / 窗口拖拽（高熵 58% 面积窗口，30 fps，11 s 动态波动）")
                out.append("")
                out.append("| 网络画像 | 路径 | 有效帧率 | 交付 | 延迟 p50 / p95 / Max | 卡顿次数 / 总时长 / 最长 | 帧往返 p50 / p95 | 目标(最低/末) / 实发 | 在途丢 / 码控丢 / 网丢 |")
                out.append("|---|---|---|---|---|---|---|---|---|")
                for group in grouped(scroll, by: { "\($0.profile.id)|\($0.transport.rawValue)" }) {
                    let r = group[0]
                    out.append("| \(r.profile.name)<br><sub>\(r.profile.summary)</sub> | \(r.transport.rawValue) | "
                               + "\(fmt1(med(group.map(\.fps)))) fps | \(fmtPct(med(group.map(\.delivered)))) | "
                               + "\(fmtMs(med(group.map(\.latP50)))) / \(fmtMs(med(group.map(\.latP95)))) / \(fmtMs(med(group.map(\.latMax)))) | "
                               + "\(Int(med(group.map { Double($0.stalls) }))) / \(fmt1(med(group.map(\.stallSeconds)))) s / \(fmt2(med(group.map(\.longestGap)))) s | "
                               + "\(fmtMs(med(group.map(\.rtP50)))) / \(fmtMs(med(group.map(\.rtP95)))) | "
                               + "\(fmt1(med(group.map(\.targetMinMbps))))/\(fmt1(med(group.map(\.targetEndMbps)))) / \(fmt1(med(group.map(\.sentMbps)))) Mbps | "
                               + "\(Int(med(group.map { Double($0.congestionDrops) }))) / \(Int(med(group.map { Double($0.encoderDrops) }))) / \(Int(med(group.map { Double($0.lostFrames) }))) |")
                }
                out.append("")
            }

            if !refine.isEmpty {
                out.append("### 3. 动静交替精修与突发打字打断（滚动 1.8 s → 静止 2.5 s / 1.35 s → 突击打字）")
                out.append("")
                out.append("| 网络画像 | 路径 | 精修帧数 | 停手→精修收敛 | 突击首键回显 | 打断打字 p50 / p95 / Max | 运动帧率 | 运动 p95 延迟 |")
                out.append("|---|---|---|---|---|---|---|---|")
                for group in grouped(refine, by: { "\($0.profile.id)|\($0.transport.rawValue)" }) {
                    let r = group[0]
                    let converges = group.compactMap(\.refineConvergeMillis)
                    let firstKeys = group.compactMap(\.interruptFirstKeyMillis)
                    out.append("| \(r.profile.name)<br><sub>\(r.profile.summary)</sub> | \(r.transport.rawValue) | "
                               + "\(Int(med(group.map { Double($0.refineCount) }))) | "
                               + "\(converges.isEmpty ? "未触发" : fmtMs(med(converges))) | "
                               + "\(firstKeys.isEmpty ? "—" : fmtMs(med(firstKeys))) | "
                               + "\(fmtMs(med(group.map(\.interruptKeyP50)))) / \(fmtMs(med(group.map(\.interruptKeyP95)))) / \(fmtMs(med(group.map(\.interruptKeyMax)))) | "
                               + "\(fmt1(med(group.map(\.motionFps)))) fps | \(fmtMs(med(group.map(\.motionLatP95)))) |")
                }
                out.append("")
            }

            if !blackout.isEmpty {
                out.append("### 4. 突发丢包 / 450 ms 短暂黑洞恢复")
                out.append("")
                out.append("| 网络画像 | 路径 | 黑洞解除→新帧恢复 | 黑洞冻结总间隔 | 25%丢包风暴→恢复 | 恢复后 2 s 延迟 p95 | 关键帧 / 网丢帧 | 链路存活 |")
                out.append("|---|---|---|---|---|---|---|---|")
                for group in grouped(blackout, by: { "\($0.profile.id)|\($0.transport.rawValue)" }) {
                    let r = group[0]
                    let br = group.compactMap(\.blackoutRecoverMillis)
                    let bf = group.compactMap(\.blackoutFreezeMillis)
                    let sr = group.compactMap(\.stormRecoverMillis)
                    let aliveCount = group.filter(\.alive).count
                    out.append("| \(r.profile.name)<br><sub>\(r.profile.summary)</sub> | \(r.transport.rawValue) | "
                               + "\(br.isEmpty ? "未恢复" : fmtMs(med(br))) | "
                               + "\(bf.isEmpty ? "—" : fmtMs(med(bf))) | "
                               + "\(sr.isEmpty ? "未恢复" : fmtMs(med(sr))) | "
                               + "\(fmtMs(med(group.map(\.postRecoveryP95)))) | "
                               + "\(Int(med(group.map { Double($0.keyframes) }))) / \(Int(med(group.map { Double($0.lostFrames) }))) | "
                               + "\(aliveCount)/\(group.count) |")
                }
                out.append("")
            }

            return out.joined(separator: "\n")
        }

        private func grouped<T>(_ items: [T], by key: (T) -> String) -> [[T]] {
            var order: [String] = []
            var map: [String: [T]] = [:]
            for item in items {
                let k = key(item)
                if map[k] == nil { order.append(k) }
                map[k, default: []].append(item)
            }
            return order.compactMap { map[$0] }
        }

        private func med(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            let s = values.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
    }

    nonisolated(unsafe) static let report = LabReport()

    nonisolated override class func tearDown() {
        guard !report.isEmpty else { return }
        let md = report.markdown()
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("network-lab-report.md")
        try? md.write(to: url, atomically: true, encoding: .utf8)
        print("<!-- network-lab:begin -->\n\(md)\n<!-- network-lab:end -->")
        print("[网络实验台] 报告：\(url.path)")
    }
}

// MARK: - 轻量辅助

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; _value += 1; return _value }
}

private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    func toggle() -> Bool { lock.lock(); defer { lock.unlock() }; _value.toggle(); return _value }
}

private nonisolated func pctValue(_ values: [Double], _ q: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
}

private nonisolated func fmtMs(_ v: Double) -> String {
    v >= 10_000 ? String(format: "%.1f s", v / 1000) : String(format: "%.0f ms", v)
}

private nonisolated func fmtMsOpt(_ v: Double?) -> String {
    v.map(fmtMs) ?? "—"
}

private nonisolated func fmt1(_ v: Double) -> String { String(format: "%.1f", v) }
private nonisolated func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
private nonisolated func fmtPct(_ v: Double) -> String { String(format: "%.0f%%", v * 100) }
