import AppKit
import Foundation
import UniformTypeIdentifiers

// 文件拖进、拖出远程画面。远程桌面窗口（主程序）和独立远程窗口（代理进程）共用这一份：这里只管 AppKit 的拖放，
// 内容怎么传由各自给的闭包去办。

/// 从本机拖进来。
nonisolated enum RemoteShareDragIn {
    /// 认得的类型：文件，和「放下时才给文件」的（照片、邮件附件、截图的缩略图）。
    static let types: [NSPasteboard.PasteboardType] =
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    @MainActor
    static func accepts(_ info: any NSDraggingInfo) -> Bool {
        // 从远程画面里拖出去、又拖回来的不算。
        !(info.draggingSource is RemoteShareDragSource) && info.draggingPasteboard.availableType(from: types) != nil
    }

    /// 松手：把文件交给 `deliver`（主线程）。「放下时才给」的先收进 `folder` 下的临时目录，收齐了再给；`failed` 是其中没给成
    /// 的个数（照片还在 iCloud 上、磁盘满了）。
    @MainActor
    static func read(_ info: any NSDraggingInfo, folder: URL,
                     deliver: @escaping @MainActor (_ files: [URL], _ failed: Int) -> Void) -> Bool {
        let board = info.draggingPasteboard
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            deliver(urls, 0)
            return true
        }
        let receivers = board.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
        guard !receivers.isEmpty else { return false }
        purge(folder)
        let place = folder.appendingPathComponent("drop-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)) != nil else { return false }
        let received = Received(expected: receivers.reduce(0) { $0 + max(1, $1.fileTypes.count) }, deliver: deliver)
        let queue = OperationQueue()
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: place, options: [:], operationQueue: queue) { url, error in
                let landed = error == nil ? url : nil
                DispatchQueue.main.async { MainActor.assumeIsolated { received.add(landed) } }
            }
        }
        return true
    }

    /// 收过的放一天就清（送完之后没人再用它）。
    private static func purge(_ folder: URL) {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for old in found where old.lastPathComponent.hasPrefix("drop-") {
            let modified = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified.timeIntervalSinceNow < -86_400 { try? FileManager.default.removeItem(at: old) }
        }
    }

    @MainActor
    final class Received {
        private var remaining: Int
        private var failed = 0
        private var urls: [URL] = []
        private let deliver: @MainActor ([URL], Int) -> Void
        private let patience: Duration
        private var timeout: Task<Void, Never>?

        /// `expected` 只是估计：来源 App 可能少回几次，甚至一次都不回。`patience` 这么久没动静就不等了，先送已经拿到的。
        init(expected: Int, patience: Duration = .seconds(60), deliver: @escaping @MainActor ([URL], Int) -> Void) {
            remaining = expected
            self.patience = patience
            self.deliver = deliver
            wait()
        }

        private func wait() {
            timeout?.cancel()
            // 拿着自己：这期间没有别人保证它还在。
            timeout = Task { [patience] in
                try? await Task.sleep(for: patience)
                guard !Task.isCancelled, self.remaining > 0 else { return }
                let missing = self.failed + self.remaining
                self.remaining = 0
                self.deliver(self.urls, missing)
            }
        }

        func add(_ url: URL?) {
            // 已经送出去了：来晚的不要。
            guard remaining > 0 else { return }
            if let url { urls.append(url) } else { failed += 1 }
            remaining -= 1
            guard remaining == 0 else { return wait() }
            timeout?.cancel()
            deliver(urls, failed)
        }
    }
}

/// 拖出远程画面之后，本机这次拖放的来源。
@MainActor
final class RemoteShareDragSource: NSObject, NSDraggingSource {
    private let ended: @MainActor (NSDragOperation) -> Void
    private let allows: @MainActor () -> Bool
    /// 拖放期间没有别人持有它。
    private static var active: RemoteShareDragSource?

    private init(allows: @escaping @MainActor () -> Bool, ended: @escaping @MainActor (NSDragOperation) -> Void) {
        self.allows = allows
        self.ended = ended
    }

    /// 从 `view` 起一次拖放，内容放下时才取。`event` 要是左键拖动。
    static func begin(_ items: [RemoteSharePromiseProvider], from view: NSView, event: NSEvent,
                      ended: @escaping @MainActor () -> Void) {
        begin(items.map { ($0, $0.icon) }, from: view, event: event) { _ in ended() }
    }

    /// `allows` 回 false 之后，松在哪儿都不算放下。
    @discardableResult
    static func begin(_ items: [(writer: any NSPasteboardWriting, icon: NSImage)], from view: NSView, event: NSEvent,
                      allows: @escaping @MainActor () -> Bool = { true },
                      ended: @escaping @MainActor (NSDragOperation) -> Void) -> NSDraggingSession {
        let source = RemoteShareDragSource(allows: allows, ended: ended)
        active = source
        let origin = view.convert(event.locationInWindow, from: nil)
        let dragged = items.enumerated().map { offset, item -> NSDraggingItem in
            let entry = NSDraggingItem(pasteboardWriter: item.writer)
            // 多样东西叠着错开几个点，和访达差不多。
            let shift = CGFloat(min(offset, 4)) * 4
            entry.setDraggingFrame(NSRect(x: origin.x - 16 + shift, y: origin.y - 16 + shift, width: 32, height: 32),
                                   contents: item.icon)
            return entry
        }
        return view.beginDraggingSession(with: dragged, event: event, source: source)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { allows() ? .copy : [] }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ended(operation)
        if Self.active === self { Self.active = nil }
    }
}

/// 拖出去的一样东西：放下时才取回来。
nonisolated final class RemoteSharePromiseProvider: NSFilePromiseProvider, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private var name = ""
    private var fetch: (@Sendable () async throws -> URL)?
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.remote.share.promise"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// - Parameters:
    ///   - name: 已经清洗过的文件名。
    ///   - fetch: 取回来，给出在本机的位置；几样东西共用一次取回由它自己管。
    convenience init(name: String, isFolder: Bool, fetch: @escaping @Sendable () async throws -> URL) {
        self.init()
        self.name = name
        self.fetch = fetch
        fileType = isFolder ? UTType.folder.identifier
            : UTType(filenameExtension: (name as NSString).pathExtension)?.identifier ?? UTType.data.identifier
        delegate = self
    }

    @MainActor
    var icon: NSImage { NSWorkspace.shared.icon(for: UTType(fileType) ?? .data) }

    /// 盖上「从另一台 Mac 来的」标记：再拖着它推屏幕边缘时不会又往回送。
    static let marker = NSPasteboard.PasteboardType("com.uozi.uTerm.remote-share")

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [Self.marker]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == Self.marker ? "drag" : super.pasteboardPropertyList(forType: type)
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        guard let fetch else { return completionHandler(CocoaError(.fileNoSuchFile)) }
        nonisolated(unsafe) let done = completionHandler
        Task.detached(priority: .userInitiated) {
            do {
                // 暂存的那份留着：同一次拖放可能还要给别的 App。同一块盘上拷贝是写时复制，不占地方也不花时间。
                try FileManager.default.copyItem(at: try await fetch(), to: url)
                done(nil)
            } catch {
                done(error)
            }
        }
    }
}
