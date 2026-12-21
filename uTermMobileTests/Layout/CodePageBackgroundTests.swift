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
            .environment(\.mAccent, M.accentInk).tint(M.accentInk))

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

    /// Duo 展开横屏（951×669，右边 84pt 是状态栏那一列）：列表、控制台、状态栏那一列、最顶上是同一个底色；
    /// 主机名那一行在最顶上，不再空一截（2026-12-20 用户报）。收起列表、还没取到聊天的样子也各拍一张。
    func testUnfoldedDuoIsOneBackgroundUpToTheStatusColumn() async throws {
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let suite = "CodePageBackgroundTests.duo.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = RemoteMacClient(macName: "Jacky 的 MacBook Pro", endpoint: .hostPort(host: "127.0.0.1", port: 1),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.adoptFeaturesForTesting([RemoteFeature.consoles, RemoteFeature.localShell])
        let console = UUID()
        client.receiveConsoles(.init(consoles: [RemoteConsoleInfo(
            id: console, name: "nginx-ui-console", directory: "/srv/nginx-ui", state: "running", connected: true,
            revision: 1, waiting: 6, lastActivity: nil, attention: nil)]))
        let source = MobileAgentHistoryFixture.source()
        let code = ClaudeHistoryTab(host: client.filesTabHost, connection: AgentHistoryConnection(
            preferredDirectory: nil, tools: AgentHistoryTool.allCases, followsCurrentProject: false,
            makeSource: { _, _ in source },
            connect: { _ in MobileFakeClaudeTree(home: MobileClaudeFixture.home, files: []) }), remoteMac: client)
        await code.connection.open()
        _ = await MobileFakeClaudeHistory.settle(code)
        defer { code.close() }
        var fails = true
        let chat = ConsoleRemoteChat(consoleID: console) { request in
            if fails { throw RemoteAttachError.unreachable("Mac 没有回应。可能已睡眠，或网络不稳定。") }
            return RemoteConsoleReply(requestID: request.requestID, revision: 1, items: [
                ConsoleChatItem(role: .claude, kind: .message, text: "两个 PR 都过了 CI，要不要现在合并？"),
                ConsoleChatItem(role: .user, kind: .message, text: "先合第一个")], reset: true)
        }
        code.consoleChats[console] = chat
        code.selectConsole(console)
        let store = MobileStore(), workspace = MobileWorkspace()
        store.tab = .code
        workspace.openHistory(code)

        let size = CGSize(width: 951, height: 669)
        var chrome = MChromeGeometry()
        chrome.root = CGRect(x: 0, y: 0, width: size.width - 84, height: size.height)
        chrome.safeAreaInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 84)
        chrome.topBar = CGRect(x: 24, y: 10, width: 820, height: 48)
        let host = UIHostingController(rootView: ZStack { MobileTabShellLayer(); WorkspaceLayer() }
            .environment(store).environment(workspace).environment(HostKeyChallengeRelay()).environment(TerminalActivityCenter())
            .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                            dataStore: LANSyncDataStore(container: container)))
            .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()),
                                            defaults: defaults))
            .environment(CloudKitSyncMonitor())
            .modelContainer(container).defaultAppStorage(defaults)
            .environment(\.mChrome, chrome).environment(\.scenePhase, .active)
            .environment(\.mAccent, M.accent).tint(M.accent))
        let scene = try XCTUnwrap(MobileProbeWindow.activeScene())
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.windowLevel = MobileProbeWindow.level
        window.isHidden = false
        window.frame = CGRect(origin: .zero, size: size)
        // 把这台模拟器自己的安全区抵掉，只留右边那一列。
        let own = window.safeAreaInsets
        host.additionalSafeAreaInsets = UIEdgeInsets(top: -own.top, left: -own.left, bottom: -own.bottom, right: 84 - own.right)
        defer { window.isHidden = true; window.rootViewController = nil }
        let shots = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"].map { URL(fileURLWithPath: $0) }

        func shoot(_ name: String) async throws {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(900))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            if let shots { try image.pngData()?.write(to: shots.appendingPathComponent("code-duo-\(name).png")) }
            let pixels = try XCTUnwrap(image.cgImage.flatMap(Pixels.init))
            // 列表右边沿、详情（标题行上沿、中间）、状态栏那一列的上中下。
            let points = [CGPoint(x: 296, y: 3), CGPoint(x: 600, y: 3), CGPoint(x: 860, y: 300), CGPoint(x: 875, y: 3),
                          CGPoint(x: 945, y: 200), CGPoint(x: 945, y: 660)]
            let colors = points.map { pixels[Int($0.x * image.scale), Int($0.y * image.scale)] }
            print("[code-duo] \(name) \(colors)")
            for (point, color) in zip(points, colors) {
                XCTAssertTrue(zip(color, colors[0]).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
                              "\(name)：\(point) 是 \(color)，列表是 \(colors[0])")
            }
        }
        for style in [UIUserInterfaceStyle.dark, .light] {
            window.overrideUserInterfaceStyle = style
            let mode = style == .dark ? "dark" : "light"
            if fails {
                try await shoot("failed-" + mode)
                XCTAssertFalse(chat.hasLoaded)
                fails = false
                await chat.reload()
                XCTAssertTrue(chat.hasLoaded)
                XCTAssertNil(chat.error)
            }
            try await shoot("console-" + mode)
            code.listCollapsed = true
            try await shoot("collapsed-" + mode)
            code.listCollapsed = false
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
