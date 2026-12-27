import AppKit
import SwiftData
import SwiftUI
import UAppKitBridge
import UDesignKit
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 密钥详情的自适应：窄到窗口最小时的右栏、很长的公钥和一串主机名都不顶出去，同一行的按钮不被压没。
@MainActor
final class KeyDetailViewStyleTests: XCTestCase {
    func testDetailFitsNarrowPaneWithLongContent() throws {
        let container = try ModelContainer(for: Schema(ModelRegistry.types),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let key = SSHKey()
        key.name = String(repeating: "很长的密钥名字", count: 12)
        key.publicKey = "ssh-rsa " + String(repeating: "AAAAB3NzaC1yc2E", count: 40)
        key.fingerprint = "SHA256:" + String(repeating: "x", count: 80)
        key.comment = String(repeating: "comment-", count: 20)
        context.insert(key)
        for index in 0..<30 {
            let host = ServerProfile()
            host.name = "host-\(index)-with-a-long-name"
            host.keyID = key.id
            context.insert(host)
        }
        try context.save()
        let page = KeyDetailPage(key: key, profiles: ModelQuery(context), onRename: { _ in }, onDelete: {})
        for width in [CGFloat(560), 900] {
            page.frame = NSRect(x: 0, y: 0, width: width, height: 520)
            // 标签换行后的高度要下一趟布局才定。
            for _ in 0..<3 { page.needsLayout = true; page.layoutSubtreeIfNeeded() }
            let buttons = DropLayerTesting.descendants(of: page).compactMap { $0 as? UDButtonView }
            XCTAssertEqual(buttons.count, 4)
            for button in buttons {
                let frame = button.convert(button.bounds, to: page)
                XCTAssertLessThanOrEqual(frame.maxX, width, "\(button.title) 顶出右边")
                XCTAssertGreaterThanOrEqual(frame.width, button.intrinsicContentSize.width - 0.5, "\(button.title) 被压窄")
            }
        }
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

        let (window, host) = T.host(AppKitHost { KeyImportPage(existingKeys: { [] }, onCancel: {}, onCreate: { _ in }) },
                                    size: NSSize(width: 560, height: 640))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let layer = try XCTUnwrap(T.descendants(of: host).first { $0 is FileDropView }, "私钥文本框一个收文件的落点")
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
