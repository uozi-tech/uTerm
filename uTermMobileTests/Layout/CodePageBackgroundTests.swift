import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// Code 页从状态栏到内容是同一个底色，浅深各一遍：有页头的列表、窄屏上收起页头的记录和终端都算。
/// 挂在宿主 App 自己的主窗口上、真的标签页层里：系统的底、安全区、工具栏都和 App 里一样。
@MainActor
final class CodePageBackgroundTests: XCTestCase {
    func testHeaderAndContentShareOneBackground() async throws {
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let suite = "CodePageBackgroundTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let relay = HostKeyChallengeRelay(), workspace = MobileWorkspace(), store = MobileStore()
        let tab = workspace.openHistory(MobileAgentHistoryFixture.tab(host: profile, source: MobileAgentHistoryFixture.source()))
        tab.runTerminalFactory = { MobileFakeTerminal.tab(host: $0, MobileFakeTerminalScript.transcript("working\r\n")).0 }
        _ = await MobileFakeClaudeHistory.settle(tab)
        defer { tab.close() }
        let model = try XCTUnwrap(tab.connection.history)
        let file = try XCTUnwrap(model.visibleFiles.first { $0.tool == .codex })
        store.tab = .code
        store.showWorkspace = false

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController, originalStyle = window.overrideUserInterfaceStyle
        defer {
            window.rootViewController = original
            window.overrideUserInterfaceStyle = originalStyle
        }
        window.rootViewController = UIHostingController(rootView: ZStack { MobileTabShellLayer(); WorkspaceLayer() }
            .environment(store).environment(workspace).environment(relay).environment(TerminalActivityCenter())
            .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                            dataStore: LANSyncDataStore(container: container)))
            .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                            defaults: defaults))
            .environment(CloudKitSyncMonitor())
            .modelContainer(container).defaultAppStorage(defaults)
            .environment(\.mAccent, M.accent).tint(M.accent))

        for style in [UIUserInterfaceStyle.dark, .light] {
            window.overrideUserInterfaceStyle = style
            let mode = style == .dark ? "dark" : "light"
            tab.backToList()
            try await check("list-" + mode, window)
            tab.select(file)
            _ = await MobileFakeTerminal.waitUntil { model.transcript?.reachedStart == true }
            try await check("record-" + mode, window)
            if let run = tab.runs.runs.first {
                tab.setShowsTerminal(run.id, true)
            } else {
                let plan = try XCTUnwrap(model.resumeCommand(for: file))
                tab.resumeInPlace(file, command: plan.command, directory: plan.directory, container: container, relay: relay)
                let run = try XCTUnwrap(tab.runs.focused)
                _ = await MobileFakeTerminal.waitUntilConnected(run.terminal.controller)
            }
            // 终端自己的底跟着终端配色走，只比状态栏和它下面那条标题。
            try await check("terminal-" + mode, window, includesContent: false)
            if let run = tab.runs.runs.first { tab.setShowsTerminal(run.id, false) }
        }
    }

    private func check(_ name: String, _ window: UIWindow, includesContent: Bool = true) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(1_200))
        let bounds = window.bounds, insets = window.safeAreaInsets
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        let shot = XCTAttachment(image: image)
        shot.name = "code-page-" + name
        shot.lifetime = .keepAlways
        add(shot)
        let pixels = try XCTUnwrap(image.cgImage.flatMap(Pixels.init))
        // 贴着右边的一条：没有字和按钮。状态栏一处、页头一处、内容两处；状态栏在侧边时（Duo 展开）再加侧边那一条。
        let x = bounds.width - insets.right - 5
        var points = [CGPoint(x: x, y: max(2, insets.top / 2)), CGPoint(x: x, y: insets.top + 6)]
        if includesContent { points += [CGPoint(x: x, y: insets.top + 130), CGPoint(x: x, y: bounds.height * 0.6)] }
        if insets.left > 10 { points.append(CGPoint(x: 5, y: bounds.height * 0.6)) }
        if insets.right > 10 { points.append(CGPoint(x: bounds.width - 5, y: bounds.height * 0.6)) }
        let colors = points.map { pixels[Int($0.x * image.scale), Int($0.y * image.scale)] }
        print("[code-page] \(name) \(bounds.size) 安全区 \(insets) 颜色 \(colors)")
        let last = try XCTUnwrap(colors.last)
        for (point, color) in zip(points, colors) {
            XCTAssertTrue(zip(color, last).allSatisfy { abs(Int($0) - Int($1)) <= 2 }, "\(name)：\(point) 是 \(color)，别处是 \(last)")
        }
    }

    private struct Pixels {
        let width: Int, bytes: [UInt8]

        init?(_ image: CGImage) {
            let width = image.width, height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.width = width
            self.bytes = bytes
        }

        subscript(x: Int, y: Int) -> [UInt8] { (0..<3).map { bytes[(y * width + x) * 4 + $0] } }
    }
}
