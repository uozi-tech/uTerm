import AppKit
import CoreVideo
import SwiftUI
import XCTest
@testable import uTerm

/// 远程桌面指示条（屏幕顶部那条「×× 正在控制这台 Mac」）的阴影要在面板里淡完。
///
/// 面板按内容大小定、本身透明无窗口阴影，阴影是 SwiftUI 画在内容里的。四周留白不够时，阴影会在
/// 窗口边上被齐刷刷截断，看上去是胶囊外面套了个灰色矩形。这里把视图按面板的大小渲染出来，
/// 量最外一圈像素的不透明度。
@MainActor
final class RemoteDesktopIndicatorRenderTests: XCTestCase {

    func test_shadow_fades_out_before_the_panel_edge() throws {
        let viewer = RemoteHostServer.DesktopViewer(connection: UUID(), channel: 1, deviceName: "iPhone",
                                                    canControl: true, isControlling: true)
        let host = NSHostingView(rootView: RemoteDesktopIndicatorView(viewer: viewer, onDisconnect: {}))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: host.frame, styleMask: [.borderless], contentView: host,
                                      key: false, placement: .offScreen)
        defer { window.orderOut(nil) }
        window.isOpaque = false
        window.backgroundColor = .clear
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()

        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var edge: CGFloat = 0
        var center: CGFloat = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                let alpha = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                if x == 0 || y == 0 || x == rep.pixelsWide - 1 || y == rep.pixelsHigh - 1 { edge = max(edge, alpha) }
                if y == rep.pixelsHigh / 2 { center = max(center, alpha) }
            }
        }
        XCTAssertEqual(center, 1, accuracy: 0.01, "胶囊本身是不透明的：没渲染出来的话边缘的读数没有意义")
        XCTAssertLessThan(edge, 2.0 / 255, "面板最外一圈还有阴影（不透明度 \(edge)），说明阴影被窗口边截断了")
    }
}

/// 编码器丢帧诊断：画面变化的量法与 2 秒一行的摘要。
final class RemoteEncoderDiagnosticsTests: XCTestCase {
    func test_change_probe_tells_identical_frames_from_changed_ones() {
        let probe = RemoteFrameChangeProbe()
        let a = RemoteDesktopFixture.makeFrame(width: 640, height: 400, seed: 1)
        XCTAssertNil(probe.measure(a), "第一张没有可比的")
        XCTAssertEqual(probe.measure(a), 0, "同一张：完全相同")
        let b = RemoteDesktopFixture.makeFrame(width: 640, height: 400, seed: 2)
        XCTAssertGreaterThan(probe.measure(b) ?? 0, 0.5, "整屏色块都换了")
        // 只改左上角 10%×10%：变化面积约 1%。
        let c = RemoteDesktopFixture.makeFrame(width: 640, height: 400, seed: 2)
        CVPixelBufferLockBaseAddress(c, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(c, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(c, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<40 { for x in 0..<64 { luma[y * stride + x] = luma[y * stride + x] &+ 50 } }
        CVPixelBufferUnlockBaseAddress(c, [])
        XCTAssertEqual(probe.measure(c) ?? 0, 0.01, accuracy: 0.004)
        let small = RemoteDesktopFixture.makeFrame(width: 320, height: 200, seed: 2)
        XCTAssertNil(probe.measure(small), "尺寸变了不比")
    }

    func test_summary_separates_drop_kinds_and_change_sizes() {
        var diagnostics = RemoteEncoderDiagnostics()
        XCTAssertNil(diagnostics.drain(), "什么都没发生不写")
        for _ in 0..<3 { diagnostics.recordCapture(change: 0) }
        diagnostics.recordCapture(change: 0.2)
        diagnostics.recordDrop(keyframe: false, refresh: false, change: 0)
        diagnostics.recordDrop(keyframe: false, refresh: true, change: 0.2)
        diagnostics.recordDrop(keyframe: true, refresh: false, change: nil)
        diagnostics.recordSent(change: 0.2)
        let line = try? XCTUnwrap(diagnostics.drain())
        XCTAssertEqual(line, "编码器丢 普通 1 刷新 1 关键帧 1｜采集 4 帧，与上一张完全相同 3，变化面积 p50 0.0% / p95 20.0%"
                       + "｜被丢的帧变化 p50 20.0% / p95 20.0%｜发出的帧变化 p50 20.0% / p95 20.0%")
        XCTAssertNil(diagnostics.drain(), "摘要后清零")
    }
}

/// 被顶替之后的退避：5 分钟起、每次翻倍、最多 1 小时，「重新连接」从头算。
final class RemoteRelaySupersededBackoffTests: XCTestCase {
    func test_standard_sequence_doubles_from_five_minutes_up_to_an_hour() {
        var backoff = RemoteRelaySupersededBackoff.standard
        let minutes = (0..<7).map { _ in backoff.take() / .seconds(60) }
        XCTAssertEqual(minutes, [5, 10, 20, 40, 60, 60, 60])
    }

    func test_reset_starts_over() {
        var backoff = RemoteRelaySupersededBackoff(initial: .seconds(1), maximum: .seconds(8))
        _ = backoff.take()
        _ = backoff.take()
        XCTAssertEqual(backoff.next, .seconds(4))
        backoff.reset()
        XCTAssertEqual(backoff.take(), .seconds(1))
    }
}
