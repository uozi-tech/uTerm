import CoreVideo
import UIKit
import XCTest
@testable import uTermMobile

/// 菜单栏让开屏幕圆角的样子，给人看：横屏铺满一张假 Mac 桌面，停 N 秒供截屏（画面在 `AVSampleBufferDisplayLayer` 里，
/// 进程内截不到，要在外面截：模拟器 `xcrun simctl io <udid> screenshot`，真机看实物）。
///
/// 跑法：`TEST_RUNNER_UTERM_MENUBAR_HOLD=20 xcodebuild test … -only-testing:uTermMobileTests/RemoteDesktopMenuBarProbe`。
/// 前一半时间照原样画，后一半收起来，看得见过渡。
@MainActor
final class RemoteDesktopMenuBarProbe: XCTestCase {
    func testHoldNarrowedMenuBarOnScreen() async throws {
        guard let hold = ProcessInfo.processInfo.environment["UTERM_MENUBAR_HOLD"].flatMap(Double.init) else {
            throw XCTSkip("只在手动截图时跑")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer { window.rootViewController = original }
        let controller = UIViewController()
        window.rootViewController = controller
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        try await Task.sleep(for: .seconds(1.5))

        let view = window.bounds.size
        let factor = max(1280 / view.width, 800 / view.height)
        let display = CGSize(width: (view.width * factor).rounded(), height: (view.height * factor).rounded())
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 2560, maxHeight: 1600)
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        defer { canvas.teardown() }
        canvas.frame = controller.view.bounds
        controller.view.addSubview(canvas)
        session.showGalleryWindow(try desktop(display), windowID: nil, title: nil, pointSize: display)
        canvas.updateContentSize(display)
        canvas.layoutIfNeeded()
        try await Task.sleep(for: .seconds(hold / 2))

        // 桌面静止、菜单栏高度比画面晚到：不再送新画面，盖上去的那条也得有内容。
        canvas.updateMenuBarHeight(30)
        try await Task.sleep(for: .seconds(hold / 2))
        let fit = try XCTUnwrap(canvas.menuBarFit, "屏幕 \(view) 没有收菜单栏")
        XCTAssertEqual(fit, canvas.menuBarRestFit)
        print("菜单栏探针：屏幕 \(view)，左让 \(fit.left * view.width)，右让 \(fit.right * view.width)")
    }

    /// 斜条纹壁纸（接缝最显眼的一种）+ 透明菜单栏 + 一扇窗口。
    private func desktop(_ size: CGSize) throws -> CVPixelBuffer {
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
        let colors: [UIColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemMint]
        for (index, x) in stride(from: -size.height, to: size.width, by: 60).enumerated() {
            let stripe = UIBezierPath()
            stripe.move(to: CGPoint(x: x, y: size.height))
            stripe.addLine(to: CGPoint(x: x + size.height, y: 0))
            stripe.addLine(to: CGPoint(x: x + size.height + 60, y: 0))
            stripe.addLine(to: CGPoint(x: x + 60, y: size.height))
            colors[index % colors.count].setFill()
            stripe.fill()
        }
        let font: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: UIColor.black]
        ("\u{F8FF}   访达   文件   编辑   显示   前往   窗口   帮助" as NSString).draw(at: CGPoint(x: 14, y: 7), withAttributes: font)
        let clock = "12月25日 周五 14:32" as NSString
        clock.draw(at: CGPoint(x: size.width - 14 - clock.size(withAttributes: font).width, y: 7), withAttributes: font)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: CGRect(x: size.width * 0.3, y: 120, width: size.width * 0.4, height: size.height * 0.5),
                     cornerRadius: 12).fill()
        return image
    }
}
