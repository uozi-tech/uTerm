import AppKit
import UniformTypeIdentifiers

extension UTType {
    /// SFTP 远端文件行拖拽载荷。仅用于本进程内服务器侧移动；拖到 Finder
    /// 另走同一个条目上的文件承诺。
    nonisolated static let utermRemoteFile = UTType(exportedAs: "com.uozi.uterm.remote-file")
}

nonisolated struct RemoteFileDragItem: Codable, Equatable, Sendable {
    let scopeID: UUID
    let path: String
    let name: String
    let isDirectory: Bool
}

extension NSPasteboard.PasteboardType {
    nonisolated static let remoteFile = Self(UTType.utermRemoteFile.identifier)
}

nonisolated enum RemoteFileDragPayload {
    static func data(_ item: RemoteFileDragItem) -> Data { (try? JSONEncoder().encode(item)) ?? Data() }

    static func items(in pasteboard: NSPasteboard) -> [RemoteFileDragItem] {
        (pasteboard.pasteboardItems ?? []).compactMap { $0.data(forType: .remoteFile) }
            .compactMap { try? JSONDecoder().decode(RemoteFileDragItem.self, from: $0) }
    }
}

/// 拖出去的一个远端文件：窗口之间移动读自己的类型，拖到 Finder 时兑现成文件（那时才下载）。
nonisolated final class RemoteFilePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    // 只在建好时写一次，之后只读。
    nonisolated(unsafe) private var item: RemoteFileDragItem?
    nonisolated(unsafe) private var save: (@MainActor (URL) async -> Bool)?

    convenience init(item: RemoteFileDragItem, type: UTType, save: @escaping @MainActor (URL) async -> Bool) {
        self.init()
        fileType = type.identifier
        self.item = item
        self.save = save
        delegate = self
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.remoteFile] + super.writableTypes(for: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .remoteFile ? item.map(RemoteFileDragPayload.data) : super.pasteboardPropertyList(forType: type)
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == .remoteFile ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        ExternalFileStager.sanitizedFileName(item?.name ?? "")
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void) {
        nonisolated(unsafe) let save = save, finish = completionHandler
        Task { @MainActor in
            finish(await save?(url) == true ? nil : NSError(domain: "uTerm.RemoteFileDrag", code: 1,
                                                                       userInfo: [NSLocalizedDescriptionKey: String(localized: "下载失败")]))
        }
    }
}
