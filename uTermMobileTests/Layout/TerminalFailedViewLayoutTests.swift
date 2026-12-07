import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 终端「连接失败」页的位置。
///
/// 起因（2026-12 Duo 横屏实机截图）：失败页一块内容既不上下居中（顶上写死 56pt），也不左右居中——
/// 右边是 Duo 的状态栏那一列（安全区），内容按安全区居中，整块偏左。
@MainActor
final class TerminalFailedViewLayoutTests: XCTestCase {

    /// 一侧有安全区（Duo 横屏的状态栏列）时，内容按整块会话区上下、左右居中。
    func testFailedContentIsCenteredOnTheWholeBodyWithASideColumn() async throws {
        let box = try await contentBox(size: CGSize(width: 900, height: 520), sideColumn: 88)
        XCTAssertEqual(box.midX, 450, accuracy: 2, "左右按整块屏幕居中，不按安全区：\(box)")
        XCTAssertEqual(box.midY, 260, accuracy: 2, "上下居中：\(box)")
        XCTAssertLessThan(box.maxX, 900 - 88, "内容不进侧边安全区：\(box)")
    }

    /// 没有侧边安全区（竖屏、分屏的一格）时照样居中。
    func testFailedContentIsCenteredWithoutSafeArea() async throws {
        let box = try await contentBox(size: CGSize(width: 600, height: 700), sideColumn: 0)
        XCTAssertEqual(box.midX, 300, accuracy: 2, "\(box)")
        XCTAssertEqual(box.midY, 350, accuracy: 2, "\(box)")
    }

    // MARK: - 夹具

    /// 把一个连接失败的会话主体挂进窗口，返回和底色不同的那些像素的外框（窗口坐标，pt）。
    private func contentBox(size: CGSize, sideColumn: CGFloat) async throws -> CGRect {
        defer { MobileProbeWindow.closeAll() }
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let (tab, _) = MobileFakeTerminal.tab(
            host: profile, MobileFakeTerminalScript(linesPerSecond: 0, seconds: 0, connectFailure: "登录阶段超时"))
        tab.controller.start(profile: profile, container: container, relay: HostKeyChallengeRelay())
        let failed = await MobileFakeTerminal.waitUntil {
            if case .failed = tab.controller.state { true } else { false }
        }
        XCTAssertTrue(failed, "假传输应当让连接失败：\(tab.controller.state)")
        defer { tab.controller.close() }

        let body = TerminalSessionBody(tab: tab, isActive: true, onClose: {})
            .environment(MobileStore())
            .modelContainer(container)
        let (window, host) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, isolateHost: true,
                                                    rootView: body)
        host.overrideUserInterfaceStyle = .light
        host.safeAreaRegions = .all
        host.additionalSafeAreaInsets = UIEdgeInsets(
            top: -window.safeAreaInsets.top, left: -window.safeAreaInsets.left,
            bottom: -window.safeAreaInsets.bottom, right: sideColumn - window.safeAreaInsets.right)
        host.view.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(host.view.safeAreaInsets.right, sideColumn, accuracy: 0.5)
        XCTAssertEqual(host.view.safeAreaInsets.top, 0, accuracy: 0.5)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return try XCTUnwrap(Self.inkBox(image), "画面上应当有失败页的内容")
    }

    /// 和左上角底色差得明显的像素的外框。
    private static func inkBox(_ image: UIImage) -> CGRect? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let background = Array(pixels[0..<3])
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let differs = (0..<3).contains { abs(Int(pixels[i + $0]) - Int(background[$0])) > 6 }
                guard differs else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        let scaleX = image.size.width / CGFloat(width), scaleY = image.size.height / CGFloat(height)
        return CGRect(x: CGFloat(minX) * scaleX, y: CGFloat(minY) * scaleY,
                      width: CGFloat(maxX - minX + 1) * scaleX, height: CGFloat(maxY - minY + 1) * scaleY)
    }
}
