import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 授权引导窗口的整窗高度：一眼看完、不让人以为下面还有内容。
///
/// 设 `UTERM_PERMISSION_GUIDE_SNAPSHOT_DIR`（xcodebuild 下写成 `TEST_RUNNER_UTERM_PERMISSION_GUIDE_SNAPSHOT_DIR`）
/// 时把浅色 / 深色各一张 PNG 写进该目录（测试宿主有沙盒，目录要在它的容器 tmp 下），供人眼核对版式。
@MainActor
final class PermissionGuideLayoutTests: XCTestCase {
    /// 13 寸屏扣掉菜单栏和程序坞后大约剩这么高；最高的一态也要放得下。
    private let worstCaseLimit: CGFloat = 640
    /// 第一次打开：总开关都关着（中文 379pt，译文最长的德语 407pt）。
    private let firstOpenLimit: CGFloat = 430

    private enum Scene: String, CaseIterable {
        /// 第一次打开，远控和命令行都关着。
        case first
        /// 都打开，正在按 27.3 的步骤授权键盘与鼠标，屏幕录制也在等。
        case steps
        /// 只授权了部分 App。
        case partial
        /// 更早的系统：重启远控进程后仍没读到，给出重新启动的退路。
        case legacy
        /// 都给了。
        case done
    }

    private func model(_ scene: Scene) async -> PermissionGuideModel {
        let host = switch scene {
        case .partial: RemoteHostAgentPermissions(screenCapture: true, postEvents: false, postEventsPartial: true)
        case .done: RemoteHostAgentPermissions(screenCapture: true, postEvents: true)
        default: RemoteHostAgentPermissions(screenCapture: false, postEvents: false)
        }
        let environment = PermissionGuideEnvironment(
            controlPermission: scene == .legacy ? .accessibility : .protectionOverride,
            notificationStatus: { scene == .done ? .granted : .notAsked },
            requestNotifications: {},
            hostPermissions: { host },
            requestScreenCapture: {},
            requestControl: { true },
            restartHost: { .restarted },
            observeLocalNetwork: { update in
                update(.granted)
                return {}
            },
            openSettings: { _ in },
            relaunch: {})
        let model = PermissionGuideModel(environment: environment)
        guard scene != .first else {
            await model.refresh()
            return model
        }
        await model.setNeedsRemotePermissions(true)
        if scene == .steps || scene == .legacy {
            await model.request(.screenCapture)
            await model.request(.control)
        }
        if scene == .legacy { await model.appBecameActive() }
        return model
    }

    /// 界面读写的设置全放进一次性的 suite，不碰测试宿主共用的正式版偏好。
    private func view(_ scene: Scene, defaults: UserDefaults) async -> some View {
        let remote = RemoteControlSettings(defaults: defaults)
        remote.isEnabled = scene != .first
        remote.isDesktopEnabled = true
        let cli = ControlSettings(defaults: defaults)
        cli.isEnabled = scene != .first
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        return PermissionGuideView(model: await model(scene), appLock: AppLockToggleModel(defaults: defaults),
                                   skills: SkillManagerModel(installers: []))
            .environment(remote)
            .environment(cli)
            .environment(server)
            .environment(BackgroundServiceSettings(defaults: defaults))
            .environment(AppUpdater())
    }

    /// 用 `Task.sleep` 让出主线程，不用 `RunLoop.main.run`：用例是 async 的，本身就跑在主队列的一个任务里，
    /// 嵌套跑 runloop 排不到主队列——标题栏高度读数（`DispatchQueue.main.async` 回写）要等用例结束才生效，
    /// 窗口会一直多出 32pt。
    private func layout(_ scene: Scene, scheme: ColorScheme) async throws -> (NSHostingView<AnyView>, NSWindow) {
        let suite = "permission-guide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = await view(scene, defaults: defaults).environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: AnyView(root))
        host.sizingOptions = [.minSize, .maxSize, .preferredContentSize]
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 780, height: 400),
                                      styleMask: [.titled, .closable, .fullSizeContentView],
                                      contentView: host)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // `WorkspaceWindowChrome` 会把 window.appearance 置 nil（跟随 NSApp），这里每轮都钉回来，窗口底色才对得上。
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        for _ in 0..<6 {
            window.appearance = appearance
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
        }
        return (host, window)
    }

    private func snapshot(_ host: NSView, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["UTERM_PERMISSION_GUIDE_SNAPSHOT_DIR"] else { return }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
        print("PermissionGuide snapshot: \(url.path) \(Int(host.bounds.width))×\(Int(host.bounds.height))")
    }

    /// 开着系统的「键盘导航」时，窗口一打开不能自动选中第一个开关（外面会多一圈焦点框）：
    /// 初始焦点要落在不画东西的零尺寸占位视图上。
    func testOpeningDoesNotFocusTheFirstSwitch() async throws {
        let (_, window) = try await layout(.first, scheme: .light)
        defer { window.orderOut(nil) }
        let initial = try XCTUnwrap(window.initialFirstResponder, "没有占位视图时，AppKit 会自动挑第一个控件")
        XCTAssertEqual(initial.frame.size, .zero)
    }

    func testEverySceneFitsSmallScreens() async throws {
        for scene in Scene.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let (host, window) = try await layout(scene, scheme: scheme)
                defer { window.orderOut(nil) }
                try snapshot(host, name: "permission-guide-\(scene.rawValue)-\(scheme)")
                XCTAssertLessThanOrEqual(window.frame.height, scene == .first ? firstOpenLimit : worstCaseLimit, "\(scene) \(scheme)")
                XCTAssertEqual(window.frame.width, 780, accuracy: 0.5)
            }
        }
    }
}
