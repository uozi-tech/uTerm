import AppKit
import SwiftUI
import UAppKitBridge
import UniformTypeIdentifiers
import XCTest
@testable import uTerm

/// SFTP 窗口的文件表与工作区侧栏的文件树：远端条目拖进目录 / `..`（移动）、从 Finder 拖文件进来（上传）。
/// 落点都是 AppKit 的落点层，不是 SwiftUI 的 `.onDrop`（松手后要多等约 300ms 才结束拖动）。套路见 `DropLayerTesting`。
@MainActor
final class FileBrowserDropLayerTests: XCTestCase {
    private typealias T = DropLayerTesting
    private static let path = "/home/deploy/project"
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func model() async -> (FileBrowserModel, MockSFTP) {
        func entry(_ name: String, directory: Bool) -> RemoteEntry {
            RemoteEntry(name: name, posixPermissions: directory ? 0o040755 : 0o100644,
                        size: directory ? nil : 120, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        uid: nil, gid: nil, ownerName: "deploy", groupName: "staff")
        }
        let provider = MockSFTP(tree: [Self.path: [entry("pkg", directory: true), entry("notes.txt", directory: false)]])
        let model = FileBrowserModel(testProvider: provider, startPath: Self.path)
        await model.refresh()
        return (model, provider)
    }

    /// 拖着本窗口 `name` 那一项的拖拽板（拖拽源写的就是这样）。
    private func remotePayload(_ model: FileBrowserModel, _ name: String) throws -> NSPasteboard {
        let entry = try XCTUnwrap(model.sortedEntries.first { $0.name == name })
        let data = try JSONEncoder().encode(model.remoteDragItem(for: entry))
        return T.pasteboard(self, items: [T.item(.utermRemoteFile, data)])
    }

    private func localFile() throws -> NSPasteboard {
        let file = directory.appendingPathComponent("upload-\(UUID().uuidString.prefix(6)).txt")
        try Data("hello\n".utf8).write(to: file)
        return T.pasteboard(self, objects: [file as NSURL])
    }

    /// 条目行 `index` 的中线（落点层的坐标，第一行上面是 `..`）。
    private func rowPoint(_ layer: NSView, index: Int, parentRowHeight: CGFloat, rowHeight: CGFloat) -> NSPoint {
        layer.convert(NSPoint(x: 60, y: parentRowHeight + rowHeight * (CGFloat(index) + 0.5)), to: nil)
    }

    private func checkDrops(in window: NSWindow, host: NSView, model: FileBrowserModel, provider: MockSFTP,
                            parentRowHeight: CGFloat, rowHeight: CGFloat) async throws {
        T.assertNoSwiftUIDropTargets(in: host)
        let rows = try XCTUnwrap(T.layers(accepting: RemoteRowDropDelegate.types, in: host).first, "整表一个落点")
        let upload = try XCTUnwrap(T.layers(accepting: [.fileURL], in: host).first, "整个浏览器一个上传的落点")
        let pkg = try XCTUnwrap(model.sortedEntries.firstIndex { $0.name == "pkg" })
        let notes = try XCTUnwrap(model.sortedEntries.firstIndex { $0.name == "notes.txt" })

        // ① 远端文件拖进目录行：移进去。
        let intoPkg = rowPoint(rows, index: pkg, parentRowHeight: parentRowHeight, rowHeight: rowHeight)
        XCTAssertEqual(T.drop(in: window, at: intoPkg, pasteboard: try remotePayload(model, "notes.txt"),
                                            expecting: rows),
                       .init(operation: .move, accepted: true), "目录行由整表的落点接")
        let moved = await T.wait { await provider.renames.count == 1 }
        XCTAssertTrue(moved)
        let rename = await provider.renames.first
        XCTAssertEqual(rename?.from, "\(Self.path)/notes.txt")
        XCTAssertEqual(rename?.to, "\(Self.path)/pkg/notes.txt")

        // ② 拖到文件行上：不接（和以前只有目录行收货一样）。
        let ontoFile = rowPoint(rows, index: notes, parentRowHeight: parentRowHeight, rowHeight: rowHeight)
        XCTAssertEqual(T.drop(in: window, at: ontoFile, pasteboard: try remotePayload(model, "pkg"),
                                            expecting: rows),
                       .init(operation: [], accepted: false))

        // ③ 拖到 `..`：移到上一级。
        let ontoParent = rows.convert(NSPoint(x: 60, y: parentRowHeight / 2), to: nil)
        XCTAssertEqual(T.drop(in: window, at: ontoParent, pasteboard: try remotePayload(model, "pkg"),
                                            expecting: rows)?.accepted, true)
        let movedUp = await T.wait { await provider.renames.count == 2 }
        XCTAssertTrue(movedUp)
        let up = await provider.renames.last
        XCTAssertEqual(up?.to, "/home/deploy/pkg")

        // ④ Finder 拖文件进来，落在行下面的空白处：上传到当前目录。
        let below = upload.convert(NSPoint(x: upload.bounds.midX, y: upload.bounds.height - 40), to: nil)
        let files = try localFile()
        XCTAssertTrue(AppKitDropProbe.destination(in: window, at: below, pasteboard: files) === upload,
                      "行下面的空白处由上传的落点接")
        XCTAssertEqual(T.drop(in: window, at: below, pasteboard: files),
                       .init(operation: .copy, accepted: true))
        let queued = await T.wait { model.transfers.count == 1 }
        XCTAssertTrue(queued, "拖进来的文件进了传输队列")

        // ⑤ Finder 拖文件落在行上（文件行、目录行都一样）：也上传到当前目录。以前表上只收远端条目，
        // 行铺满视口时文件没处放。
        for (index, label) in [(notes, "文件行"), (pkg, "目录行")] {
            let onRow = rowPoint(rows, index: index, parentRowHeight: parentRowHeight, rowHeight: rowHeight)
            let file = try localFile()
            XCTAssertTrue(AppKitDropProbe.destination(in: window, at: onRow, pasteboard: file) === rows)
            XCTAssertEqual(T.drop(in: window, at: onRow, pasteboard: file, expecting: rows),
                           .init(operation: .copy, accepted: true), "\(label)上松手：上传")
        }
        let queuedFromRows = await T.wait { model.transfers.count == 3 }
        XCTAssertTrue(queuedFromRows, "落在行上的文件也进了传输队列")
        let renames = await provider.renames.count
        XCTAssertEqual(renames, 2, "拖进来的文件不当远端条目移动")
    }

    func testSFTPWindowDropsThroughAppKitLayers() async throws {
        let (model, provider) = await model()
        let (window, host) = T.host(SFTPBrowserView(model: model, server: ServerProfile(), openWorkspace: {}),
                                    size: NSSize(width: 1100, height: 640))
        defer { T.close(window) }
        try await checkDrops(in: window, host: host, model: model, provider: provider,
                             parentRowHeight: SFTPFileTable.parentRowHeight, rowHeight: SFTPFileTable.rowHeight)
    }

    func testWorkspaceFileTreeDropsThroughAppKitLayers() async throws {
        let (model, provider) = await model()
        let (window, host) = T.host(FileBrowserContent(model: model), size: NSSize(width: 320, height: 640))
        defer { T.close(window) }
        try await checkDrops(in: window, host: host, model: model, provider: provider,
                             parentRowHeight: FileBrowserContent.rowHeight, rowHeight: FileBrowserContent.rowHeight)
    }
}
