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
