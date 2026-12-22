import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 整个外壳（标签栏 / iPad 侧栏 + 首页）在这台设备上长什么样：挂到宿主 App 自己的主窗口，竖着、横着各拍一遍，存成附件。
/// iPhone、Duo、iPad 各跑一次就是全部形态；设了 `UTERM_STYLE_SHOTS_DIR` 时另写一份到那里。
///
/// 断言只管结构：侧栏该有时有、标签栏随之藏起、窄列表连成一块。图是给人看的。
/// 主机、Mac、Provider 的账户都在内存里，目录走不出网的假传输。
@MainActor
final class HomeShellSnapshotTests: XCTestCase {

    private struct CatalogTransport: ProviderHTTPTransport {
        let body: Data

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            ProviderHTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body)
        }
    }

    private static func target(_ name: String, kind: String = "mac", group: String? = nil, detail: String? = nil,
                               privilege: String = "control", ready: Bool = true,
                               features: [String] = ["screen", "pointer"]) -> [String: Any] {
        var target: [String: Any] = [
            "id": name, "kind": kind, "name": name, "privilege": privilege, "features": features,
            "availability": ready ? ["state": "ready"] : ["state": "unavailable", "code": "not_ready", "reason": "booting"],
        ]
        target["group"] = group
        target["detail"] = detail
        return target
    }

    private func filledDirectory() async throws -> ProviderDirectory {
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let account = ProviderAccount(id: UUID(), baseURL: "https://example.com", name: "云手机",
                                      deviceID: "device-1", addedAt: Date())
        try store.save(account)
        try store.saveKey(ProviderDeviceKeys.generate(preferEnclave: false), for: account.id)
        try store.saveTokens(ProviderTokenPair(
            tokenId: "tok-0", accessToken: "at-0", accessTokenExpiresAt: Date().addingTimeInterval(900),
            refreshToken: "rt-0", refreshTokenExpiresAt: Date().addingTimeInterval(86400), accountName: "me"),
            for: account.id)
        let body = try JSONSerialization.data(withJSONObject: ["revision": "r1", "targets": [
            Self.target("iPhone 测试机", kind: "ios-vm", detail: "iOS 27.1"),
            Self.target("ci-runner-arm64-ubuntu-noble-build-cache-primary-07", kind: "host", group: "CI",
                        detail: "Ubuntu 24.04 · aarch64", features: ["terminal", "files", "exec"]),
            Self.target("iPad 测试机", kind: "ios-vm", ready: false),
        ]])
        let name = "uTerm.tests.home-shell-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("home-shell-\(UUID().uuidString)"))
        let directory = ProviderDirectory(store: store, cache: cache, transport: CatalogTransport(body: body),
                                          defaults: UserDefaults(suiteName: name)!, authenticator: nil)
        await directory.refresh()
        return directory
    }

    private func container() throws -> ModelContainer {
        let container = try MobileFixtures.modelContainer(seed: .init(servers: 0, groups: 0, keys: 0, commands: 0, runs: 0, sessions: 0))
        let context = container.mainContext
        for (name, hex) in [("vps", "#22c55e"), ("内网", "#f59e0b")] {
            context.insert(ServerGroup(name: name, colorHex: hex))
        }
        for (index, host) in [("web-01", "vps"), ("db-01", "vps"), ("cache-01", "vps"), ("build-01", "vps"),
                              ("nas", "内网"), ("router", "内网"), ("printer", "内网")].enumerated() {
            let profile = ServerProfile()
            profile.name = host.0
            profile.host = "10.0.0.\(11 + index)"
            profile.username = "root"
            profile.group = host.1
            profile.sortOrder = index
            profile.isPinned = index == 0
            profile.lastConnectedAt = index < 3 ? Date(timeIntervalSinceNow: -Double(index + 1) * 7200) : nil
            context.insert(profile)
        }
        try context.save()
        return container
    }

    func testRenderShell() async throws {
        let container = try container()
        let suite = "HomeShellSnapshotTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        for (index, name) in ["Mac Studio", "MacBook Pro"].enumerated() {
            try identity.trust(RemotePeer(id: UUID(), name: name, publicKey: Data(repeating: UInt8(index + 3), count: 32), pairedAt: .now))
        }
        let macs = RemoteMacDirectory(identity: identity, defaults: defaults)
        let providers = try await filledDirectory()
        XCTAssertEqual(providers.sections.first?.rows.count, 3)
        let store = MobileStore(), workspace = MobileWorkspace()
        let hosts = try container.mainContext.fetch(FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)]))
        workspace.open(.files(FileTab(host: hosts[4])))
        let fake = MobileFakeTerminal.tab(host: hosts[0], MobileFakeTerminalScript.transcript("ready\r\n")).0
        workspace.open(.terminal(fake))
        store.recentDesktop = MRecentDesktop(
            client: RemoteMacClient(macName: "Mac Studio", endpoint: .hostPort(host: "127.0.0.1", port: 1), identity: identity),
            openedAt: Date(timeIntervalSinceNow: -300))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController, originalStyle = window.overrideUserInterfaceStyle, originalFrame = window.frame
        defer {
            window.rootViewController = original
            window.overrideUserInterfaceStyle = originalStyle
            window.frame = originalFrame
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
        window.rootViewController = UIHostingController(rootView: ZStack { MobileTabShellLayer(); WorkspaceLayer() }
            .mMeasuresChrome()
            .environment(store).environment(workspace).environment(HostKeyChallengeRelay()).environment(TerminalActivityCenter())
            .environment(LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                            dataStore: LANSyncDataStore(container: container)))
            .environment(macs).environment(providers).environment(CloudKitSyncMonitor())
            .modelContainer(container).defaultAppStorage(defaults)
            .environment(\.mAccent, M.accentInk).tint(M.accentInk))
        let device = UIDevice.current.name.replacingOccurrences(of: " ", with: "-")

        // iPad 顺带看「正在运行」条：横屏时在侧栏底部。
        if UIDevice.current.userInterfaceIdiom == .pad {
            store.parallelSessions = [ParallelRunSession(request: ParallelRunRequest(
                commandID: UUID(), name: "磁盘占用", command: "df -h", intent: "", aiAssisted: false, serverIDs: hosts.map(\.id)))]
        }

        for (orientation, name) in [(UIInterfaceOrientationMask.portrait, "portrait"), (.landscapeRight, "landscape")] {
            if UIDevice.current.userInterfaceIdiom == .pad {
                // iPad 的窗口不由 App 转向：直接把窗口摆成横屏那么大。
                let size = scene.screen.bounds.size, long = max(size.width, size.height), short = min(size.width, size.height)
                window.frame = CGRect(origin: .zero, size: name == "portrait" ? CGSize(width: short, height: long)
                                                                              : CGSize(width: long, height: short))
            } else {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            }
            try await Task.sleep(for: .seconds(1.5))
            store.tab = .home
            store.homeFilter = .all
            window.overrideUserInterfaceStyle = .light
            try await shoot("\(device)-\(name)-home", window)

            let sidebar = MobileSidebar.fits(windowWidth: window.bounds.width, idiom: UIDevice.current.userInterfaceIdiom)
            for tab in MTab.allCases where sidebar {
                store.tab = tab
                try await Task.sleep(for: .milliseconds(500))
                let shown = Self.tabBarController(in: window.rootViewController).map { !$0.isTabBarHidden } ?? false
                XCTAssertFalse(shown, "有侧栏时不该还有标签栏：\(tab)")
            }
            store.tab = .home

            window.overrideUserInterfaceStyle = .dark
            try await shoot("\(device)-\(name)-home-dark", window)
            window.overrideUserInterfaceStyle = .light
            store.homeFilter = .group("内网")
            try await shoot("\(device)-\(name)-group", window)
            store.tab = .code
            try await shoot("\(device)-\(name)-code", window)
        }
        // 转回来停稳了再结束：转到一半就让下一条用例挂窗口，会卡住主线程。
        if UIDevice.current.userInterfaceIdiom == .phone {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            try await Task.sleep(for: .seconds(1.5))
        }
    }

    private static func tabBarController(in root: UIViewController?) -> UITabBarController? {
        guard let root else { return nil }
        if let tabs = root as? UITabBarController { return tabs }
        for child in root.children { if let found = tabBarController(in: child) { return found } }
        return nil
    }

    private func shoot(_ name: String, _ window: UIWindow) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let data = try XCTUnwrap(image.pngData())
        XCTAssertGreaterThan(data.count, 20_000, "\(name) 画出来几乎是空的")
        if let dir = ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS_DIR"] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
