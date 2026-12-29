import CoreVideo
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 窗口模式让开屏幕圆角和摄像头开孔的样子，给人看：按这台设备量出来的边距摆一扇假 Mac 窗口，竖握、横握各停 N 秒供截屏
/// （画面在 `AVSampleBufferDisplayLayer` 里，进程内截不到，要在外面截：`xcrun simctl io <udid> screenshot`，真机看实物）。
/// 每种握法各看四扇窗口：带状态栏的编辑器、底边正好压在文字上的网页（浅色、深色）、弹着键盘的网页。
///
/// 跑法：`TEST_RUNNER_UTERM_WINDOWROOM_HOLD=8 xcodebuild test … -only-testing:uTermMobileTests/RemoteDesktopWindowRoomProbe`。
/// 模拟器展不开 Duo 时：在 iPad 上给 `TEST_RUNNER_UTERM_WINDOWROOM_DUO=1`，在屏幕左上角按 Duo 内屏的大小和边距摆。
/// 自动截：再给 `TEST_RUNNER_UTERM_WINDOWROOM_SHOTS=<目录>`，每停住一处就在里面放一个 `<名字>.ready`，外面截完删掉它再往下走
/// （最多等 `HOLD` 秒）。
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

            let asDuo = ProcessInfo.processInfo.environment["UTERM_WINDOWROOM_DUO"] != nil
            if asDuo, orientation != .portrait { continue }
            let view = asDuo ? CGSize(width: 951, height: 669) : window.bounds.size
            if asDuo { measured = RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14) }
            print("窗口模式探针：\(scene.effectiveGeometry.interfaceOrientation.rawValue) 屏幕 \(view)，让 \(measured)")
            let room = RemoteDesktopWindowRoom.room(view, insets: measured)
            let size = try XCTUnwrap(RemoteDesktopWindowFit.size(canvas: room, textScale: RemoteDesktopWindowFit.sharpest,
                                                                 displayScale: window.screen.scale))
            let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                         identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
            let session = RemoteDesktopSession(client: client, maxWidth: 2560, maxHeight: 2560)
            let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
            defer { canvas.teardown() }
            canvas.frame = CGRect(origin: .zero, size: view)
            canvas.layer.cornerRadius = asDuo ? 55 : 0
            controller.view.addSubview(canvas)
            session.showGalleryWindow(try image(size, .editor), windowID: 1, title: "Orders.swift", pointSize: size)
            canvas.updateContentSize(size)
            canvas.updateStreamPixels(CGSize(width: size.width * 2, height: size.height * 2))
            canvas.updateWindowInsets(measured)
            canvas.layoutIfNeeded()
            let name = "\(Int(view.width))x\(Int(view.height))-\(scene.effectiveGeometry.interfaceOrientation.rawValue)"
            try await pause(hold, "\(name)-editor")
            XCTAssertEqual(canvas.windowEdgeFill != nil, measured != .zero)
            for look in [Look.page, .darkPage] {
                session.showGalleryWindow(try image(size, look), windowID: 1, title: "Page", pointSize: size)
                try await pause(hold, "\(name)-\(look)")
            }
            // 弹着键盘：窗口底边贴着键盘，光标在最上面时窗口上沿让开圆角。
            canvas.fitHeight = view.height
            canvas.coveredBottom = view.height * 0.45
            canvas.setNeedsLayout()
            canvas.layoutIfNeeded()
            session.showGalleryWindow(try image(size, .page), windowID: 1, title: "Page", pointSize: size)
            try await pause(hold, "\(name)-keyboard")
        }
    }

    /// 连着送 6 秒画面（每秒 60 张，Duo 内屏大小的窗口），量这个进程用了多少 CPU，供改补边前后对比。
    /// 送到显示服务的那一半在外面量（`ps` 看模拟器的 `backboardd` 和渲染服务）：开始和结束时各打印一行。
    func testCostOfStreaming() async throws {
        guard ProcessInfo.processInfo.environment["UTERM_WINDOWROOM_COST"] != nil else { throw XCTSkip("只在手动对比时跑") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer { window.rootViewController = original }
        window.rootViewController = UIViewController()
        let size = CGSize(width: 1303, height: 961)
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 2852, maxHeight: 2007)
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        defer { canvas.teardown() }
        canvas.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.rootViewController?.view.addSubview(canvas)
        let frames = [try image(size, .page), try image(size, .editor)]
        session.showGalleryWindow(frames[0], windowID: 1, title: "Page", pointSize: size)
        canvas.updateContentSize(size)
        canvas.updateWindowInsets(RemoteDesktopEdgeInsets(left: 41, top: 14, right: 41, bottom: 14))
        canvas.layoutIfNeeded()
        XCTAssertNotNil(canvas.windowEdgeFill)
        try await Task.sleep(for: .seconds(2))
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        print("补边开销 开始")
        let start = cpu(), clock = ContinuousClock(), begun = clock.now
        for index in 0..<360 {
            session.receiver.showGalleryImage(frames[index % 2])
            try await clock.sleep(until: begun + .milliseconds(Double(index + 1) * 1000 / 60))
        }
        print("补边开销 结束：进程 CPU \(String(format: "%.3f", cpu() - start)) 秒 / 6 秒")
    }

    private func pause(_ hold: Double, _ name: String) async throws {
        try await Task.sleep(for: .seconds(0.8))
        guard let folder = ProcessInfo.processInfo.environment["UTERM_WINDOWROOM_SHOTS"] else {
            return try await Task.sleep(for: .seconds(hold))
        }
        let flag = URL(fileURLWithPath: folder).appendingPathComponent("\(name).ready")
        try Data().write(to: flag)
        let deadline = Date().addingTimeInterval(hold)
        while FileManager.default.fileExists(atPath: flag.path), Date() < deadline { try await Task.sleep(for: .seconds(0.1)) }
    }

    private enum Look { case editor, page, darkPage }

    /// 采集到的窗口：圆角外面是黑的，最外圈有一道描边；标题栏、侧栏、状态栏颜色各不同，接不上一眼看得出。
    private func image(_ size: CGSize, _ look: Look) throws -> CVPixelBuffer {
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
        if look != .editor { page(size, dark: look == .darkPage, fill: fill) } else {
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
        }
        context.restoreGState()
        UIColor(white: 0.45, alpha: 1).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        return image
    }

    /// 一篇网页：没有状态栏，最后一行字正好被窗口底边切掉一半；右边一列灰底，顶上一条深色工具条。
    private func page(_ size: CGSize, dark: Bool, fill: (UIColor, CGRect) -> Void) {
        let ink: UIColor = dark ? UIColor(white: 0.9, alpha: 1) : .darkText
        fill(dark ? UIColor(white: 0.11, alpha: 1) : .white, CGRect(origin: .zero, size: size))
        fill(dark ? UIColor(white: 0.17, alpha: 1) : UIColor(white: 0.965, alpha: 1), CGRect(x: 0, y: 0, width: size.width * 0.28, height: size.height))
        fill(dark ? UIColor(white: 0.2, alpha: 1) : UIColor(white: 0.94, alpha: 1), CGRect(x: size.width * 0.78, y: 90, width: size.width * 0.15, height: size.height))
        fill(UIColor(red: 0.11, green: 0.13, blue: 0.15, alpha: 1), CGRect(x: size.width * 0.28, y: 52, width: size.width, height: 38))
        for (index, color) in [UIColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            color.setFill()
            UIBezierPath(ovalIn: CGRect(x: 19 + CGFloat(index) * 23, y: 19, width: 14, height: 14)).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: ink]
        // 从底边往上排：最后一行露出上面大半截。
        for (row, y) in stride(from: size.height - 13, to: 100, by: -28).enumerated() {
            ("最近 \(row + 1)" as NSString).draw(at: CGPoint(x: 22, y: y), withAttributes: attributes)
            let line = "走。因工作关系，我时隔七年又回到这里，把实验室搬进了自己的办公室。" as NSString
            line.draw(in: CGRect(x: size.width * 0.33, y: y, width: size.width * 0.43, height: 20), withAttributes: attributes)
            ("目录 \(row + 1)" as NSString).draw(at: CGPoint(x: size.width * 0.8, y: y), withAttributes: attributes)
        }
    }
}
