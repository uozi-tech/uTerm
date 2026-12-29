import CoreVideo
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 液态玻璃的浮动控件和手势引导压在真的 Mac 画面上是什么样，给人看：玻璃和视频层进程内都截不到，停住供外面截屏
/// （模拟器 `xcrun simctl io <udid> screenshot`）。每换一幕打印一行 `玻璃探针：<名字>`。
///
/// 跑法：`TEST_RUNNER_UTERM_GLASS_HOLD=3 xcodebuild test … -only-testing:uTermMobileTests/RemoteDesktopGlassProbe`。
/// 只看几幕：`TEST_RUNNER_UTERM_GLASS_SHOTS=keyboard,keyboard-zoomed-tools`；胶囊放左边：`TEST_RUNNER_UTERM_GLASS_SIDE=left`；
/// 键盘再高一截（第三方输入法顶上的工具条）：`TEST_RUNNER_UTERM_GLASS_KEYBOARD_EXTRA=58`。
@MainActor
final class RemoteDesktopGlassProbe: XCTestCase {
    func testHoldGlassControlsOnScreen() async throws {
        guard let hold = ProcessInfo.processInfo.environment["UTERM_GLASS_HOLD"].flatMap(Double.init) else {
            throw XCTSkip("只在手动截图时跑")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer {
            window.endEditing(true)
            window.rootViewController = original
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        let environment = ProcessInfo.processInfo.environment
        let suite = "glass-probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(RemoteDesktopHUDPosition(x: environment["UTERM_GLASS_SIDE"] == "left" ? 0 : 1, y: 0.9).rawValue,
                     forKey: DefaultsKey.remoteDesktopAssistPosition)
        if let extra = environment["UTERM_GLASS_KEYBOARD_EXTRA"].flatMap(Double.init) {
            let bar = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: extra))
            let getter: @convention(block) (AnyObject) -> UIView? = { _ in bar }
            class_addMethod(RemoteKeyInputView.self, #selector(getter: UIResponder.inputAccessoryView), imp_implementationWithBlock(getter), "@@:")
        }
        let shots = environment["UTERM_GLASS_SHOTS"]?.split(separator: ",").map(String.init)
            ?? ["controls", "tools", "keyboard", "keyboard-tools", "keyboard-zoomed-tools", "intro-0", "intro-1", "intro-3", "intro-4"]
        for (name, orientation) in [("portrait", UIInterfaceOrientationMask.portrait), ("landscape", .landscapeRight),
                                    ("landscapeLeft", .landscapeLeft)] {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            try await Task.sleep(for: .seconds(1.2))
            let size = CGSize(width: 1512, height: 982)
            for shot in shots {
                let client = RemoteMacClient(macName: "MacBook Pro", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                             identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
                client.adoptFeaturesForTesting([RemoteFeature.desktopWindows, RemoteFeature.desktopAudio])
                let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964)
                session.showGalleryWindow(try desktop(size), windowID: nil, title: nil, pointSize: size)
                let screen = RemoteDesktopScreen(client: client, started: session, keyBar: shot.hasPrefix("keyboard"), hud: shot == "tools",
                                                 toolbar: shot.hasSuffix("tools"), gestureIntro: false, onClose: {})
                let step = shot.hasPrefix("intro") ? Int(shot.suffix(1)) : nil
                window.rootViewController = UIHostingController(rootView: ZStack {
                    screen
                    if let step {
                        RemoteDesktopGestureIntro(touchMode: false, wholeScreen: true, startAt: step) {}
                            .environment(\.colorScheme, .dark)
                    }
                }.defaultAppStorage(defaults))
                window.makeKeyAndVisible()
                // 画布挂上之后再送一次画面：挂上之前送的那张它收不到。
                try await Task.sleep(for: .milliseconds(300))
                session.showGalleryWindow(try desktop(size), windowID: nil, title: nil, pointSize: size)
                try await Task.sleep(for: .milliseconds(shot.hasPrefix("keyboard") ? 1_500 : 900))
                if shot.contains("zoomed") {
                    // 放大着时多一个「适配屏幕」，图标最多。
                    canvas(in: window)?.onZoomedChange?(true)
                    try await Task.sleep(for: .milliseconds(600))
                }
                print("玻璃探针：\(name)-\(shot)")
                try await Task.sleep(for: .seconds(hold))
                window.endEditing(true)
                session.stop()
            }
        }
    }

    private func canvas(in view: UIView) -> RemoteDesktopCanvasView? {
        (view as? RemoteDesktopCanvasView) ?? view.subviews.lazy.compactMap { self.canvas(in: $0) }.first
    }

    /// 停在远程桌面页上给人（或模拟器的合成触摸）操作：按住胶囊呼出快捷面板。
    ///
    /// 跑法：`TEST_RUNNER_UTERM_PANEL_HOLD=60 xcodebuild test … -only-testing:…/testHoldForQuickPanel`，横屏加 `TEST_RUNNER_UTERM_PANEL_LANDSCAPE=1`。
    func testHoldForQuickPanel() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let hold = environment["UTERM_PANEL_HOLD"].flatMap(Double.init) else { throw XCTSkip("只在手动操作时跑") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer {
            window.endEditing(true)
            window.rootViewController = original
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: environment["UTERM_PANEL_LANDSCAPE"] == nil ? .portrait : .landscapeRight))
        try await Task.sleep(for: .seconds(1.2))
        // `UTERM_PANEL_INTRO=1`：先放一遍引导里「快捷面板」那一步，看完再操作（2026-12-26 真机上看完引导后推边没反应）。
        let intro = environment["UTERM_PANEL_INTRO"] != nil
        if intro {
            UserDefaults.standard.set(true, forKey: DefaultsKey.remoteDesktopTrackpadIntroSeen)
            UserDefaults.standard.removeObject(forKey: DefaultsKey.remoteDesktopPanelIntroSeen)
        }
        let size = CGSize(width: 1512, height: 982)
        let client = RemoteMacClient(macName: "MacBook Pro", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 3024, maxHeight: 1964)
        session.showGalleryWindow(try desktop(size), windowID: nil, title: nil, pointSize: size)
        window.rootViewController = UIHostingController(rootView: RemoteDesktopScreen(client: client, started: session,
                                                                                      gestureIntro: intro, onClose: {}))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(500))
        session.showGalleryWindow(try desktop(size), windowID: nil, title: nil, pointSize: size)
        if #available(iOS 27.1, *), let view = window.rootViewController?.view {
            print("系统报的遮挡区 \(view.reservedRegions(kind: .occlusion, options: .includeInactive).map { ($0.frame, $0.isActive) })")
        }
        print("快捷面板探针：可以操作了；窗口 \(window.bounds.size)，安全区 \(window.safeAreaInsets)")
        try await Task.sleep(for: .seconds(hold))
        session.stop()
    }

    /// 彩色壁纸上一大扇白窗口：玻璃底下最难看清图标的一种。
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
        let colors: [UIColor] = [.systemBlue, .systemTeal, .systemIndigo, .systemOrange]
        for (index, x) in stride(from: -size.height, to: size.width, by: 160).enumerated() {
            let stripe = UIBezierPath()
            stripe.move(to: CGPoint(x: x, y: size.height))
            stripe.addLine(to: CGPoint(x: x + size.height, y: 0))
            stripe.addLine(to: CGPoint(x: x + size.height + 160, y: 0))
            stripe.addLine(to: CGPoint(x: x + 160, y: size.height))
            colors[index % colors.count].setFill()
            stripe.fill()
        }
        let page = CGRect(x: size.width * 0.4, y: 70, width: size.width * 0.6, height: size.height * 0.86)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: page, cornerRadius: 14).fill()
        let font: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 20), .foregroundColor: UIColor.black]
        for line in 0..<24 {
            ("第 \(line + 1) 行　The quick brown fox jumps over the lazy dog. 0123456789" as NSString)
                .draw(at: CGPoint(x: page.minX + 30, y: page.minY + 40 + CGFloat(line) * 32), withAttributes: font)
        }
        return image
    }
}
