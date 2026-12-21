import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 窗口模式里的「打开 App」页：进来就能打字，列表按查询筛选。图挂成附件给人眼验收。
@MainActor
final class RemoteAppLauncherPageTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    func testPageFocusesSearchAndFiltersInDark() async throws { try await checkPage(.dark, "dark") }
    func testPageFocusesSearchAndFiltersInLight() async throws { try await checkPage(.light, "light") }

    private func checkPage(_ style: UIUserInterfaceStyle, _ theme: String) async throws {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let launcher = RemoteAppLauncher(client: client)
        launcher.show(RemoteDesktopAppList(requestID: UUID(), apps: [
            RemoteDesktopApp(id: "/a/Calculator.app", name: "计算器", aliases: ["Calculator"]),
            RemoteDesktopApp(id: "/a/Notes.app", name: "备忘录", aliases: ["Notes"], running: true),
            RemoteDesktopApp(id: "/a/Xcode.app", name: "Xcode", running: true),
            RemoteDesktopApp(id: "/a/WeChat.app", name: "微信", aliases: ["WeChat"]),
        ]))
        let root = Color.black
            .sheet(isPresented: .constant(true)) {
                NavigationStack { RemoteAppLauncherPage(launcher: launcher) { _ in } }
                    .presentationBackground(M.canvas)
            }
            .environment(\.mAccent, M.accentInk)
            .tint(M.accentInk)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: root)
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window

        var field: UITextField?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(150))
            field = window.rootViewController?.presentedViewController?.view.firstTextField
            if field?.isFirstResponder == true { break }
        }
        let search = try XCTUnwrap(field, "页面里没有搜索框")
        XCTAssertTrue(search.isFirstResponder, "进来就能直接打字")
        try await Task.sleep(for: .seconds(1))
        attach(window, "launcher-page-\(theme)")

        search.insertText("wx")
        for _ in 0..<20 where launcher.query != "wx" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(launcher.results.map(\.name), ["微信"])
        try await Task.sleep(for: .milliseconds(500))
        attach(window, "launcher-page-query-\(theme)")
    }

    /// 点了一个 App、Mac 还没回话：地址连不通，`launch` 就一直停在等待。
    func testWaitingCoversListWithSpinnerAndCancels() async throws {
        let client = RemoteMacClient(macName: "测试 Mac", endpoint: .hostPort(host: "10.255.255.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let launcher = RemoteAppLauncher(client: client)
        let apps = (0..<30).map { RemoteDesktopApp(id: "/a/\($0).app", name: "App \($0)", running: $0 % 3 == 0) }
        launcher.show(RemoteDesktopAppList(requestID: UUID(), apps: apps))
        let root = Color.black
            .sheet(isPresented: .constant(true)) {
                NavigationStack { RemoteAppLauncherPage(launcher: launcher) { _ in } }
                    .presentationDetents([.medium, .large])
                    .presentationBackground(M.canvas)
            }
            .environment(\.mAccent, M.accentInk).tint(M.accentInk)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: root)
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window
        try await Task.sleep(for: .seconds(3))
        let launch = Task { await launcher.launch(apps[2], activate: false) }
        defer { launch.cancel() }
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(launcher.launching, apps[2])
        let spinner = try XCTUnwrap(window.rootViewController?.presentedViewController?.view.firstSpinner, "等待时没有转圈")
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertGreaterThan(spinner.bounds.width, 30, "要大到一眼看得见")
        attach(window, "launcher-waiting")
        // 键盘占着的那一段也要盖住：靠下的一条不该有列表的字和分隔线（整条同一个颜色）。
        let strip = CGRect(x: 40, y: window.bounds.height * 0.75, width: window.bounds.width - 80, height: 120)
        XCTAssertEqual(distinctColors(in: strip, of: window), 1, "等待时底下的列表露出来了")

        launcher.cancelLaunch()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.rootViewController?.presentedViewController?.view.firstSpinner, "取消后回到列表")
    }

    private func distinctColors(in rect: CGRect, of window: UIWindow) -> Int {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -rect.minX, dy: -rect.minY), afterScreenUpdates: true)
        }
        guard let cg = image.cgImage else { return 0 }
        var pixels = [UInt32](repeating: 0, count: cg.width * cg.height)
        let context = CGContext(data: &pixels, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return Set(pixels).count
    }

    private func attach(_ window: UIWindow, _ name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private extension UIView {
    var firstSpinner: UIActivityIndicatorView? {
        (self as? UIActivityIndicatorView) ?? subviews.lazy.compactMap(\.firstSpinner).first
    }

    var firstTextField: UITextField? {
        (self as? UITextField) ?? subviews.lazy.compactMap(\.firstTextField).first
    }
}
