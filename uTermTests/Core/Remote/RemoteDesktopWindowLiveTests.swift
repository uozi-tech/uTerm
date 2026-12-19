import AppKit
import CoreGraphics
import CoreVideo
import XCTest
@testable import uTerm

/// 用真的 ScreenCaptureKit 按窗口采集：测试宿主自己开一个窗口，走生产的 `ScreenCaptureFrameSource`。
///
/// 要屏幕录制授权。测试宿主（开发签名的 uTerm）通常没有，没有就跳过，不弹系统授权框。要跑的话在
/// 「系统设置 › 隐私与安全性 › 录屏与系统录音」里给这份测试构建的 uTerm 打开开关。
@MainActor
final class RemoteDesktopWindowLiveTests: XCTestCase {
    func test_real_window_capture_lists_drops_static_frames_and_reports_resize() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("测试宿主没有屏幕录制授权，跳过真实采集")
        }
        let window = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 400, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "uTerm 窗口采集探针"
        let view = FillView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(600))

        // 1. 列表里有它，带着标题和点尺寸。
        let id = UInt32(window.windowNumber)
        let listed = try XCTUnwrap(RemoteDesktopWindows.list().first { $0.id == id }, "窗口不在可单独看的列表里")
        XCTAssertEqual(listed.title, "uTerm 窗口采集探针")
        XCTAssertEqual(listed.width, 400, accuracy: 1)

        // 2. 采集目标按窗口此刻的位置和所在显示器的倍数来。
        let target = try XCTUnwrap(RemoteDesktopWindows.target(id: id)).display
        XCTAssertEqual(target.windowID, id)
        XCTAssertEqual(target.bounds.width, 400, accuracy: 1)
        let scale = RemoteDesktopWindows.pixelScale(of: target.id)
        XCTAssertEqual(target.pixelWidth, Int((target.bounds.width * scale).rounded()))

        let size = RemoteDesktopGeometry.streamSize(
            displayPixels: CGSize(width: target.pixelWidth, height: target.pixelHeight), maxWidth: 4000, maxHeight: 4000)
        let source = ScreenCaptureFrameSource(display: target, width: size.width, height: size.height, tenBit: false)
        let frames = FrameLog()
        source.observeGeometry { frames.add($0) }
        try await source.start(onFrame: { image, _ in frames.add(image) }, onStop: { _ in })
        defer { source.stop() }

        // 3. 开流就有第一帧，尺寸是要的那个。
        let first = await waitUntil { frames.count >= 1 }
        XCTAssertTrue(first, "开始采集后应有第一帧")
        XCTAssertEqual(frames.lastSize?.width, size.width)
        XCTAssertEqual(frames.lastSize?.height, size.height)

        // 4. 画面不变：系统照样一帧帧地出（每秒几十帧），采集源比对后一张都不该再交。留一点余量给窗口刚出现时的重画。
        try await Task.sleep(for: .milliseconds(700))
        let settled = frames.count
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertLessThanOrEqual(frames.count - settled, 2, "静止 1.5 秒里交出了 \(frames.count - settled) 帧")

        // 5. 内容变了：马上有新帧。
        let beforeChange = frames.count
        view.color = .systemBlue
        view.needsDisplay = true
        let changed = await waitUntil { frames.count > beforeChange }
        XCTAssertTrue(changed, "窗口内容变了应有新帧")

        // 6. 窗口放大：流不断，报来新的范围，占比小于 1（新范围被缩进同一帧）。
        window.setContentSize(NSSize(width: 520, height: 380))
        let resized = await waitUntil { abs((frames.lastGeometry?.bounds.width ?? 0) - 520) <= 1 }
        XCTAssertTrue(resized, "窗口放大后应报新的范围：\(String(describing: frames.lastGeometry))")
        let geometry = try XCTUnwrap(frames.lastGeometry)
        XCTAssertLessThan(min(geometry.contentFraction.width, geometry.contentFraction.height), 0.99)
        XCTAssertEqual(geometry.bounds.width / geometry.bounds.height, window.frame.width / window.frame.height, accuracy: 0.02)
        XCTAssertEqual(frames.lastSize?.width, size.width, "视频帧的尺寸开流后不变")
    }

    /// 附属窗口往左、往下各伸出 1 点（Chrome 的网址气泡）反复出现：交出去的每一帧都该是 1:1 像素、位置不动。
    func test_protruding_child_window_never_blurs_or_shifts_the_picture() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("测试宿主没有屏幕录制授权，跳过真实采集")
        }
        let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 800, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = StripeView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        let bubble = NSWindow(contentRect: NSRect(x: 299, y: 299, width: 200, height: 24),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        bubble.isReleasedWhenClosed = false
        bubble.backgroundColor = .systemBlue
        defer { bubble.close() }
        try await Task.sleep(for: .milliseconds(500))

        let target = try XCTUnwrap(RemoteDesktopWindows.target(id: UInt32(window.windowNumber))).display
        let source = ScreenCaptureFrameSource(display: target, width: target.pixelWidth, height: target.pixelHeight,
                                              tenBit: false, preferRawBGRA: true)
        let sharpness = SharpnessLog()
        try await source.start(onFrame: { image, _ in sharpness.add(image) }, onStop: { _ in })
        defer { source.stop() }
        func run(_ rounds: Int) async throws {
            for _ in 0..<rounds {
                window.addChildWindow(bubble, ordered: .above)
                for _ in 0..<15 { view.nudge(); try await Task.sleep(for: .milliseconds(16)) }
                window.removeChildWindow(bubble)
                bubble.orderOut(nil)
                for _ in 0..<15 { view.nudge(); try await Task.sleep(for: .milliseconds(16)) }
            }
        }
        try await run(8)
        let values = sharpness.values
        print("[crop] 交出 \(values.count) 帧，最低对比 \(values.map(\.contrast).min() ?? -1)，错位 \(values.filter { !$0.aligned }.count) 帧")
        XCTAssertGreaterThan(values.count, 100)
        XCTAssertGreaterThan(values.map(\.contrast).min() ?? 0, 200)
        XCTAssertEqual(values.filter { !$0.aligned }.count, 0)
    }

    /// App 把主窗口藏起来、拿几扇高层级的窗口拼成整屏（2026-12-19 Gemini）：同一路流接着采那一整屏，不停在最后一帧；
    /// 退出后回到窗口自己。会盖住整块屏幕约两秒。
    func test_stream_follows_the_app_into_its_own_full_screen() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("测试宿主没有屏幕录制授权，跳过真实采集")
        }
        let screen = try XCTUnwrap(NSScreen.screens.first).frame
        func window(_ frame: NSRect, _ color: NSColor, level: Int) -> (NSWindow, FillView) {
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.level = NSWindow.Level(level)
            let view = FillView(frame: NSRect(origin: .zero, size: frame.size))
            view.color = color
            window.contentView = view
            return (window, view)
        }
        let (main, _) = window(NSRect(x: 240, y: 240, width: 800, height: 500), .red, level: 0)
        let (backdrop, _) = window(screen, .blue, level: 2)
        let (panel, panelView) = window(screen.insetBy(dx: screen.width / 4, dy: screen.height / 4), .green, level: 3)
        defer { [main, backdrop, panel].forEach { $0.close() } }
        main.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(600))

        let id = UInt32(main.windowNumber)
        let target = try XCTUnwrap(RemoteDesktopWindows.target(id: id)).display
        let source = ScreenCaptureFrameSource(display: target, width: target.pixelWidth, height: target.pixelHeight, tenBit: false,
                                              preferRawBGRA: true)
        let frames = FrameLog()
        source.observeGeometry { frames.add($0) }
        try await source.start(onFrame: { image, _ in frames.add(image) }, onStop: { _ in })
        defer { source.stop() }
        let started = await waitUntil { frames.center == .red }
        XCTAssertTrue(started, "先采到主窗口：\(String(describing: frames.center))")

        backdrop.orderFrontRegardless()
        panel.orderFrontRegardless()
        main.orderOut(nil)
        let entered = await waitUntil { frames.center == .green && abs((frames.lastGeometry?.bounds.width ?? 0) - screen.width) <= 1 }
        XCTAssertTrue(entered, "该换成整屏：中间 \(String(describing: frames.center))，范围 \(String(describing: frames.lastGeometry?.bounds))")
        XCTAssertEqual(try XCTUnwrap(frames.lastGeometry).bounds.height, screen.height, accuracy: 1)
        panelView.color = .yellow
        panelView.needsDisplay = true
        let live = await waitUntil { frames.center == .yellow }
        XCTAssertTrue(live, "整屏里的内容变了要有新画面")

        main.orderFrontRegardless()
        panel.orderOut(nil)
        backdrop.orderOut(nil)
        let left = await waitUntil { frames.center == .red && abs((frames.lastGeometry?.bounds.width ?? 0) - 800) <= 1 }
        XCTAssertTrue(left, "退出后该回到窗口：中间 \(String(describing: frames.center))，范围 \(String(describing: frames.lastGeometry?.bounds))")
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}

private final class FillView: NSView {
    var color = NSColor.systemRed
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

/// 采集队列上记帧数、最后一帧的尺寸、最后一份几何。
private final class FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var size: (width: Int, height: Int)?
    private var geometry: RemoteDesktopFrameGeometry?

    /// 画面正中的颜色（BGRA 的帧才认）。
    enum Color { case red, green, blue, yellow, other }
    private var middle: Color?
    var center: Color? { lock.lock(); defer { lock.unlock() }; return middle }

    private static func center(of image: CVPixelBuffer) -> Color? {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let pixel = base + CVPixelBufferGetHeight(image) / 2 * CVPixelBufferGetBytesPerRow(image) + CVPixelBufferGetWidth(image) / 2 * 4
        switch (pixel[2] > 128, pixel[1] > 128, pixel[0] > 128) {
        case (true, false, false): return .red
        case (false, true, false): return .green
        case (false, false, true): return .blue
        case (true, true, false): return .yellow
        default: return .other
        }
    }

    func add(_ image: CVPixelBuffer) {
        let color = Self.center(of: image)
        lock.lock(); defer { lock.unlock() }
        frames += 1
        middle = color
        size = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
    }

    func add(_ geometry: RemoteDesktopFrameGeometry) {
        lock.lock(); defer { lock.unlock() }
        self.geometry = geometry
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return frames }
    var lastSize: (width: Int, height: Int)? { lock.lock(); defer { lock.unlock() }; return size }
    var lastGeometry: RemoteDesktopFrameGeometry? { lock.lock(); defer { lock.unlock() }; return geometry }
}

/// 1 像素宽的黑白竖条，左上角一块红（量错位）；`nudge` 让右下角一小块变色，好让系统一直出帧。
private final class StripeView: NSView {
    private var tick = 0
    func nudge() { tick += 1; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let scale = window?.backingScaleFactor ?? 2
        NSColor.white.setFill()
        bounds.fill()
        NSColor.black.setFill()
        for column in stride(from: 0, to: bounds.width * scale, by: 2) {
            NSRect(x: column / scale, y: 0, width: 1 / scale, height: bounds.height).fill()
        }
        NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
        NSRect(x: 0, y: bounds.height - 20, width: 20, height: 20).fill()
        (tick % 2 == 0 ? NSColor.systemGreen : NSColor.systemOrange).setFill()
        NSRect(x: bounds.width - 40, y: 0, width: 40, height: 40).fill()
    }
}

private final class SharpnessLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(contrast: Int, aligned: Bool)] = []
    var values: [(contrast: Int, aligned: Bool)] { lock.withLock { entries } }
    func reset() { lock.withLock { entries.removeAll() } }

    /// 10-bit 与 8-bit 的 BGRA 都读绿色分量的高 8 位。
    func add(_ image: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return }
        let row = CVPixelBufferGetBytesPerRow(image)
        let isTenBit = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_ARGB2101010LEPacked
        func green(_ x: Int, _ y: Int) -> Int {
            let word = base.loadUnaligned(fromByteOffset: y * row + x * 4, as: UInt32.self)
            return isTenBit ? Int((word >> 12) & 0xFF) : Int((word >> 8) & 0xFF)
        }
        let middle = CVPixelBufferGetHeight(image) / 2
        let contrast = (600..<1400).reduce(0) { $0 + abs(green($1, middle) - green($1 + 1, middle)) } / 800
        // 红块正好 40 像素宽：第 39 列是红（绿色低），第 40 列是竖条的黑、第 41 列是白。
        let aligned = green(38, 10) < 120 && green(39, 10) < 120 && green(41, 10) > 200
        lock.withLock { entries.append((contrast, aligned)) }
    }
}
