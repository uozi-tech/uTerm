import SwiftUI
import XCTest
@testable import uTerm

/// 性能 HUD 上写什么、停在哪个角。
@MainActor
final class RemoteDesktopHUDContentTests: XCTestCase {
    private func sample(_ fps: Double, _ mbps: Double, p50: Double = 30, p95: Double = 60) -> RemoteDesktopPerformanceSample {
        RemoteDesktopPerformanceSample(fps: fps, megabitsPerSecond: mbps, latencyP50Millis: p50, latencyP95Millis: p95,
                                       hasLatency: true, transferMillis: 5, transferP95Millis: 8, networkMicros: nil,
                                       isRDMA: false)
    }

    private func info() -> RemoteDesktopInfo {
        var info = RemoteDesktopInfo(requestID: UUID())
        info.streamWidth = 2560
        info.streamHeight = 1440
        info.frameRate = 60
        info.chroma444 = true
        info.videoDatagrams = true
        return info
    }

    func test_network_link_content() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 58, megabitsPerSecond: 13.5, decodeMillis: 5.9,
                                                        decodeP95Millis: 8.1, lostFrames: 2, skippedFrames: 1,
                                                        presentSkippedFrames: 3)
        let items = RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: 30, p95Millis: 128),
                                            networkMillis: 12, video: video, audio: nil)
        let content = RemoteDesktopHUDContent(items: items, video: video, history: [sample(62, 28.6), sample(58, 13.5)],
                                              info: info(), pathLabel: "LAN")
        XCTAssertEqual(content.summary.map(\.kind), [.latency, .frameRate, .bitrate])
        XCTAssertEqual(content.route, "LAN · UDP")
        XCTAssertEqual(content.format, "2560×1440 · HEVC 4:4:4 · 60 Hz")
        XCTAssertEqual(content.charts.map(\.id), [.latency, .frameRate, .bitrate])
        XCTAssertTrue(content.charts[1].stat.detail?.contains("62") == true)
        XCTAssertTrue(content.charts[2].stat.detail?.contains("28.6") == true)
        XCTAssertEqual(content.rows.map(\.value), ["12 ms", "5.9 ms", "2", "4"], "网络、解码、丢帧、跳帧；没失败过就不占一行")
        XCTAssertEqual(Set(content.rows.map(\.id)).count, content.rows.count)
    }

    /// 老 Mac 不报画面延迟：简单版用网络往返顶上，完整版不画一条假的延迟曲线。
    func test_without_picture_latency() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 30)
        let items = RemoteDesktopStat.items(latency: nil, networkMillis: 18, video: video, audio: nil)
        let content = RemoteDesktopHUDContent(items: items, video: video, history: [], info: nil, pathLabel: nil)
        XCTAssertEqual(content.summary.map(\.kind), [.network, .frameRate, .bitrate])
        XCTAssertEqual(content.charts.map(\.id), [.frameRate, .bitrate])
        XCTAssertNil(content.route)
        XCTAssertNil(content.charts[0].stat.detail, "还没有历史就不写最高值")
    }

    func test_rdma_content() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 60, megabitsPerSecond: 2150, decodeMillis: 3,
                                                        decodeFailures: 1, avgWireBytesPerFrame: 3 * 1024 * 1024,
                                                        avgRawBytesPerFrame: 45 * 1024 * 1024,
                                                        pixelFormat: kCVPixelFormatType_ARGB2101010LEPacked,
                                                        pixelWidth: 4608, pixelHeight: 2592)
        let items = RemoteDesktopStat.items(latency: nil, video: video, audio: nil, isRDMA: true, rdmaLinkGbps: 80,
                                            rdmaRoundTripMicros: 42)
        let content = RemoteDesktopHUDContent(items: items, video: video, history: [sample(60, 2400)], info: info(),
                                              pathLabel: "LAN", isRDMA: true, rdmaLinkGbps: 80)
        XCTAssertEqual(content.route, RemoteDesktopStat.rdmaBadgeText(linkGbps: 80))
        XCTAssertEqual(content.format, "4608×2592 · 10-bit P3 · 60 Hz")
        XCTAssertEqual(content.rows.map(\.value), ["42 µs", "3.0 ms", "3.0 MB", "0", "0", "1"])
        XCTAssertTrue(content.rows[2].detail?.contains("45.0 MB") == true)
        XCTAssertTrue(content.charts.last?.stat.detail?.contains("2.40 Gbps") == true)
    }

    /// 画面静止、60 秒内又有过大流量：最高值按自己的大小选单位，不跟当前值走。
    func test_peak_bitrate_picks_its_own_unit() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 1, megabitsPerSecond: 16.8)
        let items = RemoteDesktopStat.items(latency: nil, video: video, audio: nil, isRDMA: true, rdmaLinkGbps: 80)
        let content = RemoteDesktopHUDContent(items: items, video: video, history: [sample(108, 20905.1), sample(1, 16.8)],
                                              info: nil, pathLabel: nil, isRDMA: true, rdmaLinkGbps: 80)
        let bitrate = content.charts.last?.stat
        XCTAssertEqual(bitrate.map { "\($0.value) \($0.unit)" }, "16.8 Mbps")
        XCTAssertTrue(bitrate?.detail?.contains("20.9 Gbps") == true, bitrate?.detail ?? "")
    }

    /// 时间轴总是 60 秒：不够时左边补 0，多了只留最后 60 个。
    func test_series_always_spans_sixty_seconds() {
        XCTAssertEqual(RemoteDesktopHUDContent.padded([12, 24]), Array(repeating: 0, count: 58) + [12, 24])
        let full = RemoteDesktopHUDContent.padded((1...75).map(Double.init))
        XCTAssertEqual(full.count, 60)
        XCTAssertEqual(full.first, 16)
        XCTAssertEqual(full.last, 75)
    }

    /// 读数很小时纵轴有下限，几毫秒的抖动不画成满屏起伏；超过下限时最高点正好到顶。
    func test_chart_ceiling() {
        let video = RemoteDesktopReceiverStats.Snapshot()
        let items = RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: 4, p95Millis: 7), video: video, audio: nil)
        func ceilings(_ history: [RemoteDesktopPerformanceSample]) -> [Double] {
            RemoteDesktopHUDContent(items: items, video: video, history: history, info: nil, pathLabel: nil)
                .charts.map(\.ceiling)
        }
        XCTAssertEqual(ceilings([sample(20, 1, p50: 4, p95: 7)]), [50, 60, 10])
        XCTAssertEqual(ceilings([sample(120, 40, p50: 90, p95: 240)]), [240, 120, 40])
    }

    /// 拖到哪就停在哪，拖出画面的收回边上。
    func test_hud_position_stays_where_it_is_dropped() {
        let hud = CGSize(width: 200, height: 40), container = CGSize(width: 1000, height: 600)
        func settled(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            RemoteDesktopHUDPosition(origin: CGPoint(x: x, y: y), hud: hud, container: container)
                .origin(hud: hud, container: container)
        }
        XCTAssertEqual(settled(333, 217).x, 333, accuracy: 0.01)
        XCTAssertEqual(settled(333, 217).y, 217, accuracy: 0.01)
        XCTAssertEqual(settled(-50, -50), CGPoint(x: 6, y: 6))
        XCTAssertEqual(settled(5000, 5000), CGPoint(x: 794, y: 554))
    }

    /// 窗口缩放、面板变大之后，贴着右下角的仍然贴着，别的也不会跑出画面。
    func test_hud_position_survives_resizing() {
        let corner = RemoteDesktopHUDPosition(x: 1, y: 1)
        XCTAssertEqual(corner.origin(hud: CGSize(width: 248, height: 310), container: CGSize(width: 500, height: 400)),
                       CGPoint(x: 246, y: 84))
        let tooSmall = corner.origin(hud: CGSize(width: 248, height: 310), container: CGSize(width: 200, height: 100))
        XCTAssertEqual(tooSmall, CGPoint(x: 6, y: 6), "画面比面板还小时从左上角排")
    }

    func test_hud_position_round_trips_through_preferences() {
        let position = RemoteDesktopHUDPosition(x: 0.25, y: 0.75)
        XCTAssertEqual(RemoteDesktopHUDPosition(rawValue: position.rawValue), position)
        for broken in ["", "topLeading", "0.5", "nan,0.5", "1,2,3"] {
            XCTAssertNil(RemoteDesktopHUDPosition(rawValue: broken), broken)
        }
    }

    /// 关了再开还是上次那种。
    func test_mode_binding_remembers_the_detail_level() {
        var shown = false, expanded = false
        let mode = Binding.hud(shown: Binding(get: { shown }, set: { shown = $0 }),
                               expanded: Binding(get: { expanded }, set: { expanded = $0 }))
        XCTAssertEqual(mode.wrappedValue, .off)
        mode.wrappedValue = .full
        XCTAssertEqual(mode.wrappedValue, .full)
        mode.wrappedValue = .off
        XCTAssertTrue(expanded)
        shown = true
        XCTAssertEqual(mode.wrappedValue, .full)
    }

    func test_system_stats_rows_render_for_provider_and_native_sessions() {
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: 60)
        let items = RemoteDesktopStat.items(latency: nil, networkMillis: 15, video: video, audio: nil)
        let sys = RemoteSystemStats(
            cpu: 0.82, cores: 10, load: 4.25,
            memoryUsed: 12 * 1_073_741_824, memoryTotal: 16 * 1_073_741_824,
            diskAvailable: 100 * 1_073_741_824, diskTotal: 500 * 1_073_741_824,
            received: nil, sent: nil, uptime: 3600, cpuHistory: nil
        )
        let content = RemoteDesktopHUDContent(items: items, video: video, history: [], info: info(),
                                              pathLabel: "直连", systemStats: sys)
        let cpuRow = content.rows.first { $0.label == "CPU" }
        let memRow = content.rows.first { $0.label == String(localized: "内存") }
        let diskRow = content.rows.first { $0.label == String(localized: "磁盘") }
        XCTAssertEqual(cpuRow?.value, "82%")
        XCTAssertEqual(cpuRow?.level, .warning)
        XCTAssertEqual(memRow?.value, "12.0 GB")
        XCTAssertEqual(diskRow?.value, "400 GB")
        XCTAssertEqual(Set(content.rows.map(\.id)).count, content.rows.count)
    }
}
