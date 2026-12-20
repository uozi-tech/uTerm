import AppKit
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

final class KeyDetailViewStyleTests: XCTestCase {
    private func sRGB(_ color: Color, _ appearance: NSAppearance.Name) -> (Double, Double, Double) {
        var out: (Double, Double, Double) = (0, 0, 0)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
            out = (Double(resolved.redComponent),
                   Double(resolved.greenComponent),
                   Double(resolved.blueComponent))
        }
        return out
    }

    @MainActor
    func testPublicKeyBlockBackgroundFollowsWindowAppearance() {
        let light = sRGB(KeyDetailView.publicKeyBlockBackground, .aqua)
        let dark = sRGB(KeyDetailView.publicKeyBlockBackground, .darkAqua)

        XCTAssertGreaterThan(light.0 + light.1 + light.2, 2.2,
                             "Light mode public-key block should use a light code surface.")
        XCTAssertLessThan(dark.0 + dark.1 + dark.2, 0.6,
                          "Dark mode public-key block should stay on a dark surface.")
    }
}

/// 导入密钥时把私钥文件拖进文本框：落点是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`
/// （松手后要多等约 300ms 才结束拖动）。套路见 `DropLayerTesting`。
@MainActor
final class KeyImportDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    func testDroppingAKeyFileFillsTheKeyAndName() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("deploy_ed25519.pem")
        let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nZHJvcC10ZXN0\n-----END OPENSSH PRIVATE KEY-----\n"
        try Data(keyText.utf8).write(to: file)

        let (window, host) = T.host(KeyImportView(existingKeys: [], onCancel: {}, onCreate: { _ in }),
                                    size: NSSize(width: 560, height: 640))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let layer = try XCTUnwrap(T.layers(accepting: [.fileURL], in: host).first, "私钥文本框一个收文件的落点")
        let pasteboard = T.pasteboard(self, objects: [file as NSURL])
        XCTAssertEqual(T.drop(in: window, at: T.point(in: layer), pasteboard: pasteboard),
                       .init(operation: .copy, accepted: true), "文本框上由它接（盖在上面的文字视图不抢）")

        let filled = await T.wait {
            T.descendants(of: host).contains { ($0 as? NSTextView)?.string.contains("ZHJvcC10ZXN0") == true }
        }
        XCTAssertTrue(filled, "私钥读进文本框")
        let named = await T.wait {
            T.descendants(of: host).contains { ($0 as? NSTextField)?.stringValue == "deploy_ed25519" }
        }
        XCTAssertTrue(named, "名称取文件名")
    }
}
