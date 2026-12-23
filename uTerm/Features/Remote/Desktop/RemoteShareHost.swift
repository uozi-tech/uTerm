import Foundation

/// 一条连接上互传内容的账本（被控端）：发出去的令牌各指代什么。
///
/// 主控端只能拿令牌来读用户刚拷贝的那几样东西，或往一个新建的暂存目录里写；令牌只在这条连接上认，换了剪贴板、
/// 停了桌面流、断了连接就作废。带令牌的文件请求在连接队列上直接接住、在自己的队列里读写，不经主线程，也不经辅助程序：
/// 用户拷贝的文件系统只对读剪贴板的这个进程开了权限。
nonisolated final class RemoteShareHost: @unchecked Sendable {
    /// 剪贴板换了之后，正在传的那一份最多闲这么久就作废。
    static let supersededGrace: TimeInterval = 15
    /// 要了暂存目录却迟迟不写完。
    static let sinkIdleLimit: TimeInterval = 600
    /// 开始取了的令牌闲这么久就作废。取完时主控端会说一声（`abandon`），当场作废；这里管它没说的（中断、对端出错）。
    static let usedIdleLimit: TimeInterval = 600
    static let maxSinks = 4
    /// 门禁多久重新看一次。开关变了会主动推过来（`apply`）；这一眼管的是别的，如对端已经不在控制画面了。
    private static let gateInterval: TimeInterval = 1

    private final class Outgoing {
        let make: @Sendable () throws -> RemoteShareSource
        var source: RemoteShareSource?
        var usedAt = Date()
        /// 有人开始取了。之前跟着剪贴板走：拷贝之后隔多久粘贴都行。
        var used = false
        var superseded = false
        let origin: RemoteShareOffer.Origin
        let isData: Bool
        /// 拖着推过屏幕边缘的。
        let isBridged: Bool
        init(origin: RemoteShareOffer.Origin, isData: Bool, isBridged: Bool, make: @escaping @Sendable () throws -> RemoteShareSource) {
            self.isBridged = isBridged
            self.origin = origin
            self.isData = isData
            self.make = make
        }
    }

    private struct Incoming {
        let sink: RemoteShareSink
        let items: [RemoteShareItem]
        var usedAt = Date()
        var isData: Bool { items.first?.kind.isData == true }
    }

    /// 门禁的两档：图片、文字只看远程桌面和控制权，文件还要看文件访问的开关。
    struct Refusal: Sendable {
        var all: RemoteFileError?
        var files: RemoteFileError?
        func covers(isData: Bool) -> RemoteFileError? { all ?? (isData ? nil : files) }
    }

    private let link: RemoteLink
    private let folder: URL
    /// 在 `enable` 时给，之前一概不接。回主线程重新看一次门禁，再 `apply` 回来。
    private var recheck: (@MainActor @Sendable () -> Void)?
    private let lock = NSLock()
    /// 走目录树、读剪贴板图片可能要一会儿，单独一把锁，不挡别的令牌。
    private let makeLock = NSLock()
    private var outgoing: [UUID: Outgoing] = [:]
    private var incoming: [UUID: Incoming] = [:]
    private var blocked = RemoteShareHost.notControlled
    private var checkedAt = Date.distantPast
    private let work: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.uozi.uTerm.remote.share"
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(link: RemoteLink, folder: URL = RemoteShareHost.defaultFolder) {
        self.link = link
        self.folder = folder
    }

    /// 还没控制过画面：一概不放行。
    static let notControlled = Refusal(all: RemoteFileError(.disabled, String(localized: "那台 Mac 现在不接受远程控制")))

    /// 对端通过认证、也认得互传之后才开始接带令牌的请求。
    func enable(recheck: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { self.recheck = recheck }
    }

    /// 门禁的最新结果，立刻生效：不再放行的那些令牌当场作废，在传的下一段就读不到、写不进。回作废了哪些。
    func apply(_ refusal: Refusal) -> [UUID] {
        let (tokens, sinks) = lock.withLock { () -> ([UUID], [RemoteShareSink]) in
            blocked = refusal
            checkedAt = Date()
            let read = outgoing.filter { refusal.covers(isData: $0.value.isData) != nil }
            let write = incoming.filter { refusal.covers(isData: $0.value.isData) != nil }
            read.keys.forEach { outgoing[$0] = nil }
            write.keys.forEach { incoming[$0] = nil }
            return (Array(read.keys) + Array(write.keys), write.values.map(\.sink))
        }
        discard(sinks)
        return tokens
    }

    /// 暂存目录：本进程容器的临时目录里，超过一天的下一次用时清掉。
    static var defaultFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RemoteShare", isDirectory: true)
    }

    // MARK: - 令牌

    /// 记下一份要给对端的内容。同一来路（剪贴板 / 拖放）上一份随之作废，正在传的那份传完为止。
    func offer(origin: RemoteShareOffer.Origin, token: UUID, isData: Bool, isBridged: Bool = false,
               make: @escaping @Sendable () throws -> RemoteShareSource) {
        lock.withLock {
            expireLocked()
            for held in outgoing.values where held.origin == origin { held.superseded = true }
            outgoing[token] = Outgoing(origin: origin, isData: isData, isBridged: isBridged, make: make)
        }
    }

    /// 剪贴板换成了不给对端的东西：旧的不再接新的读取。
    func retire(origin: RemoteShareOffer.Origin) {
        lock.withLock {
            for held in outgoing.values where held.origin == origin { held.superseded = true }
            expireLocked()
        }
    }

    /// 给对端开一个暂存目录。
    func openSink(_ request: RemoteSharePrepare) throws -> UUID {
        guard RemoteShareSink.hasRoom(for: request.totalBytes, at: folder) else { throw RemoteShareFileError.noSpace }
        RemoteShareSink.purge(folder)
        let token = UUID()
        let sink = try RemoteShareSink(parent: folder, token: token, names: request.items.map(\.name),
                                       quota: RemoteShareSink.quota(for: request.totalBytes))
        let evicted = lock.withLock { () -> [RemoteShareSink] in
            expireLocked()
            var dropped: [RemoteShareSink] = []
            while incoming.count >= Self.maxSinks, let oldest = incoming.min(by: { $0.value.usedAt < $1.value.usedAt }) {
                incoming.removeValue(forKey: oldest.key)
                dropped.append(oldest.value.sink)
            }
            incoming[token] = Incoming(sink: sink, items: request.items)
            return dropped
        }
        discard(evicted)
        return token
    }

    /// 写完了：收成正式的文件，令牌作废。
    func finishSink(_ token: UUID) throws -> (items: [RemoteShareItem], urls: [URL]) {
        guard let held = lock.withLock({ incoming.removeValue(forKey: token) }) else { throw RemoteShareFileError.badPath("") }
        return (held.items, try held.sink.finish().urls)
    }

    /// 主控端取完了：这个令牌用过就作废，再要得重新拷贝。
    func dropOffer(_ token: UUID) {
        lock.withLock { _ = outgoing.removeValue(forKey: token) }
    }

    func dropSink(_ token: UUID) {
        if let held = lock.withLock({ incoming.removeValue(forKey: token) }) { discard([held.sink]) }
    }

    /// 删一棵大目录要一会儿，不在调用方（多半是主线程）上删。
    private func discard(_ sinks: [RemoteShareSink]) {
        guard !sinks.isEmpty else { return }
        work.addOperation { sinks.forEach { $0.discard() } }
    }

    /// 给出去的作废，对端正往这边写的留着。推过屏幕边缘的那次拖放也留着：它跟远程桌面画面没关系。
    func revokeOffers() { lock.withLock { outgoing = outgoing.filter { $0.value.isBridged } } }

    /// 全部作废（停流、断开、关了开关）。
    func revokeAll() {
        let sinks = lock.withLock { () -> [RemoteShareSink] in
            let all = incoming.values.map(\.sink)
            outgoing.removeAll()
            incoming.removeAll()
            return all
        }
        discard(sinks)
    }

    private func expireLocked(now: Date = Date()) {
        outgoing = outgoing.filter { _, held in
            let idle = now.timeIntervalSince(held.usedAt)
            if held.superseded { return idle < Self.supersededGrace }
            return !held.used || idle < Self.usedIdleLimit
        }
        incoming = incoming.filter { now.timeIntervalSince($0.value.usedAt) < Self.sinkIdleLimit }
    }

    private func source(_ token: UUID) throws -> RemoteShareSource {
        let held = lock.withLock { () -> Outgoing? in
            expireLocked()
            guard let held = outgoing[token] else { return nil }
            held.usedAt = Date()
            held.used = true
            return held
        }
        guard let held else { throw Self.expired }
        makeLock.lock()
        defer { makeLock.unlock() }
        if let source = held.source { return source }
        let made = try held.make()
        held.source = made
        return made
    }

    private func sink(_ token: UUID) throws -> RemoteShareSink {
        try lock.withLock {
            guard incoming[token] != nil else { throw Self.expired }
            incoming[token]!.usedAt = Date()
            return incoming[token]!.sink
        }
    }

    private static var expired: RemoteFileError {
        RemoteFileError(.permissionDenied, String(localized: "这份内容已经失效，请重新拷贝"))
    }

    // MARK: - 门禁

    private func currentRefusal(_ token: UUID) -> RemoteFileError? {
        let (result, check) = lock.withLock { () -> (RemoteFileError?, (@MainActor @Sendable () -> Void)?) in
            guard let recheck else { return (Self.expired, nil) }
            let isData = outgoing[token]?.isData ?? incoming[token]?.isData ?? false
            let stale = Date().timeIntervalSince(checkedAt) > Self.gateInterval
            if stale { checkedAt = Date() }
            return (blocked.covers(isData: isData), stale ? recheck : nil)
        }
        if let check { DispatchQueue.main.async { MainActor.assumeIsolated { check() } } }
        return result
    }

    // MARK: - 文件请求（连接队列上进来）

    private static let marker = Data(".uterm-share".utf8)

    /// 带令牌的文件请求在这里接住，回 true；别的原样放过。
    func handle(_ message: RemoteMessage) -> Bool {
        guard message.kind == .fileRequest, lock.withLock({ recheck != nil }) else { return false }
        let payload = message.payload
        // 头在最前面；普通文件请求在这儿只多花一次短查找，不解 JSON。
        let count = payload.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        let header = payload.dropFirst(4).prefix(max(0, min(count, RemoteFileLimits.maxHeaderBytes)))
        guard header.range(of: Self.marker) != nil,
              let (request, _) = try? RemoteFileCodec.decode(RemoteFileRequest.self, from: Data(payload.prefix(4)) + header),
              RemoteSharePath.matches(request.path) else { return false }
        let link = self.link
        work.addOperation { [weak self] in
            let reply = self?.answer(payload) ?? RemoteFileCodec.packReply(.failure(request.id, Self.expired), compress: false)
            link.queue.async {
                link.sendOnQueue(RemoteMessage(.fileReply, channel: RemoteConstants.fileChannel, payload: reply),
                                 countsTowardBackpressure: false)
            }
        }
        return true
    }

    private func answer(_ payload: Data) -> Data {
        let request: RemoteFileRequest
        let body: Data
        do {
            (request, body) = try RemoteFileCodec.unpackRequest(payload)
        } catch {
            return RemoteFileCodec.packReply(.failure(RemoteFileCodec.requestID(of: payload) ?? UUID(),
                                                      RemoteFileError(.invalid, error.localizedDescription)), compress: false)
        }
        do {
            guard let path = RemoteSharePath(request.path) else { throw RemoteFileError(.invalid, String(localized: "请求解不开")) }
            if let refusal = currentRefusal(path.token) { throw refusal }
            var reply = RemoteFileReply(id: request.id)
            let output = try perform(request, path: path, body: body, reply: &reply)
            return RemoteFileCodec.packReply(reply, body: output, compress: request.acceptsCompression == true)
        } catch {
            return RemoteFileCodec.packReply(.failure(request.id, RemoteShareFailure.wire(error)), compress: false)
        }
    }

    private func perform(_ request: RemoteFileRequest, path: RemoteSharePath, body: Data,
                         reply: inout RemoteFileReply) throws -> Data {
        switch request.op {
        case .treeManifest:
            let entries = try source(path.token).entries()
            let start = min(entries.count, Int(clamping: request.offset ?? 0))
            reply.count = entries.count
            return RemoteFileBatchCodec.encode(entries[start..<min(entries.count, start + RemoteShareTransferLimits.pageCount)]
                .map(\.batchItem))
        case .read where request.include != nil:
            let paths = try (request.include ?? []).prefix(RemoteShareTransferLimits.batchCount)
                .map(RemoteShareEntryPath.init(decoding:))
            return RemoteFileBatchCodec.encode(try source(path.token).batch(paths, limit: RemoteFileLimits.maxBatchBytes))
        case .read:
            let entry = try RemoteShareEntryPath(decoding: path.entry ?? "")
            let length = min(max(0, request.length ?? 0), RemoteFileLimits.maxChunkBytes)
            return try source(path.token).piece(entry, offset: Int64(clamping: request.offset ?? 0), length: length)
        case .batchApply:
            let sink = try sink(path.token)
            for item in try RemoteFileBatchCodec.decode(body) {
                switch item.kind {
                case .writeFile: try sink.write(item)
                case .mkdir: try sink.makeFolder(RemoteShareEntry(item))
                case .symlink: try sink.addLink(RemoteShareEntry(item))
                case .remove, .rmdir: throw RemoteShareFileError.badPath(item.relativePath)
                }
            }
            return Data()
        case .write:
            let entry = try RemoteShareEntryPath(decoding: path.entry ?? "")
            let sink = try sink(path.token)
            if request.writeMode == "create" {
                close(try sink.create(entry))
                return Data()
            }
            let fd = try sink.reopen(entry)
            defer { close(fd) }
            try sink.writePiece(fd, body, offset: Int64(clamping: request.offset ?? 0), path: entry)
            return Data()
        case .touch:
            let entry = try RemoteShareEntryPath(decoding: path.entry ?? "")
            let fd = try sink(path.token).reopen(entry)
            defer { close(fd) }
            let seconds = request.seconds ?? 0
            RemoteShareSink.apply(fd, mode: request.mode ?? 0o644,
                                  mtimeNanos: seconds.isFinite && seconds > 0 && seconds < 9e9 ? Int64(seconds * 1e9) : 0)
            return Data()
        default:
            throw RemoteFileError(.permissionDenied, String(localized: "互传的内容不支持这个操作"))
        }
    }

    /// RDMA QP2 直传：按令牌替对端把文件打开。不是互传的路径、撤销传输（用不着文件）回 nil。
    func openForBulk(_ request: RemoteRDMABulkRequest) throws -> FileHandle? {
        guard RemoteSharePath.matches(request.path) else { return nil }
        guard let path = RemoteSharePath(request.path) else { throw Self.expired }
        if let refusal = currentRefusal(path.token) { throw refusal }
        // 直传一旦开始就由网卡读写，这边插不上手：一次只给这么长，门禁关掉之后最多漏出这一段。
        guard request.length <= UInt64(RemoteShareTransferLimits.bulkSegmentBytes) else { throw RemoteShareFileError.overQuota }
        let entry = try RemoteShareEntryPath(decoding: path.entry ?? "")
        let fd: Int32
        switch request.direction {
        case .download:
            fd = try source(path.token).open(entry)
        case .uploadPrepare:
            let sink = try sink(path.token)
            try sink.reserve(entry, offset: Int64(clamping: request.offset), length: Int64(clamping: request.length))
            fd = try sink.reopen(entry)
        case .uploadFinish:
            // 收数据用的是 `uploadPrepare` 时打开的那个；这里只确认令牌还在。
            fd = try sink(path.token).reopen(entry)
        case .uploadCancel:
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// 两端共用的几个批量上限（主控端的 `RemoteShareTransfer` 不编进远控进程）。
nonisolated enum RemoteShareTransferLimits {
    /// 清单一页多少条。
    static let pageCount = 20_000
    /// 一个批包最多几个小文件。
    static let batchCount = 256
    /// RDMA 直传一次最多多长。主控端照这个分段（看得到进度、停得下来），被控端超过就拒绝。
    static let bulkSegmentBytes: Int64 = 128 * 1024 * 1024
}

/// 本地读写失败翻成给人看的话，和线上的错误码。
nonisolated enum RemoteShareFailure {
    static func wire(_ error: Error) -> RemoteFileError {
        if let error = error as? RemoteFileError { return error }
        guard let error = error as? RemoteShareFileError else { return RemoteFileError(.failed, error.localizedDescription) }
        switch error {
        case .badPath: return RemoteFileError(.invalid, String(localized: "请求里的位置不对"))
        case .unreadable(let name, let code):
            return RemoteFileError(code == EACCES || code == EPERM ? .permissionDenied : .failed,
                                   String(localized: "无法读取「\(name)」：\(String(cString: strerror(code)))"))
        case .unwritable(let name, let code):
            return RemoteFileError(.failed, String(localized: "无法写入「\(name)」：\(String(cString: strerror(code)))"))
        case .noSpace: return RemoteFileError(.tooLarge, String(localized: "磁盘空间不足"))
        case .tooMany: return RemoteFileError(.tooLarge, String(localized: "项目太多，一次最多 \(RemoteShareSource.maxEntries) 个"))
        case .missing(let names):
            let shown = names.prefix(3).joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
            return RemoteFileError(.notFound, names.count > 3
                ? String(localized: "「\(shown)」等 \(names.count) 个项目已经不在了，或没有权限读取，请重新拷贝")
                : String(localized: "「\(shown)」已经不在了，或没有权限读取，请重新拷贝"))
        case .tooLargeToPrefetch: return RemoteFileError(.tooLarge, String(localized: "内容较大，粘贴时再取"))
        case .tooManySelected: return RemoteFileError(.tooLarge, String(localized: "项目太多，一次最多 \(RemoteShareOffer.maxItems) 个"))
        case .overQuota: return RemoteFileError(.tooLarge, String(localized: "写入的内容比预计的多，已停止"))
        }
    }

    static func message(_ error: Error) -> String { wire(error).message }
}
