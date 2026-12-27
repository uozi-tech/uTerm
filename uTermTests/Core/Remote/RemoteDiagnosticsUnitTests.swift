import AppKit
import CoreVideo
import SwiftUI
import XCTest
@testable import uTerm

/// 主控端浮动指示条（屏幕顶部那条「claude 正在操作「××」的屏幕 · 停止」）的阴影要在面板里淡完。
///
/// 面板按内容大小定、本身透明无窗口阴影，阴影是 SwiftUI 画在内容里的。四周留白不够时，阴影会在
/// 窗口边上被齐刷刷截断，看上去是胶囊外面套了个灰色矩形。这里把视图按面板的大小渲染出来，
/// 量最外一圈像素的不透明度。（被控端那条已改成菜单栏图标，见 `RemoteDesktopIndicatorMenuTests`。）
@MainActor
final class ControlScreenGrantIndicatorRenderTests: XCTestCase {

    func test_shadow_fades_out_before_the_panel_edge() throws {
        let item = ControlScreenGrantIndicatorView.Item(id: "mac", macName: "工作室 Mac", callerName: "claude")
        let host = NSHostingView(rootView: ControlScreenGrantIndicatorView(items: [item], onStop: { _ in }))
        try assertShadowFades(host, size: host.fittingSize)
    }

    /// 互传文件的进度条和提示是同一种面板，短句和两行长句都要淡完。
    func test_share_status_shadow_fades_out_before_the_panel_edge() throws {
        for text in ["已放弃", String(repeating: "「季度汇报.key」没有传完，", count: 8)] {
            let status = RemoteShareStatus()
            status.note(text)
            let host = NSHostingView(rootView: RemoteShareStatusView(status: status))
            try assertShadowFades(host, size: RemoteShareStatusView.panelSize(of: host))
        }
    }

    private func assertShadowFades(_ host: NSView, size: NSSize, file: StaticString = #filePath, line: UInt = #line) throws {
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
        XCTAssertEqual(center, 1, accuracy: 0.01, "浮层本身是不透明的：没渲染出来的话边缘的读数没有意义", file: file, line: line)
        XCTAssertLessThan(edge, 2.0 / 255, "面板最外一圈还有阴影（不透明度 \(edge)），说明阴影被窗口边截断了", file: file, line: line)
    }
}

/// 「对方不接受键鼠」那类提示：四角不能露出直角的底。
///
/// 底是透出窗口后面的材质，由窗口服务器画，图层的 `cornerRadius` 裁不到它（2026-12-27 用户截图），只认 `maskImage`。
@MainActor
final class RemoteScreenBridgeNoticePanelTests: XCTestCase {
    func test_background_is_clipped_by_a_mask_image_at_every_size() throws {
        let panel = RemoteScreenBridgeNoticePanel.shared
        defer { panel.orderOut(nil) }
        let screen = CGRect(origin: .zero, size: try XCTUnwrap(NSScreen.screens.first).frame.size)
        let surface = try XCTUnwrap(panel.contentView as? RemoteScreenBridgeNoticeSurface)
        let background = surface.background
        XCTAssertFalse(panel.hasShadow, "系统的窗口阴影自带一圈深色的线，边框会显得很重")
        let mask = try XCTUnwrap(background.maskImage, "没有 maskImage，四角会露出直角的底")
        XCTAssertEqual(mask.resizingMode, .stretch)

        var heights: [CGFloat] = []
        for text in ["对方不接受键鼠", String(repeating: "uTerm 没有授权，不能用这台 Mac 的键鼠操作「工作室」。", count: 4)] {
            panel.show(text, on: screen)
            surface.layoutSubtreeIfNeeded()
            let size = background.frame.size
            XCTAssertEqual(panel.frame.maxY - RemoteScreenBridgeNoticeSurface.insets.top, screen.height - 80, accuracy: 1, "看得见的那块离屏幕顶边 80")
            let shadow = try XCTUnwrap(surface.layer?.sublayers?.first { $0.shadowOpacity > 0 })
            let fade = shadow.shadowRadius * 2.5
            let reach = background.frame.insetBy(dx: -fade, dy: -fade).offsetBy(dx: shadow.shadowOffset.width, dy: shadow.shadowOffset.height)
            XCTAssertTrue(surface.bounds.insetBy(dx: -0.5, dy: -0.5).contains(reach), "阴影 \(reach) 伸出了面板 \(surface.bounds)")
            heights.append(size.height)
            XCTAssertGreaterThanOrEqual(size.height, mask.capInsets.top + mask.capInsets.bottom, "比两个圆角还矮，圆角会被压扁")
            XCTAssertLessThanOrEqual(size.width, 392 + 1)

            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            mask.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
            NSGraphicsContext.restoreGraphicsState()
            func alpha(_ x: Int, _ y: Int) -> CGFloat { rep.colorAt(x: x, y: y)?.alphaComponent ?? -1 }
            let right = rep.pixelsWide - 1, bottom = rep.pixelsHigh - 1
            for (x, y) in [(0, 0), (right, 0), (0, bottom), (right, bottom)] { XCTAssertEqual(alpha(x, y), 0, accuracy: 0.02, "角上 \(x),\(y)") }
            for (x, y) in [(right / 2, 0), (right / 2, bottom), (0, bottom / 2), (right, bottom / 2), (right / 2, bottom / 2)] {
                XCTAssertEqual(alpha(x, y), 1, accuracy: 0.02, "边上和中间 \(x),\(y)")
            }
        }
        XCTAssertGreaterThan(heights[1], heights[0], "长句换行后面板跟着变高")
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
