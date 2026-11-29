import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// Code 标签页两栏并排时，详情要一直画到格子右边。
///
/// 2026-11-29 用户截图（Duo 展开）：控制台的字、终端的行在详情中间被截断，右边空着一大块。外层 `ZStack` 只有详情那么宽
/// （它的大小不算平移），裁剪框就把挪到列表右边的详情裁掉了列表那么宽的一截。这里把列表涂红、详情涂蓝，渲染出来看右边沿是不是蓝的。
@MainActor
final class CodeBrowserColumnsTests: XCTestCase {
    private func render(size: CGSize, collapsed: Bool) throws -> UIImage {
        let frames = CodeBrowserLayout(size: size, listWidth: 300, sideBySideMinWidth: 700,
                                       listCollapsed: collapsed, detailActive: true)
        let view = CodeBrowserColumns(frames: frames, size: size) {
            Color.red
        } detail: {
            Color.blue
        }
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        return try XCTUnwrap(renderer.uiImage)
    }

    private func color(in image: UIImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let cg = try XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    private func assertBlue(_ c: (r: UInt8, g: UInt8, b: UInt8), _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(c.b > 200 && c.r < 60, "\(message)：读到 \(c)", file: file, line: line)
    }

    func testDetailReachesTheRightEdgeBesideTheList() throws {
        let size = CGSize(width: 951, height: 200)
        let image = try render(size: size, collapsed: false)
        let left = try color(in: image, x: 10, y: 100)
        XCTAssertTrue(left.r > 200 && left.b < 120, "列表在左边：读到 \(left)")
        assertBlue(try color(in: image, x: 320, y: 100), "详情从列表右边开始")
        assertBlue(try color(in: image, x: Int(size.width) - 5, y: 100), "详情一直画到格子右边，不被裁掉列表那么宽的一截")
    }

    func testDetailFillsTheWidthWithTheListCollapsed() throws {
        let size = CGSize(width: 951, height: 200)
        let image = try render(size: size, collapsed: true)
        assertBlue(try color(in: image, x: 5, y: 100), "收起列表后详情从左边开始")
        assertBlue(try color(in: image, x: Int(size.width) - 5, y: 100), "一直画到右边")
    }
}
