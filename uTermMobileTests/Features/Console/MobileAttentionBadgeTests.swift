import SwiftUI
import XCTest
@testable import uTermMobile

/// 「几项等你处理」的数字：看得清、在胶囊正中间。两端各画各的，字体的行高可能不一样，所以两边都量（另一份在 `uTermTests`）。
@MainActor
final class MobileAttentionBadgeTests: XCTestCase {
    /// 列表里用的字号。
    private static let fontSize: CGFloat = 11.5

    func testDigitsAreCentered() throws {
        for scale in [1, 2, 3] as [CGFloat] {
            for count in [0, 3, 8, 28, 88, 100] {
                let offset = try inkOffset(count, scale: scale)
                print("[badge] \(AttentionBadge.text(count)) @\(Int(scale))x 横 \(offset.x) 竖 \(offset.y) pt")
                // 1x 时一个像素就是 1 pt，墨迹宽是奇是偶差半个；0.02 是量的误差。
                XCTAssertLessThanOrEqual(abs(offset.y), 0.52, "\(count) @\(scale)x 上下偏了")
                XCTAssertLessThanOrEqual(abs(offset.x), 0.52, "\(count) @\(scale)x 左右偏了")
            }
        }
    }

    func testOneToTwoDigitsKeepsTheShapeAndCapsAt99() throws {
        XCTAssertEqual(AttentionBadge.text(99), "99")
        XCTAssertEqual(AttentionBadge.text(100), "99+")
        XCTAssertEqual(try render(1, scale: 2).width, try render(7, scale: 2).width, "等宽数字：换一个数字不变宽")
        let one = try render(3, scale: 2)
        XCTAssertEqual(one.width, one.height, "一位数是正圆")
        XCTAssertEqual(one.height, try render(100, scale: 2).height)
    }

    func testWhiteReadsOnTheFill() {
        for dark in [false, true] {
            var environment = EnvironmentValues()
            environment.colorScheme = dark ? .dark : .light
            let fill = AttentionBadge.fill.resolve(in: environment)
            let luminance = 0.2126 * Double(fill.linearRed) + 0.7152 * Double(fill.linearGreen) + 0.0722 * Double(fill.linearBlue)
            XCTAssertGreaterThanOrEqual(1.05 / (luminance + 0.05), 4.5, "白字")
            XCTAssertGreaterThanOrEqual((luminance + 0.05) / 0.06, 3, "胶囊在接近黑的底上")
        }
    }

    private func render(_ count: Int, scale: CGFloat) throws -> CGImage {
        let renderer = ImageRenderer(content: AttentionBadge(count: count, fontSize: Self.fontSize))
        renderer.scale = scale
        return try XCTUnwrap(renderer.cgImage)
    }

    /// 墨迹的中心离胶囊的中心多远（pt；右、下为正）。边缘按盖住的比例算，抗锯齿的半个像素也算得准。
    private func inkOffset(_ count: Int, scale: CGFloat) throws -> CGPoint {
        let image = try render(count, scale: scale), width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // 蓝色通道：胶囊是 0，白字是 255。
        var columns = [Double](repeating: 0, count: width), rows = [Double](repeating: 0, count: height)
        for y in 0..<height { for x in 0..<width {
            let ink = Double(pixels[(y * width + x) * 4 + 2]) / 255
            columns[x] = max(columns[x], ink)
            rows[y] = max(rows[y], ink)
        } }
        func center(_ line: [Double]) throws -> Double {
            let first = try XCTUnwrap(line.firstIndex { $0 > 0.15 }), last = try XCTUnwrap(line.lastIndex { $0 > 0.15 })
            let peak = line.max()!
            return ((Double(first + 1) - line[first] / peak) + (Double(last) + line[last] / peak)) / 2
        }
        return CGPoint(x: (try center(columns) - Double(width) / 2) / scale, y: (try center(rows) - Double(height) / 2) / scale)
    }
}
