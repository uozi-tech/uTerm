import Foundation

/// 手机这边把粘贴内容排着队发出去。大内容切块，发完一块再发下一块，中间按键和确认能插进来。
nonisolated final class RemoteDesktopPasteUploader: @unchecked Sendable {
    static let chunkBytes = 32 * 1024
    /// 同时在途几块。太少的话直连上每个往返只传一块（确认才算完成），太多又把链路占满。
    static let window = 4

    /// 文件一块多大。比图片的块大：视频几十上百 MB，块太小光往返就要很久。
    static let fileChunkBytes = 256 * 1024

    /// 排着队的一条内容和它的回调。只在 `link.queue` 上碰（所以 `@unchecked`）。
    private final class Item: @unchecked Sendable {
        enum Source {
            /// 打好包的图片 / 文字（`RemoteDesktopPaste.encoded()`）。
            case data(Data)
            /// 一个文件，从头顺着读。
            case file(FileHandle, name: String)
        }

        let source: Source
        let total: Int
        let progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)?
        let completion: (@Sendable (Error?) -> Void)?
        private var sent = 0
        private var finished = false

        init(source: Source, total: Int, progress: (@Sendable (Int, Int) -> Void)?,
             completion: (@Sendable (Error?) -> Void)?) {
            self.source = source
            self.total = total
            self.progress = progress
            self.completion = completion
        }

        /// 链路接走了 `bytes` 字节（`error` 非 nil 时是没接走）。
        func handedOff(_ bytes: Int, error: Error?) {
            guard !finished else { return }
            if let error { return finish(error) }
            sent += bytes
            progress?(sent, total)
            if sent >= total { finish(nil) }
        }

        func finish(_ error: Error?) {
            guard !finished else { return }
            finished = true
            completion?(error)
        }
    }

    private let link: RemoteLink
    private let channel: UInt32
    private let supportsChunks: Bool
    private var waiting: [Item] = []
    private var current: Item?
    private var offset = 0
    private var inFlight = 0
    private var nextID: UInt32 = 1
    private var failed = false

    init(link: RemoteLink, channel: UInt32, supportsChunks: Bool) {
        self.link = link
        self.channel = channel
        self.supportsChunks = supportsChunks
    }

    deinit {
        // 还没发完的不能让等着的人一直等。
        let pending = waiting + (current.map { [$0] } ?? [])
        guard !pending.isEmpty else { return }
        link.queue.async { pending.forEach { $0.finish(RemoteProtocolError.closed) } }
    }

    func isFor(link other: RemoteLink, channel otherChannel: UInt32) -> Bool {
        link === other && channel == otherChannel
    }

    /// 排一条内容。打包（几 MB 的拷贝）在链路队列上做，不占调用方的线程。
    /// - Parameters:
    ///   - progress: 链路已接走多少字节 / 总字节数，在 `link.queue` 上调。
    ///   - completion: 全部交给链路后（或发不出去时带着错误）在 `link.queue` 上调一次。
    func enqueue(_ content: RemoteDesktopPaste,
                 progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)? = nil,
                 completion: (@Sendable (Error?) -> Void)? = nil) {
        link.queue.async { [self] in
            guard !failed else {
                completion?(RemoteProtocolError.closed)
                return
            }
            let payload = content.encoded()
            waiting.append(Item(source: .data(payload), total: payload.count, progress: progress, completion: completion))
            pump()
        }
    }

    /// 排一个文件（视频）：边读边发，不整份读进内存。调用前应已确认 Mac 认得 `desktopPasteFile`。
    /// `name`：Mac 上存成的文件名。回调同 `enqueue(_:progress:completion:)`。
    func enqueueFile(at url: URL, name: String,
                     progress: (@Sendable (_ sent: Int, _ total: Int) -> Void)? = nil,
                     completion: (@Sendable (Error?) -> Void)? = nil) {
        link.queue.async { [self] in
            guard !failed else {
                completion?(RemoteProtocolError.closed)
                return
            }
            guard let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd(), size > 0,
                  (try? handle.seek(toOffset: 0)) != nil else {
                completion?(RemoteDesktopPasteFileError.unreadable)
                return
            }
            guard size <= RemoteDesktopPasteFileChunk.maxTotalBytes else {
                completion?(RemoteDesktopPasteFileError.tooLarge)
                return
            }
            waiting.append(Item(source: .file(handle, name: name), total: Int(size), progress: progress, completion: completion))
            pump()
        }
    }

    /// 一切都在 `link.queue` 上。
    private func pump() {
        while !failed {
            if current == nil {
                guard !waiting.isEmpty else { return }
                let next = waiting.removeFirst()
                if case .data(let payload) = next.source, !(supportsChunks && payload.count > Self.chunkBytes) {
                    // 排在队里的就按序发：小内容不能抢到前面的大内容之前。
                    let count = payload.count
                    link.sendOnQueue(RemoteMessage(.desktopPaste, channel: channel, payload: payload),
                                     completion: { error in next.handedOff(count, error: error) })
                    continue
                }
                current = next
                offset = 0
            }
            guard let item = current else { return }
            var unreadable = false
            while inFlight < Self.window, offset < item.total {
                guard let (message, length) = nextChunk(of: item) else {
                    unreadable = true
                    break
                }
                offset += length
                inFlight += 1
                link.sendOnQueue(message, completion: { [weak self] error in
                    item.handedOff(length, error: error)
                    self?.chunkFinished(error)
                })
            }
            if unreadable {
                // 文件读不下去了（被删了、比开始时短了）：这一条算失败，后面排着的照发。Mac 那边没收齐的半个文件
                // 等下一次粘贴来时扔掉。
                current = nil
                nextID &+= 1
                item.finish(RemoteDesktopPasteFileError.unreadable)
                continue
            }
            guard offset >= item.total else { return }
            current = nil
            nextID &+= 1
        }
    }

    /// `current` 从 `offset` 起的下一块。文件读不出来时返回 nil。
    private func nextChunk(of item: Item) -> (RemoteMessage, Int)? {
        switch item.source {
        case .data(let payload):
            let end = min(payload.count, offset + Self.chunkBytes)
            let chunk = RemoteDesktopPasteChunk(pasteID: nextID, offset: UInt32(offset), total: UInt32(payload.count),
                                                bytes: Data(payload[(payload.startIndex + offset)..<(payload.startIndex + end)]))
            return (RemoteMessage(.desktopPasteChunk, channel: channel, payload: chunk.encoded()), end - offset)
        case .file(let handle, let name):
            let want = min(Self.fileChunkBytes, item.total - offset)
            guard let bytes = try? handle.read(upToCount: want), !bytes.isEmpty else { return nil }
            let chunk = RemoteDesktopPasteFileChunk(pasteID: nextID, offset: UInt64(offset), total: UInt64(item.total),
                                                    name: name, bytes: bytes)
            return (RemoteMessage(.desktopPasteFile, channel: channel, payload: chunk.encoded()), bytes.count)
        }
    }

    private func chunkFinished(_ error: Error?) {
        inFlight -= 1
        if let error {
            failed = true
            let dropped = waiting + (current.map { [$0] } ?? [])
            waiting = []
            current = nil
            dropped.forEach { $0.finish(error) }
            return
        }
        pump()
    }
}
