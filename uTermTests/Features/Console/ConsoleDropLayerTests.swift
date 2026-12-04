import AppKit
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// 控制台的对话里拖文件进来当附件：落点是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`
/// （松手后要多等约 300ms 才结束拖动）。套路见 `DropLayerTesting`。
@MainActor
final class ConsoleDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting

    func testDroppingFilesOntoTheChatIsTakenByAnAppKitLayer() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appendingPathComponent("notes.md")
        try Data("# notes\n".utf8).write(to: notes)

        let hub = ConsoleChatHub(consoleID: UUID(),
                                 storage: ConsoleChatStorage(directory: directory.appendingPathComponent("chat")))
        let (window, host) = T.host(ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}),
                                    size: NSSize(width: 760, height: 520))
        defer { T.close(window) }

        T.assertNoSwiftUIDropTargets(in: host)
        let layer = try XCTUnwrap(T.layers(accepting: [.fileURL], in: host).first, "整个对话一个收文件的落点")
        XCTAssertEqual(layer.convert(layer.bounds, to: nil).size, host.bounds.size, "落点铺满整个对话")
        let pasteboard = T.pasteboard(self, objects: [notes as NSURL])
        let middle = T.point(in: layer, y: 0.4)
        XCTAssertTrue(AppKitDropProbe.destination(in: window, at: middle, pasteboard: pasteboard) === layer)
        XCTAssertEqual(T.drop(in: window, at: middle, pasteboard: pasteboard),
                       .init(operation: .copy, accepted: true))
    }
}
