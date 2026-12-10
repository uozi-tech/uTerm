import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 图片预览的适应与缩放回归测试（2026-12-10 用户报：右侧图片预览器无法缩放图片，大图按原尺寸撑爆、点击无变化）。
@MainActor
final class ImageBodyZoomTests: XCTestCase {

    func testFitScaleShrinksLargeImagesAndKeepsSmallImagesCrisp() {
        let pane = CGSize(width: 480, height: 720)

        // 2880×1800 截图放进 480×720 的右侧预览格：可用宽 480 - 32 = 448 → 448 / 2880 ≈ 0.1555。
        let largeFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 2_880, height: 1_800), viewportSize: pane)
        XCTAssertEqual(largeFit, 448.0 / 2_880.0, accuracy: 0.0001)
        XCTAssertLessThan(largeFit, 0.25, "低于 NSScrollView 默认的 0.25 下限，不能被夹回 25%")

        // 超大图适应比例小于 10% 时，最小比例跟着放宽到适应比例。
        let hugeFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 8_000, height: 6_000), viewportSize: pane)
        XCTAssertLessThan(hugeFit, ImagePreviewZoom.floorScale)
        XCTAssertEqual(ImagePreviewZoom.minScale(fitScale: hugeFit), hugeFit, accuracy: 0.0001)

        // 小图标默认保持 1:1，不拉糊；仍允许缩小到 10% 或放大到 800%。
        let smallFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 96, height: 64), viewportSize: pane)
        XCTAssertEqual(smallFit, 1.0, accuracy: 0.0001)
        XCTAssertEqual(ImagePreviewZoom.minScale(fitScale: smallFit), 0.1, accuracy: 0.0001)
    }

    func testStepZoomVisitsActualSizeAndClampsToBounds() {
        let fit: CGFloat = 0.31
        var current = fit
        var visited: [CGFloat] = [current]
        for _ in 0..<20 {
            let next = ImagePreviewZoom.stepIn(from: current, fitScale: fit)
            if abs(next - current) < 0.0001 { break }
            visited.append(next)
            current = next
        }
        XCTAssertTrue(visited.contains { abs($0 - 1.0) < 0.0001 }, "步进放大途经 100%：\(visited)")
        XCTAssertEqual(visited.last ?? 0, ImagePreviewZoom.maxScale, accuracy: 0.0001)

        // 再一路缩小到底。
        for _ in 0..<20 {
            current = ImagePreviewZoom.stepOut(from: current, fitScale: fit)
        }
        XCTAssertEqual(current, ImagePreviewZoom.minScale(fitScale: fit), accuracy: 0.0001)
    }

    func testDoubleClickTogglesBetweenFitAndActualOrTwoX() {
        // 大图：适应 ↔ 100%。
        let toOne = ImagePreviewZoom.doubleClickTarget(current: 0.32, isFitting: true, fitScale: 0.32)
        XCTAssertEqual(toOne.scale, 1.0, accuracy: 0.0001)
        XCTAssertFalse(toOne.fits)

        let backToFit = ImagePreviewZoom.doubleClickTarget(current: 1.0, isFitting: false, fitScale: 0.32)
        XCTAssertEqual(backToFit.scale, 0.32, accuracy: 0.0001)
        XCTAssertTrue(backToFit.fits)

        // 小图（适应本身就是 100%）：100% ↔ 200%。
        let toTwoX = ImagePreviewZoom.doubleClickTarget(current: 1.0, isFitting: true, fitScale: 1.0)
        XCTAssertEqual(toTwoX.scale, 2.0, accuracy: 0.0001)
        XCTAssertFalse(toTwoX.fits)

        let backToOne = ImagePreviewZoom.doubleClickTarget(current: 2.0, isFitting: false, fitScale: 1.0)
        XCTAssertEqual(backToOne.scale, 1.0, accuracy: 0.0001)
        XCTAssertTrue(backToOne.fits)
    }

    func testScrollViewFitsCentersZoomsAndRespondsToResize() {
        let image = Self.solidImage(size: CGSize(width: 2_000, height: 1_200))
        let scroll = ImageZoomScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 700))
        let controller = ImageZoomController()
        scroll.controller = controller
        controller.scrollView = scroll

        let firstID = UUID()
        scroll.setImage(image, identity: firstID)
        scroll.layoutSubtreeIfNeeded()

        let expectedFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 2_000, height: 1_200),
                                                    viewportSize: CGSize(width: 500, height: 700))
        XCTAssertEqual(scroll.magnification, expectedFit, accuracy: 0.001, "初始打开按格子宽度等比缩小")
        XCTAssertTrue(scroll.isFitting)
        XCTAssertFalse(scroll.canPan, "适应态整张图都在视口内，不出滚动拖移")

        // 画面在视口里水平、垂直居中（clipView.bounds 的左右与上下留白对称）。
        let clipBounds = scroll.contentView.bounds
        XCTAssertEqual(-clipBounds.minX, clipBounds.maxX - 2_000, accuracy: 1.0, "水平居中")
        XCTAssertEqual(-clipBounds.minY, clipBounds.maxY - 1_200, accuracy: 1.0, "垂直居中")

        // 适应态下拉宽分隔条：比例跟着新宽度重算。
        scroll.frame = NSRect(x: 0, y: 0, width: 800, height: 700)
        scroll.layoutSubtreeIfNeeded()
        let widerFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 2_000, height: 1_200),
                                                 viewportSize: CGSize(width: 800, height: 700))
        XCTAssertEqual(scroll.magnification, widerFit, accuracy: 0.001)

        // 切到 1:1、步进放大、缩小：脱离适应态，开启平移，改窗宽不再覆盖手动比例。
        scroll.zoomToActualSize(animated: false)
        XCTAssertEqual(scroll.magnification, 1.0, accuracy: 0.001)
        XCTAssertFalse(scroll.isFitting)
        XCTAssertTrue(scroll.canPan)

        scroll.stepZoomIn(animated: false)
        let zoomedIn = scroll.magnification
        XCTAssertGreaterThan(zoomedIn, 1.0)

        scroll.frame = NSRect(x: 0, y: 0, width: 600, height: 700)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.magnification, zoomedIn, accuracy: 0.001, "手动缩放后调格子尺寸不冲掉当前缩放")

        scroll.stepZoomOut(animated: false)
        XCTAssertLessThan(scroll.magnification, zoomedIn)

        // 切回适应窗口。
        scroll.zoomToFit(animated: false)
        let refit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 2_000, height: 1_200),
                                              viewportSize: CGSize(width: 600, height: 700))
        XCTAssertEqual(scroll.magnification, refit, accuracy: 0.001)
        XCTAssertTrue(scroll.isFitting)

        // 同一临时格换看下一张图：回到新图的适应比例。
        scroll.zoomToActualSize(animated: false)
        let secondImage = Self.solidImage(size: CGSize(width: 3_000, height: 1_500))
        scroll.setImage(secondImage, identity: UUID())
        scroll.layoutSubtreeIfNeeded()
        let secondFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 3_000, height: 1_500),
                                                  viewportSize: CGSize(width: 600, height: 700))
        XCTAssertTrue(scroll.isFitting)
        XCTAssertEqual(scroll.magnification, secondFit, accuracy: 0.001)
    }

    func testImageBodyMountsZoomableScrollViewInsideWindow() async throws {
        let png = try Self.pngData(width: 1_600, height: 1_000)
        let buffer = FileBuffer(remotePath: "/Users/me/shot.png", kind: .image)
        buffer.imageData = png
        buffer.imageSize = CGSize(width: 1_600, height: 1_000)
        buffer.state = .loaded

        let paneSize = NSSize(width: 460, height: 640)
        let host = NSHostingView(rootView: ImageBody(buffer: buffer)
            .frame(width: paneSize.width, height: paneSize.height))
        host.frame = NSRect(origin: .zero, size: paneSize)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: paneSize),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }

        var mounted: ImageZoomScrollView?
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            host.layoutSubtreeIfNeeded()
            if let found = Self.findZoomScrollView(in: host), found.bounds.width > 0 {
                mounted = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let scroll = try XCTUnwrap(mounted, "ImageBody 未挂载 ImageZoomScrollView")
        let expectedFit = ImagePreviewZoom.fitScale(imageSize: CGSize(width: 1_600, height: 1_000),
                                                    viewportSize: paneSize)
        XCTAssertEqual(scroll.magnification, expectedFit, accuracy: 0.002)
    }

    // MARK: - Helpers

    private static func solidImage(size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
    }

    private static func pngData(width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private static func findZoomScrollView(in root: NSView) -> ImageZoomScrollView? {
        if let hit = root as? ImageZoomScrollView { return hit }
        for child in root.subviews {
            if let hit = findZoomScrollView(in: child) { return hit }
        }
        return nil
    }
}
