import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 远程桌面的性能 HUD 在手机上放不放得下。
@MainActor
final class RemoteDesktopHUDTests: XCTestCase {
    private func content(latency: Int, p95: Int, network: Int, fps: Double, mbps: Double, decode: Double,
                         concealed: Int = 0) -> RemoteDesktopHUDContent {
        var audio = RemoteAudioReceiver.Snapshot()
        audio.bufferedMillis = 288
        audio.targetMillis = 300
        audio.counters.concealed = concealed
        let video = RemoteDesktopReceiverStats.Snapshot(framesPerSecond: fps, megabitsPerSecond: mbps,
                                                        decodeMillis: decode, decodeP95Millis: decode * 1.6,
                                                        lostFrames: 3, skippedFrames: 12)
        var info = RemoteDesktopInfo(requestID: UUID())
        info.streamWidth = 2868
        info.streamHeight = 1320
        info.frameRate = 120
        info.chroma444 = true
        info.videoDatagrams = true
        let history = (0..<45).map { second in
            let wave = 1 + 0.25 * sin(Double(second) / 3) + (second == 30 ? 0.8 : 0)
            return RemoteDesktopPerformanceSample(fps: min(120, fps * wave), megabitsPerSecond: mbps * wave,
                                                  latencyP50Millis: Double(latency) * wave,
                                                  latencyP95Millis: Double(p95) * wave, hasLatency: true,
                                                  transferMillis: decode, transferP95Millis: decode, networkMicros: nil,
                                                  isRDMA: false)
        }
        return RemoteDesktopHUDContent(
            items: RemoteDesktopStat.items(latency: RemoteDesktopLatency(p50Millis: latency, p95Millis: p95),
                                           networkMillis: network, video: video, audio: audio),
            video: video, history: history, info: info, pathLabel: RemoteLinkPath.localNetwork.label)
    }

    private var typical: RemoteDesktopHUDContent {
        content(latency: 30, p95: 52, network: 12, fps: 60, mbps: 13.5, decode: 5.9)
    }
    /// 每一项都取位数最多的读数。
    private var widest: RemoteDesktopHUDContent {
        content(latency: 1280, p95: 2400, network: 1280, fps: 120, mbps: 128.6, decode: 18.4, concealed: 128)
    }

    private func size(_ view: some View) -> CGSize {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 2000))
    }

    /// 最窄的画面是 Duo 分屏的 330pt，两边各让 24pt；最矮的是横握的 iPhone，约 375pt 高，顶上让出约 60pt。
    func test_panels_fit_the_smallest_canvas() {
        for content in [typical, widest] {
            XCTAssertLessThanOrEqual(size(RemoteDesktopHUDSimplePanel(content: content)).width, 282)
            let full = size(RemoteDesktopHUDFullPanel(content: content))
            XCTAssertLessThanOrEqual(full.width, 282)
            XCTAssertLessThanOrEqual(full.height, 303, "横握的手机上要放得下带曲线的完整版")
        }
    }

    /// 键盘弹着时放不下曲线：去掉曲线后确实矮一截，再不够才退回一行。
    func test_panels_get_shorter_step_by_step() {
        let full = size(RemoteDesktopHUDFullPanel(content: typical)).height
        let plain = size(RemoteDesktopHUDFullPanel(content: typical, showsCharts: false)).height
        let simple = size(RemoteDesktopHUDSimplePanel(content: typical)).height
        XCTAssertLessThan(plain, full - 60)
        XCTAssertLessThan(simple, 40)
        XCTAssertLessThan(simple, plain)
    }

    /// 截图给人看（按需）：`TEST_RUNNER_UTERM_STYLE_SHOTS_DIR=/path`。
    func test_snapshot() throws {
        guard let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"], !dir.isEmpty else {
            throw XCTSkip("未设置 UTERM_STYLE_SHOTS_DIR")
        }
        let view = HStack(alignment: .top, spacing: 16) {
            ForEach(Array([typical, widest].enumerated()), id: \.offset) { _, content in
                VStack(alignment: .trailing, spacing: 16) {
                    RemoteDesktopHUDSimplePanel(content: content)
                    RemoteDesktopHUDFullPanel(content: content)
                }
            }
        }
        .padding(20)
        .background(LinearGradient(colors: [.white, .blue, .black], startPoint: .topLeading, endPoint: .bottomTrailing))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let data = try XCTUnwrap(renderer.uiImage?.pngData())
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("remote-hud-ios.png"))
    }

    /// 真的远程桌面页上 HUD 摆在哪（按需截图）：竖握、横握、横握弹着键盘条。
    func test_snapshot_on_screen() async throws {
        guard let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"], !dir.isEmpty else {
            throw XCTSkip("未设置 UTERM_STYLE_SHOTS_DIR")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        let saved = UserDefaults.standard.object(forKey: DefaultsKey.remoteDesktopStatsExpanded)
        defer {
            window.endEditing(true)
            window.rootViewController = original
            UserDefaults.standard.set(saved, forKey: DefaultsKey.remoteDesktopStatsExpanded)
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        for (name, orientation, expanded, keyBar, toolbar) in [
            ("portrait-simple", UIInterfaceOrientationMask.portrait, false, false, true),
            ("portrait-full", .portrait, true, false, false),
            ("landscape-full", .landscapeRight, true, false, false),
            ("landscape-toolbar", .landscapeRight, false, false, true),
            ("landscape-keyboard", .landscapeRight, true, true, false),
            ("portrait-keyboard-toolbar", .portrait, false, true, true),
            ("landscape-keyboard-toolbar", .landscapeRight, false, true, true),
            ("landscape-full-toolbar", .landscapeRight, true, false, true),
        ] {
            UserDefaults.standard.set(expanded, forKey: DefaultsKey.remoteDesktopStatsExpanded)
            let client = RemoteMacClient(macName: "MacBook Pro", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                         identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
            let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964)
            session.showGalleryWindow(try picture(), windowID: nil, title: nil, pointSize: CGSize(width: 1512, height: 982))
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            window.rootViewController = UIHostingController(rootView: RemoteDesktopScreen(
                client: client, started: session, keyBar: keyBar, hud: true, toolbar: toolbar, gestureIntro: false, onClose: {}))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(1_800))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: dir).appendingPathComponent("remote-hud-\(name).png"))
            session.stop()
        }
        // 等屏幕真的转回竖着再结束：后面的用例一上来就量窗口大小。
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        try await Task.sleep(for: .seconds(1))
    }

    private func picture() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1512, 982, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 0xB0, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }
}
