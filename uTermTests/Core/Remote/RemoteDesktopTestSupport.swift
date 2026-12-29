import CoreGraphics
import CoreVideo
import Foundation
import os
import XCTest
@testable import uTerm

/// 远程桌面测试夹具：合成画面、合成采集源、输入记录器、像素抽样。
/// 屏幕录制与事件注入在测试进程里没有授权，所以采集与注入两端换成这些，其余全走生产代码。
enum RemoteDesktopFixture {
    /// 一张 4:2:0 视频范围的合成画面：4×4 色块网格（每块的 Y / Cb / Cr 由 `seed` 决定），
    /// `detail` 时再叠上类似文字的细线（压力场景，用于读数）。
    /// `window`（按宽高的比例）：只有这块区域按 `seed` 画，其余按 `background` 画——像真实桌面那样只有一个窗口在变。
    static func makeFrame(width: Int, height: Int, seed: Int, detail: Bool = false,
                          window: CGRect? = nil, background: Int = 0) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes as CFDictionary, &buffer)
        precondition(status == kCVReturnSuccess, "CVPixelBufferCreate \(status)")
        let image = buffer!
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1)!.assumingMemoryBound(to: UInt8.self)
        let area = window.map {
            (x0: Int($0.minX * Double(width)), x1: Int($0.maxX * Double(width)),
             y0: Int($0.minY * Double(height)), y1: Int($0.maxY * Double(height)))
        }
        func seedAt(x: Int, y: Int) -> Int {
            guard let area else { return seed }
            return x >= area.x0 && x < area.x1 && y >= area.y0 && y < area.y1 ? seed : background
        }
        // 一整张只有十来种行：同一种只逐像素算一次，其余整行复制。Debug 下逐行都算，一张 2852×1070 要几百毫秒，
        // 采集源换尺寸后的第一帧迟迟出不来，按固定时间等它的用例就红了。
        struct RowKind: Hashable { let block: Int; let inWindow: Bool; let ruled: Bool }
        func kind(of y: Int) -> RowKind {
            RowKind(block: y * 4 / height, inWindow: area.map { y >= $0.y0 && y < $0.y1 } ?? true, ruled: detail && y % 14 == 3)
        }
        var lumaRows: [RowKind: Int] = [:]
        for y in 0..<height {
            if let same = lumaRows.updateValue(y, forKey: kind(of: y)) {
                memcpy(luma + y * lumaStride, luma + same * lumaStride, width)
                continue
            }
            for x in 0..<width {
                let seed = seedAt(x: x, y: y)
                let block = (y * 4 / height) * 4 + (x * 4 / width)
                var value = Int(lumaValue(block: block, seed: seed))
                if detail, (x + seed * 3) % 9 == 0 || (y % 14 == 3 && (x / 5 + seed) % 3 != 0) {
                    value = value > 128 ? 30 : 220
                }
                luma[y * lumaStride + x] = UInt8(value)
            }
        }
        var chromaRows: [RowKind: Int] = [:]
        for y in 0..<(height / 2) {
            if let same = chromaRows.updateValue(y, forKey: kind(of: y * 2)) {
                memcpy(chroma + y * chromaStride, chroma + same * chromaStride, width / 2 * 2)
                continue
            }
            for x in 0..<(width / 2) {
                let block = (y * 2 * 4 / height) * 4 + (x * 2 * 4 / width)
                let (cb, cr) = chromaValue(block: block, seed: seedAt(x: x * 2, y: y * 2))
                chroma[y * chromaStride + x * 2] = cb
                chroma[y * chromaStride + x * 2 + 1] = cr
            }
        }
        return image
    }

    static func lumaValue(block: Int, seed: Int) -> UInt8 {
        UInt8(32 + (block * 37 + seed * 53) % 180)
    }

    static func chromaValue(block: Int, seed: Int) -> (UInt8, UInt8) {
        (UInt8(80 + (block * 23 + seed * 7) % 96), UInt8(80 + (block * 41 + seed * 13) % 96))
    }

    /// 读亮度平面上一点，换算到 8-bit 刻度：解码器按码流位深出画面，Main10 是 x420（16 位存、高 10 位有效）。
    /// 调用方负责锁住 base address。
    static func lumaReader(_ image: CVPixelBuffer) -> (_ x: Int, _ y: Int) -> Double {
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!
        let format = CVPixelBufferGetPixelFormatType(image)
        if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange {
            return { x, y in Double(base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)[x]) / 256 }
        }
        let luma = base.assumingMemoryBound(to: UInt8.self)
        return { x, y in Double(luma[y * stride + x]) }
    }

    /// 每个色块中心区域（避开块边缘的振铃）的平均 Y，用于比对解码结果。
    static func blockLuma(_ image: CVPixelBuffer) -> [Double] {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let luma = lumaReader(image)
        var result: [Double] = []
        for block in 0..<16 {
            let bx = block % 4, by = block / 4
            let x0 = bx * width / 4 + width / 16, x1 = (bx + 1) * width / 4 - width / 16
            let y0 = by * height / 4 + height / 16, y1 = (by + 1) * height / 4 - height / 16
            var sum = 0.0, count = 0
            for y in Swift.stride(from: y0, to: y1, by: 2) {
                for x in Swift.stride(from: x0, to: x1, by: 2) {
                    sum += luma(x, y)
                    count += 1
                }
            }
            result.append(sum / Double(max(1, count)))
        }
        return result
    }

    /// 两张同尺寸 4:2:0 画面的亮度 PSNR（dB）。
    static func lumaPSNR(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        let width = CVPixelBufferGetWidthOfPlane(a, 0), height = CVPixelBufferGetHeightOfPlane(a, 0)
        let pa = lumaReader(a), pb = lumaReader(b)
        var squared = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let d = pa(x, y) - pb(x, y)
                squared += d * d
            }
        }
        let mse = squared / Double(width * height)
        return mse == 0 ? 99 : 10 * log10(255 * 255 / mse)
    }

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }
}

/// 合成画面怎么变（弱网矩阵用）。真实使用里多数时候只有一小块在变；满屏每帧都变是压力上限。
nonisolated enum SyntheticContent: String, CaseIterable, Sendable {
    /// 每帧满屏变化（滚动整页、播视频），30 fps。
    case fullScreen = "full"
    /// 终端里打字：静止桌面上一块深色文字区，一个字一个字出现，光标跟着走；每秒 10 个字。
    case typing
    /// 一个窗格（约四成屏幕）里的文字匀速往上滚，其余不动；30 fps。
    case scroll
    /// 屏幕一角约 4% 的区域整块变化（进度动画、小窗视频），30 fps。
    case smallArea = "area"

    /// 出帧节奏：打字是每秒 10 个字，其余按 30 fps。
    var fps: Int { self == .typing ? 10 : 30 }
}

/// 局部变化的画面：一张静止底图，每帧复制一份、只改一小块。
///
/// 每帧现场生成（Debug 下改一小块只要几毫秒）；滚动窗格事先画好一条比窗格高出一个循环周期的亮度条，
/// 每帧按偏移整行拷贝，循环处严丝合缝（周期是行高的整数倍）。
final class LocalChangeRenderer: @unchecked Sendable {
    let content: SyntheticContent
    let width: Int
    let height: Int
    private let base: CVPixelBuffer

    // 打字
    private let cellWidth: Int
    private let cellHeight: Int
    private let textColumns = 60
    private let textLines = 8
    private let textOrigin: (x: Int, y: Int)

    // 滚动
    private let pane: (x: Int, y: Int, w: Int, h: Int)
    private let rowHeight: Int
    private let scrollStep: Int
    private let scrollPeriodRows = 12
    private var strip: [UInt8] = []

    // 小区域
    private let area: (x: Int, y: Int, w: Int, h: Int)

    init(content: SyntheticContent, width: Int, height: Int) {
        self.content = content
        self.width = width
        self.height = height
        cellWidth = max(4, width / 160) / 2 * 2
        cellHeight = cellWidth * 2
        textOrigin = (width / 10 / 2 * 2, height / 4 / 2 * 2)
        pane = (width * 12 / 100 / 2 * 2, height * 12 / 100 / 2 * 2, width * 55 / 100 / 2 * 2, height * 70 / 100 / 2 * 2)
        rowHeight = max(10, height / 60 / 5 * 5)
        scrollStep = rowHeight / 5
        area = (width * 72 / 100 / 2 * 2, height * 8 / 100 / 2 * 2, width * 20 / 100 / 2 * 2, height * 20 / 100 / 2 * 2)
        base = RemoteDesktopFixture.makeFrame(width: width, height: height, seed: 1000, detail: true)
        switch content {
        case .typing:
            fill(base, x: textOrigin.x - cellWidth, y: textOrigin.y - cellHeight / 2,
                 w: (textColumns + 2) * cellWidth, h: textLines * cellHeight * 3 / 2 + cellHeight, luma: 28)
        case .scroll:
            buildStrip()
        default:
            break
        }
    }

    /// 第 `index` 帧（从 0 起）。
    func frame(_ index: Int) -> CVPixelBuffer {
        let image = copy(base)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        switch content {
        case .fullScreen:
            preconditionFailure("满屏变化走 SyntheticFrameSource.prepareCycle")
        case .typing:
            let typed = index % (textColumns * textLines) + 1
            for i in 0..<typed { drawGlyph(i, luma: luma, stride: stride) }
            // 光标：下一个字的位置一个实心块。
            let (cx, cy) = cellOrigin(typed)
            for y in cy..<(cy + cellHeight) { for x in cx..<(cx + cellWidth) { luma[y * stride + x] = 170 } }
        case .scroll:
            let offset = (index % (scrollPeriodRows * rowHeight / scrollStep)) * scrollStep
            strip.withUnsafeBufferPointer { source in
                for row in 0..<pane.h {
                    let from = source.baseAddress! + (row + offset) * pane.w
                    (luma + (pane.y + row) * stride + pane.x).update(from: from, count: pane.w)
                }
            }
        case .smallArea:
            for y in 0..<area.h {
                for x in 0..<area.w {
                    let cell = ((x + index * 5) / 6) &* 31 ^ ((y + index * 3) / 6) &* 17
                    luma[(area.y + y) * stride + area.x + x] = UInt8(40 + (cell &+ index * 7) % 170)
                }
            }
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
            let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<(area.h / 2) {
                for x in 0..<(area.w / 2) {
                    let at = (area.y / 2 + y) * chromaStride + (area.x / 2 + x) * 2
                    chroma[at] = UInt8(90 + (index * 7 + x / 4) % 60)
                    chroma[at + 1] = UInt8(90 + (index * 11 + y / 4) % 60)
                }
            }
        }
        return image
    }

    private func cellOrigin(_ i: Int) -> (Int, Int) {
        let i = i % (textColumns * textLines)
        return (textOrigin.x + (i % textColumns) * cellWidth, textOrigin.y + (i / textColumns) * cellHeight * 3 / 2)
    }

    /// 第 `i` 个字：3×5 点阵，笔画由 `i` 决定；每 7 个左右有一个空格。
    private func drawGlyph(_ i: Int, luma: UnsafeMutablePointer<UInt8>, stride: Int) {
        let bits = Self.glyphBits(i)
        guard bits != 0 else { return }
        let (ox, oy) = cellOrigin(i)
        for gy in 1..<(cellHeight - 1) {
            for gx in 1..<(cellWidth - 1) where bits >> ((gy * 5 / cellHeight) * 3 + gx * 3 / cellWidth) & 1 == 1 {
                luma[(oy + gy) * stride + ox + gx] = 215
            }
        }
    }

    private static func glyphBits(_ i: Int) -> Int {
        let hash = (UInt64(i) &+ 1) &* 0x9E37_79B9_7F4A_7C15
        if hash >> 59 % 7 == 0 { return 0 }
        return Int(truncatingIfNeeded: hash >> 20) & 0x7FFF | 0x2
    }

    /// 滚动窗格的亮度条：窗格高 + 一个周期，第 r 行文字的内容只看 r 对周期取模，循环无缝。
    private func buildStrip() {
        let period = scrollPeriodRows * rowHeight
        let total = pane.h + period
        let glyphWidth = max(4, rowHeight * 2 / 5)
        strip = [UInt8](repeating: 28, count: pane.w * total)
        for y in 0..<total {
            let textRow = (y / rowHeight) % scrollPeriodRows
            let inRow = y % rowHeight
            guard inRow >= 2, inRow < rowHeight - 2 else { continue }
            let length = 20 + (textRow * 37) % 50
            for x in 0..<pane.w {
                let column = x / glyphWidth
                guard column < length else { break }
                let bits = Self.glyphBits(textRow * 97 + column)
                let gx = (x % glyphWidth) * 3 / glyphWidth, gy = (inRow - 2) * 5 / (rowHeight - 4)
                if bits >> (gy * 3 + gx) & 1 == 1 { strip[y * pane.w + x] = 205 }
            }
        }
    }

    private func fill(_ image: CVPixelBuffer, x: Int, y: Int, w: Int, h: Int, luma value: UInt8) {
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        for row in max(0, y)..<min(height, y + h) {
            (luma + row * stride + max(0, x)).update(repeating: value, count: min(width, x + w) - max(0, x))
        }
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(image, 1)!.assumingMemoryBound(to: UInt8.self)
        for row in max(0, y / 2)..<min(height / 2, (y + h) / 2) {
            (chroma + row * chromaStride + max(0, x) / 2 * 2).update(repeating: 128, count: (min(width, x + w) - max(0, x)) / 2 * 2)
        }
    }

    private func copy(_ source: CVPixelBuffer) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes as CFDictionary, &buffer)
        precondition(status == kCVReturnSuccess, "CVPixelBufferCreate \(status)")
        let image = buffer!
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(image, [])
        defer {
            CVPixelBufferUnlockBaseAddress(image, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        for plane in 0..<2 {
            let rows = CVPixelBufferGetHeightOfPlane(source, plane)
            let from = CVPixelBufferGetBaseAddressOfPlane(source, plane)!
            let to = CVPixelBufferGetBaseAddressOfPlane(image, plane)!
            let fromStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let toStride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let bytes = min(fromStride, toStride)
            for row in 0..<rows { (to + row * toStride).copyMemory(from: from + row * fromStride, byteCount: bytes) }
        }
        return image
    }
}

/// 合成采集源：按需（`emit`）或按定时器出帧，模拟 ScreenCaptureKit「有变化才出帧」的行为。
final class SyntheticFrameSource: RemoteDesktopFrameSource, @unchecked Sendable {
    /// 出的画面的像素数。`retarget` 会换（原地换尺寸）。
    var width: Int { lock.lock(); defer { lock.unlock() }; return size.width }
    var height: Int { lock.lock(); defer { lock.unlock() }; return size.height }
    private var size: (width: Int, height: Int)
    let detail: Bool
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "test.synthetic.capture", qos: .userInteractive)
    private var onFrame: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
    private var onStop: (@Sendable (Error?) -> Void)?
    private var timer: DispatchSourceTimer?
    private var seed = 0
    private(set) var started = false
    private(set) var stopped = false
    /// 已经交出去的帧的 seed（按顺序）。
    private(set) var emitted: [Int] = []
    /// 设了它，精修时来源换给一张这个 seed 的画面（模拟「运动帧快缩、精修用 Lanczos 重缩」）。
    var refinedSeed: Int? {
        get { lock.lock(); defer { lock.unlock() }; return _refinedSeed }
        set { lock.lock(); _refinedSeed = newValue; lock.unlock() }
    }
    private var _refinedSeed: Int?
    /// 精修时来源被问了几次。
    private(set) var refinedRequests = 0
    /// 定时器出过几帧（`run` / `play`；每帧都是新画面）。
    private var ticks = 0
    var produced: Int { lock.lock(); defer { lock.unlock() }; return ticks }
    private var local: LocalChangeRenderer?

    init(width: Int, height: Int, detail: Bool = false) {
        size = (width, height)
        self.detail = detail
    }

    /// 被原地换过几次尺寸，换成了多大。
    private var retargets: [(width: Int, height: Int)] = []
    var retargetedSizes: [(width: Int, height: Int)] { lock.lock(); defer { lock.unlock() }; return retargets }

    /// 和 ScreenCaptureKit 一样：换好之后的帧是新尺寸的，并且马上出一张。按旧尺寸备好的那组画面作废。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {
        lock.lock()
        size = (width, height)
        retargets.append((width, height))
        cycle = []
        lock.unlock()
        queue.async { self.emit() }
    }

    func start(onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws {
        install(onFrame, onStop: onStop)
        // 与 ScreenCaptureKit 一样：开始采集后立刻交出第一张完整画面。
        emit()
    }

    private func install(_ handler: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
                         onStop: @escaping @Sendable (Error?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        onFrame = handler
        self.onStop = onStop
        started = true
    }

    private var onGeometry: (@Sendable (RemoteDesktopFrameGeometry) -> Void)?

    func observeGeometry(_ handler: @escaping @Sendable (RemoteDesktopFrameGeometry) -> Void) {
        lock.lock(); defer { lock.unlock() }
        onGeometry = handler
    }

    private var onPopups: (@Sendable (RemotePopupOverlay) -> Void)?

    func observePopups(_ handler: @escaping @Sendable (RemotePopupOverlay) -> Void) {
        lock.withLock { onPopups = handler }
    }

    var observesPopups: Bool { lock.withLock { onPopups != nil } }

    /// 模拟菜单伸出了窗口。
    func report(_ popups: RemotePopupOverlay) {
        let handler = lock.withLock { onPopups }
        queue.sync { handler?(popups) }
    }

    /// 主控端报来的「看得见的那一块」（按顺序；nil = 回到整块）。
    private var regionRequests: [RemoteDesktopRegion?] = []
    var requestedRegions: [RemoteDesktopRegion?] { lock.lock(); defer { lock.unlock() }; return regionRequests }
    /// 设了它，之后 `emit` 出的帧都标成只画了这一块（模拟来源按区域取画面）。
    var emittedRegion: RemoteDesktopRegion? {
        get { lock.lock(); defer { lock.unlock() }; return _emittedRegion }
        set { lock.lock(); _emittedRegion = newValue; lock.unlock() }
    }
    private var _emittedRegion: RemoteDesktopRegion?

    func setRegion(_ visible: RemoteDesktopRegion?) {
        lock.lock(); regionRequests.append(visible); lock.unlock()
    }

    /// 有没有人订了几何（只看一个窗口的流才订）。
    var observesGeometry: Bool { lock.lock(); defer { lock.unlock() }; return onGeometry != nil }

    /// 模拟按窗口采集时系统报来的新范围（窗口挪了、改了大小、菜单伸出窗口）。
    func report(_ geometry: RemoteDesktopFrameGeometry) {
        lock.lock(); let handler = onGeometry; lock.unlock()
        queue.sync { handler?(geometry) }
    }

    func simulateCaptureStop() {
        lock.lock(); let handler = onStop; lock.unlock()
        handler?(nil)
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        onFrame = nil
        onStop = nil
        timer?.cancel()
        timer = nil
    }

    var isStarted: Bool { lock.lock(); defer { lock.unlock() }; return started && !stopped }

    func refinedImage(of frame: CVPixelBuffer) -> CVPixelBuffer? {
        lock.lock()
        refinedRequests += 1
        let seed = _refinedSeed
        lock.unlock()
        return seed.map { RemoteDesktopFixture.makeFrame(width: width, height: height, seed: $0, detail: detail) }
    }

    /// 出一帧（新画面）。
    @discardableResult
    func emit() -> Int {
        lock.lock()
        seed += 1
        let current = seed
        let handler = onFrame
        let region = _emittedRegion
        emitted.append(current)
        lock.unlock()
        let image = RemoteDesktopFixture.makeFrame(width: width, height: height, seed: current, detail: detail)
        RemoteFrameRegionTag.set(region, on: image)
        handler?(image, DispatchTime.now().uptimeNanoseconds)
        return current
    }

    /// 预先生成的一组画面（Debug 下逐像素生成一张 1856×1206 要上百毫秒，现场生成会让采集源自己成为瓶颈）。
    private var cycle: [CVPixelBuffer] = []
    private var cycleIndex = 0

    /// `window`：只让这块区域变（其余保持最后一次 `emit` 的画面），见 `RemoteDesktopFixture.makeFrame`。
    func prepareCycle(count: Int, window: CGRect? = nil) {
        lock.lock(); let background = seed; lock.unlock()
        let frames = (0..<count).map {
            RemoteDesktopFixture.makeFrame(width: width, height: height, seed: 1000 + $0, detail: detail,
                                           window: window, background: background)
        }
        lock.lock(); cycle = frames; lock.unlock()
    }

    /// 按帧率连续出帧（画面每帧都变，等同滚动 / 播放视频的压力场景）。用 `prepareCycle` 备好的画面轮流出。
    func run(fps: Int) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let handler = self.onFrame
            let frames = self.cycle
            let local = self.local
            let tick = self.ticks
            self.ticks += 1
            self.cycleIndex = frames.isEmpty ? 0 : (self.cycleIndex + 1) % frames.count
            let index = self.cycleIndex
            self.lock.unlock()
            if let local {
                handler?(local.frame(tick), DispatchTime.now().uptimeNanoseconds)
                return
            }
            guard !frames.isEmpty else {
                self.emit()
                return
            }
            handler?(frames[index], DispatchTime.now().uptimeNanoseconds)
        }
        lock.lock()
        self.timer?.cancel()
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    /// 外部直接注入一帧（交互打字回显、光标闪烁、自定义滚动实验用）。
    func emitFrame(_ image: CVPixelBuffer, captureNanos: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        let handler = onFrame
        let region = _emittedRegion
        ticks += 1
        lock.unlock()
        RemoteFrameRegionTag.set(region, on: image)
        handler?(image, captureNanos)
    }

    func pause() {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }

    /// 按 `content` 的方式与节奏连续出帧。满屏变化同 `prepareCycle(count: 12)` + `run(fps: 30)`。
    func play(_ content: SyntheticContent) {
        if content == .fullScreen {
            prepareCycle(count: 12)
        } else {
            let renderer = LocalChangeRenderer(content: content, width: width, height: height)
            lock.lock(); local = renderer; lock.unlock()
        }
        run(fps: content.fps)
    }
}

/// 内存里的 Mac 剪贴板（替代 `NSPasteboard.general`，测试不碰真实剪贴板）。
final class FakeClipboard: RemoteDesktopClipboardSource, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var content: String?

    var changeCount: Int { lock.lock(); defer { lock.unlock() }; return count }

    /// 读文字要卡多久（模拟接力来的内容：系统去别的设备取，取不到要等超时）。
    var readDelay: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return _readDelay }
        set { lock.lock(); _readDelay = newValue; lock.unlock() }
    }
    private var _readDelay: TimeInterval = 0
    /// 读过几次文字。
    private(set) var reads = 0

    func text() -> String? {
        let delay = readDelay
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return content
    }

    /// 模拟 Mac 上的一次拷贝；nil = 拷贝了不是文字的东西（图片、文件）。
    func copy(_ text: String?) {
        lock.lock(); count += 1; content = text; lock.unlock()
    }
}

/// 记录注入的输入（替代 CGEvent）。粘贴像生产一样先写剪贴板（给了 `clipboard` 时）。
final class RecordingInputSink: RemoteDesktopInputSink, @unchecked Sendable {
    private let clipboard: FakeClipboard?
    private let lock = NSLock()
    private var inputs: [RemoteDesktopInput] = []
    private var pastes: [RemoteDesktopPaste] = []
    private var releases = 0
    private var injectCallback: (@Sendable (RemoteDesktopInput) -> Void)?

    var onInject: (@Sendable (RemoteDesktopInput) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return injectCallback }
        set { lock.lock(); injectCallback = newValue; lock.unlock() }
    }

    func inject(_ input: RemoteDesktopInput) {
        lock.lock()
        inputs.append(input)
        let callback = injectCallback
        lock.unlock()
        callback?(input)
    }

    private var reachValue: CGRect?
    var reach: CGRect? { lock.withLock { reachValue } }
    func updateReach(_ reach: CGRect?) { lock.withLock { reachValue = reach } }

    init(clipboard: FakeClipboard? = nil) {
        self.clipboard = clipboard
    }

    func paste(_ content: RemoteDesktopPaste) {
        switch content {
        case .text(let text): clipboard?.copy(text)
        case .png, .jpeg: clipboard?.copy(nil)
        }
        lock.lock(); pastes.append(content); lock.unlock()
    }

    private var pasteKeys = 0

    /// 只按 ⌘V（剪贴板已经放好）的次数。
    var pasteKeyPresses: Int { lock.withLock { pasteKeys } }
    func pressPaste() { lock.withLock { pasteKeys += 1 } }
    func globalPoint(x: Float, y: Float) -> CGPoint? { CGPoint(x: CGFloat(x) * 1000, y: CGFloat(y) * 1000) }

    private var files: [URL] = []

    func pasteFile(at url: URL) {
        clipboard?.copy(nil)
        lock.lock(); files.append(url); lock.unlock()
    }

    /// 贴过来的文件（已经落在本机的位置）。
    var pastedFiles: [URL] {
        lock.lock(); defer { lock.unlock() }
        return files
    }

    func releaseButtons() {
        lock.lock(); releases += 1; lock.unlock()
    }

    private var pointer: CGPoint?

    /// 不为 nil = 这个落点自己管指针（按进程投递），主控端的指针跟着它走。
    var virtualPointer: CGPoint? {
        lock.lock(); defer { lock.unlock() }
        return pointer
    }

    func setVirtualPointer(_ point: CGPoint?) {
        lock.lock(); pointer = point; lock.unlock()
    }

    private var boundsUpdates: [CGRect] = []

    func updateBounds(_ bounds: CGRect) {
        lock.lock(); boundsUpdates.append(bounds); lock.unlock()
    }

    /// 只看一个窗口时发送端报来的范围（按顺序）。
    var allBounds: [CGRect] { lock.lock(); defer { lock.unlock() }; return boundsUpdates }

    var releaseCount: Int { lock.lock(); defer { lock.unlock() }; return releases }
    var all: [RemoteDesktopInput] { lock.lock(); defer { lock.unlock() }; return inputs }
    var allPastes: [RemoteDesktopPaste] { lock.lock(); defer { lock.unlock() }; return pastes }
}

/// 合成的系统声音：每 10 ms 出一块（与 SCK 的节拍相近），可切成静音。
final class SyntheticAudioSource: RemoteAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "test.audio.source")
    private var timer: DispatchSourceTimer?
    private var onSamples: (@Sendable ([Float], UInt64) -> Void)?
    private var frame = 0
    private var silent = false
    private(set) var started = false
    private(set) var stopped = false

    func setSilent(_ value: Bool) { lock.lock(); silent = value; lock.unlock() }

    func start(onSamples: @escaping @Sendable ([Float], UInt64) -> Void,
               onStop: @escaping @Sendable (Error?) -> Void) async throws {
        begin(onSamples)
    }

    private func begin(_ onSamples: @escaping @Sendable ([Float], UInt64) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.lock()
        self.onSamples = onSamples
        started = true
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    private func tick() {
        lock.lock()
        let handler = onSamples
        let quiet = silent
        let start = frame
        frame += 480
        lock.unlock()
        var samples = [Float](repeating: 0, count: 960)
        if !quiet {
            for index in 0..<480 {
                let value = Float(sin(Double(start + index) * 2 * .pi * 440 / 48_000)) * 0.5
                samples[2 * index] = value
                samples[2 * index + 1] = value
            }
        }
        handler?(samples, DispatchTime.now().uptimeNanoseconds &- 10_000_000)
    }

    func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        onSamples = nil
        stopped = true
        lock.unlock()
    }
}

/// 手机端的假扬声器：不出声，只记下有没有在放、把取样的回调留给用例自己拉。
@MainActor
final class SilentAudioOutput: RemoteAudioOutput {
    var onInterrupted: ((String) -> Void)?
    private(set) var isPlaying = false
    /// 用例按帧数拉一段交错采样。
    private(set) var pull: (@Sendable (Int) -> [Float])?

    /// 设了就模拟手机上的声音打不开（通话中 `AVAudioSession.setActive` 抛错）。
    var startError: Error?

    func start(pull: @escaping @Sendable (UnsafeMutableBufferPointer<Float>, Int) -> Void) throws {
        if let startError { throw startError }
        isPlaying = true
        self.pull = { frames in
            var samples = [Float](repeating: 0, count: frames * Int(RemoteAudioPolicy.channels))
            samples.withUnsafeMutableBufferPointer { pull($0, frames) }
            return samples
        }
    }

    func stop() {
        isPlaying = false
        pull = nil
    }
}

nonisolated final class FakeTouchSink: RemoteNativeTouchSink, @unchecked Sendable {
    struct State {
        var frames: [RemoteTouchFrame] = []
        var displays: Set<UInt32> = []
        var releases = 0
        var closed = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let onClosed: @Sendable () -> Void
    init(onClosed: @escaping @Sendable () -> Void) { self.onClosed = onClosed }
    func send(_ frame: RemoteTouchFrame, display: UInt32) {
        state.withLock {
            $0.frames.append(frame)
            $0.displays.insert(display)
        }
    }
    func releaseAll() { state.withLock { $0.releases += 1 } }
    func close() { state.withLock { $0.closed = true } }
}

/// 一个可变的「Mac 环境」：开关与授权可在用例里随时改。
@MainActor
final class FakeDesktopMac {
    /// 假装的屏幕共享：开没开、登录密码、登录成功后建的通道。
    var screenSharing = true
    static let loginPassword = "test-login"
    private(set) var touchSinks: [FakeTouchSink] = []

    private func openNativeTouch(password: String?, onClosed: @escaping @Sendable () -> Void) -> RemoteNativeTouchOpening {
        guard screenSharing else { return .failed(.sharingOff) }
        guard let password else { return .failed(.needsPassword) }
        guard password == Self.loginPassword else { return .failed(.rejected) }
        let sink = FakeTouchSink(onClosed: onClosed)
        touchSinks.append(sink)
        return .opened(sink)
    }

    var audioEnabled = true
    private(set) var audioSources: [SyntheticAudioSource] = []
    /// 每次开声音要的是不是只有窗口所属 App 的。
    private(set) var audioRequests: [Bool] = []
    /// 假装的窗口红绿灯（相对窗口左上角）。可在开流前设，也可经 `windowChromeButtons` 动态改。
    var windowButtons: [CGRect]? {
        get { windowChromeButtons.withLock { $0 } }
        set { windowChromeButtons.withLock { $0 = newValue } }
    }
    let windowChromeButtons = OSAllocatedUnfairLock<[CGRect]?>(initialState: nil)
    /// 假装的窗口 `AXFullScreen` 属性（nil = 未读到 / 退回几何判断）。
    let windowAXFullScreen = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    /// 被远控请求切换过原生全屏的窗口号（按顺序）。
    private(set) var toggledFullScreenWindows: [UInt32] = []
    /// 为 true 时每次 `toggleWindowFullScreen` 自动翻转 `windowAXFullScreen`（测试端到端全屏刷新）。
    var toggleFullScreenFlipsAXState = false
    /// 假装的窗口缩略图（回的时候后面接上要的像素数）。要在 `environment()` 之前设。
    var windowThumbnails: [UInt32: Data] = [:]
    /// 头几次读不到（窗口正在被挪动）。
    let windowButtonMisses = OSAllocatedUnfairLock(initialState: 0)
    var latestAudioSource: SyntheticAudioSource? { audioSources.last }
    var enabled = true
    var thermalState: ProcessInfo.ThermalState = .nominal
    var screenAuthorized = true
    var canControl = true
    var unlockEnabled = true
    let screen = FakeScreenController()
    let display = RemoteDesktopDisplay(id: 7, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                       pixelWidth: 3024, pixelHeight: 1964)
    /// 第二块显示器（外接 1080p，放在主显示器右边）。只在 `hasSecondDisplay` 时报给主控端。
    let secondDisplay = RemoteDesktopDisplay(id: 9, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
                                             pixelWidth: 1920, pixelHeight: 1080)
    var hasSecondDisplay = false
    /// 设了就模拟无显示器的 Mac：叫醒主显示器（7）时系统把它换成这块新号的屏，之后只报这块。
    var displayAfterWake: RemoteDesktopDisplay?
    private var mainReplaced = false
    /// 不经叫醒、直接把主显示器换成 `displayAfterWake`（人开远程桌面时远控进程建了 2 倍的虚拟屏）。
    func replaceMainDisplay() { mainReplaced = true }
    /// 光标此刻的样子（nil = 不报形状）。
    var cursorShape: RemoteDesktopCursorImage?
    /// 取了几次图（指纹没变就不该取）。
    private(set) var cursorImageReads = 0
    /// 每次开流用的是哪块显示器。
    private(set) var openedDisplays: [UInt32] = []
    /// 能单独看的窗口：号 → 位置（全局坐标，点）。按 2 倍屏算像素。
    var windows: [(id: UInt32, app: String, title: String, bounds: CGRect)] = []
    var windowsOnOtherSpaces: Set<UInt32> = []
    /// 假装的 App 图标（键是 App 名）。
    var windowIcons: [String: Data] = [:]
    /// 装着的 App、假装的图标（键是 App 的 id）。
    var apps: [RemoteDesktopApp] = []
    var appIcons: [String: Data] = [:]
    /// 打开某个 App 时出来的窗口；没写的 App 打开后没有窗口。
    var windowsOnLaunch: [String: (id: UInt32, app: String, title: String, bounds: CGRect)] = [:]
    /// 设了就让打开 App 失败。
    var launchFailure: (any Error)?
    /// 打开 App 到窗口出来要多久。
    var launchDelay: Duration = .zero
    /// 每次打开的 App 和要不要激活（按顺序）。
    private(set) var launchedApps: [(id: String, activate: Bool)] = []
    /// 每次开流采的是哪个窗口（nil = 整块显示器）。
    private(set) var openedWindows: [UInt32?] = []
    /// 被提到最前的窗口（按顺序）。
    private(set) var raisedWindows: [UInt32] = []
    /// 没激活 App、只在自家窗口堆里提上来的（输入按进程投递时开流前做的）。
    private(set) var surfacedWindows: [UInt32] = []
    /// 每次建输入落点时主控端要没要「独立键鼠」。
    private(set) var independentInputs: [Bool] = []
    /// 这台 Mac 建不建得了按进程投递的落点（系统里找不到私有接口时建不了）。
    var canDeliverToWindow = true
    /// 这些窗口的 App 此刻不在最前（别的 App 到前面来了）。提一次就回到最前。
    var windowsBehind: Set<UInt32> = []
    /// 被调过大小的窗口和要的尺寸、被还原的窗口和位置（按顺序）。
    private(set) var fittedWindows: [(id: UInt32, size: CGSize)] = []
    private(set) var restoredWindows: [(id: UInt32, frame: CGRect)] = []
    /// 请它挪过的窗口和要的位置（按顺序，改不动的也记）。
    private(set) var placedWindows: [(id: UInt32, frame: CGRect)] = []
    /// 鼠标左键按着（正拖着窗口）。
    var mouseDown = false
    /// App 的最小窗口尺寸：要的比它小时只能调到它。
    var minimumWindowSize = CGSize(width: 400, height: 350)
    /// 还原窗口要多久（真实环境里是异步的辅助功能调用，几十到几百毫秒）。
    var restoreDelay: Duration = .zero
    /// 改窗口大小要多久（真的 App 改大小带动画，辅助功能接口要等它停下来）。
    var fitDelay: Duration = .zero
    /// Mac 停在锁屏界面（窗口模式判断要不要等着调大小用；手机那头的锁屏遮罩看 `screen.locked`）。
    var screenLocked = false
    /// true = 锁没锁也看 `screen`（免密解锁、停流锁屏改的是它），用来测锁屏和调窗口大小撞在一起。
    var lockFollowsScreen = false
    private var lockedNow: Bool { screenLocked || (lockFollowsScreen && screen.locked) }
    /// 锁屏时辅助功能改不动别的 App 的窗口（2026-11-25 真机）：锁着时调大小、还原一律不生效。
    var fitRefusedWhileLocked = false
    /// 放回窗口一律不成（App 不让改）。
    var restoreRefused = false
    private(set) var abandonedWindows: [UInt32] = []
    /// 被拒掉的还原（锁着屏时，按顺序）。
    private(set) var refusedRestores: [(id: UInt32, frame: CGRect)] = []
    /// 停在别的桌面上、这会儿够不着的窗口：调大小一律不生效。
    var windowsOutOfReach: Set<UInt32> = []
    /// 有没有窗口模式的虚拟屏可用；要在 `environment()` 之前设。
    var hasStage = false
    /// 放到虚拟屏上去调的窗口（按顺序）。
    private(set) var stagedWindows: [UInt32] = []
    /// App 不让改窗口大小（锁不锁屏都改不动）。
    var fitRefused = false
    /// 解锁后头几次调大小还是不生效（2026-11-27 真机：解锁后第一次只挪了 1 点）。每拒一次减一。
    var fitRefusalsAfterUnlock = 0
    /// 被拒掉的调大小（按顺序）。
    private(set) var refusedFits: [(id: UInt32, size: CGSize)] = []
    /// 开流前整理过几次显示器（无显示器换 2 倍模式那一步）。
    private(set) var preparedDisplays = 0
    /// 每次整理显示器时看的设备要的像素。
    private(set) var preparedViewerPixels: [(width: Int, height: Int)] = []
    private(set) var preparedPointScales: [Double?] = []
    /// 有没有人在看桌面的通知（true = 有人开始看，false = 没人看了）。
    private(set) var displayUse: [Bool] = []
    /// 设备连上来时预建显示器用的尺寸（见 `RemoteHostServer.prewarmDesktop`）。
    private(set) var prewarmedViewerPixels: [(width: Int, height: Int)] = []
    /// 预建或开流前设下的文字缩放与刷新率。
    private(set) var preferredTextScales: [Double?] = []
    private(set) var preferredRefreshRates: [Int?] = []
    /// 要过几次「预热硬件编码器」。
    let encoderPrewarms = OSAllocatedUnfairLock(initialState: 0)
    let clipboard = FakeClipboard()
    lazy var injector = RecordingInputSink(clipboard: clipboard)
    var detail = false
    private(set) var sources: [SyntheticFrameSource] = []
    var cursor = CGPoint(x: 756, y: 491)

    var latestSource: SyntheticFrameSource? { sources.last }

    // MARK: 程序的屏幕会话（computer use）

    /// 安全输入开着（任何线程读）。
    let secureInput = FlagBox()
    /// 屏上有系统验证框。
    var authPromptShown = false
    /// 顶上显示着的菜单栏多高（按显示器号），没有的就是没显示。
    var menuBarHeights: [UInt32: Double] = [:]
    /// 系统操作绑着的快捷键；nil = 老 Mac，不报。
    var systemShortcuts: [String: RemoteSystemShortcut]?
    /// 屏上系统授权框（TCC）的全局坐标范围；nil = 没有。
    var consentPromptBounds: CGRect?
    /// 程序用的注入器（和人的远程桌面的 `injector` 分开，同生产）。
    let agentInjector = RecordingInputSink()
    /// 每次截图的目标与参数（按顺序）。
    private(set) var captureRequests: [(target: RemoteDesktopDisplay, shot: RemoteComputerUseShot)] = []
    /// 设了就让截图失败。
    var captureFailure: RemoteComputerUseError?
    /// 截图按 `shot` 算出尺寸，内容是一段带尺寸的假字节。
    static func fakeImage(width: Int, height: Int) -> Data {
        Data("fake-image \(width)x\(height)".utf8)
    }

    func environment() -> RemoteDesktopEnvironment {
        var environment = desktopEnvironment()
        let secureInput = self.secureInput
        environment.isWindowWithinReach = { [weak self] id in self?.windowsOutOfReach.contains(id) != true }
        if hasStage {
            let fit = environment.fitWindow
            environment.stageWindow = { [weak self] id, size in
                self?.stagedWindows.append(id)
                return await fit(id, size)
            }
        }
        environment.setPreferredTextScale = { [weak self] in self?.preferredTextScales.append($0) }
        environment.setPreferredRefreshRate = { [weak self] in self?.preferredRefreshRates.append($0) }
        let encoderPrewarms = self.encoderPrewarms
        environment.prewarmEncoder = { encoderPrewarms.withLock { $0 += 1 } }
        environment.secureInputActive = { secureInput.value }
        environment.authPromptOnScreen = { [weak self] in self?.authPromptShown ?? false }
        environment.consentPromptBounds = { [weak self] in self?.consentPromptBounds }
        environment.makeAgentInjector = { [weak self] _ in self?.agentInjector ?? RecordingInputSink() }
        environment.captureScreenshot = { [weak self] target, shot in
            guard let self else { throw RemoteComputerUseError(code: "capture_failed", message: "gone") }
            self.captureRequests.append((target, shot))
            if let failure = self.captureFailure { throw failure }
            let size = RemoteComputerUseGeometry.imageSize(native: (target.pixelWidth, target.pixelHeight), shot: shot)
            return RemoteComputerUseCapture(data: Self.fakeImage(width: size.width, height: size.height),
                                            width: size.width, height: size.height, format: shot.format,
                                            capturedAt: Date())
        }
        return environment
    }

    private func desktopEnvironment() -> RemoteDesktopEnvironment {
        let cursorBox = CursorBox(self.cursor)
        self.cursorBox = cursorBox
        return RemoteDesktopEnvironment(
            isEnabled: { [weak self] in self?.enabled ?? false },
            thermalState: { [weak self] in self?.thermalState ?? .nominal },
            screenCaptureAuthorized: { [weak self] in self?.screenAuthorized ?? false },
            canPostEvents: { [weak self] in self?.canControl ?? false },
            display: { [weak self] requested in
                guard let self else { return nil }
                if self.mainReplaced, let replacement = self.displayAfterWake {
                    return requested == nil || requested == replacement.id ? replacement : nil
                }
                return requested == self.secondDisplay.id && self.hasSecondDisplay ? self.secondDisplay : self.display
            },
            prepareDisplays: { [weak self] viewer, scale in
                self?.preparedDisplays += 1
                self?.preparedViewerPixels.append(viewer)
                self?.preparedPointScales.append(scale)
            },
            prewarmDisplays: { [weak self] viewer, _ in self?.prewarmedViewerPixels.append(viewer) },
            displaysInUse: { [weak self] inUse in self?.displayUse.append(inUse) },
            listDisplays: { [weak self] in
                guard let self, self.hasSecondDisplay else { return [] }
                return [self.display, self.secondDisplay].map {
                    RemoteDesktopDisplaySummary(id: $0.id, name: $0.id == 7 ? "内建显示器" : "外接显示器",
                                                width: $0.bounds.width, height: $0.bounds.height, isMain: $0.id == 7)
                }
            },
            listWindows: { [weak self] scope in
                guard let self else { return [] }
                return windows.filter { scope == .allSpaces || !windowsOnOtherSpaces.contains($0.id) }.map {
                    RemoteDesktopWindowSummary(id: $0.id, app: $0.app, title: $0.title,
                                               width: $0.bounds.width, height: $0.bounds.height)
                }
            },
            listWindowIcons: { [weak self] _ in self?.windowIcons ?? [:] },
            listApps: { [weak self] in self?.apps ?? [] },
            appIcons: { [weak self] ids in (self?.appIcons ?? [:]).filter { ids.contains($0.key) } },
            launchApp: { [weak self] id, activate in
                guard let self else { return nil }
                self.launchedApps.append((id, activate))
                if self.launchDelay > .zero { try await Task.sleep(for: self.launchDelay) }
                if let failure = self.launchFailure { throw failure }
                guard let window = self.windowsOnLaunch[id] else { return nil }
                self.windows.insert(window, at: 0)
                return RemoteDesktopWindowSummary(id: window.id, app: window.app, title: window.title,
                                                  width: window.bounds.width, height: window.bounds.height)
            },
            window: { [weak self] id in
                guard let self, let window = self.windows.first(where: { $0.id == id }) else { return nil }
                let display = RemoteDesktopDisplay(id: self.display.id, bounds: window.bounds,
                                                   pixelWidth: Int(window.bounds.width * 2),
                                                   pixelHeight: Int(window.bounds.height * 2), windowID: id)
                return (display, window.title.isEmpty ? window.app : window.title)
            },
            raiseWindow: { [weak self] id in
                self?.raisedWindows.append(id)
                self?.windowsBehind.remove(id)
            },
            surfaceWindow: { [weak self] id in self?.surfacedWindows.append(id) },
            windowAppIsFront: { [weak self] id in self?.windowsBehind.contains(id) != true },
            fitWindow: { [weak self] id, size in
                if let delay = self?.fitDelay, delay > .zero { try? await Task.sleep(for: delay) }
                guard let self, let index = self.windows.firstIndex(where: { $0.id == id }) else { return nil }
                if self.fitRefused || self.windowsOutOfReach.contains(id)
                    || (self.fitRefusedWhileLocked && self.lockedNow) {
                    self.refusedFits.append((id, size))
                    return nil
                }
                if self.fitRefusalsAfterUnlock > 0 {
                    self.fitRefusalsAfterUnlock -= 1
                    self.refusedFits.append((id, size))
                    return nil
                }
                self.fittedWindows.append((id, size))
                let original = self.windows[index].bounds
                let fitted = CGSize(width: max(size.width, self.minimumWindowSize.width),
                                    height: max(size.height, self.minimumWindowSize.height))
                guard fitted != original.size else { return nil }
                self.windows[index].bounds = CGRect(origin: original.origin, size: fitted)
                return original
            },
            restoreWindow: { [weak self] id, frame in
                if let delay = self?.restoreDelay, delay > .zero { try? await Task.sleep(for: delay) }
                guard let self else { return true }
                guard let index = self.windows.firstIndex(where: { $0.id == id }) else { return true }
                if self.restoreRefused || (self.fitRefusedWhileLocked && self.lockedNow) {
                    self.refusedRestores.append((id, frame))
                    return false
                }
                self.restoredWindows.append((id, frame))
                self.windows[index].bounds = frame
                return true
            },
            abandonWindow: { [weak self] id in self?.abandonedWindows.append(id) },
            makeSource: { [weak self] display, width, height, _ in
                self?.openedDisplays.append(display.id)
                self?.openedWindows.append(display.windowID)
                let source = SyntheticFrameSource(width: width, height: height, detail: self?.detail ?? false)
                self?.sources.append(source)
                return source
            },
            makeInjector: { [weak self] display, independent in
                guard let self else { return RecordingInputSink() }
                self.independentInputs.append(independent)
                // 按进程投递时落点自己管指针，起点在窗口正中。
                self.injector.setVirtualPointer(independent && self.canDeliverToWindow
                                                ? CGPoint(x: display.bounds.midX, y: display.bounds.midY) : nil)
                return self.injector
            },
            cursorLocation: { cursorBox.value },
            cursorSignature: { [weak self] in self?.cursorShape.map { $0.png.hashValue ^ Int($0.hotX * 100) } },
            cursorImage: { [weak self] in
                self?.cursorImageReads += 1
                return self?.cursorShape
            },
            clipboard: clipboard,
            makeScreenController: { [weak self] in self?.screen ?? FakeScreenController() },
            isUnlockEnabled: { [weak self] in self?.unlockEnabled ?? false },
            wakeDisplay: { [weak self] id in
                guard let self, id == self.display.id, self.displayAfterWake != nil else { return }
                self.mainReplaced = true
            },
            isScreenLocked: { [weak self] in self?.lockedNow ?? false },
            menuBarHeight: { [weak self] id in self?.menuBarHeights[id] },
            systemShortcuts: { [weak self] in self?.systemShortcuts },
            cornerScene: { [weak self] id in
                guard let self, !self.mouseDown, id == self.display.id else { return nil }
                let screen = self.display.bounds
                return RemoteCornerScene(screen: screen,
                                         usable: CGRect(x: screen.minX, y: screen.minY + 38, width: screen.width, height: screen.height - 38),
                                         windows: self.windows.map { .init(id: $0.id, frame: $0.bounds) })
            },
            placeWindow: { [weak self] id, frame in
                guard let self, let index = self.windows.firstIndex(where: { $0.id == id }) else { return nil }
                self.placedWindows.append((id, frame))
                if self.fitRefused || (self.fitRefusedWhileLocked && self.lockedNow) { return nil }
                self.windows[index].bounds = frame
                return frame
            },
            openNativeTouch: { [weak self] password, onClosed in
                guard let self else { return .failed(.failed) }
                return self.openNativeTouch(password: password, onClosed: onClosed)
            },
            isAudioEnabled: { [weak self] in self?.audioEnabled ?? false },
            makeAudioSource: { [weak self] _, windowAppOnly in
                self?.audioRequests.append(windowAppOnly)
                let source = SyntheticAudioSource()
                self?.audioSources.append(source)
                return source
            },
            windowChromeState: { [buttons = windowChromeButtons, fullScreen = windowAXFullScreen, misses = windowButtonMisses] _ in
                let missed = misses.withLock { left -> Bool in
                    if left > 0 { left -= 1; return true }
                    return false
                }
                if missed { return nil }
                let isFS = fullScreen.withLock { $0 }
                let rawButtons = buttons.withLock { $0 }
                guard isFS != nil || rawButtons != nil else { return nil }
                let validButtons = rawButtons.flatMap { RemoteDesktopWindows.validTitleButtons($0, isFullScreen: isFS) }
                return RemoteDesktopWindows.ChromeState(isFullScreen: isFS, buttons: validButtons)
            },
            toggleWindowFullScreen: { [weak self] id in
                guard let self else { return false }
                self.toggledFullScreenWindows.append(id)
                if self.toggleFullScreenFlipsAXState {
                    self.windowAXFullScreen.withLock { current in
                        current = !(current ?? false)
                    }
                }
                return true
            },
            windowThumbnails: { [thumbnails = windowThumbnails] ids, pixels in
                thumbnails.filter { ids.contains($0.key) }.mapValues { $0 + Data(String(pixels).utf8) }
            })
    }

    private var cursorBox: CursorBox?

    func moveCursor(to point: CGPoint) {
        cursorBox?.value = point
    }

    final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return flag }
            set { lock.lock(); flag = newValue; lock.unlock() }
        }
    }

    final class CursorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var point: CGPoint
        init(_ point: CGPoint) { self.point = point }
        var value: CGPoint {
            get { lock.lock(); defer { lock.unlock() }; return point }
            set { lock.lock(); point = newValue; lock.unlock() }
        }
    }
}

/// 记录型「屏幕控制」假件：锁屏状态、解锁结果可编排，帘幕与锁屏调用都记下来，供远程解锁用例断言。
@MainActor
final class FakeScreenController: RemoteScreenController {
    var locked = true
    /// 下一次 `unlock` 是否成功。
    var unlockSucceeds = true
    /// 下一次 `unlock` 报「有程序占着键盘」（优先于 `unlockSucceeds`）。
    var inputBlocked = false
    /// 「锁屏接入」插件的状态（测试默认没装，不改变现有手动密码解锁用例）；nil = 没查到。
    var passwordlessState: RemoteLockUnlockInstallState? = .notInstalled
    var passwordlessUnlockAvailable: Bool {
        get { passwordlessState == .installed }
        set { passwordlessState = newValue ? .installed : .notInstalled }
    }
    var autoUnlockSucceeds = true
    private(set) var autoUnlockCalls = 0
    private(set) var curtainedAtAutoUnlockTrigger: [Bool] = []
    /// 收到的密码（断言用完清零，默认不校验内容）。
    private(set) var lastPassword: String?
    private(set) var unlockCalls = 0
    private(set) var curtainHistory: [Bool] = []
    private(set) var lockScreenCalls = 0
    /// 锁屏过多久才生效（真机约 0.1–0.25 秒）；nil = 立刻。
    var lockDelay: Duration?
    private var lockLanding = false
    /// 免密解锁要多久（真机按下回车到解开约 70 毫秒以上）。
    var autoUnlockDelay: Duration = .zero
    private(set) var wakeCalls = 0
    var onLocalCurtainRelease: (() -> Void)?

    var isLocked: Bool { locked }
    private(set) var isCurtained = false
    /// false = 没接显示器：帘幕只拦本机键鼠，没有黑窗口。
    var hasPhysicalScreen = true
    func curtainCovers(_ display: UInt32) -> Bool { isCurtained && hasPhysicalScreen }
    var passwordlessUnlockState: RemoteLockUnlockInstallState? {
        get async { passwordlessState }
    }

    func wake() { wakeCalls += 1 }

    /// 每次 `unlock` 打密码时帘幕是否挂着（应是关的：帘幕开着时按键进不了锁屏密码框）。
    private(set) var curtainedDuringUnlock: [Bool] = []
    /// 每次按回车提交时帘幕是否挂着（应已挂上：锁屏一消失物理屏就是黑的）。
    private(set) var curtainedAtSubmit: [Bool] = []

    func unlock(password: String, beforeSubmit: @escaping @MainActor () -> Void) async -> RemoteUnlockAttempt {
        unlockCalls += 1
        lastPassword = password
        curtainedDuringUnlock.append(isCurtained)
        if inputBlocked { return .inputBlocked }
        beforeSubmit()
        curtainedAtSubmit.append(isCurtained)
        if unlockSucceeds { locked = false }
        return unlockSucceeds ? .unlocked : .stillLocked
    }

    func autoUnlock(beforeTrigger: @escaping @MainActor () -> Void) async -> RemoteUnlockAttempt {
        autoUnlockCalls += 1
        beforeTrigger()
        curtainedAtAutoUnlockTrigger.append(isCurtained)
        if autoUnlockDelay > .zero { try? await Task.sleep(for: autoUnlockDelay) }
        if autoUnlockSucceeds { locked = false }
        return autoUnlockSucceeds ? .unlocked : .stillLocked
    }

    func lockScreen() {
        lockScreenCalls += 1
        guard let lockDelay else {
            locked = true
            return
        }
        // 上一次还没落下来时再锁一次，还是同一次锁屏。
        guard !lockLanding else { return }
        lockLanding = true
        Task {
            try? await Task.sleep(for: lockDelay)
            lockLanding = false
            locked = true
        }
    }

    func setCurtain(_ on: Bool) {
        isCurtained = on
        curtainHistory.append(on)
    }

    /// 触发「本机解除帘幕」出口（模拟坐在 Mac 前的人连按 Esc）。
    func fireLocalRelease() { onLocalCurtainRelease?() }

    /// 屏上的验证框（nil = 没有）。
    var authPrompt: RemoteDesktopAuthPrompt?
    /// 下一次回应验证框的结果。
    var authPromptAttempt: RemoteAuthPromptAttempt = .accepted
    /// 收到的回应（动作、密码）。
    private(set) var authPromptAnswers: [(id: UInt32, action: RemoteDesktopAuthPromptRequest.Action, password: String?)] = []

    func currentAuthPrompt() -> RemoteDesktopAuthPrompt? { authPrompt }

    func answerAuthPrompt(id: UInt32, action: RemoteDesktopAuthPromptRequest.Action,
                          password: String?) async -> RemoteAuthPromptAttempt {
        authPromptAnswers.append((id, action, password))
        if authPromptAttempt == .accepted || authPromptAttempt == .cancelled { authPrompt = nil }
        return authPromptAttempt
    }
}
