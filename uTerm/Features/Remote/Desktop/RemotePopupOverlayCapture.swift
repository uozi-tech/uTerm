import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 菜单、弹出面板伸出窗口外时，反复截下窗口外的那一块（带透明度），变了就报（见 `RemotePopupOverlay`）。
///
/// 另截而不是把主画面放大一圈：主画面换尺寸要重新登记雷电 RDMA 的表面，名额有限，菜单开开关关很快就用光。
/// 截一次约 28 ms（2026-12-17 实测），菜单开着的这几秒里一直截，收起就停。
nonisolated final class RemotePopupOverlayCapture: @unchecked Sendable {
    private struct Target: Equatable {
        /// 全局坐标。
        var window: CGRect
        var area: CGRect
    }

    /// 建好就不改，两张截图同时用它。
    private struct Range: @unchecked Sendable { let filter: SCContentFilter }

    private static let interval: Duration = .milliseconds(33)

    private let windowID: UInt32
    private let displayFrame: CGRect
    private let pixelScale: CGFloat
    private let onChange: @Sendable (RemotePopupOverlay) -> Void
    private let lock = NSLock()
    private var target: Target?
    private var task: Task<Void, Never>?

    init(windowID: UInt32, displayFrame: CGRect, pixelScale: CGFloat,
         onChange: @escaping @Sendable (RemotePopupOverlay) -> Void) {
        self.windowID = windowID
        self.displayFrame = displayFrame
        self.pixelScale = pixelScale
        self.onChange = onChange
    }

    /// `popups`：伸出去的菜单、面板（全局坐标）；空 = 没有了。
    func update(window: CGRect, popups: [CGRect]) {
        let area = Self.area(window: window, popups: popups)?.intersection(displayFrame)
        lock.withLock {
            guard let area, !area.isNull, area.width >= 1, area.height >= 1 else {
                guard target != nil else { return }
                target = nil
                task?.cancel()
                task = nil
                onChange(.gone)
                return
            }
            target = Target(window: window, area: area.integral)
            if task == nil { task = Task.detached(priority: .userInitiated) { [weak self] in await self?.run() } }
        }
    }

    func stop() { update(window: .zero, popups: []) }

    /// 要截哪一块：只从一边伸出去时就截那一边外面的，从几边伸出去时截整个并集（窗口里面的部分截完清掉）。
    static func area(window: CGRect, popups: [CGRect]) -> CGRect? {
        guard let first = popups.first else { return nil }
        let union = popups.dropFirst().reduce(first) { $0.union($1) }
        let sides = [
            CGRect(x: union.minX, y: union.minY, width: window.minX - union.minX, height: union.height),
            CGRect(x: window.maxX, y: union.minY, width: union.maxX - window.maxX, height: union.height),
            CGRect(x: union.minX, y: union.minY, width: union.width, height: window.minY - union.minY),
            CGRect(x: union.minX, y: window.maxY, width: union.width, height: union.maxY - window.maxY),
        ].filter { $0.size.width > 0 && $0.size.height > 0 }
        return sides.count <= 1 ? sides.first : union
    }

    private func run() async {
        var last: RemotePopupOverlay?
        var range: (target: Target, value: Range)?
        while !Task.isCancelled, let target = lock.withLock({ target }) {
            let started = ContinuousClock.now
            // 截单张时，范围里只有建它那一刻已经在屏幕上的附属窗口：菜单变了要重新建。
            if range?.target != target { range = await makeRange().map { (target, $0) } }
            if let value = range?.value, let overlay = await capture(target, range: value) {
                // 菜单刚弹出时系统的窗口清单里还没有它，截到的是空的：重新建范围再截。不相干的窗口压在旁边也是空的。
                guard overlay.pixels.contains(where: { $0 != 0 }) else {
                    range = nil
                    try? await Task.sleep(until: started + Self.interval, clock: .continuous)
                    continue
                }
                lock.withLock {
                    // 截的这会儿菜单可能收了、换了地方：旧的不报。
                    guard self.target == target, overlay != last else { return }
                    last = overlay
                    onChange(overlay)
                }
            }
            try? await Task.sleep(until: started + Self.interval, clock: .continuous)
        }
    }

    /// 只含这扇窗口和它的附属窗口：别的窗口、桌面都不在里面，露出来的地方是透明的。
    private func makeRange() async -> Range? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == windowID }),
              let display = content.displays.first(where: { $0.frame == displayFrame }) else { return nil }
        return Range(filter: SCContentFilter(display: display, including: [window]))
    }

    private func capture(_ target: Target, range: Range) async -> RemotePopupOverlay? {
        let width = Int((target.area.width * pixelScale).rounded()), height = Int((target.area.height * pixelScale).rounded())
        guard (1...RemotePopupOverlay.maxDimension).contains(width), (1...RemotePopupOverlay.maxDimension).contains(height) else { return nil }
        // 菜单是半透明的玻璃，透明底下按黑底来算，浅色菜单会发灰：浅色外观时再按白底截一张，不透明的地方取它的颜色。
        let isDark = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String == "Dark"
        async let clear = shot(target.area, range: range, width: width, height: height, background: CGColor.clear)
        async let light = isDark ? nil : shot(target.area, range: range, width: width, height: height, background: CGColor.white)
        guard var pixels = await clear else { return nil }
        let solid = await light
        let inside = target.window.intersection(target.area)
        let hidden = inside.isNull ? nil : CGRect(x: (inside.minX - target.area.minX) * pixelScale, y: (inside.minY - target.area.minY) * pixelScale,
                                                  width: inside.width * pixelScale, height: inside.height * pixelScale)
        Self.compose(&pixels, solid: solid, width: width, height: height, hidden: hidden)
        return RemotePopupOverlay(frame: target.area.offsetBy(dx: -target.window.minX, dy: -target.window.minY),
                                  windowSize: target.window.size, pixelWidth: width, pixelHeight: height, pixels: pixels)
    }

    /// `pixels` 里完全不透明的像素换成 `solid` 的颜色；`hidden`（窗口里面，主画面已经有了）清成透明。
    static func compose(_ pixels: inout Data, solid: Data?, width: Int, height: Int, hidden: CGRect?) {
        pixels.withUnsafeMutableBytes { raw in
            let target = raw.bindMemory(to: UInt32.self)
            if let solid, solid.count == raw.count {
                solid.withUnsafeBytes { source in
                    let source = source.bindMemory(to: UInt32.self)
                    for index in 0..<(width * height) where target[index] >> 24 == 0xFF { target[index] = source[index] | 0xFF00_0000 }
                }
            }
            guard let hidden else { return }
            let columns = max(0, Int(hidden.minX))..<min(width, Int(hidden.maxX.rounded()))
            for row in max(0, Int(hidden.minY))..<min(height, Int(hidden.maxY.rounded())) where !columns.isEmpty {
                for column in columns { target[row * width + column] = 0 }
            }
        }
    }

    private func shot(_ area: CGRect, range: Range, width: Int, height: Int, background: CGColor) async -> Data? {
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = area.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.displayP3
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.shouldBeOpaque = false
        configuration.ignoreShadowsDisplay = true
        // 这个属性不持有颜色对象：只能给系统常驻的常量（`CGColor.clear` / `.white`），临时建的会崩。
        configuration.backgroundColor = background
        // 用 `captureImage`：`captureSampleBuffer` 截不到菜单这些附属窗口，给出来是全透明的（2026-12-18，macOS 27.3）。
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: range.filter, configuration: configuration),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        var data = Data(count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                              | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return data
    }
}
