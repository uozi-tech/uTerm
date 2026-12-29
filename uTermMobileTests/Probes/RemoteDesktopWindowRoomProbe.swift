import CoreVideo
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 窗口模式让开屏幕圆角和摄像头开孔的样子，给人看：按这台设备量出来的边距摆一扇假 Mac 窗口，竖握、横握各停 N 秒供截屏
/// （画面在 `AVSampleBufferDisplayLayer` 里，进程内截不到，要在外面截：`xcrun simctl io <udid> screenshot`，真机看实物）。
///
/// 跑法：`TEST_RUNNER_UTERM_WINDOWROOM_HOLD=8 xcodebuild test … -only-testing:uTermMobileTests/RemoteDesktopWindowRoomProbe`。
@MainActor
final class RemoteDesktopWindowRoomProbe: XCTestCase {
    func testHoldWindowClearOfTheCorners() async throws {
        guard let hold = ProcessInfo.processInfo.environment["UTERM_WINDOWROOM_HOLD"].flatMap(Double.init) else {
            throw XCTSkip("只在手动截图时跑")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer { window.rootViewController = original }
        for orientation in [UIInterfaceOrientationMask.portrait, .landscapeRight, .landscapeLeft] {
            var measured = RemoteDesktopEdgeInsets.zero
            let controller = UIHostingController(rootView: ScreenCornerInsetsReader(
                insets: .constant(.default), screen: .constant(nil),
                window: Binding(get: { measured }, set: { measured = $0 })).ignoresSafeArea().statusBarHidden(true))
            window.rootViewController = controller
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            try await Task.sleep(for: .seconds(2))

            let view = window.bounds.size
            print("窗口模式探针：\(scene.effectiveGeometry.interfaceOrientation.rawValue) 屏幕 \(view)，让 \(measured)")
            let room = RemoteDesktopWindowRoom.room(view, insets: measured)
            let size = try XCTUnwrap(RemoteDesktopWindowFit.size(canvas: room, textScale: RemoteDesktopWindowFit.sharpest,
                                                                 displayScale: window.screen.scale))
            let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                         identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
            let session = RemoteDesktopSession(client: client, maxWidth: 2560, maxHeight: 2560)
            let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
            defer { canvas.teardown() }
            canvas.frame = controller.view.bounds
            controller.view.addSubview(canvas)
            session.showGalleryWindow(try image(size), windowID: 1, title: "Orders.swift", pointSize: size)
            canvas.updateContentSize(size)
            canvas.updateStreamPixels(CGSize(width: size.width * 2, height: size.height * 2))
            canvas.updateWindowInsets(measured)
            canvas.layoutIfNeeded()
            try await Task.sleep(for: .seconds(hold))
            XCTAssertEqual(canvas.windowEdgeFill != nil, measured != .zero)
        }
    }

    /// 采集到的窗口：圆角外面是黑的，最外圈有一道描边；标题栏、侧栏、状态栏颜色各不同，接不上一眼看得出。
    private func image(_ size: CGSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let width = Int(size.width) * 2, height = Int(size.height) * 2
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
                            &buffer)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let context = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(image), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(image), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 2, y: -2)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        let bounds = CGRect(origin: .zero, size: size)
        UIColor.black.setFill()
        UIRectFill(bounds)
        let shape = UIBezierPath(roundedRect: bounds, cornerRadius: 26)
        context.saveGState()
        shape.addClip()
        func fill(_ color: UIColor, _ rect: CGRect) { color.setFill(); UIRectFill(rect) }
        fill(.white, bounds)
        fill(UIColor(red: 0.88, green: 0.92, blue: 0.97, alpha: 1), CGRect(x: 0, y: 52, width: 200, height: size.height))
        fill(UIColor(white: 0.95, alpha: 1), CGRect(x: 0, y: 0, width: size.width, height: 52))
        fill(UIColor(white: 0.8, alpha: 1), CGRect(x: 0, y: 51, width: size.width, height: 1))
        fill(UIColor(red: 0.2, green: 0.45, blue: 0.85, alpha: 1), CGRect(x: 0, y: size.height - 26, width: size.width, height: 26))
        for (index, color) in [UIColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            color.setFill()
            UIBezierPath(ovalIn: CGRect(x: 19 + CGFloat(index) * 23, y: 19, width: 14, height: 14)).fill()
        }
        func text(_ string: String, _ point: CGPoint, _ color: UIColor = .darkText) {
            (string as NSString).draw(at: point, withAttributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: color])
        }
        text("Orders.swift", CGPoint(x: size.width / 2 - 40, y: 18))
        for row in 0..<Int((size.height - 110) / 24) {
            text("文件 \(row + 1)", CGPoint(x: 14, y: 64 + CGFloat(row) * 24))
            text("let line\(row + 1) = \"第一列到最后一列\"", CGPoint(x: 214, y: 64 + CGFloat(row) * 24))
        }
        text("main", CGPoint(x: 10, y: size.height - 21), .white)
        text("UTF-8", CGPoint(x: size.width - 50, y: size.height - 21), .white)
        context.restoreGState()
        UIColor(white: 0.45, alpha: 1).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        return image
    }
}
