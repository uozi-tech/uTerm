import Foundation

/// 一次互传的进度。各条流水并发地记，界面按自己的节奏来看，不逐片回主线程。
nonisolated final class RemoteShareProgress: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var totalBytes: Int64 = 0
        var doneBytes: Int64 = 0
        var startedAt: UInt64 = 0
        var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }

        /// 照目前的速度还要几秒；还看不出来时 nil。
        func remainingSeconds(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double? {
            guard doneBytes > 0, startedAt > 0, now > startedAt else { return nil }
            return Double(totalBytes - doneBytes) / (Double(doneBytes) / (Double(now - startedAt) / 1e9))
        }
    }

    private let lock = NSLock()
    private var value = Snapshot()

    var snapshot: Snapshot { lock.withLock { value } }
    func begin(total: Int64) {
        lock.withLock { value = Snapshot(totalBytes: total, doneBytes: 0, startedAt: DispatchTime.now().uptimeNanoseconds) }
    }
    func add(_ bytes: Int64) { lock.withLock { value.doneBytes += bytes } }
}

/// 主控端到被控端的两条现成通道：文件请求（TCP / 直连 / 中继）与 RDMA QP2 直传。
nonisolated struct RemoteShareWire: Sendable {
    var send: RemoteMacFileProvider.Send
    var bulkDownload: RemoteMacFileProvider.BulkDownload? = nil
    var bulkUpload: RemoteMacFileProvider.BulkUpload? = nil

    /// 只在开头取一次连接，之后每条请求都不再回主线程（传文件时一秒上千条）。连接断了在途的全部失败，不接着传。
    @MainActor
    init(client: RemoteMacClient) throws {
        guard client.state == .connected, let link = client.link else {
            throw RemoteFileError(.unreachable, String(localized: "没有连上 Mac"))
        }
        let waiters = client.fileWaiters
        // 局域网与雷电上不压：压缩比网络还慢。公网上才压。
        let compresses = client.path?.isInternet == true
        send = { request, body, timeout in
            var request = request
            request.acceptsCompression = compresses
            let payload = RemoteFileCodec.packRequest(request, body: body, compress: compresses)
            let raw = try await waiters.exchange(payload, id: request.id, timeout: timeout ?? .seconds(60), peer: "Mac") {
                link.send(RemoteMessage(.fileRequest, channel: RemoteConstants.fileChannel, payload: $0))
            }
            let (reply, data) = try RemoteFileCodec.unpackReply(raw)
            if let error = reply.error { throw error }
            return (reply, data)
        }
        bulkDownload = { [weak client] path, fd, offset, length in
            await client?.rdmaDownloadFile(remotePath: path, localFD: fd, offset: offset, length: length) ?? false
        }
        bulkUpload = { [weak client] fd, path, offset, length in
            await client?.rdmaUploadFile(localFD: fd, remotePath: path, offset: offset, length: length) ?? false
        }
    }

    init(send: @escaping RemoteMacFileProvider.Send, bulkDownload: RemoteMacFileProvider.BulkDownload? = nil,
         bulkUpload: RemoteMacFileProvider.BulkUpload? = nil) {
        self.send = send
        self.bulkDownload = bulkDownload
        self.bulkUpload = bulkUpload
    }
}

/// 把一次共享的内容整个搬过来（或推过去）。
///
/// 小文件凑成批包，一条请求来回好几百个；大文件优先走 RDMA QP2，不通就切成片。两类各走各的流水，都有固定的在途量，
/// 所以往返时间只影响起步，不按文件数累加。
nonisolated enum RemoteShareTransfer {
    /// 到这么大就单独传，不进批包（也是 QP2 直传的起步大小）。
    static let largeBytes = RemoteMacFileProvider.rdmaBulkThresholdBytes
    static let batchBytes: Int64 = 1024 * 1024
    static let batchCount = RemoteShareTransferLimits.batchCount
    /// 同时在途几个批包、每个大文件几片、几个大文件。
    static let batchWindow = 8
    static let pieceWindow = 6
    static let fileWindow = 3
    static let pieceBytes = RemoteFileLimits.maxChunkBytes
    /// QP2 一次直传多大一段：分段才看得到进度、停得下来。
    static let bulkSegmentBytes = RemoteShareTransferLimits.bulkSegmentBytes
    static let pageCount = RemoteShareTransferLimits.pageCount

    struct Plan: Sendable {
        var folders: [RemoteShareEntry] = []
        var links: [RemoteShareEntry] = []
        var batches: [[RemoteShareEntry]] = []
        var large: [RemoteShareEntry] = []
        var totalBytes: Int64 = 0

        init(_ entries: [RemoteShareEntry]) {
            var batch: [RemoteShareEntry] = []
            var bytes: Int64 = 0
            for entry in entries {
                switch entry.kind {
                case .directory: folders.append(entry)
                case .link: links.append(entry)
                case .file:
                    totalBytes += entry.size
                    if entry.size >= RemoteShareTransfer.largeBytes {
                        large.append(entry)
                        continue
                    }
                    if !batch.isEmpty, bytes + entry.size > RemoteShareTransfer.batchBytes
                        || batch.count >= RemoteShareTransfer.batchCount {
                        batches.append(batch)
                        batch = []
                        bytes = 0
                    }
                    batch.append(entry)
                    bytes += entry.size
                }
            }
            if !batch.isEmpty { batches.append(batch) }
        }
    }

    // MARK: - 取过来

    /// 按令牌取回对端刚拷贝的东西，放进 `parent` 下的暂存目录。失败、取消都不留半截文件。
    /// - Parameter limit: 自动取回（没人在等）时最多收多少字节；按实际收到的算，不看对端报的大小。
    static func download(token: UUID, items: [RemoteShareItem], wire: RemoteShareWire, into parent: URL,
                         limit: Int64? = nil, progress: RemoteShareProgress) async throws -> (urls: [URL], skippedLinks: Int) {
        let entries = try await manifest(token: token, wire: wire)
        try check(entries, against: items)
        let plan = Plan(entries)
        if let limit, plan.totalBytes > limit { throw RemoteShareFileError.tooLargeToPrefetch }
        guard RemoteShareSink.hasRoom(for: plan.totalBytes, at: parent) else { throw RemoteShareFileError.noSpace }
        let quota = min(RemoteShareSink.quota(for: plan.totalBytes), limit ?? .max)
        let sink = try RemoteShareSink(parent: parent, token: UUID(), names: items.map(\.name), quota: quota)
        do {
            progress.begin(total: plan.totalBytes)
            for folder in plan.folders { try sink.makeFolder(folder) }
            for link in plan.links { try sink.addLink(link) }
            try await run(plan, batch: { entries in
                var request = RemoteFileRequest(op: .read, path: RemoteSharePath(token: token).encoded)
                request.include = entries.map(\.path.encoded)
                let (_, body) = try await wire.send(request, Data(), nil)
                let items = try RemoteFileBatchCodec.decode(body)
                guard items.count == entries.count else { throw RemoteShareFileError.badPath("") }
                for (item, entry) in zip(items, entries) {
                    // 回来的必须正是要的那几个：别让对端借机往暂存目录里塞别的名字。
                    guard item.kind == .writeFile, item.relativePath == entry.path.encoded else {
                        throw RemoteShareFileError.badPath(item.relativePath)
                    }
                    try sink.write(item)
                }
                progress.add(entries.reduce(0) { $0 + $1.size })
            }, large: { entry, bulk in
                let path = RemoteSharePath(token: token, entry: entry.path.encoded).encoded
                let fd = try sink.create(entry.path)
                defer { close(fd) }
                try await copy(entry, bulk: wire.bulkDownload == nil ? nil : bulk, progress: progress, segment: { offset, length in
                    try sink.reserve(entry.path, offset: offset, length: length)
                    return await wire.bulkDownload?(path, fd, UInt64(offset), UInt64(length)) == true
                }, piece: { offset, length in
                    var request = RemoteFileRequest(op: .read, path: path)
                    request.offset = UInt64(offset)
                    request.length = length
                    let (_, data) = try await wire.send(request, Data(), nil)
                    guard data.count == length else { throw RemoteShareFileError.unreadable(entry.path.relative, ESTALE) }
                    try sink.writePiece(fd, data, offset: offset, path: entry.path)
                })
                RemoteShareSink.apply(fd, mode: entry.mode, mtimeNanos: entry.mtimeNanos)
            })
            try Task.checkCancellation()
            return try sink.finish()
        } catch {
            sink.discard()
            throw error
        }
    }

    /// 清单得和当初报的对得上：每样东西正好一个，类型一致，图片就是单独一个文件。
    private static func check(_ entries: [RemoteShareEntry], against items: [RemoteShareItem]) throws {
        var seen = Set<Int>()
        for entry in entries {
            guard items.indices.contains(entry.path.index) else { throw RemoteShareFileError.badPath(entry.path.encoded) }
            let isFolder = items[entry.path.index].kind == .directory
            if entry.path.relative.isEmpty {
                guard seen.insert(entry.path.index).inserted, entry.kind == (isFolder ? .directory : .file) else {
                    throw RemoteShareFileError.badPath(entry.path.encoded)
                }
            } else if !isFolder {
                throw RemoteShareFileError.badPath(entry.path.encoded)
            }
        }
        let missing = items.indices.filter { !seen.contains($0) }
        guard missing.isEmpty else { throw RemoteShareFileError.missing(missing.map { RemoteShareName.clean(items[$0].name) }) }
    }

    private static func manifest(token: UUID, wire: RemoteShareWire) async throws -> [RemoteShareEntry] {
        var entries: [RemoteShareEntry] = []
        while true {
            var request = RemoteFileRequest(op: .treeManifest, path: RemoteSharePath(token: token).encoded)
            request.offset = UInt64(entries.count)
            // 第一页要走完整棵目录树。
            let (reply, body) = try await wire.send(request, Data(), .seconds(120))
            let page = try RemoteFileBatchCodec.decode(body).map(RemoteShareEntry.init)
            entries += page
            guard let total = reply.count, total <= RemoteShareSource.maxEntries else { throw RemoteShareFileError.tooMany }
            if entries.count >= total || page.isEmpty { return entries }
        }
    }

    // MARK: - 推过去

    /// 把本机的几样东西推进对端的暂存目录。`prepare` 拿总字节数换令牌。没传完就失败、取消时由调用方发 `abandon`。
    static func upload(_ source: RemoteShareSource, wire: RemoteShareWire, progress: RemoteShareProgress,
                       prepare: @Sendable (Int64) async throws -> UUID) async throws -> UUID {
        let plan = Plan(try source.entries())
        let token = try await prepare(plan.totalBytes)
        progress.begin(total: plan.totalBytes)
        let root = RemoteSharePath(token: token).encoded
        // 目录要先外后里，所以这几页一页一页来；一页两万条，页数很少。
        let skeleton = plan.folders + plan.links
        for start in stride(from: 0, to: skeleton.count, by: pageCount) {
            let page = skeleton[start..<min(skeleton.count, start + pageCount)].map(\.batchItem)
            _ = try await wire.send(RemoteFileRequest(op: .batchApply, path: root), RemoteFileBatchCodec.encode(page), nil)
        }
        try await run(plan, batch: { entries in
            let items = try source.batch(entries.map(\.path), limit: RemoteFileLimits.maxBatchBytes)
            _ = try await wire.send(RemoteFileRequest(op: .batchApply, path: root), RemoteFileBatchCodec.encode(items), nil)
            progress.add(entries.reduce(0) { $0 + $1.size })
        }, large: { entry, bulk in
            let path = RemoteSharePath(token: token, entry: entry.path.encoded).encoded
            let fd = try source.open(entry.path)
            defer { close(fd) }
            var create = RemoteFileRequest(op: .write, path: path)
            create.writeMode = "create"
            _ = try await wire.send(create, Data(), nil)
            try await copy(entry, bulk: wire.bulkUpload == nil ? nil : bulk, progress: progress, segment: { offset, length in
                await wire.bulkUpload?(fd, path, UInt64(offset), UInt64(length)) == true
            }, piece: { offset, length in
                let data = try RemoteShareSource.read(fd, offset: offset, length: length, name: entry.path.relative)
                guard data.count == length else { throw RemoteShareFileError.unreadable(entry.path.relative, ESTALE) }
                var request = RemoteFileRequest(op: .write, path: path)
                request.offset = UInt64(offset)
                request.writeMode = "write"
                _ = try await wire.send(request, data, nil)
            })
            var finish = RemoteFileRequest(op: .touch, path: path)
            finish.mode = entry.mode
            finish.seconds = Double(entry.mtimeNanos) / 1e9
            _ = try await wire.send(finish, Data(), nil)
        })
        try Task.checkCancellation()
        return token
    }

    // MARK: - 流水

    /// QP2 一次只跑得了一个直传：几个大文件并排着做时在这儿排队。直传失败过一次就不再试（那一路已经停用）。
    actor BulkGate {
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var isBroken = false

        func run(_ work: @Sendable () async throws -> Bool) async throws -> Bool {
            while busy { await withCheckedContinuation { waiters.append($0) } }
            guard !isBroken else { return false }
            busy = true
            defer {
                busy = false
                let next = waiters
                waiters = []
                next.forEach { $0.resume() }
            }
            let moved = try await work()
            if !moved { isBroken = true }
            return moved
        }
    }

    private static func run(_ plan: Plan, batch: @escaping @Sendable ([RemoteShareEntry]) async throws -> Void,
                            large: @escaping @Sendable (RemoteShareEntry, BulkGate) async throws -> Void) async throws {
        let gate = BulkGate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await windowed(plan.batches, window: batchWindow, batch) }
            group.addTask { try await windowed(plan.large, window: fileWindow) { try await large($0, gate) } }
            try await group.waitForAll()
        }
    }

    /// 一个大文件的内容：先一段一段走直传，直传不通（或没有）剩下的切成片。
    private static func copy(_ entry: RemoteShareEntry, bulk: BulkGate?, progress: RemoteShareProgress,
                             segment: @escaping @Sendable (Int64, Int64) async throws -> Bool,
                             piece: @escaping @Sendable (Int64, Int) async throws -> Void) async throws {
        var offset: Int64 = 0
        if let bulk {
            while offset < entry.size {
                try Task.checkCancellation()
                let start = offset, length = min(bulkSegmentBytes, entry.size - offset)
                // 尾巴太短不值得再协调一次。
                guard length >= largeBytes, try await bulk.run({ try await segment(start, length) }) else { break }
                progress.add(length)
                offset += length
            }
        }
        let pieces = stride(from: offset, to: entry.size, by: pieceBytes).map { ($0, Int(min(Int64(pieceBytes), entry.size - $0))) }
        try await windowed(pieces, window: pieceWindow) { start, length in
            try await piece(start, length)
            progress.add(Int64(length))
        }
    }

    private static func windowed<Item: Sendable>(_ items: [Item], window: Int,
                                                 _ work: @escaping @Sendable (Item) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            while next < min(window, items.count) {
                let item = items[next]
                next += 1
                group.addTask { try await work(item) }
            }
            while try await group.next() != nil {
                guard next < items.count else { continue }
                let item = items[next]
                next += 1
                group.addTask { try await work(item) }
            }
        }
    }
}
