import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 远程桌面独占全屏时，本机窗口的红绿灯不能露在那台 Mac 的菜单栏上面（2026-12-20 user 截图：一排「灰、灰、绿」
/// 压在远端的苹果菜单上）。
///
/// **必须用 SwiftUI 自己管的场景窗口测**：把藏好的标题栏放出来、把 `.resizable` 写回 `styleMask`（AppKit 随之新建三颗按钮）
/// 的都是 SwiftUI 给场景窗口配的窗口控制器。普通 `NSWindow` + `NSHostingView` 里没有它，缺陷不出现，用例会假绿。
@MainActor
final class RemoteDesktopFullScreenChromeTests: XCTestCase {
    private static let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    func testExclusiveFullScreenKeepsTrafficLightsHidden() async throws {
        let window = try await openSceneWindow(nativeWindowMode: false)
        defer { window.close() }
        XCTAssertEqual(visibleButtons(in: window), 3, "平时红绿灯照常露着")
        let frame = window.frame

        try enterFullScreen(window)
        try await assertChromeStaysHidden(in: window)

        // SwiftUI 重算窗口配置时最容易把标题栏放出来：换标题、失去再得到焦点各来一次。
        window.title = "after-enter"
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try await assertChromeStaysHidden(in: window)

        try leaveFullScreen(window)
        try await waitUntil("退出全屏后红绿灯没回来") { self.visibleButtons(in: window) == 3 && window.frame == frame }
        XCTAssertTrue(window.styleMask.isSuperset(of: [.closable, .miniaturizable, .resizable]))

        // 再进一次：按钮实例已经换过一轮。
        try enterFullScreen(window)
        try await assertChromeStaysHidden(in: window)
        try leaveFullScreen(window)
        try await waitUntil("第二次退出全屏后红绿灯没回来") { self.visibleButtons(in: window) == 3 }
    }

    /// 无边框的单窗口模式平时就藏着本机红绿灯（露的是远端窗口自己那三颗），进出全屏前后都不能露出来。
    func testNativeWindowModeKeepsTrafficLightsHiddenAcrossFullScreen() async throws {
        let window = try await openSceneWindow(nativeWindowMode: true)
        defer { window.close() }
        try await waitUntil("无边框模式下红绿灯没藏") { self.visibleButtons(in: window) == 0 }

        try enterFullScreen(window)
        try await assertChromeStaysHidden(in: window)

        try leaveFullScreen(window)
        try await waitUntil("退出全屏后窗口样式没还原") {
            window.styleMask.isSuperset(of: [.closable, .miniaturizable, .resizable])
        }
        try await settle()
        XCTAssertEqual(visibleButtons(in: window), 0, "退出全屏后本机红绿灯不能露出来")
    }

    /// SwiftUI 按场景名把窗口位置记进设置，测试宿主和正式版共用那一份：关窗之后删掉，别留给正式版，
    /// 也别让下一次跑从上一次的全屏大小起步。
    override func tearDown() async throws {
        try await settle()
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame \(Self.sceneID)") {
            defaults.removeObject(forKey: key)
        }
        try await super.tearDown()
    }

    // MARK: - 工具

    /// 用例自己的场景：每扇窗口一个 `RemoteDesktopContent`，外框修饰和 App 里一样。
    private static let sceneID = "remote-desktop-fullscreen-tests"
    private static let openScene: (Bool) -> Void = {
        let scene = NSHostingSceneRepresentation {
            WindowGroup(sceneID, id: sceneID, for: Bool.self) { $native in
                SceneRoot(nativeWindowMode: native ?? false)
            }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 800, height: 500)
            .restorationBehavior(.disabled)
        }
        NSApplication.shared.addSceneRepresentation(scene)
        return { scene.environment.openWindow(id: sceneID, value: $0) }
    }()

    private struct SceneRoot: View {
        let nativeWindowMode: Bool
        @State private var model: RemoteDesktopWindowModel

        init(nativeWindowMode: Bool) {
            self.nativeWindowMode = nativeWindowMode
            let target = ProviderTarget(id: "desk", kind: "mac", name: "desk", privilege: "control",
                                        features: ["screen", "pointer"], availability: .ready)
            let session = ProviderDesktopSource.session(target: target, maxWidth: 1280, maxHeight: 720,
                                                        maxFrameRate: 60) { _ in nil }
            _model = State(initialValue: RemoteDesktopWindowModel(client: session.client, session: session,
                                                                  windowID: nativeWindowMode ? 42 : nil))
        }

        var body: some View {
            RemoteDesktopContent(model: model, nativeWindowMode: nativeWindowMode)
                .remoteDesktopWindowChrome(title: "desk", nativeBorderless: nativeWindowMode)
                .onDisappear { model.close() }
        }
    }

    private func openSceneWindow(nativeWindowMode: Bool) async throws -> NSWindow {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        func opened() -> NSWindow? {
            NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.styleMask.contains(.titled) }
        }
        Self.openScene(nativeWindowMode)
        try await waitUntil("场景窗口没开出来") {
            // 全屏会铺满整块屏：看不见、不接鼠标，不打扰正在用这台 Mac 的人。
            opened()?.alphaValue = 0
            opened()?.ignoresMouseEvents = true
            return opened()?.isVisible == true
        }
        let window = try XCTUnwrap(opened())
        try await settle()
        return window
    }

    /// 绿色按钮被接管成「切换独占全屏」，按它等于用户点了它。
    private func enterFullScreen(_ window: NSWindow) throws {
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        // 没被接管的绿钮会把窗口送进系统原生全屏（切走用户正看着的桌面），先核对再按。
        _ = try XCTUnwrap(zoom.target as? NSView, "绿色按钮没被远程桌面接管")
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(zoom.action), to: zoom.target, from: zoom))
    }

    /// 全屏里没有按钮可按，走 ⌃⌥⌘F。
    private func leaveFullScreen(_ window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option, .command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: UInt16(RemoteDesktopKeyboardCapture.fullScreenEscapeKeyCode)))
        NSApp.sendEvent(event)
    }

    /// 进全屏、等 SwiftUI 那几轮回写都跑完之后：三颗都不可见，窗口也没有变回可缩放。
    private func assertChromeStaysHidden(in window: NSWindow, file: StaticString = #filePath, line: UInt = #line) async throws {
        // 只比大小：测试宿主不在前台、藏不了菜单栏，系统会把窗口往下挪一个菜单栏的高度。
        try await waitUntil("没进独占全屏", file: file, line: line) { window.frame.size == window.screen?.frame.size }
        try await settle()
        XCTAssertEqual(visibleButtons(in: window), 0, "独占全屏时本机红绿灯露了出来", file: file, line: line)
        XCTAssertTrue(window.styleMask.isDisjoint(with: [.closable, .miniaturizable, .resizable]),
                      "独占全屏时窗口样式被写回：\(window.styleMask.rawValue)", file: file, line: line)
    }

    private func visibleButtons(in window: NSWindow) -> Int {
        Self.buttons.filter { window.standardWindowButton($0)?.isHiddenOrHasHiddenAncestor == false }.count
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    private func waitUntil(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail(message, file: file, line: line)
    }
}
