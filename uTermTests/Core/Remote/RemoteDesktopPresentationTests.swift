import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 远程桌面两端共用的界面判定与打包（`RemoteDesktopPresentation` / `RemoteDesktopPasteEncoding`）。
final class RemoteDesktopPresentationTests: XCTestCase {
    /// 帘幕按钮：锁着时不能切；开帘幕要那台 Mac 允许远程解锁；帘幕开着时开关被关掉，照样能关帘幕。
    func test_curtain_toggle_follows_the_host_rule() {
        func state(locked: Bool = false, curtained: Bool = false, available: Bool) -> RemoteDesktopScreenState {
            RemoteDesktopScreenState(locked: locked, curtained: curtained, unlockAvailable: available)
        }
        XCTAssertTrue(state(available: true).canToggleCurtain(supportsUnlock: true))
        XCTAssertFalse(state(available: false).canToggleCurtain(supportsUnlock: true), "没开远程解锁时开不了")
        XCTAssertTrue(state(curtained: true, available: false).canToggleCurtain(supportsUnlock: true),
                      "帘幕开着、开关被关：仍要能关掉")
        XCTAssertFalse(state(locked: true, available: true).canToggleCurtain(supportsUnlock: true), "锁着时没意义")
        XCTAssertFalse(state(available: true).canToggleCurtain(supportsUnlock: false), "老 Mac 不支持")
    }

    func test_unlock_failure_messages() {
        XCTAssertNil(RemoteDesktopUnlockResult.Outcome.unlocked.failureMessage)
        XCTAssertNil(RemoteDesktopUnlockResult.Outcome.notLocked.failureMessage)
        for outcome: RemoteDesktopUnlockResult.Outcome in [.stillLocked, .inputBlocked, .timedOut, .notAllowed] {
            XCTAssertNotNil(outcome.failureMessage, "\(outcome)")
        }
    }

    /// 读数分项：老 Mac 不报画面延迟、首次 ping 未回、没开声音时对应的项不出现；数值、单位、补充读数各归各的。
    func test_stat_items_follow_what_is_measured() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 4.6, megabitsPerSecond: 13.52, decodeMillis: 5.94)
        let bare = RemoteDesktopStat.items(latency: nil, networkMillis: nil, video: video, audio: nil)
        XCTAssertEqual(bare.map(\.kind), [.frameRate, .bitrate, .decode])
        XCTAssertEqual(bare.map(\.value), ["5", "13.5", "5.9"])
        XCTAssertEqual(bare.map(\.unit), ["fps", "Mbps", "ms"])

        var audio = RemoteAudioReceiver.Snapshot()
        audio.bufferedMillis = 88
        audio.targetMillis = 150
        let full = RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: 30, p95Millis: 128),
                                           networkMillis: 18, video: video, audio: audio)
        XCTAssertEqual(full.map(\.kind), [.latency, .network, .frameRate, .bitrate, .decode, .audio], "延迟与网络放最前")
        XCTAssertEqual(full[0].value, "30")
        XCTAssertEqual(full[0].detail, "p95 128")
        XCTAssertEqual(full[1].value, "18")
        XCTAssertEqual(full[1].unit, "ms")
        XCTAssertNil(full[1].detail)
        XCTAssertEqual(full.last?.value, "88")
        XCTAssertEqual(full.last?.detail?.contains("150"), true)
        XCTAssertEqual(full.last?.detail?.contains("·"), false, "没补过洞就不写补洞")

        let networkOnly = RemoteDesktopStat.items(latency: nil, networkMillis: 12, video: video, audio: nil)
        XCTAssertEqual(networkOnly.map(\.kind), [.network, .frameRate, .bitrate, .decode], "老 Mac 不报画面延迟时仍显示网络延迟")

        audio.counters.concealed = 3
        let concealed = RemoteDesktopStat.items(latency: nil, networkMillis: nil, video: video, audio: audio)
        XCTAssertEqual(concealed.last?.detail?.hasSuffix("3"), true, "补过洞才写累计数")
        XCTAssertFalse(RemoteDesktopStat.spokenText(full).isEmpty)
        XCTAssertTrue(RemoteDesktopStat.spokenText(full).contains("18 ms"))
    }

    /// 变色：画面延迟与网络延迟过 100 ms 黄、过 200 ms 红；解码超过 60 Hz 的一帧时间黄；帧率、码率低不算问题。
    func test_stat_levels() {
        func latencyLevel(_ p50: Int) -> RemoteDesktopStat.Level? {
            RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: p50, p95Millis: 500),
                                    networkMillis: nil, video: .init(), audio: nil).first?.level
        }
        XCTAssertEqual(latencyLevel(30), .normal, "只看中位数，p95 高不变色")
        XCTAssertEqual(latencyLevel(99), .normal)
        XCTAssertEqual(latencyLevel(100), .warning)
        XCTAssertEqual(latencyLevel(199), .warning)
        XCTAssertEqual(latencyLevel(200), .poor)

        func networkLevel(_ millis: Int) -> RemoteDesktopStat.Level? {
            RemoteDesktopStat.items(latency: nil, networkMillis: millis, video: .init(), audio: nil).first?.level
        }
        XCTAssertEqual(networkLevel(18), .normal)
        XCTAssertEqual(networkLevel(99), .normal)
        XCTAssertEqual(networkLevel(100), .warning)
        XCTAssertEqual(networkLevel(199), .warning)
        XCTAssertEqual(networkLevel(200), .poor)

        func levels(_ video: RemoteDesktopReceiverStats.Snapshot) -> [RemoteDesktopStat.Level] {
            RemoteDesktopStat.items(latency: nil, networkMillis: nil, video: video, audio: nil).map(\.level)
        }
        XCTAssertEqual(levels(.init(framesPerSecond: 1, megabitsPerSecond: 0.1, decodeMillis: 6)),
                       [.normal, .normal, .normal], "画面不动时帧率、码率本来就低")
        XCTAssertEqual(levels(.init(framesPerSecond: 60, megabitsPerSecond: 20, decodeMillis: 17)),
                       [.normal, .normal, .warning])
    }

    /// 雷电 RDMA 零编码无损读数：头部带无损标记、码率 ≥ 1000 Mbps 自动换算 Gbps、原「解码」改标为「RDMA」，
    /// 关闭 RDMA 时保持与旧版完全一致。
    func test_rdma_stat_items_format_gbps_badge_and_transfer_label() {
        let highRate = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 120, megabitsPerSecond: 2456.7, decodeMillis: 0.36)
        let rdma80 = RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: 4, p95Millis: 7),
                                             networkMillis: 1, video: highRate, audio: nil,
                                             isRDMA: true, rdmaLinkGbps: 80)
        XCTAssertEqual(rdma80.map(\.kind), [.rdma, .latency, .network, .frameRate, .bitrate, .decode])
        XCTAssertEqual(rdma80[0].label, "")
        XCTAssertEqual(rdma80[0].value, "\(RemoteDesktopStat.rdmaBadgeLabel) · 80G")
        XCTAssertEqual(rdma80[0].unit, "")

        let bitrate80 = rdma80.first { $0.kind == .bitrate }
        XCTAssertEqual(bitrate80?.value, "2.46")
        XCTAssertEqual(bitrate80?.unit, "Gbps")

        let transfer80 = rdma80.first { $0.kind == .decode }
        XCTAssertEqual(transfer80?.label, "RDMA")
        XCTAssertEqual(transfer80?.value, "0.4")
        XCTAssertEqual(transfer80?.unit, "ms")
        XCTAssertEqual(transfer80?.level, .normal)

        let spoken = RemoteDesktopStat.spokenText(rdma80)
        XCTAssertTrue(spoken.hasPrefix("\(RemoteDesktopStat.rdmaBadgeLabel) · 80G"), spoken)
        XCTAssertTrue(spoken.contains("2.46 Gbps"), spoken)
        XCTAssertTrue(spoken.contains("RDMA 0.4 ms"), spoken)
        XCTAssertFalse(spoken.contains("  "), "空 label/unit 不应留下多余空格：\(spoken)")

        // 边界值：恰好 1000 Mbps 切换为 1.00 Gbps；低于 1000 Mbps（如局部脏条带或静止画面）留在 Mbps。
        let exact1G = RemoteDesktopStat.items(latency: nil, networkMillis: nil,
                                              video: .init(framesPerSecond: 60, megabitsPerSecond: 1000.0, decodeMillis: 17.0),
                                              audio: nil, isRDMA: true, rdmaLinkGbps: nil)
        XCTAssertEqual(exact1G[0].value, RemoteDesktopStat.rdmaBadgeLabel, "未知链路速率时不拼速率后缀")
        XCTAssertEqual(exact1G.first { $0.kind == .bitrate }?.value, "1.00")
        XCTAssertEqual(exact1G.first { $0.kind == .bitrate }?.unit, "Gbps")
        XCTAssertEqual(exact1G.first { $0.kind == .decode }?.level, .warning, "RDMA 单帧传输超 16.67 ms 仍应标黄")

        let subGig = RemoteDesktopStat.items(latency: nil, networkMillis: nil,
                                             video: .init(framesPerSecond: 60, megabitsPerSecond: 999.9, decodeMillis: 0.2),
                                             audio: nil, isRDMA: true, rdmaLinkGbps: 0)
        XCTAssertEqual(subGig[0].value, RemoteDesktopStat.rdmaBadgeLabel, "0 Gbps 视为未知速率，不显示 0G")
        XCTAssertEqual(subGig.first { $0.kind == .bitrate }?.value, "999.9")
        XCTAssertEqual(subGig.first { $0.kind == .bitrate }?.unit, "Mbps")

        // isRDMA == false 时不显示 RDMA 标记，标签保持「解码」；码率换算不分链路。
        let legacy = RemoteDesktopStat.items(latency: nil, networkMillis: nil, video: highRate, audio: nil,
                                             isRDMA: false, rdmaLinkGbps: 80)
        XCTAssertEqual(legacy.map(\.kind), [.frameRate, .bitrate, .decode])
        XCTAssertEqual(legacy.first { $0.kind == .bitrate }?.value, "2.46")
        XCTAssertEqual(legacy.first { $0.kind == .bitrate }?.unit, "Gbps")
        XCTAssertEqual(legacy.first { $0.kind == .decode }?.label, String(localized: "解码"))

        // 实测 RDMA QP0 微秒级往返：替代可能走 Wi-Fi 的 TCP networkMillis，直接显示 µs（≥ 1000 µs 换算 ms）。
        let rdmaMicros = RemoteDesktopStat.items(latency: nil, networkMillis: 48, video: highRate, audio: nil,
                                                 isRDMA: true, rdmaLinkGbps: 40, rdmaRoundTripMicros: 14)
        let netUs = rdmaMicros.first { $0.kind == .network }
        XCTAssertEqual(netUs?.value, "14")
        XCTAssertEqual(netUs?.unit, "µs")
        XCTAssertEqual(netUs?.level, .normal)

        let rdmaMs = RemoteDesktopStat.items(latency: nil, networkMillis: 48, video: highRate, audio: nil,
                                             isRDMA: true, rdmaLinkGbps: 40, rdmaRoundTripMicros: 1250)
        let netMs = rdmaMs.first { $0.kind == .network }
        XCTAssertEqual(netMs?.value, "1.2")
        XCTAssertEqual(netMs?.unit, "ms")
        XCTAssertEqual(netMs?.level, .normal)
    }

    func test_bitrate_picks_its_unit() {
        for (mbps, expected) in [(0, "0 kbps"), (0.0164, "16 kbps"), (0.9994, "999 kbps"), (0.9996, "1.0 Mbps"),
                                 (16.8, "16.8 Mbps"), (999.9, "999.9 Mbps"), (999.96, "1.00 Gbps"),
                                 (2456.7, "2.46 Gbps"), (9996, "10.0 Gbps"), (20905.1, "20.9 Gbps")] as [(Double, String)] {
            let text = RemoteDesktopStat.bitrateText(megabitsPerSecond: mbps)
            XCTAssertEqual("\(text.value) \(text.unit)", expected, "\(mbps) Mbps")
        }
    }

    func test_requested_size_is_at_least_1080p() {
        XCTAssertTrue(RemoteDesktopSession.requestedSize(longPixels: 1179, shortPixels: 639) == (1920, 1080))
        XCTAssertTrue(RemoteDesktopSession.requestedSize(longPixels: 5120, shortPixels: 2880) == (5120, 2880))
        XCTAssertTrue(RemoteDesktopSession.requestedSize(longPixels: 0, shortPixels: 0) == (1920, 1080))
    }

    func test_clipboard_notes_name_both_ends() {
        let mac = RemoteDesktopPasteEncoding.receivedNote(.text("x"), source: "那台 Mac", here: "这台 Mac")
        XCTAssertEqual(mac, "已拷贝到这台 Mac")
        let big = RemoteDesktopPasteEncoding.receivedNote(.tooLarge(bytes: 5_000_000), source: "Mac", here: "手机")
        XCTAssertTrue(big.hasPrefix("Mac 上拷贝的内容太大"), big)
        XCTAssertTrue(big.hasSuffix("没有拷贝到手机"), big)
        XCTAssertEqual(RemoteDesktopPasteEncoding.sentNote(.text("x")), "已把文字粘贴到 Mac")
        XCTAssertEqual(RemoteDesktopPasteEncoding.sentNote(.png(Data())), "已把图片粘贴到 Mac")
    }

    /// 重新编码时按 EXIF 方向转正：竖拍（方向 6，存成横的像素）的照片到那台 Mac 上要是竖的。
    /// 全尺寸那一步以前用 `CGImageSourceCreateImageAtIndex`，不转方向。
    func test_reencoded_image_is_upright() async throws {
        let width = 64, height = 40
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!,
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        // TIFF 不在原样发的格式里，一定重新编码。
        let pasted = try await RemoteDesktopPasteEncoding.image(data: output as Data)
        let data: Data
        switch pasted {
        case .png(let encoded), .jpeg(let encoded): data = encoded
        case .text: return XCTFail("应是图片")
        }
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, height, "转正后宽高互换")
        XCTAssertEqual(image.height, width)
    }

    func test_text_limit() throws {
        XCTAssertEqual(try RemoteDesktopPasteEncoding.text("hi"), .text("hi"))
        XCTAssertThrowsError(try RemoteDesktopPasteEncoding.text("hello", limit: 3)) { error in
            XCTAssertEqual(error as? RemoteDesktopPasteEncoding.Failure, .textTooLong)
        }
    }
}
