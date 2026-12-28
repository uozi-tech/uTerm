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
    private func check(_ page: FileBrowserPage, _ model: FileBrowserModel, _ provider: MockSFTP, size: NSSize) async throws {
        let window = WelcomeFixture.mount(page, size: size, self)
        func row(_ name: String?) throws -> NSPoint {
            let view = try XCTUnwrap(WelcomeFixture.views(FileRowView.self, in: page).first { view in
                switch view.row {
                case .parent: name == nil
                case .entry(let entry): entry.name == name
                case nil: false
                }
            })
            return T.point(in: view)
        }
        // ① 远端文件拖进目录行：移进去。
        XCTAssertEqual(T.drop(in: window, at: try row("pkg"), pasteboard: try remotePayload(model, "notes.txt"), expecting: page),
                       .init(operation: .move, accepted: true))
        let moved = await T.wait { await provider.renames.count == 1 }
        XCTAssertTrue(moved)
        let rename = await provider.renames.first
        XCTAssertEqual(rename?.from, "\(Self.path)/notes.txt")
        XCTAssertEqual(rename?.to, "\(Self.path)/pkg/notes.txt")

        // ② 拖到文件行上：不接。
        XCTAssertEqual(T.drop(in: window, at: try row("notes.txt"), pasteboard: try remotePayload(model, "pkg"), expecting: page),
                       .init(operation: [], accepted: false))

        // ③ 拖到 `..`：移到上一级。
        XCTAssertEqual(T.drop(in: window, at: try row(nil), pasteboard: try remotePayload(model, "pkg"), expecting: page)?.accepted, true)
        let movedUp = await T.wait { await provider.renames.count == 2 }
        XCTAssertTrue(movedUp)
        let up = await provider.renames.last
        XCTAssertEqual(up?.to, "/home/deploy/pkg")

        // ④ Finder 拖来的文件落在哪儿都是传到当前目录：空白处、文件行、文件夹行。
        let blank = page.convert(NSPoint(x: 60, y: 60), to: nil)
        for (index, point) in [blank, try row("notes.txt"), try row("pkg")].enumerated() {
            XCTAssertEqual(T.drop(in: window, at: point, pasteboard: try localFile(), expecting: page), .init(operation: .copy, accepted: true))
            let queued = await T.wait { model.transfers.count == index + 1 }
            XCTAssertTrue(queued, "拖进来的文件进了传输队列")
        }
        let renames = await provider.renames.count
        XCTAssertEqual(renames, 2, "拖进来的文件不当远端条目移动")
    }

    func testSFTPWindow() async throws {
        let (model, provider) = await model()
        try await check(SFTPBrowserPage(model: model, externalOpen: nil, openWorkspace: {}, openTerminal: nil), model, provider, size: NSSize(width: 1100, height: 640))
    }

    func testWorkspaceSidebar() async throws {
        let (model, provider) = await model()
        try await check(FileSidebarPage(model: model), model, provider, size: NSSize(width: 320, height: 640))
    }

    /// 拖出去的文件：窗口之间认自己的类型，Finder 认文件承诺；文件夹只能在窗口之间移动。
    func testDraggedEntriesCarryTheirPayload() async throws {
        let (model, _) = await model()
        for entry in model.sortedEntries {
            let pasteboard = T.pasteboard(self, objects: [model.remoteDragWriter(for: entry)])
            XCTAssertEqual(RemoteFileDragPayload.items(in: pasteboard), [model.remoteDragItem(for: entry)])
            let promised = pasteboard.types?.contains { NSFilePromiseReceiver.readableDraggedTypes.contains($0.rawValue) } ?? false
            XCTAssertEqual(promised, !entry.isDirectory, entry.name)
        }
    }
}
