import CoreImage
import CoreVideo
import VideoToolbox
import XCTest
@testable import uTerm

/// 画面比屏幕上要显示的像素少时先放大再显示（`RemoteDesktopUpscaler`）。
final class RemoteDesktopUpscalerTests: XCTestCase {
    // MARK: - 放不放、放多大

    func test_window_at_two_pixels_per_point_is_scaled_to_a_three_pixel_screen() throws {
        let size = try XCTUnwrap(RemoteDesktopUpscaler.outputSize(image: (1902, 1338), display: (2853, 2007)))
        XCTAssertEqual(size.width, 2852, "取偶数")
        XCTAssertEqual(size.height, 2006)
    }

    func test_picture_already_dense_enough_is_left_alone() {
        XCTAssertNil(RemoteDesktopUpscaler.outputSize(image: (2853, 2007), display: (2853, 2007)), "看整个屏幕：视频就是按屏幕像素送来的")
        XCTAssertNil(RemoteDesktopUpscaler.outputSize(image: (2600, 1800), display: (2853, 2007)), "只差一成：双线性看不出糊")
        XCTAssertNil(RemoteDesktopUpscaler.outputSize(image: (3840, 2160), display: (1280, 720)), "要缩小的不归这里管")
        XCTAssertNil(RemoteDesktopUpscaler.outputSize(image: (0, 0), display: (100, 100)))
    }

    func test_scale_is_capped() throws {
        let doubled = try XCTUnwrap(RemoteDesktopUpscaler.outputSize(image: (800, 600), display: (4000, 3000)))
        XCTAssertEqual(doubled.width, 1600, "最多放大 2 倍，剩下的交给显示层")
        XCTAssertEqual(doubled.height, 1200)
        let big = try XCTUnwrap(RemoteDesktopUpscaler.outputSize(image: (2560, 1600), display: (5120, 3200)))
        XCTAssertLessThanOrEqual(big.width * big.height, RemoteDesktopUpscaler.maximumPixels, "输出不超过像素上限")
        XCTAssertGreaterThan(big.width, 2560)
    }

    // MARK: - 放大出来的画面

    private let transfer: VTPixelTransferSession = {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        return session!
    }()

    private func buffer(_ width: Int, _ height: Int, _ format: OSType) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
        return out!
    }

    private func convert(_ source: CVPixelBuffer, to format: OSType) -> CVPixelBuffer {
        let out = buffer(CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), format)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(transfer, from: source, to: out), noErr)
        return out
    }

    /// 左半是四块纯色，右半是两像素宽的黑白竖条（最容易被放大抹糊的东西）。
    private func testCard(width: Int, height: Int) -> CVPixelBuffer {
        let card = buffer(width, height, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(card, [])
        let base = CVPixelBufferGetBaseAddress(card)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(card)
        let colors: [(UInt8, UInt8, UInt8)] = [(40, 60, 220), (30, 180, 60), (220, 120, 30), (128, 128, 128)]   // BGR
        for y in 0..<height {
            for x in 0..<width {
                let p = base + y * stride + x * 4
                if x < width / 2 {
                    let c = colors[(y * 2 / height) * 2 + (x * 4 / width)]
                    p[0] = c.0; p[1] = c.1; p[2] = c.2
                } else {
                    let v: UInt8 = x % 4 < 2 ? 20 : 235
                    p[0] = v; p[1] = v; p[2] = v
                }
                p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(card, [])
        return card
    }

    private func pixel(_ image: CVPixelBuffer, x: Double, y: Double) -> (b: Int, g: Int, r: Int) {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let px = Int(x * Double(CVPixelBufferGetWidth(image))), py = Int(y * Double(CVPixelBufferGetHeight(image)))
        let p = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
            + py * CVPixelBufferGetBytesPerRow(image) + px * 4
        return (Int(p[0]), Int(p[1]), Int(p[2]))
    }

    /// 右半（竖条那块）水平相邻像素差的平方和：越大边缘越利。
    private func edgeEnergy(_ image: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(image)
        var sum = 0.0
        for y in Swift.stride(from: height / 4, to: height * 3 / 4, by: 7) {
            for x in (width * 5 / 8)..<(width * 7 / 8) {
                let d = Double(base[y * stride + (x + 1) * 4 + 1]) - Double(base[y * stride + x * 4 + 1])
                sum += d * d
            }
        }
        return sum
    }

    private func upscaled(_ format: OSType, file: StaticString = #filePath, line: UInt = #line)
        -> (source: CVPixelBuffer, output: CVPixelBuffer) {
        let source = convert(testCard(width: 640, height: 400), to: format)
        let upscaler = RemoteDesktopUpscaler()
        upscaler.setDisplayPixels(width: 960, height: 600)
        return (source, upscaler.process(source))
    }

    func test_without_a_display_size_or_when_dense_enough_the_same_buffer_comes_back() {
        let source = convert(testCard(width: 640, height: 400), to: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let upscaler = RemoteDesktopUpscaler()
        XCTAssertTrue(upscaler.process(source) === source, "画布还没报显示多大")
        upscaler.setDisplayPixels(width: 680, height: 425)
        XCTAssertTrue(upscaler.process(source) === source, "差不到 1.15 倍")
    }

    func test_output_is_display_sized_and_keeps_format_and_color_tags() {
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange] {
            let (source, output) = upscaled(format)
            XCTAssertFalse(output === source)
            XCTAssertEqual(CVPixelBufferGetWidth(output), 960)
            XCTAssertEqual(CVPixelBufferGetHeight(output), 600)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(output), format, "位深和取样不变，显示层照原来的路走")
            let key = kCVImageBufferYCbCrMatrixKey
            let before = CVBufferCopyAttachment(source, key, nil) as? String
            XCTAssertNotNil(before, "前提：源图带着矩阵标记")
            XCTAssertEqual(CVBufferCopyAttachment(output, key, nil) as? String, before)
        }
    }

    func test_flat_colors_come_out_unchanged() {
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange] {
            let (source, output) = upscaled(format)
            let before = convert(source, to: kCVPixelFormatType_32BGRA), after = convert(output, to: kCVPixelFormatType_32BGRA)
            for (x, y) in [(0.06, 0.25), (0.18, 0.25), (0.31, 0.25), (0.43, 0.25), (0.06, 0.75), (0.31, 0.75)] {
                let a = pixel(before, x: x, y: y), b = pixel(after, x: x, y: y)
                XCTAssertLessThanOrEqual(max(abs(a.b - b.b), abs(a.g - b.g), abs(a.r - b.r)), 3,
                                         "纯色块放大后颜色不能变（格式 \(format)，位置 \(x),\(y)）：\(a) → \(b)")
            }
        }
    }

    func test_edges_stay_sharper_than_plain_bilinear_scaling() {
        let (source, output) = upscaled(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let bilinear = buffer(960, 600, kCVPixelFormatType_32BGRA)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        let linear = CIImage(cvPixelBuffer: convert(source, to: kCVPixelFormatType_32BGRA)).samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: 1.5, y: 1.5))
        context.render(linear, to: bilinear, bounds: CGRect(x: 0, y: 0, width: 960, height: 600), colorSpace: nil)
        let sharp = edgeEnergy(convert(output, to: kCVPixelFormatType_32BGRA)), soft = edgeEnergy(bilinear)
        // 这种满幅的密条上双三次比双线性多留约 17% 的边缘能量（真实文字页面上是 47% 对 68–74%，见放大器的注释）。
        XCTAssertGreaterThan(sharp, soft * 1.1, "密竖条放大后要比双线性利（\(sharp) 对 \(soft)）")
    }

    // MARK: - 画面在动时不放大

    private let ms: UInt64 = 1_000_000

    /// 按间隔（毫秒）依次送帧，返回每一帧放不放大。
    private func admits(_ upscaler: RemoteDesktopUpscaler, gaps: [UInt64], from start: UInt64 = 0) -> [Bool] {
        var now = start
        return gaps.map { gap in
            now += gap * ms
            return upscaler.admit(now: now)
        }
    }

    func test_slow_trickle_of_frames_is_scaled_every_time() {
        let upscaler = RemoteDesktopUpscaler()
        XCTAssertEqual(admits(upscaler, gaps: [0, 33, 33, 500, 33, 40]), Array(repeating: true, count: 6),
                       "转圈的小动画、光标闪、打字：每秒三十帧以下，张张放大")
    }

    func test_fast_frames_are_passed_through_and_scaling_resumes_only_after_a_calm_run() {
        let upscaler = RemoteDesktopUpscaler()
        XCTAssertEqual(admits(upscaler, gaps: [0, 33, 16, 17, 16]), [true, true, false, false, false], "滚动：不放大")
        let calm = admits(upscaler, gaps: Array(repeating: 33, count: RemoteDesktopUpscaler.calmFramesToResume), from: 82 * ms)
        XCTAssertEqual(calm.dropLast(), ArraySlice(repeating: false, count: calm.count - 1), "刚慢下来还不放大：帧率在分界上下晃时不能一帧利一帧糊")
        XCTAssertEqual(calm.last, true, "连着慢够了才重新放大")
    }

    func test_one_fast_frame_in_the_calm_run_starts_the_count_over() {
        let upscaler = RemoteDesktopUpscaler()
        _ = admits(upscaler, gaps: [0, 16])
        let count = RemoteDesktopUpscaler.calmFramesToResume
        var gaps = Array(repeating: UInt64(33), count: count - 1)
        gaps.append(16)
        gaps.append(contentsOf: Array(repeating: 33, count: count - 1))
        XCTAssertFalse(admits(upscaler, gaps: gaps, from: 16 * ms).contains(true))
    }

    func test_device_too_slow_for_the_frame_rate_passes_frames_through() {
        let upscaler = RemoteDesktopUpscaler()
        for _ in 0..<40 { upscaler.record(costMillis: 30) }
        XCTAssertEqual(admits(upscaler, gaps: [0, 33, 33, 200]), [true, false, false, true],
                       "放大一帧要 30 ms：每秒三十帧赶不上就不放，隔得够久的照放")
    }

    func test_last_frame_of_a_scroll_is_scaled_once_the_picture_stops() {
        let source = convert(testCard(width: 640, height: 400), to: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let upscaler = RemoteDesktopUpscaler()
        upscaler.setDisplayPixels(width: 960, height: 600)
        XCTAssertFalse(upscaler.process(source, now: 0) === source, "第一帧放大")
        XCTAssertNil(upscaler.settle(source), "最后显示的已经是放大的：停下来不用补")
        XCTAssertTrue(upscaler.process(source, now: 16 * ms) === source, "滚动中：原样")
        XCTAssertTrue(upscaler.process(source, now: 32 * ms) === source)
        let settled = try? XCTUnwrap(upscaler.settle(source))
        XCTAssertEqual(settled.map(CVPixelBufferGetWidth), 960, "停下来：把最后那张补放大")
        XCTAssertNil(upscaler.settle(source), "只补一次")
        XCTAssertFalse(upscaler.process(source, now: 500 * ms) === source, "停过之后来得慢的帧直接放大，不用再数")
    }

    func test_settle_has_nothing_to_do_when_the_picture_needs_no_scaling() {
        let source = convert(testCard(width: 640, height: 400), to: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let upscaler = RemoteDesktopUpscaler()
        upscaler.setDisplayPixels(width: 640, height: 400)
        _ = upscaler.process(source, now: 0)
        _ = upscaler.process(source, now: 16 * ms)
        XCTAssertNil(upscaler.settle(source), "看整个屏幕：本来就不放大")
    }

    // MARK: - 送显示不排队

    private func frame(_ sequence: UInt32) -> RemoteDesktopFrame {
        RemoteDesktopFrame(flags: [], codec: .hevc, sequence: sequence, captureNanos: 0, width: 16, height: 16,
                           parameterSets: [], data: Data())
    }

    func test_presenter_returns_at_once_and_shows_only_the_latest_when_showing_is_slow() {
        let image = testCard(width: 16, height: 16)
        let shown = Shown()
        let firstStarted = expectation(description: "第一张开始显示"), release = DispatchSemaphore(value: 0)
        let allDone = expectation(description: "最后一张显示完")
        let presenter = RemoteDesktopPresenter(present: { _, frame in
            shown.append(frame.sequence)
            if frame.sequence == 1 {
                firstStarted.fulfill()
                release.wait()      // 第一张显示得很慢
            }
            if frame.sequence == 4 { allDone.fulfill() }
        })
        let start = Date()
        presenter.submit(image, frame(1))
        wait(for: [firstStarted], timeout: 2)
        presenter.submit(image, frame(2))
        presenter.submit(image, frame(3))
        presenter.submit(image, frame(4))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "交出去立刻返回，不等显示")
        release.signal()
        wait(for: [allDone], timeout: 2)
        XCTAssertEqual(shown.values, [1, 4], "显示慢的时候中间的不显示，只显示最新的一张")
        XCTAssertEqual(presenter.skipped, 2)
    }

    func test_presenter_shows_every_frame_in_order_when_it_keeps_up() {
        let image = testCard(width: 16, height: 16)
        let shown = Shown()
        let presenter = RemoteDesktopPresenter(present: { _, frame in shown.append(frame.sequence) })
        for sequence in 1...20 as ClosedRange<UInt32> {
            let done = expectation(description: "显示 \(sequence)")
            shown.onAppend = { done.fulfill() }
            presenter.submit(image, frame(sequence))
            wait(for: [done], timeout: 2)
        }
        XCTAssertEqual(shown.values, Array(1...20))
        XCTAssertEqual(presenter.skipped, 0)
    }

    func test_presenter_calls_settle_once_with_the_last_frame_after_frames_stop() {
        let image = testCard(width: 16, height: 16)
        let settled = Shown()
        let done = expectation(description: "停稳")
        let presenter = RemoteDesktopPresenter(settleDelay: 0.05, present: { _, _ in }, settle: { _, frame in
            settled.append(frame.sequence)
            done.fulfill()
        })
        for sequence in 1...5 as ClosedRange<UInt32> {
            presenter.submit(image, frame(sequence))
            Thread.sleep(forTimeInterval: 0.01)
        }
        wait(for: [done], timeout: 2)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(settled.values, [5], "帧还在来的时候不调；停下来只拿最后一张调一次")
    }

    func test_diagonal_stroke_at_5x_zoom_reconstructs_straight_vector_contour_without_staircases() throws {
        // 用 Core Graphics 绘制真实的 1:3 缓斜边黑白分界（最容易在 5× 放大后产生 15px 宽方块台阶的斜线角度）
        let srcW = 160, srcH = 160
        let bgra = buffer(srcW, srcH, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(bgra, [])
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(bgra),
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(bgra),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) {
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: srcW, height: srcH))
            ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1))
            let path = CGMutablePath()
            // CoreGraphics 原点在左下，画一条斜率 dx/dy = 1/3 的斜向半平面分界
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 52, y: 0))
            path.addLine(to: CGPoint(x: 52.0 + Double(srcH) / 3.0, y: Double(srcH)))
            path.addLine(to: CGPoint(x: 0, y: Double(srcH)))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.fillPath()
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        let source = convert(bgra, to: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        let upscaler = RemoteDesktopUpscaler()
        let vp = RemoteZoomViewport.State(
            visible: .whole,
            picturePixels: CGSize(width: srcW * 5, height: srcH * 5),
            contentOrigin: .zero,
            contentFraction: CGSize(width: 1, height: 1),
            isPinching: false
        )
        let result = try XCTUnwrap(upscaler.upscaleZoomedImmediate(source, imageRegion: .whole, viewport: vp))
        let outBGRA = convert(result.image, to: kCVPixelFormatType_32BGRA)
        let outW = CVPixelBufferGetWidth(outBGRA), outH = CVPixelBufferGetHeight(outBGRA)
        XCTAssertEqual(outW, srcW * 5)
        XCTAssertEqual(outH, srcH * 5)

        // 逐行测量 50% 亮度等值线的亚像素横坐标 x(y)，拟合直线后检查残差均方根误差（RMS）：
        // 旧式覆盖率插值 + 锐化的台阶摆动 RMS > 0.9 px，Eikonal Vector-SDF 矢量重建应保持在亚像素级（< 0.45 px），且过渡带宽度紧致（< 2.5 px）。
        CVPixelBufferLockBaseAddress(outBGRA, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(outBGRA, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(outBGRA)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(outBGRA)

        var ys: [Double] = []
        var xs: [Double] = []
        var widths: [Double] = []
        let mid = 0.5 * (0.08 + 0.95) * 255.0
        for y in 120..<(outH - 120) {
            var crossing: Double?
            var x20: Double?
            var x80: Double?
            for x in 150..<(outW - 150) {
                let v0 = Double(base[y * stride + x * 4 + 1])
                let v1 = Double(base[y * stride + (x + 1) * 4 + 1])
                if crossing == nil, v0 <= mid, v1 > mid {
                    crossing = Double(x) + (mid - v0) / max(1e-6, v1 - v0)
                }
                if x20 == nil, v0 <= 70, v1 > 70 {
                    x20 = Double(x) + (70 - v0) / max(1e-6, v1 - v0)
                }
                if x80 == nil, v0 <= 190, v1 > 190 {
                    x80 = Double(x) + (190 - v0) / max(1e-6, v1 - v0)
                }
            }
            if let crossing {
                ys.append(Double(y))
                xs.append(crossing)
            }
            if let x20, let x80 {
                widths.append(x80 - x20)
            }
        }
        XCTAssertGreaterThan(xs.count, 400)
        let meanY = ys.reduce(0, +) / Double(ys.count)
        let meanX = xs.reduce(0, +) / Double(xs.count)
        var num = 0.0, den = 0.0
        for i in 0..<ys.count {
            num += (ys[i] - meanY) * (xs[i] - meanX)
            den += (ys[i] - meanY) * (ys[i] - meanY)
        }
        let slope = num / den
        var err2 = 0.0
        for i in 0..<ys.count {
            let predicted = meanX + slope * (ys[i] - meanY)
            let diff = xs[i] - predicted
            err2 += diff * diff
        }
        let rms = (err2 / Double(ys.count)).squareRoot()
        let avgWidth = widths.reduce(0, +) / Double(max(1, widths.count))
        XCTAssertLessThan(rms, 0.45, "5× 放大下 1:3 斜向等值线应接近理想直线、无周期波浪台阶（RMS = \(rms) px）")
        XCTAssertLessThan(avgWidth, 2.5, "5× 放大下斜边过渡带应保持约 1 屏幕像素锐度、不糊边（20%..80% 宽度 = \(avgWidth) px）")
    }

    func test_low_contrast_fine_grid_details_next_to_strong_edges_are_not_erased_at_3x_zoom() throws {
        // 复现图表/编辑器场景：高对比度深色曲线（亮度 ~35）紧邻 2px 处有一条浅灰 1px 细网格线（亮度 212，白底 250）。
        // 旧版 4×4 窗口端点搜索会被深色曲线劫持，把浅灰网格线判定为 >0.5 背景整块抹成纯白；新版 straddleGate 必须完整保留细网格线。
        let srcW = 128, srcH = 96
        let bgra = buffer(srcW, srcH, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(bgra, [])
        let base = CVPixelBufferGetBaseAddress(bgra)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(bgra)
        for y in 0..<srcH {
            for x in 0..<srcW {
                let p = base + y * stride + x * 4
                let v: UInt8
                if (44...46).contains(y) {
                    v = 32          // 强对比深色横线
                } else if y == 48 {
                    v = 208         // 距离强边仅 2px 的低对比度浅灰细网格线
                } else {
                    v = 250         // 白底
                }
                p[0] = v; p[1] = v; p[2] = v; p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        let source = convert(bgra, to: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        let upscaler = RemoteDesktopUpscaler()
        let vp = RemoteZoomViewport.State(
            visible: .whole,
            picturePixels: CGSize(width: srcW * 3, height: srcH * 3),
            contentOrigin: .zero,
            contentFraction: CGSize(width: 1, height: 1),
            isPinching: false
        )
        let result = try XCTUnwrap(upscaler.upscaleZoomedImmediate(source, imageRegion: .whole, viewport: vp))
        let outBGRA = convert(result.image, to: kCVPixelFormatType_32BGRA)

        CVPixelBufferLockBaseAddress(outBGRA, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(outBGRA, .readOnly) }
        let outBase = CVPixelBufferGetBaseAddress(outBGRA)!.assumingMemoryBound(to: UInt8.self)
        let outStride = CVPixelBufferGetBytesPerRow(outBGRA)
        let midX = (srcW * 3) / 2
        let whiteBg = Int(outBase[20 * outStride + midX * 4 + 1])
        var gridMin = 255
        for outY in (48 * 3 - 1)...(48 * 3 + 2) {
            gridMin = min(gridMin, Int(outBase[outY * outStride + midX * 4 + 1]))
        }
        XCTAssertGreaterThanOrEqual(whiteBg - gridMin, 24,
                                    "强边旁边的低对比浅灰细网格线在 3× 超分后必须清晰保留，不能被抹成纯白（白底 \(whiteBg)，网格最低值 \(gridMin)）")
    }

    func test_weak_network_low_quality_frames_bypass_whole_frame_sharpening_and_refine_restores_immediately() throws {
        let source = convert(testCard(width: 640, height: 400), to: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let upscaler = RemoteDesktopUpscaler()
        upscaler.setDisplayPixels(width: 960, height: 600)
        upscaler.setNominalStreamSize(width: 1280, height: 800)

        let flaggedFrame = RemoteDesktopFrame(flags: [.lowQuality], codec: .hevc, sequence: 1, captureNanos: 0,
                                              width: 1280, height: 800, parameterSets: [], data: Data([1]))
        let oldHostDownscaledFrame = RemoteDesktopFrame(flags: [], codec: .hevc, sequence: 2, captureNanos: 0,
                                                        width: 640, height: 400, parameterSets: [], data: Data([1]))
        let refineFrame = RemoteDesktopFrame(flags: [.keyframe, .refine, .sidecar], codec: .hevc, sequence: 3,
                                             captureNanos: 0, width: 640, height: 400, parameterSets: [Data([1])], data: Data([1]))

        XCTAssertEqual(upscaler.qualityFactor(for: flaggedFrame, image: source), 0.0)
        XCTAssertEqual(upscaler.qualityFactor(for: oldHostDownscaledFrame, image: source), 0.0,
                       "旧版被控端触发 RemoteStreamScale 降到 1/2 分辨率时也应识别为弱网降采样帧")
        XCTAssertEqual(upscaler.qualityFactor(for: refineFrame, image: source), 1.0,
                       "静止精修帧始终恢复满血超分")

        // 弱网降级帧跳过整帧锐化（包括停稳 settle），避免放大 DCT 块效应。
        XCTAssertTrue(upscaler.process(source, qualityFactor: 0.0, now: 10 * ms) === source)
        XCTAssertNil(upscaler.settle(source, qualityFactor: 0.0))

        // 即使刚经历高速滚动（运动门控冷却中），一旦 `.refine` 精修帧到达必须立即执行超分，不等 8 帧冷却。
        _ = upscaler.process(source, qualityFactor: 1.0, now: 100 * ms)
        XCTAssertTrue(upscaler.process(source, qualityFactor: 1.0, now: 116 * ms) === source, "高速运动帧直通")
        let refinedOut = upscaler.process(source, qualityFactor: 1.0, isRefine: true, now: 125 * ms)
        XCTAssertFalse(refinedOut === source, "精修帧不受运动冷却限制，当场超分")
        XCTAssertEqual(CVPixelBufferGetWidth(refinedOut), 960)
    }
}

private final class Shown: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [UInt32] = []
    var onAppend: (() -> Void)?

    func append(_ value: UInt32) {
        lock.lock()
        list.append(value)
        let notify = onAppend
        lock.unlock()
        notify?()
    }

    var values: [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }
}
