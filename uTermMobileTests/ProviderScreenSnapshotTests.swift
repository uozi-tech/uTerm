import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// Provider 标签页在 iOS 上长什么样：有目标时的卡片（窄屏与宽屏）各画一张，存成附件。
///
/// 用例本身只断言目录取到了、画出来的图不是空的；图是给人看的（`xcresulttool export attachments`，
/// 或者日志里打出来的目录）。账户、令牌都在内存里，目录走不出网的假传输。
@MainActor
final class ProviderScreenSnapshotTests: XCTestCase {
    override func tearDown() {
        MobileProbeWindow.closeAll()
        super.tearDown()
    }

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
        let account = ProviderAccount(id: UUID(), baseURL: "https://example.com", name: "Example Fleet",
                                      deviceID: "device-1", addedAt: Date())
        try store.save(account)
        try store.saveKey(ProviderDeviceKeys.generate(preferEnclave: false), for: account.id)
        try store.saveTokens(ProviderTokenPair(
            tokenId: "tok-0", accessToken: "at-0", accessTokenExpiresAt: Date().addingTimeInterval(900),
            refreshToken: "rt-0", refreshTokenExpiresAt: Date().addingTimeInterval(86400), accountName: "me"),
            for: account.id)
        let body = try JSONSerialization.data(withJSONObject: ["revision": "r1", "targets": [
            Self.target("Studio", group: "Build", detail: "macOS 27.2 · M4 Max",
                        features: ["screen", "pointer", "terminal", "files"]),
            Self.target("Mac mini", group: "Build", privilege: "view"),
            Self.target("iPhone 17 Pro", kind: "ios-vm", group: "Test devices", detail: "iOS 27.1"),
            Self.target("iPhone Air", kind: "ios-vm", group: "Test devices", ready: false),
            Self.target("Render node 03"),
            Self.target("ci-runner-arm64-ubuntu-noble-build-cache-primary-07", kind: "host", group: "CI",
                        detail: "Ubuntu 24.04 · aarch64", features: ["terminal", "files", "exec"]),
            Self.target("artifact-store", kind: "host", privilege: "view", features: ["files"]),
            Self.target("db-replica", kind: "host", ready: false, features: ["terminal", "files"]),
        ]])
        let name = "uTerm.tests.provider-screen-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-screen-\(UUID().uuidString)"))
        let directory = ProviderDirectory(store: store, cache: cache, transport: CatalogTransport(body: body),
                                          defaults: UserDefaults(suiteName: name)!, authenticator: nil)
        await directory.refresh()
        return directory
    }

    func testRenderProviderScreen() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("uTermMobile-provider-shots", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let directory = try await filledDirectory()
        XCTAssertEqual(directory.sections.first?.rows.count, 8)
        for (name, size) in [("ios-provider-phone", CGSize(width: 393, height: 1180)),
                             ("ios-provider-wide", CGSize(width: 820, height: 900))] {
            try await shoot(name, size: size, into: dir) {
                ProviderScreen()
                    .environment(directory)
                    .environment(MobileStore())
            }
        }
        try await shoot("ios-provider-phone-rtl", size: CGSize(width: 393, height: 1180), into: dir) {
            ProviderScreen()
                .environment(directory)
                .environment(MobileStore())
                .environment(\.layoutDirection, .rightToLeft)
        }
        print("PROVIDER_SHOTS_DIR=\(dir.path)")
    }

    private func shoot<V: View>(_ name: String, size: CGSize, into dir: URL, @ViewBuilder _ content: () -> V) async throws {
        for dark in [false, true] {
            let (window, host) = MobileProbeWindow.make(size: size, placement: .visibleOnScreen, rootView: content())
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            host.view.backgroundColor = .clear
            for _ in 0..<6 {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
            }
            let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
            let image = renderer.image { _ in _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            let data = try XCTUnwrap(image.pngData())
            XCTAssertGreaterThan(data.count, 4_000, "\(name) 画出来几乎是空的")
            let file = "\(name)-\(dark ? "dark" : "light").png"
            try data.write(to: dir.appendingPathComponent(file))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = file
            attachment.lifetime = .keepAlways
            add(attachment)
            MobileProbeWindow.close(window)
        }
    }
}
