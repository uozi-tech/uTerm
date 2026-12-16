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
            .environment(\.mAccent, M.accent)
            .tint(M.accent)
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
    var firstTextField: UITextField? {
        (self as? UITextField) ?? subviews.lazy.compactMap(\.firstTextField).first
    }
}
