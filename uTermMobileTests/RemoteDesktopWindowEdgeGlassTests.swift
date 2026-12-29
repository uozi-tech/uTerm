import CoreVideo
import XCTest
@testable import uTermMobile

/// 窗口四周那层毛玻璃算出来的颜色：和窗口边上接得上、不带角上的黑色、文字揉匀了、滚动时变化小，各种像素格式都一样。
@MainActor
final class RemoteDesktopWindowEdgeGlassTests: XCTestCase {
    private typealias Glass = RemoteDesktopWindowEdgeGlass
    private let view = CGSize(width: 951, height: 669)
    /// Duo 展开横握：窗口按每点 2 像素送来。
    private let frame = CGRect(x: 41, y: 14, width: 869, height: 641)
    private let content = CGSize(width: 1303.5, height: 961.5)

    private func geometry() throws -> Glass.Geometry {
        Glass.Geometry(fill: try XCTUnwrap(RemoteDesktopWindowEdgeFill(picture: frame, content: content, view: view)), view: view,
                       contentFraction: CGSize(width: 1, height: 1), contentOrigin: .zero)
    }

    /// 按亮度画一扇窗口（`luma` 收 Mac 的点）：圆角外面是黑的，最外圈一道灰描边。
    private func picture(_ format: OSType, luma: (CGFloat, CGFloat) -> Double) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let width = 1304, height = 962
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                                         kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        func value(_ x: Int, _ y: Int) -> Double {
            let px = CGFloat(x) + 0.5, py = CGFloat(y) + 0.5, r: CGFloat = 26
            let dx = max(0, r - min(px, content.width - px)), dy = max(0, r - min(py, content.height - py))
            if dx > 0, dy > 0, hypot(dx, dy) > r { return 0 }
            let edge = dx > 0 && dy > 0 ? r - hypot(dx, dy) : min(px, py, content.width - px, content.height - py)
            return edge < 1 ? 0.4 : luma(px, py)
        }
        if format == kCVPixelFormatType_32BGRA {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)), stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                let row = (base + y * stride).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    let v = UInt8(value(x, y) * 255)
                    for c in 0..<3 { row[x * 4 + c] = v }
                    row[x * 4 + 3] = 255
                }
            }
            return buffer
        }
        let ten = try XCTUnwrap(RemoteYCbCrPixelFormat(cvPixelFormat: format)).tenBit
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let w = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane + 1), h = CVPixelBufferGetHeightOfPlane(buffer, plane)
            for y in 0..<h {
                for x in 0..<w {
                    let v = plane == 0 ? value(x, y) : 0.5
                    if ten { (base + y * stride).assumingMemoryBound(to: UInt16.self)[x] = UInt16(v * 1023) << 6 }
                    else { (base + y * stride).assumingMemoryBound(to: UInt8.self)[x] = UInt8(v * 255) }
                }
            }
        }
        return buffer
    }

    private func paint(_ image: CVPixelBuffer, painter: Glass.Painter? = nil) throws -> [[Double]] {
        let painter = try XCTUnwrap(painter ?? Glass.Painter())
        let done = expectation(description: "算完")
        nonisolated(unsafe) var result: CVPixelBuffer?
        XCTAssertTrue(painter.paint(image, geometry: try geometry()) { result = $0; done.fulfill() })
        wait(for: [done], timeout: 10)
        let output = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(output), CVPixelBufferGetPixelFormatType(image))
        CVPixelBufferLockBaseAddress(output, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        let planar = CVPixelBufferIsPlanar(output), format = CVPixelBufferGetPixelFormatType(output)
        let base = try XCTUnwrap(planar ? CVPixelBufferGetBaseAddressOfPlane(output, 0) : CVPixelBufferGetBaseAddress(output))
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(output, 0) : CVPixelBufferGetBytesPerRow(output)
        let ten = RemoteYCbCrPixelFormat(cvPixelFormat: format)?.tenBit == true
        return (0..<CVPixelBufferGetHeight(output)).map { y in
            (0..<CVPixelBufferGetWidth(output)).map { x in
                if ten { return Double((base + y * stride).assumingMemoryBound(to: UInt16.self)[x] >> 6) / 1023 }
                return Double((base + y * stride).assumingMemoryBound(to: UInt8.self)[planar ? x : x * 4]) / 255
            }
        }
    }

    /// 屏幕上空出来的那些格子。
    private func gap(_ grid: [[Double]]) -> [(x: CGFloat, y: CGFloat, value: Double)] {
        grid.enumerated().flatMap { y, row in
            row.enumerated().compactMap { x, value in
                let p = CGPoint(x: (CGFloat(x) + 0.5) * Glass.texel, y: (CGFloat(y) + 0.5) * Glass.texel)
                return frame.contains(p) ? nil : (p.x, p.y, value)
            }
        }
    }

    private let formats = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                           kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, kCVPixelFormatType_32BGRA]

    /// 纯色窗口：补出来的每一处都是同一个颜色，深色浅色都一样，角上不发黑、描边不带进来。
    func testPlainWindowIsContinuedInExactlyTheSameColour() throws {
        for format in formats {
            for shade in [0.96, 0.12] {
                for cell in gap(try paint(try picture(format) { _, _ in shade })) {
                    XCTAssertEqual(cell.value, shade, accuracy: 0.006, "格式 \(format)，\(cell)")
                }
            }
        }
    }

    /// 底边压在一行字上（黑白相间的竖条，和笔画差不多粗细）：看不出一条一条的了。
    func testTextOnTheEdgeIsSmoothedOut() throws {
        let image = try picture(formats[0]) { x, y in y > 940 && Int(x / 3) % 2 == 0 ? 0.1 : 0.95 }
        let row = gap(try paint(image)).filter { $0.y > 660 && $0.x > 120 && $0.x < 830 }.sorted { $0.x < $1.x }
        XCTAssertGreaterThan(row.count, 100)
        for (a, b) in zip(row, row.dropFirst()) { XCTAssertLessThan(abs(a.value - b.value), 0.02, "x \(a.x)") }
    }

    /// 文字一行行滚过底边：补出来的颜色跟着变，但比「拉开最边上 4 点」小（这里的笔画占三分之一，比真的文字密）；慢慢滚过一条深色横条时一路连续，不跳。
    func testScrollingTextDoesNotFlash() throws {
        let painter = try XCTUnwrap(Glass.Painter())
        func ink(_ x: CGFloat, _ y: CGFloat, _ offset: CGFloat) -> Double {
            (y + offset).truncatingRemainder(dividingBy: 24) < 13 && Int(x / 3) % 3 == 0 ? 0.1 : 0.95
        }
        var glass: [Double] = [], stretched: [Double] = []
        for step in 0..<12 {
            let offset = CGFloat(step) * 2
            let cells = gap(try paint(try picture(formats[0]) { ink($0, $1, offset) }, painter: painter)).filter { $0.y > 660 && $0.x > 300 && $0.x < 600 }
            glass.append(cells.map(\.value).reduce(0, +) / Double(cells.count))
            let old = (0..<400).flatMap { x in (0..<8).map { ink(450 + CGFloat(x), content.height - 7 + CGFloat($0) / 2, offset) } }
            stretched.append(old.reduce(0, +) / Double(old.count))
        }
        let swing = glass.max()! - glass.min()!, before = stretched.max()! - stretched.min()!
        print("毛玻璃：滚动时平均亮度起伏 \(swing)，原来拉伸 \(before)")
        XCTAssertLessThan(swing, before * 0.65)
        for (a, b) in zip(glass, glass.dropFirst()) { XCTAssertLessThan(abs(a - b), 0.06) }

        // 深色横条从下面滚上来：每滚 1 点变一点。
        var bar: [Double] = []
        for step in 0..<30 {
            let top = content.height - CGFloat(step)
            let cells = gap(try paint(try picture(formats[0]) { _, y in y > top ? 0.1 : 0.9 }, painter: painter)).filter { $0.y > 660 && $0.x > 300 && $0.x < 600 }
            bar.append(cells.map(\.value).reduce(0, +) / Double(cells.count))
        }
        XCTAssertEqual(bar.first ?? 0, 0.9, accuracy: 0.02)
        XCTAssertEqual(bar.last ?? 0, 0.1, accuracy: 0.02)
        let jump = zip(bar, bar.dropFirst()).map { abs($0 - $1) }.max() ?? 1
        print("毛玻璃：深色横条滚过底边，每点最多变 \(jump)")
        XCTAssertLessThan(jump, 0.3)
    }

    /// 侧栏和正文的分界在补边里还在原来的位置，只是揉软了。
    func testBoundariesStayWhereTheyAre() throws {
        let cells = gap(try paint(try picture(formats[0]) { x, _ in x < 400 ? 0.3 : 0.9 })).filter { $0.y < 6 }.sorted { $0.x < $1.x }
        let middle = try XCTUnwrap(cells.first { $0.value > 0.6 })
        XCTAssertEqual(middle.x, 41 + 400 * frame.width / content.width, accuracy: 5)
    }

    /// 耗时只打印，不设线（机器忙闲差很多）。
    func testCost() throws {
        let painter = try XCTUnwrap(Glass.Painter()), image = try picture(formats[2]) { x, y in x > y ? 0.2 : 0.8 }
        var times: [Double] = []
        for _ in 0..<60 {
            _ = try paint(image, painter: painter)
            times.append(painter.gpuSeconds * 1000)
        }
        times.sort()
        print("毛玻璃：GPU 每张中位 \(times[30]) ms，最慢 \(times[59]) ms")
    }
}
