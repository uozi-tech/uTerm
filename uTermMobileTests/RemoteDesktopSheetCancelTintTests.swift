import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 远程桌面里弹出的面板（窗口模式、解锁密码）左上角的「取消」：iOS 26 把它画成玻璃胶囊，
/// 胶囊里的字不该染成强调色——蓝字落在深灰玻璃上发闷，和标题的白字也不是一套（2026-11-28 Duo 实测报）。
/// 手机系统是浅色、深色都要成立：远程桌面这一屏永远按深色画，系统浅色时更容易配错。
@MainActor
final class RemoteDesktopSheetCancelTintTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    func testWindowPickerCancelIsNotAccentTintedInDarkSystem() async throws {
        try await assertCancelNeutral(system: .dark)
    }

    func testWindowPickerCancelIsNotAccentTintedInLightSystem() async throws {
        try await assertCancelNeutral(system: .light)
    }

    private func assertCancelNeutral(system: UIUserInterfaceStyle) async throws {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800)
        // 和 `MobileRootView` 盖远程桌面时给的环境一样：强调色 + 这一屏强制深色。
        let root = Color.black
            .sheet(isPresented: .constant(true)) {
                RemoteDesktopWindowPicker(session: session, canvasSize: CGSize(width: 800, height: 400))
            }
            .environment(\.colorScheme, .dark)
            .environment(\.mAccent, M.accent)
            .tint(M.accent)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = system
        window.rootViewController = UIHostingController(rootView: root)
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window

        // 弹层里的导航栏：「取消」在它左边那一段（标题居中，白字，不会被算成蓝）。
        var bar: UINavigationBar?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(150))
            let presented = window.rootViewController?.presentedViewController?.view
            bar = presented?.allSubviews.compactMap { $0 as? UINavigationBar }.first { !$0.bounds.isEmpty }
            if bar != nil { break }
        }
        let navigationBar = try XCTUnwrap(bar, "弹层里没有导航栏")
        try await Task.sleep(for: .seconds(1)) // 等弹出动画停稳

        let barFrame = window.convert(navigationBar.bounds, from: navigationBar)
        let frame = CGRect(x: barFrame.minX, y: barFrame.minY, width: barFrame.width * 0.3, height: barFrame.height)
        let pixels = window.rgbPixels(in: frame)
        if let image = window.snapshot(in: frame) {
            let attachment = XCTAttachment(image: image)
            attachment.name = "cancel-\(system == .dark ? "dark" : "light")"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertFalse(pixels.isEmpty)
        // 强调色（暗夜下约 18,127,226）蓝比红、绿都高出一大截；白字、灰玻璃三者差不多。
        let tinted = pixels.filter { Int($0.b) - Int(max($0.r, $0.g)) > 40 }
        XCTAssertLessThan(Double(tinted.count) / Double(pixels.count), 0.005,
                          "「取消」染成了强调色（系统 \(system == .dark ? "深色" : "浅色")，\(tinted.count)/\(pixels.count) 个蓝像素）")
    }
}

private extension UIView {
    var allSubviews: [UIView] { subviews.flatMap { [$0] + $0.allSubviews } }

    func snapshot(in rect: CGRect) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            drawHierarchy(in: bounds.offsetBy(dx: -rect.minX, dy: -rect.minY), afterScreenUpdates: true)
        }
    }

    func rgbPixels(in rect: CGRect) -> [(r: UInt8, g: UInt8, b: UInt8)] {
        guard let cg = snapshot(in: rect)?.cgImage else { return [] }
        let width = cg.width, height = cg.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: data.count, by: 4).map { (data[$0], data[$0 + 1], data[$0 + 2]) }
    }
}
