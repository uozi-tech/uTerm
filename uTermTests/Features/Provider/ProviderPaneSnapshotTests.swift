import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 欢迎窗口的 Provider 页渲染成 PNG，给人眼验收卡片的排版。不做断言。
///
/// **不进常规全量**：设置了 `UTERM_REMOTE_SHOTS=<目录>`（经 xcodebuild 写成 `TEST_RUNNER_UTERM_REMOTE_SHOTS`）
/// 才跑，图写进临时目录的 `remote-shots/`（同 `RemoteMacControllerSnapshotTests`）。
@MainActor
final class ProviderPaneSnapshotTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
    }

    private func directory() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["UTERM_REMOTE_SHOTS"] ?? env["TEST_RUNNER_UTERM_REMOTE_SHOTS"], !raw.isEmpty else {
            throw XCTSkip("设置 UTERM_REMOTE_SHOTS=<目录> 才拍 Provider 页截图")
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func shoot<Content: View>(_ name: String, size: NSSize, dark: Bool, into dir: URL,
                                      @ViewBuilder content: () -> Content) async throws {
        let host = NSHostingView(rootView: AnyView(content()
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: size.width, height: size.height)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        windows.append(window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let fileName = "\(name)-\(dark ? "dark" : "light").png"
        try? png.write(to: dir.appendingPathComponent(fileName))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = fileName
        attachment.lifetime = .keepAlways
        add(attachment)
        window.orderOut(nil)
    }

    private nonisolated static func target(_ name: String, kind: String = "mac", group: String? = nil, detail: String? = nil,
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

    private func defaults() -> UserDefaults {
        let name = "uTerm.tests.provider-pane-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    /// 按种类分组，组内顺序不动；没有的种类不留空组。
    func testTargetsAreGroupedByKind() async throws {
        let (store, _) = try ProviderTestFixture.authorizedStore()
        let catalog = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [
            Self.target("b"), Self.target("phone", kind: "ios-vm"), Self.target("a"), Self.target("new", kind: "toaster"),
        ]])
        let directory = ProviderDirectory(store: store, cache: ProviderCatalogCache(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("provider-group-\(UUID().uuidString)")),
            transport: ProviderFakeTransport { _, _ in catalog }, defaults: defaults(), authenticator: nil)
        await directory.refresh()
        let rows = try XCTUnwrap(directory.sections.first?.rows)
        let groups = ProviderTargetGroup.groups(of: rows)
        XCTAssertEqual(groups.map { $0.rows.map(\.target.name) }, [["b", "a"], ["phone"], ["new"]])
        XCTAssertEqual(ProviderTargetGroup.groups(of: Array(rows.prefix(1))).count, 1)
    }

    func testRenderProviderPane() async throws {
        let dir = try directory()
        let (store, _) = try ProviderTestFixture.authorizedStore()
        let catalog = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [
            Self.target("Studio", group: "Build", detail: "macOS 27.2 · M4 Max",
                        features: ["screen", "pointer", "terminal", "files"]),
            Self.target("Mac mini", group: "Build", privilege: "view"),
            Self.target("iPhone 17 Pro", kind: "ios-vm", group: "Test devices", detail: "iOS 27.1"),
            Self.target("iPhone Air", kind: "ios-vm", group: "Test devices", ready: false),
            Self.target("Render node 03", detail: "Mac16,10 · macOS 27.2.1"),
            Self.target("ci-runner-arm64-ubuntu-noble-build-cache-primary-07", kind: "host", group: "CI",
                        detail: "Ubuntu 24.04 · 64 GB · aarch64", features: ["terminal", "files", "exec"]),
            Self.target("artifact-store", kind: "host", group: "CI", privilege: "view", features: ["files"]),
            Self.target("db-replica", kind: "host", group: "CI", ready: false, features: ["terminal", "files"]),
            Self.target("Sensor hub", kind: "gateway", features: ["files"]),
        ]])
        let transport = ProviderFakeTransport { _, _ in catalog }
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-pane-\(UUID().uuidString)"))
        let filled = ProviderDirectory(store: store, cache: cache, transport: transport, defaults: defaults(),
                                       authenticator: nil)
        await filled.refresh()
        let empty = ProviderDirectory(store: ProviderAccountStore(storage: RemoteMemoryStorage()), cache: cache,
                                      transport: transport, defaults: defaults(), authenticator: nil)
        let asking = ProviderEnrollment(directory: empty)
        asking.ask(endpoint: try XCTUnwrap(ProviderEndpoint("https://provider.example.com/fleet"))) { _ in }
        for dark in [false, true] {
            try await shoot("provider-confirm", size: NSSize(width: 520, height: 420), dark: dark, into: dir) {
                AppKitFittingHost { ProviderSettingsGroup(directory: empty, enrollment: asking) }.padding(16).background(UD.panel)
            }
            try await shoot("provider-pane", size: NSSize(width: 760, height: 720), dark: dark, into: dir) {
                ProviderPane().environment(filled)
            }
            try await shoot("provider-pane-narrow", size: NSSize(width: 480, height: 900), dark: dark, into: dir) {
                ProviderPane().environment(filled)
            }
            try await shoot("provider-pane-empty", size: NSSize(width: 760, height: 520), dark: dark, into: dir) {
                ProviderPane().environment(empty)
            }
            try await shoot("provider-pane-rtl", size: NSSize(width: 600, height: 760), dark: dark, into: dir) {
                ProviderPane().environment(filled).environment(\.layoutDirection, .rightToLeft)
            }
        }
        print("PROVIDER_SHOTS_DIR=\(dir.path)")
    }

    /// 「命令行自动 sudo」：目标没打开、目标打开了（账户有默认密码时的提示）、账户的默认 sudo 密码。
    func testRenderProviderSudoForm() async throws {
        let dir = try directory()
        let (store, account) = try ProviderTestFixture.authorizedStore()
        let catalog = ProviderFakeTransport.json(200, ["revision": "r1", "targets": [
            Self.target("ci-runner-arm64-07", kind: "host", group: "CI", features: ["terminal", "files", "exec"]),
            Self.target("build-02", kind: "host", group: "CI", features: ["terminal", "exec"]),
        ]])
        let directory = ProviderDirectory(store: store, cache: ProviderCatalogCache(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("provider-sudo-\(UUID().uuidString)")),
            transport: ProviderFakeTransport { _, _ in catalog }, defaults: defaults(), authenticator: nil)
        await directory.refresh()
        let rows = try XCTUnwrap(directory.sections.first?.rows)
        try directory.updateSudoSettings(for: account.id) { settings in
            settings.setAllowed(true, for: rows[1].hostID)
            settings.sharedPassword = "shared"
        }
        for dark in [false, true] {
            try await shoot("provider-sudo-off", size: NSSize(width: 480, height: 230), dark: dark, into: dir) {
                AppKitHost { ProviderSudoForm(directory: directory, scope: .target(rows[0])) }
            }
            try await shoot("provider-sudo-on", size: NSSize(width: 480, height: 290), dark: dark, into: dir) {
                AppKitHost { ProviderSudoForm(directory: directory, scope: .target(rows[1])) }
            }
            try await shoot("provider-sudo-account", size: NSSize(width: 480, height: 320), dark: dark, into: dir) {
                AppKitHost { ProviderSudoForm(directory: directory, scope: .account(account)) }
            }
        }
        print("PROVIDER_SHOTS_DIR=\(dir.path)")
    }
}
