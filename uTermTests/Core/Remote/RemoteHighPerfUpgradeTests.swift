import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import VideoToolbox
import XCTest
@preconcurrency import Network
@testable import uTerm

/// 对标 Apple 高性能远程桌面升级项的专项测试：
/// 1. 低延迟 HEVC 4:4:4（10-bit `xf44`）1px 彩条保真与 `EncodedFrameAvgQP` 真实 QP 反馈；
/// 2. 局域网 TCP 伴生 UDP 媒体通道自动升级与 ECN-CE 比例退避；
/// 3. 硬件编码器像素率预算探测与 120Hz ProMotion 帧率协商；
/// 4. 远程窗口子菜单左/上越界并集原点修正与缩放裁剪；
/// 5. 光标种子 `CGSCurrentCursorSeed` 缓存短路；
/// 6. 硬件低延迟超分（`VTLowLatencySuperResolutionScaler`）与 `xf44` 双三次放大。
final class RemoteHighPerfUpgradeTests: XCTestCase {

    private final class EncodedBox: @unchecked Sendable {
        let lock = NSLock()
        var frame: RemoteEncodedFrame?
        func set(_ f: RemoteEncodedFrame) { lock.withLock { frame = f } }
        func get() -> RemoteEncodedFrame? { lock.withLock { frame } }
    }

    private final class CounterBox: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        func increment() { lock.withLock { count += 1 } }
        func get() -> Int { lock.withLock { count } }
    }

    // MARK: - 1. HEVC 4:4:4 与 EncodedFrameAvgQP

    func test_hevc_444_ten_bit_preserves_single_pixel_red_cyan_stripes_and_reports_avg_qp() throws {
        guard RemoteVideoEncoder.supportsHEVC444HardwareEncode(tenBit: true),
              RemoteVideoDecoder.supportsHEVC444TenBitHardwareDecode else {
            throw XCTSkip("当前机器不支持 HEVC Main44410 硬编硬解")
        }
        let width = 256, height = 256
        var bgraOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &bgraOpt)
        let bgra = try XCTUnwrap(bgraOpt)
        CVPixelBufferLockBaseAddress(bgra, [])
        let base = CVPixelBufferGetBaseAddress(bgra)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(bgra)
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * stride + x * 4
                if x % 2 == 0 {
                    // 红条 (B=20, G=30, R=230)
                    p[0] = 20; p[1] = 30; p[2] = 230; p[3] = 255
                } else {
                    // 青条 (B=220, G=210, R=25)
                    p[0] = 220; p[1] = 210; p[2] = 25; p[3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        let converter = try XCTUnwrap(RemoteFastFrameScaler(
            width: width, height: height, outputFormat: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange))
        let xf44 = try XCTUnwrap(converter.scale(bgra))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(xf44), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)

        let encoder = try RemoteVideoEncoder(codec: .hevc, width: width, height: height,
                                             bitrate: 25_000_000, frameRate: 60,
                                             tenBit: true, chroma444: true)
        XCTAssertTrue(encoder.chroma444)

        let encodedDone = expectation(description: "4:4:4 编码完成")
        let box = EncodedBox()
        encoder.encode(xf44, presentationNanos: 1_000_000, forceKeyframe: true, refine: false) { result in
            if case .success(let frame) = result { box.set(frame) }
            encodedDone.fulfill()
        }
        wait(for: [encodedDone], timeout: 3)

        let encoded = try XCTUnwrap(box.get())
        XCTAssertTrue(encoded.isKeyframe)
        XCTAssertNotNil(encoded.averageQP, "应从 EncodedFrameAvgQP 读出本帧真实平均 QP")
        let formatDesc = try RemoteVideoDecoder.formatDescription(codec: .hevc, parameterSets: encoded.parameterSets)
        XCTAssertEqual(RemoteVideoDecoder.chromaFormat(of: formatDesc), 3, "hvcC chroma_format_idc 应为 3 (4:4:4)")

        let decoder = RemoteVideoDecoder(outputPixelFormat: nil)
        let desktopFrame = RemoteDesktopFrame(
            flags: [.keyframe], codec: .hevc, sequence: 1, captureNanos: 1_000_000,
            width: UInt16(width), height: UInt16(height),
            parameterSets: encoded.parameterSets, data: encoded.data)
        let outImage = try decoder.decode(desktopFrame)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(outImage), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
                       "解码器对 4:4:4 码流应直接输出全色度 xf44 表面，不降回 4:2:0")

        var transferOpt: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOpt)
        let transfer = try XCTUnwrap(transferOpt)
        var restoredOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &restoredOpt)
        let restored = try XCTUnwrap(restoredOpt)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: outImage, to: restored), noErr)

        CVPixelBufferLockBaseAddress(restored, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(restored, .readOnly) }
        let outBase = CVPixelBufferGetBaseAddress(restored)!.assumingMemoryBound(to: UInt8.self)
        let outStride = CVPixelBufferGetBytesPerRow(restored)
        let row = outBase + (height / 2) * outStride
        let evenRed = Int(row[100 * 4 + 2]), evenBlue = Int(row[100 * 4 + 0])
        let oddRed = Int(row[101 * 4 + 2]), oddBlue = Int(row[101 * 4 + 0])
        XCTAssertGreaterThan(evenRed - oddRed, 160, "相邻 1px 红/青竖条的红色分量必须泾渭分明：偶列 \(evenRed)，奇列 \(oddRed)")
        XCTAssertGreaterThan(oddBlue - evenBlue, 160, "相邻 1px 红/青竖条的蓝色分量必须泾渭分明：奇列 \(oddBlue)，偶列 \(evenBlue)")
    }

    func test_quality_cap_jumps_directly_to_observed_average_qp_when_tightening() {
        var cap = RemoteQualityCap(now: 0)
        // 画面持续编在 QP 28（低于 relaxed 40）且带宽宽裕：
        // 首步从 51 贴到 39（保留单次 raise(+3) 立刻退回 51 的安全余量），随后每窗按 2 档加速贴近真实 QP。
        let first = cap.record(encodedBytes: 5_000, keyframe: false, averageQP: 28,
                               targetBitrate: 50_000_000, frameRate: 60, now: RemoteQualityCap.window)
        XCTAssertTrue(first)
        XCTAssertEqual(cap.maxQP, 39)
        let second = cap.record(encodedBytes: 5_000, keyframe: false, averageQP: 28,
                                targetBitrate: 50_000_000, frameRate: 60, now: RemoteQualityCap.window * 2)
        XCTAssertTrue(second)
        XCTAssertEqual(cap.maxQP, 37, "受控区内真实 QP 更低时按 2 档加速收紧")

        // 一旦下一帧满屏剧烈变化超预算，首步收紧后的 39 只需一帧即可退回 51 不限态，不欠码率债。
        var burstCap = RemoteQualityCap(now: 0)
        _ = burstCap.record(encodedBytes: 5_000, keyframe: false, averageQP: 28,
                            targetBitrate: 50_000_000, frameRate: 60, now: RemoteQualityCap.window)
        XCTAssertEqual(burstCap.maxQP, 39)
        _ = burstCap.record(encodedBytes: 400_000, keyframe: false, averageQP: 39,
                            targetBitrate: 50_000_000, frameRate: 60, now: RemoteQualityCap.window + 16_000_000)
        XCTAssertEqual(burstCap.maxQP, RemoteQualityCap.unrestricted)

        // 当编码器自然跑在地板 QP (<= 24) 时，不再无谓压低上限。
        var sharpCap = RemoteQualityCap(now: 0)
        let changedAtFloor = sharpCap.record(encodedBytes: 5_000, keyframe: false, averageQP: 22, change: 0.25,
                                             targetBitrate: 50_000_000, frameRate: 60, now: RemoteQualityCap.window)
        XCTAssertFalse(changedAtFloor, "实质变化帧在编码器自身已跑在 QP 22 <= floor(24) 时不用继续收紧上限")

        // 真机 0.0% 光标闪烁 / 状态栏微帧（99.9% SKIP 宏块回报 QP 16）绝不能把 maxQP 冻结在 51，
        // 4:4:4 下应一路收紧到 chroma444Floor (20)。
        var microCap = RemoteQualityCap(now: 0, floor: RemoteQualityCap.chroma444Floor)
        var now: UInt64 = 0
        for _ in 0..<25 {
            now += RemoteQualityCap.window
            _ = microCap.record(encodedBytes: 2_500, keyframe: false, averageQP: 16, change: 0.0005,
                                targetBitrate: 100_000_000, frameRate: 60, now: now)
        }
        XCTAssertEqual(microCap.maxQP, RemoteQualityCap.chroma444Floor,
                       "连续 0.0% 微帧回报的 SKIP QP 16 不应阻止上限收紧到 4:4:4 地板 QP 20")
    }

    func test_metal_lanczos_downscaler_preserves_text_edge_sharpness_over_fast_scaler() throws {
        // 复现真机 4608×2592 → 2852×1604 同比例（1.615×）非整数缩小到 10-bit 4:4:4 xf44。
        let srcW = 1616, srcH = 908
        let dstW = 1000, dstH = 562
        var rawOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, srcW, srcH, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:],
                             kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &rawOpt)
        let raw = try XCTUnwrap(rawOpt)
        CVPixelBufferLockBaseAddress(raw, [])
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(raw), width: srcW, height: srcH, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(raw),
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: srcW, height: srcH))
            // 模拟终端高对比细笔画网格与彩色语法高亮字缘
            for row in stride(from: 24, to: srcH - 24, by: 18) {
                for col in stride(from: 24, to: srcW - 24, by: 7) {
                    if (col / 7 + row / 18) % 3 != 0 {
                        if (row / 18) % 2 == 0 {
                            ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.95, blue: 0.97, alpha: 1))
                        } else {
                            ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.34, blue: 0.42, alpha: 1))
                        }
                        ctx.fill(CGRect(x: col, y: row, width: 2, height: 11))
                    }
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(raw, [])
        RemoteFrameScaler.tag(raw)

        let format = kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        let referenceScaler = try XCTUnwrap(RemoteFrameScaler(width: dstW, height: dstH, outputFormat: format))
        let metalScaler = try XCTUnwrap(RemoteMetalLanczosScaler(width: dstW, height: dstH, outputFormat: format))
        let fastScaler = try XCTUnwrap(RemoteFastFrameScaler(width: dstW, height: dstH, outputFormat: format))

        let refYUV = try XCTUnwrap(referenceScaler.scale(raw))
        let metalYUV = try XCTUnwrap(metalScaler.scale(raw))
        let fastYUV = try XCTUnwrap(fastScaler.scale(raw))

        var transferOpt: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOpt)
        let transfer = try XCTUnwrap(transferOpt)
        func toBGRA(_ yuv: CVPixelBuffer) throws -> CVPixelBuffer {
            var out: CVPixelBuffer?
            CVPixelBufferCreate(nil, dstW, dstH, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
            let buf = try XCTUnwrap(out)
            XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: yuv, to: buf), noErr)
            return buf
        }
        let refBGRA = try toBGRA(refYUV)
        let metalBGRA = try toBGRA(metalYUV)
        let fastBGRA = try toBGRA(fastYUV)

        func metrics(_ candidate: CVPixelBuffer, against ref: CVPixelBuffer) -> (psnr: Double, edgeRatio: Double) {
            CVPixelBufferLockBaseAddress(candidate, .readOnly)
            CVPixelBufferLockBaseAddress(ref, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(ref, .readOnly)
                CVPixelBufferUnlockBaseAddress(candidate, .readOnly)
            }
            let pa = CVPixelBufferGetBaseAddress(ref)!.assumingMemoryBound(to: UInt8.self)
            let pb = CVPixelBufferGetBaseAddress(candidate)!.assumingMemoryBound(to: UInt8.self)
            let sa = CVPixelBufferGetBytesPerRow(ref), sb = CVPixelBufferGetBytesPerRow(candidate)
            var sq = 0.0, edgeRef = 0.0, edgeCand = 0.0
            for y in 8..<(dstH - 8) {
                for x in 8..<(dstW - 9) {
                    for c in 0..<3 {
                        let va = Double(pa[y * sa + x * 4 + c]), vb = Double(pb[y * sb + x * 4 + c])
                        sq += (va - vb) * (va - vb)
                        let da = Double(pa[y * sa + (x + 1) * 4 + c]) - va
                        let db = Double(pb[y * sb + (x + 1) * 4 + c]) - vb
                        edgeRef += da * da
                        edgeCand += db * db
                    }
                }
            }
            let count = Double((dstW - 17) * (dstH - 16) * 3)
            let psnr = 10 * log10(255.0 * 255.0 / max(1e-9, sq / count))
            return (psnr, edgeCand / max(1e-9, edgeRef))
        }

        let metalM = metrics(metalBGRA, against: refBGRA)
        let fastM = metrics(fastBGRA, against: refBGRA)
        XCTAssertGreaterThan(metalM.psnr, 45.0, "Metal 分离式线性光 Lanczos-3 应与 Core Image 线性光 Lanczos 高度一致")
        XCTAssertGreaterThan(metalM.edgeRatio, 0.96, "Metal 线性光 Lanczos-3 应完整保留细字缘梯度锐度")
        XCTAssertGreaterThan(metalM.edgeRatio, fastM.edgeRatio + 0.15,
                             "Metal Lanczos-3 字缘锐度 (\(metalM.edgeRatio)) 应显著高于 VTPixelTransferSession 快缩 (\(fastM.edgeRatio))")
    }

    // MARK: - 2. 局域网伴生 UDP 通道与 ECN-CE 退避

    @MainActor
    func test_lan_companion_udp_upgrades_desktop_video_to_datagrams_end_to_end() async throws {
        let mac = FakeDesktopMac()
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures,
                                      desktopEnvironment: mac.environment())
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let port = try XCTUnwrap(server.port)
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                     identity: phoneIdentity)
        await client.connect()
        defer { client.disconnect() }
        XCTAssertEqual(client.state, .connected)

        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800, maxFrameRate: 120)
        defer { session.stop() }
        let received = CounterBox()
        session.receiver.setHandlers(onImage: { _, _ in
            received.increment()
        }, onCursor: { _ in })

        await session.start()
        XCTAssertEqual(session.state, .streaming)
        let info = try XCTUnwrap(session.info)
        XCTAssertEqual(info.videoDatagrams, true, "局域网 TCP 连接应在探针通过后自动升级为伴生 UDP 视频通道")
        XCTAssertEqual(info.frameRate, 120, "请求 120Hz 且像素预算充裕时应协商出 120fps")

        let source = try XCTUnwrap(mac.latestSource)
        for _ in 0..<4 { _ = source.emit() }
        let arrivedDeadline = Date().addingTimeInterval(5)
        while received.get() < 4 && Date() < arrivedDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(received.get(), 4, "UDP 媒体通道应连续送达关键帧与后续 P 帧")
    }

    func test_ecn_ce_backoff_reduces_link_pacing_proportionally() {
        var estimator = RemoteLinkEstimator(config: .lan, now: 0)
        let before = estimator.state.pacingRate
        for seq: UInt64 in 1...100 {
            estimator.recordSent(sequence: seq, now: seq * 1_000_000, bytes: 1200)
        }
        // 第一份报告建立基线，第二份报告带 20% 的 ECN-CE 标记包。
        _ = estimator.record(RemoteLinkReport(highestSequence: 50, packets: 50, bytes: 60_000,
                                              echoSequence: 50, echoHeldMicros: 0, ecnCEPackets: 0),
                             now: 52_000_000)
        _ = estimator.record(RemoteLinkReport(highestSequence: 100, packets: 100, bytes: 120_000,
                                              echoSequence: 100, echoHeldMicros: 0, ecnCEPackets: 10),
                             now: 150_000_000)
        let state = estimator.state
        XCTAssertGreaterThan(state.ecnCERate, 0.15)
        XCTAssertLessThan(state.pacingRate, before, "收到 ECN-CE 拥塞标记时不等丢包就应提前按比例下调发送速率")
        XCTAssertGreaterThan(state.pacingRate, before * 0.7, "L4S 比例退避不应像严重丢包那样剧烈斩半")

        // 真机回归：桌面静止仅有 0.4 Mbps 光标闪烁微流量时，Wi-Fi 省电引起的 20ms → 85ms 往返跳变
        // 绝不能把局域网 200 Mbps 发送节奏误判为自身排队并坍缩到 1.4 Mbps。
        var lanIdle = RemoteLinkEstimator(config: .lan, now: 0)
        var now: UInt64 = 1_000_000_000
        var seq: UInt64 = 0
        var bytes: UInt64 = 0
        for step in 0..<40 {
            let trip: UInt64 = step < 12 ? 15_000_000 : 85_000_000
            for _ in 0..<2 {
                seq += 1
                lanIdle.recordSent(sequence: seq, now: now &- trip, bytes: 1200)
                bytes += 1200
            }
            _ = lanIdle.record(RemoteLinkReport(highestSequence: seq, packets: seq, bytes: bytes,
                                                echoSequence: seq, echoHeldMicros: 0), now: now)
            now += 50_000_000
        }
        XCTAssertEqual(lanIdle.pacingRate, RemoteLinkEstimator.Config.lan.initialRate,
                       "桌面空闲微流量下的 Wi-Fi 省电延迟不应把局域网 200 Mbps 节奏误杀")
    }

    func test_ecn_ce_burst_backs_off_once_not_on_every_report() {
        // 2026-12-07 审查：`ecnCERate` 按一秒窗口算，一次短促的标记在窗口里留一整秒；局域网上每 50 ms 一份报告，
        // 以前每份都按同一批标记再收一截（0.85^17），一次标记就把节奏压到地板。只有出现新标记才再退。
        var estimator = RemoteLinkEstimator(config: .lan, now: 0)
        var now: UInt64 = 0
        var seq: UInt64 = 0
        var marked: UInt64 = 0
        var rates: [Double] = []
        for step in 0..<20 {
            for _ in 0..<500 {
                seq += 1
                estimator.recordSent(sequence: seq, now: now, bytes: 1200)
            }
            now += 50_000_000
            if step == 2 { marked += 300 }
            _ = estimator.record(RemoteLinkReport(highestSequence: seq, packets: seq, bytes: seq * 1200,
                                                  echoSequence: seq, echoHeldMicros: 0, ecnCEPackets: marked),
                                 now: now)
            rates.append(estimator.pacingRate)
        }
        XCTAssertLessThan(rates[2], rates[1], "收到 CE 标记那一份就该退一次")
        XCTAssertGreaterThan(estimator.state.ecnCERate, 0, "标记还在一秒窗口里")
        XCTAssertEqual(rates.last!, rates[2], accuracy: 1, "没有新标记就不该一份接一份地再收：\(rates)")
    }

    func test_lan_companion_silence_rule_needs_the_peer_alive_on_tcp() {
        let second: UInt64 = 1_000_000_000
        let heard: UInt64 = 100 * second
        // UDP 4 秒没声音、TCP 在那之后 3 秒还收到过东西：UDP 断了。
        XCTAssertTrue(RemoteLANCompanionProbe.wentSilent(lastHeardNanos: heard, lastArrivalNanos: heard + 3 * second,
                                                         now: heard + 5 * second))
        // 对端挂起（手机进后台）：两条一起静，交给链路原有的存活判定。
        XCTAssertFalse(RemoteLANCompanionProbe.wentSilent(lastHeardNanos: heard, lastArrivalNanos: heard + second / 2,
                                                          now: heard + 30 * second))
        // UDP 刚静下来没多久：再等等。
        XCTAssertFalse(RemoteLANCompanionProbe.wentSilent(lastHeardNanos: heard, lastArrivalNanos: heard + 3 * second,
                                                          now: heard + 3 * second))
    }

    // MARK: - 3. 编码器像素率预算与 120Hz 协商

    func test_encoder_pixel_rate_negotiates_120hz_and_clamps_under_load() {
        let limits = RemoteEncoderCapabilities.HardwareLimits(maxPixelRate: 497_664_000, cores: 1)
        XCTAssertEqual(RemoteEncoderCapabilities.negotiatedFrameRate(width: 2560, height: 1440, requestedMax: 120,
                                                                     limits: limits, activeStreams: 1), 120,
                       "2560×1440@120 在 497M px/s 预算内，应准许 120fps")
        XCTAssertEqual(RemoteEncoderCapabilities.negotiatedFrameRate(width: 2852, height: 1844, requestedMax: 120,
                                                                     limits: limits, activeStreams: 1), 120,
                       "Duo 全画布虚拟屏 2852×1844 在单核 M4（497.66M px/s）上应准许进入高刷档，不能误砍回 60fps")
        XCTAssertEqual(RemoteEncoderCapabilities.negotiatedFrameRate(width: 3840, height: 2160, requestedMax: 120,
                                                                     limits: limits, activeStreams: 1), 60,
                       "4K@120 超出硬件像素率预算，应自动降到 60fps 避免排队拖延")
        XCTAssertEqual(ScreenCaptureFrameSource.recommendedQueueDepth(frameRate: 120, hasScaler: false), 10)
        XCTAssertEqual(ScreenCaptureFrameSource.recommendedQueueDepth(frameRate: 60, hasScaler: false), 7)
        XCTAssertEqual(ScreenCaptureFrameSource.recommendedQueueDepth(frameRate: 60, hasScaler: true), 8)
        XCTAssertEqual(RemoteEncoderCapabilities.negotiatedFrameRate(width: 3840, height: 2160, requestedMax: 60,
                                                                     limits: limits, activeStreams: 2), 30,
                       "单核编码器多路并发超出每路 45fps 预算时应按 Apple 策略钳到 30fps")

        let cfg60 = RemoteRateController.config(width: 1920, height: 1080, path: .localNetwork, fullFrameRate: 60)
        let cfg120 = RemoteRateController.config(width: 1920, height: 1080, path: .localNetwork, fullFrameRate: 120)
        XCTAssertGreaterThan(cfg120.maxInflightFrames, cfg60.maxInflightFrames,
                             "120Hz 下在途帧名额应比 60Hz 放宽，防止 8.3ms 帧间隔被往返确认卡住")

        // 真机 AppleVideoEncoder 不公开 MaxEncoderPixelRate（只公开 NumberOfCores）：
        // 真实硬件探测也必须让 Duo 展开态 2852×1604 4:4:4 协商出 120fps，不能因属性缺失退回 60fps。
        if RemoteVideoEncoder.supportsHEVC444HardwareEncode(tenBit: true) {
            let duo444FPS = RemoteEncoderCapabilities.negotiatedFrameRate(
                codec: .hevc, width: 2852, height: 1604, tenBit: true, chroma444: true, requestedMax: 120)
            XCTAssertEqual(duo444FPS, 120, "真机 AppleVideoEncoder 在 2852×1604 4:4:4 下应成功协商 120Hz")
        }

        // 高刷桌面采集降帧策略：4K/5K 大屏上 1%–5% 的单栏滚动绝不能在 1 秒后被降到 30fps；
        // 只有 <0.4% 的纯微噪点持续满 3 秒才降到 60fps，一旦出现单栏滚动立即恢复 120fps。
        var gov = RemoteCaptureRateGovernor(fullRate: 120, reducedRate: 60, smallFraction: 0.004,
                                            reduceAfterNanos: 3_000_000_000)
        XCTAssertNil(gov.frame(dirtyFraction: 0.03, now: 5_000_000_000), "3% 分栏滚动应全程维持 120fps")
        XCTAssertEqual(gov.rate, 120)
        XCTAssertNil(gov.frame(dirtyFraction: 0.0005, now: 6_000_000_000))
        XCTAssertNil(gov.frame(dirtyFraction: 0.0005, now: 8_500_000_000), "微噪点未满 3 秒不降帧")
        XCTAssertEqual(gov.frame(dirtyFraction: 0.0005, now: 9_000_000_000), 60, "纯微噪点满 3 秒降到 60fps 保手感")
        XCTAssertEqual(gov.frame(dirtyFraction: 0.02, now: 9_016_000_000), 120, "一旦出现 2% 局部滚动立即回满 120fps")
    }

    // MARK: - 局域网伴随 UDP 的心跳

    /// 一端的探测器，验证通过就开始心跳。
    private final class CompanionEnd: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.lan-companion")
        let socket: RemoteLANDatagramSocket
        private var probe: RemoteLANCompanionProbe!
        private var media: RemoteP2PTransport?

        init(send: SymmetricKey, receive: SymmetricKey) throws {
            let loopback = RemoteLANDatagramSocket.Address.ipv4(UInt32(0x7F00_0001).bigEndian)
            socket = try XCTUnwrap(RemoteLANDatagramSocket(localAddress: loopback, remoteAddress: loopback))
            probe = RemoteLANCompanionProbe(
                socket: socket, checkKeys: .lanCheck(sessionSend: send, sessionReceive: receive),
                controlKeys: .lanControl(sessionSend: send, sessionReceive: receive),
                mediaKeys: .media(sessionSend: send, sessionReceive: receive), queue: queue,
                onVerified: { [weak self] media in
                    self?.media = media
                    self?.probe.startHeartbeat {}
                },
                onFailed: {})
        }

        var isVerified: Bool { queue.sync { media != nil } }
        var secondsSinceHeard: Double {
            queue.sync { Double(DispatchTime.now().uptimeNanoseconds &- probe.lastHeardNanos) / 1e9 }
        }
        func learn(peerPort: UInt16) { queue.sync { probe.receivePeerPort(peerPort) } }
        func stop() {
            queue.sync {
                media?.cancel()
                probe.cancel()
            }
        }
    }

    private func waitForVerification(of end: CompanionEnd) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !end.isVerified && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
    }

    /// 对端的 UDP 探测比它在 TCP 上报的端口号先到（机器忙时会）：先验证通过、心跳已经开始，端口号随后才到。
    /// 从前端口号一到就把心跳定时器换掉了，这一端从此不发心跳；画面一静止，对端几秒后就当 UDP 断了、整条连接重连。
    func test_companion_heartbeat_survives_a_late_peer_port() async throws {
        let (forward, backward) = (SymmetricKey(size: .bits256), SymmetricKey(size: .bits256))
        let early = try CompanionEnd(send: forward, receive: backward)
        let late = try CompanionEnd(send: backward, receive: forward)
        defer {
            early.stop()
            late.stop()
        }
        early.learn(peerPort: late.socket.localPort)
        try await waitForVerification(of: late)
        XCTAssertTrue(late.isVerified, "没收到端口号也能凭对端的探测验证通过")
        late.learn(peerPort: early.socket.localPort)
        try await waitForVerification(of: early)
        XCTAssertTrue(early.isVerified)

        try await Task.sleep(for: .seconds(3.5))
        XCTAssertLessThan(early.secondsSinceHeard, 2.5, "端口号晚到的那一端没有继续发心跳")
        XCTAssertLessThan(late.secondsSinceHeard, 2.5)
    }

    // MARK: - 4. 远程窗口子菜单越界并集原点修正

    /// 露头途中窗口一半在屏外：采到的是整扇窗口，可见范围每帧都变，不能每帧要一次整张窗口表。
    func test_union_origin_of_a_partly_off_screen_window_skips_the_full_window_list() {
        let window = RemoteDesktopWindows.Entry(id: 10, pid: 42, app: "Demo", title: "", bounds: CGRect(x: 1500, y: 80, width: 600, height: 400),
                                                layer: 0, alpha: 1)
        var listed = 0
        let origin = RemoteDesktopFrameGeometry.unionOrigin(
            screenRect: CGRect(x: 1500, y: 80, width: 12, height: 400), capturedSize: CGSize(width: 600, height: 400),
            windowID: 10, ownerPID: 42, window: window, siblings: { _ in listed += 1; return [window] })
        XCTAssertEqual(origin, CGPoint(x: 1500, y: 80))
        XCTAssertEqual(listed, 0)

        // 菜单往左伸出去 50 点：采到的比窗口大，这时才要整张表。
        let menu = RemoteDesktopWindows.Entry(id: 11, pid: 42, app: "Demo", title: "", bounds: CGRect(x: 1450, y: 100, width: 200, height: 100),
                                              layer: 101, alpha: 1)
        let extended = RemoteDesktopFrameGeometry.unionOrigin(
            screenRect: window.bounds, capturedSize: CGSize(width: 650, height: 400),
            windowID: 10, ownerPID: nil, window: window,
            siblings: { pid in XCTAssertEqual(pid, 42); listed += 1; return [window, menu] })
        XCTAssertEqual(extended.x, 1450, accuracy: 0.5)
        XCTAssertEqual(listed, 1)
    }

    func test_fixed_capture_rebind_backs_off_while_no_display_matches() {
        let delays = (0...6).map { ScreenCaptureFrameSource.fixedRebindDelay(failures: $0) / 1_000_000 }
        XCTAssertEqual(delays, [500, 1000, 2000, 4000, 8000, 8000, 8000])
    }

    func test_window_union_origin_handles_popup_extending_left_or_above_and_region_crop() {
        let mainRect = CGRect(x: 200, y: 150, width: 600, height: 400)
        // 子弹出菜单（layer = 101）往左伸出 50pt（x=150）、往上伸出 30pt（y=120），并集应为 (150, 120, 650, 430)。
        let siblings: [RemoteDesktopWindows.Entry] = [
            RemoteDesktopWindows.Entry(id: 10, pid: 42, app: "Demo", title: "Main", bounds: mainRect, layer: 0, alpha: 1),
            RemoteDesktopWindows.Entry(id: 11, pid: 42, app: "Demo", title: "Menu",
                                       bounds: CGRect(x: 150, y: 120, width: 220, height: 180), layer: 101, alpha: 1),
        ]
        let origin = RemoteDesktopFrameGeometry.resolveUnionOrigin(
            screenRect: mainRect,
            capturedSize: CGSize(width: 650, height: 430),
            windowID: 10,
            siblings: siblings)
        XCTAssertEqual(origin.x, 150, accuracy: 0.5)
        XCTAssertEqual(origin.y, 120, accuracy: 0.5)

        let geometry = RemoteDesktopFrameGeometry.make(
            contentRect: CGRect(x: 40, y: 20, width: 650, height: 430),
            contentScale: 1,
            scaleFactor: 2,
            screenRect: mainRect,
            frameSize: CGSize(width: 1600, height: 1000),
            unionOrigin: origin)
        let resolved = try? XCTUnwrap(geometry)
        XCTAssertEqual(resolved?.bounds.origin.x ?? -1, 150, accuracy: 0.5)
        XCTAssertEqual(resolved?.bounds.origin.y ?? -1, 120, accuracy: 0.5)
        XCTAssertEqual(resolved?.contentOrigin.x ?? -1, 80.0 / 1600.0, accuracy: 1e-6)
        XCTAssertEqual(resolved?.contentOrigin.y ?? -1, 40.0 / 1000.0, accuracy: 1e-6)

        let crop = RemoteDesktopRegionPolicy.pixelRect(
            RemoteDesktopRegion(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            frameSize: CGSize(width: 1600, height: 1000),
            contentFraction: resolved?.contentFraction ?? CGSize(width: 1, height: 1),
            contentOrigin: resolved?.contentOrigin ?? .zero)
        XCTAssertEqual(crop.origin.x, 80 + 650, accuracy: 1)
        XCTAssertEqual(crop.origin.y, 40 + 430, accuracy: 1)
    }

    // MARK: - 5. 光标种子缓存短路

    @MainActor
    func test_cursor_seed_fast_path_skips_recompute_when_seed_unchanged() {
        RemoteSystemCursor.resetCacheForTesting()
        defer { RemoteSystemCursor.resetCacheForTesting() }
        var currentSeed: Int32 = 101
        var computeCalls = 0
        let first = RemoteSystemCursor.signature(seed: { currentSeed }, compute: {
            computeCalls += 1
            return 0xABCD
        })
        let second = RemoteSystemCursor.signature(seed: { currentSeed }, compute: {
            computeCalls += 1
            return 0x9999
        })
        XCTAssertEqual(first, 0xABCD)
        XCTAssertEqual(second, 0xABCD, "种子未变时应直接命中缓存")
        XCTAssertEqual(computeCalls, 1, "种子未变时不应重算位图哈希")

        currentSeed = 102
        let third = RemoteSystemCursor.signature(seed: { currentSeed }, compute: {
            computeCalls += 1
            return 0xEF01
        })
        XCTAssertEqual(third, 0xEF01)
        XCTAssertEqual(computeCalls, 2)
    }

    // MARK: - 6. 硬件低延迟超分与 xf44 放大

    func test_upscaler_uses_hardware_super_resolution_for_420v_and_bicubic_for_xf44() throws {
        var transferOpt: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOpt)
        let transfer = try XCTUnwrap(transferOpt)

        func makeBuffer(_ w: Int, _ h: Int, _ format: OSType) -> CVPixelBuffer {
            var out: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, format,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                 kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &out)
            return out!
        }

        let bgra = makeBuffer(640, 400, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(bgra, [])
        let base = CVPixelBufferGetBaseAddress(bgra)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(bgra)
        for y in 0..<400 {
            for x in 0..<640 {
                let p = base + y * stride + x * 4
                p[0] = 40; p[1] = 160; p[2] = 220; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        let src420 = makeBuffer(640, 400, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: bgra, to: src420), noErr)
        let upscaler = RemoteDesktopUpscaler()
        upscaler.setDisplayPixels(width: 960, height: 600)
        let out420 = upscaler.process(src420, now: 0)
        XCTAssertEqual(CVPixelBufferGetWidth(out420), 960)
        XCTAssertEqual(CVPixelBufferGetHeight(out420), 600)
        if #available(macOS 26.0, *), VTLowLatencySuperResolutionScalerConfiguration.isSupported {
            XCTAssertTrue(upscaler.lastUsedSuperResolution, "640×400 → 960×600 的 420v 画面应命中硬件低延迟超分")
        }

        let src444 = makeBuffer(640, 400, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: bgra, to: src444), noErr)
        let out444 = upscaler.process(src444, now: 1_000_000_000)
        XCTAssertEqual(CVPixelBufferGetWidth(out444), 960)
        XCTAssertEqual(CVPixelBufferGetHeight(out444), 600)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(out444), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertTrue(upscaler.lastUsedSuperResolution, "10-bit 4:4:4 画面应命中 MetalFX+CAS 超分并保留全色度格式")

        // 捏合放大 4 倍（甚至叠加在 Mac 已裁的 region 帧之上，如 4608×2592 屏裁出 2852×1604 区域后再放大到 4 倍 = 11408×6416）：
        // 应仅裁剪屏幕可见区（含余量）并用 MetalFX+CAS 超分到屏幕物理像素，对齐偶数像素零位移且总像素不超上限。
        let regionFrame = makeBuffer(1426, 802, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: bgra, to: regionFrame), noErr)
        let macRegion = RemoteDesktopRegion(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        let visible = RemoteDesktopRegion(x: 0.375, y: 0.375, width: 0.25, height: 0.25)
        let vpState = RemoteZoomViewport.State(
            visible: visible,
            picturePixels: CGSize(width: 5704, height: 3208),
            contentOrigin: .zero,
            contentFraction: CGSize(width: 1, height: 1)
        )
        let zoomed = try XCTUnwrap(upscaler.upscaleZoomedImmediate(regionFrame, imageRegion: macRegion, viewport: vpState))
        XCTAssertTrue(upscaler.lastUsedSuperResolution, "捏合放大局部视口应命中 MetalFX+CAS 超分")
        XCTAssertTrue(zoomed.region.contains(visible), "超分输出区域必须完整覆盖屏幕可见视口")
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(zoomed.image), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertGreaterThan(CVPixelBufferGetWidth(zoomed.image), 1200)
        XCTAssertLessThanOrEqual(CVPixelBufferGetWidth(zoomed.image) * CVPixelBufferGetHeight(zoomed.image),
                                 RemoteDesktopUpscaler.maximumPixels)

        // 应用窗口模式弹出菜单留边（`contentFraction < 0.92`、未捏合放大 `visible == nil`）：
        // 与捏合放大复用同一套裁剪 + MetalFX+CAS 管线，仅裁剪并超分有效窗口内容区，不浪费算力放大右侧/下侧大片黑边。
        let paddedWindow = makeBuffer(1200, 900, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: bgra, to: paddedWindow), noErr)
        let windowMenuVP = RemoteZoomViewport.State(
            visible: nil,
            picturePixels: CGSize(width: 1440, height: 1080),
            contentOrigin: .zero,
            contentFraction: CGSize(width: 0.6, height: 0.6)
        )
        XCTAssertTrue(windowMenuVP.needsOverlay)
        let windowSuperRes = try XCTUnwrap(
            upscaler.upscaleZoomedImmediate(paddedWindow, imageRegion: nil, viewport: windowMenuVP))
        XCTAssertTrue(upscaler.lastUsedSuperResolution, "应用窗口带菜单留边时应复用局部 MetalFX+CAS 超分")
        XCTAssertEqual(CVPixelBufferGetWidth(windowSuperRes.image), 1440)
        XCTAssertEqual(CVPixelBufferGetHeight(windowSuperRes.image), 1080)
        XCTAssertEqual(windowSuperRes.region.width, 1.0, accuracy: 0.01)
        XCTAssertEqual(windowSuperRes.region.height, 1.0, accuracy: 0.01)
    }

    // MARK: - 7. 伴随 UDP 回执/输入快道与动态 4:2:0 主流 + 4:4:4 静止精修

    func test_desktop_control_datagram_roundtrips_ack_batch_and_pointer_move() throws {
        let acks = [
            RemoteDesktopAck(sequence: 11, captureNanos: 100_000, decodeMicros: 2_800),
            RemoteDesktopAck(sequence: 12, captureNanos: 116_666, decodeMicros: 3_100, ltrToken: 7),
            RemoteDesktopAck(sequence: 13, captureNanos: 133_333, decodeMicros: 0, failed: true),
        ]
        let decodedAcks = try RemoteDesktopControlDatagram(
            decoding: RemoteDesktopControlDatagram.acks(channel: 9, acks).encoded())
        XCTAssertEqual(decodedAcks, .acks(channel: 9, acks))

        let move = RemoteDesktopControlDatagram.pointerMove(channel: 9, sequence: 42, barrierSequence: 40, x: 0.375, y: 0.625)
        XCTAssertEqual(try RemoteDesktopControlDatagram(decoding: move.encoded()), move)

        let inputs = [
            RemoteDesktopControlDatagram.FastDiscreteInput(sequence: 43, barrierSequence: 40, payload: RemoteDesktopInput.text("a").encoded()),
            RemoteDesktopControlDatagram.FastDiscreteInput(sequence: 44, barrierSequence: 43, payload: RemoteDesktopInput.text("b").encoded()),
        ]
        let discrete = RemoteDesktopControlDatagram.discreteInputs(channel: 9, inputs)
        XCTAssertEqual(try RemoteDesktopControlDatagram(decoding: discrete.encoded()), discrete)
    }

    func test_hevc_main10_420_clamps_expected_framerate_at_2852x1604_120hz_with_zero_encoder_drops() throws {
        let encoder = try RemoteVideoEncoder(codec: .hevc, width: 2852, height: 1604,
                                             bitrate: 80_000_000, frameRate: 120,
                                             tenBit: true, chroma444: false)
        XCTAssertFalse(encoder.chroma444)
        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, 2852, 1604, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pbOpt)
        let pb = try XCTUnwrap(pbOpt)
        let drops = CounterBox()
        let encodedCount = CounterBox()
        for index in 0..<10 {
            if index > 0 { Thread.sleep(forTimeInterval: 1.0 / 120.0) }
            let done = expectation(description: "Main10 120Hz frame \(index)")
            encoder.encode(pb, presentationNanos: DispatchTime.now().uptimeNanoseconds,
                           forceKeyframe: index == 0, refine: false) { result in
                switch result {
                case .success: encodedCount.increment()
                case .failure: drops.increment()
                }
                done.fulfill()
            }
            wait(for: [done], timeout: 2)
        }
        XCTAssertEqual(drops.get(), 0, "2852×1604 Main10 低延迟硬编在 120Hz 下不应因 Level 5.1 像素率超限丢帧")
        XCTAssertEqual(encodedCount.get(), 10)
    }

    @MainActor
    func test_udp_fast_lane_delivers_acks_and_pointer_moves_while_companion_tcp_is_stalled() async throws {
        let mac = FakeDesktopMac()
        let slowHeartbeat = RemoteHeartbeat(pingInterval: 60, replyLimit: 600, probeReplyLimit: 5, peerSilenceLimit: 600)
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures,
                                      peerSilenceLimit: slowHeartbeat.peerSilenceLimit,
                                      desktopEnvironment: mac.environment())
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let proxy = try RemoteFaultProxy(targetPort: try XCTUnwrap(server.port))
        defer { proxy.stop() }
        while proxy.port == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1",
                                                         port: NWEndpoint.Port(rawValue: try XCTUnwrap(proxy.port))!),
                                     identity: phoneIdentity,
                                     heartbeat: slowHeartbeat)
        await client.connect()
        defer { client.disconnect() }

        let received = CounterBox()
        let session = RemoteDesktopSession(client: client, maxWidth: 640, maxHeight: 400, maxFrameRate: 120)
        defer { session.stop() }
        session.receiver.setHandlers(onImage: { _, _ in received.increment() }, onCursor: { _ in })
        await session.start()
        XCTAssertEqual(session.info?.videoDatagrams, true)

        let firstDeadline = Date().addingTimeInterval(3)
        while received.get() < 1 && Date() < firstDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(received.get(), 1)

        // 给伴随 TCP 注入 1.4 s 传输阻塞（模拟 Wi-Fi 上 TCP 队头重传卡顿，字节延后有序送达、不破坏流加密序号）：
        // 若确认与指针移动走 TCP，第 14 帧起在途窗口就会卡满 1.4 s、指针移动也要 1.4 s 才到；
        // 走伴随 UDP 快道时，22 帧全部确认与指针移动都在发完后 < 300 ms 内即时落定。
        proxy.setImpairment(RemoteLinkImpairment(delay: 1.40))
        let before = received.get()
        let source = try XCTUnwrap(mac.latestSource)
        for _ in 0..<22 {
            _ = source.emit()
            try? await Task.sleep(for: .milliseconds(8))
        }
        let moveSentAt = Date()
        session.send(.move(x: 0.25, y: 0.75))
        session.send(.move(x: 0.80, y: 0.20))

        let burstDeadline = moveSentAt.addingTimeInterval(0.60)
        while (received.get() < before + 20 || mac.injector.all.last != .move(x: 0.80, y: 0.20)) && Date() < burstDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertLessThan(Date().timeIntervalSince(moveSentAt), 0.60,
                          "UDP 快道应在 1.4 s TCP 阻塞解除前就把视频确认与指针位置送达")
        XCTAssertGreaterThanOrEqual(received.get(), before + 20,
                                    "伴随 TCP 队头阻塞时，UDP 快道确认应持续释放发送端在途名额，实收 \(received.get() - before) 帧")
        XCTAssertEqual(mac.injector.all.last, .move(x: 0.80, y: 0.20),
                       "伴随 TCP 队头阻塞时，最新指针坐标应经 UDP 快道立即注入")

        // 等 1.4 s TCP 阻塞排空后恢复正常：积压在 TCP 里的旧 `.move(0.25, 0.75)` 晚到时必须被单调输入序号淘汰，绝不能把光标拉回旧位置；后续按键点击照常生效。
        proxy.setImpairment(.clean)
        try? await Task.sleep(for: .milliseconds(1550))
        XCTAssertEqual(mac.injector.all.last, .move(x: 0.80, y: 0.20), "迟到的旧 TCP .move 不能让指针回跳")
        session.send(.button(.left, down: true, clickCount: 1, x: 0.80, y: 0.20, modifiers: []))
        let clickDeadline = Date().addingTimeInterval(2)
        while mac.injector.all.last != .button(.left, down: true, clickCount: 1, x: 0.80, y: 0.20, modifiers: [])
                && Date() < clickDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(mac.injector.all.last, .button(.left, down: true, clickCount: 1, x: 0.80, y: 0.20, modifiers: []))
    }

    @MainActor
    func test_dynamic_420_mainstream_and_444_sidecar_refine_delivers_fast_420_motion_then_full_444_still_stripes() async throws {
        guard RemoteVideoEncoder.supportsHEVC444HardwareEncode(tenBit: true),
              RemoteVideoDecoder.supportsHEVC444TenBitHardwareDecode else {
            throw XCTSkip("当前机器不支持 HEVC Main44410 硬编硬解")
        }

        final class StripedHybridSource: RemoteDesktopFrameSource, @unchecked Sendable {
            let width: Int
            let height: Int
            let options: RemoteCaptureOptions
            private let lock = NSLock()
            private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
            private var last420: CVPixelBuffer?
            private var lastBGRA: CVPixelBuffer?
            private let to420: RemoteFastFrameScaler
            private let to444: RemoteFastFrameScaler

            init(width: Int, height: Int, options: RemoteCaptureOptions) throws {
                self.width = width
                self.height = height
                self.options = options
                to420 = try XCTUnwrap(RemoteFastFrameScaler(
                    width: width, height: height, outputFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange))
                to444 = try XCTUnwrap(RemoteFastFrameScaler(
                    width: width, height: height, outputFormat: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange))
            }

            func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
                       onStop: @escaping @Sendable (Error?) -> Void) async throws {
                lock.withLock { self.onFrame = onFrame }
                emitStripes(seed: 0)
            }

            func stop() {
                lock.withLock { onFrame = nil }
            }

            func emitStripes(seed: UInt8) {
                var bgraOpt: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &bgraOpt)
                guard let bgra = bgraOpt else { return }
                CVPixelBufferLockBaseAddress(bgra, [])
                let base = CVPixelBufferGetBaseAddress(bgra)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(bgra)
                for y in 0..<height {
                    for x in 0..<width {
                        let p = base + y * stride + x * 4
                        if x % 2 == 0 {
                            p[0] = 20 &+ seed; p[1] = 30; p[2] = 230; p[3] = 255
                        } else {
                            p[0] = 220; p[1] = 210; p[2] = 25 &+ seed; p[3] = 255
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(bgra, [])
                guard let yuv420 = to420.scale(bgra) else { return }
                let handler = lock.withLock { () -> (@Sendable (CVPixelBuffer, UInt64) -> Void)? in
                    last420 = yuv420
                    lastBGRA = bgra
                    return onFrame
                }
                handler?(yuv420, DispatchTime.now().uptimeNanoseconds)
            }

            func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? {
                let bgra = lock.withLock { last420 === frame ? lastBGRA : nil }
                guard options.stillChroma444, let bgra else { return nil }
                return to444.scale(bgra)
            }

            func fetchRefinedImage(of frame: CVPixelBuffer, completion: @escaping @Sendable (CVPixelBuffer?) -> Void) {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(15)) {
                    completion(self.refinedImage(of: frame))
                }
            }
        }

        final class DecodedCapture: @unchecked Sendable {
            let lock = NSLock()
            var mainFormats: [OSType] = []
            var sidecarImage: CVPixelBuffer?

            func record(_ image: CVPixelBuffer, _ frame: RemoteDesktopFrame) {
                lock.withLock {
                    if frame.flags.contains(.sidecar) {
                        sidecarImage = image
                    } else {
                        mainFormats.append(CVPixelBufferGetPixelFormatType(image))
                    }
                }
            }
        }

        let mac = FakeDesktopMac()
        var env = mac.environment()
        var activeSource: StripedHybridSource?
        env.makeStreamSource = { _, w, h, opts in
            let src = try! StripedHybridSource(width: w, height: h, options: opts)
            activeSource = src
            return src
        }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false,
                                      localFeatures: RemoteConstants.localFeatures,
                                      desktopEnvironment: env)
        server.start()
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let phoneIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        try server.trust(RemotePeer(id: RemoteLocalDevice.id(), name: "测试 iPhone",
                                    publicKey: try phoneIdentity.localIdentity().publicKey.rawRepresentation,
                                    pairedAt: Date()))
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1",
                                                         port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: phoneIdentity)
        await client.connect()
        defer { client.disconnect() }

        let capture = DecodedCapture()
        let session = RemoteDesktopSession(client: client, maxWidth: 256, maxHeight: 256, maxFrameRate: 120)
        defer { session.stop() }
        session.receiver.setHandlers(onImage: { image, frame in capture.record(image, frame) }, onCursor: { _ in })
        await session.start()
        XCTAssertEqual(session.info?.chroma444, true)
        XCTAssertEqual(activeSource?.options.chroma444, false, "主流应跑低延迟 10-bit 4:2:0")
        XCTAssertEqual(activeSource?.options.stillChroma444, true, "静止旁路精修应启用 10-bit 4:4:4")

        activeSource?.emitStripes(seed: 5)
        let refineDeadline = Date().addingTimeInterval(4)
        while capture.lock.withLock({ capture.sidecarImage == nil }) && Date() < refineDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let mainFormats = capture.lock.withLock { capture.mainFormats }
        let sidecar = try XCTUnwrap(capture.lock.withLock { capture.sidecarImage }, "静止 300ms 后应收到 4:4:4 旁路精修帧")
        XCTAssertFalse(mainFormats.isEmpty)
        XCTAssertTrue(mainFormats.allSatisfy { $0 == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange },
                      "运动主流帧应全部解为 10-bit 4:2:0 (x420)，实际 \(mainFormats)")
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(sidecar), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
                       "静止旁路精修帧应解为全色度 10-bit 4:4:4 (xf44)")

        var transferOpt: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferOpt)
        let transfer = try XCTUnwrap(transferOpt)
        var restoredOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(sidecar), CVPixelBufferGetHeight(sidecar),
                            kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &restoredOpt)
        let restored = try XCTUnwrap(restoredOpt)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: sidecar, to: restored), noErr)
        CVPixelBufferLockBaseAddress(restored, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(restored, .readOnly) }
        let outBase = CVPixelBufferGetBaseAddress(restored)!.assumingMemoryBound(to: UInt8.self)
        let outStride = CVPixelBufferGetBytesPerRow(restored)
        let row = outBase + (CVPixelBufferGetHeight(restored) / 2) * outStride
        let evenRed = Int(row[100 * 4 + 2]), oddRed = Int(row[101 * 4 + 2])
        let evenBlue = Int(row[100 * 4 + 0]), oddBlue = Int(row[101 * 4 + 0])
        XCTAssertGreaterThan(evenRed - oddRed, 150, "4:4:4 旁路精修必须恢复 1px 彩条红分量锐度")
        XCTAssertGreaterThan(oddBlue - evenBlue, 150, "4:4:4 旁路精修必须恢复 1px 彩条蓝分量锐度")
    }
}
