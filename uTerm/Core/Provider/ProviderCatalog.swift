import Foundation

/// 一个账户的目标目录，客户端自己留的那一份（协议第 4 节）。
///
/// **缺席不算删除**：Provider 连不上、或某次目录里少了一个目标时，不删它，只标成不可用。只有用户移除这个
/// 账户时才清掉。否则 Provider 短暂出错一次，用户置顶过、习惯了位置的设备就从列表里消失又回来。
nonisolated struct ProviderCatalogSnapshot: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable, Identifiable {
        var target: ProviderTarget
        /// 最近一次目录里没有它。
        var missing: Bool = false

        var id: String { target.id }
    }

    var revision: String?
    var etag: String?
    var entries: [Entry] = []
    /// 最近一次取到目录（含 304）的时刻。
    var fetchedAt: Date?

    /// 最近一次取目录失败了。不存盘：重新启动后以下一次取的结果为准。
    var unreachable = false

    private enum CodingKeys: String, CodingKey {
        case revision, etag, entries, fetchedAt
    }

    /// 收下一份新目录。顺序跟着 Provider 给的走；这次没出现的旧目标排在后面，标成缺席。
    mutating func apply(_ payload: ProviderCatalogPayload, etag: String?, at date: Date) {
        let fresh = Set(payload.targets.map(\.id))
        var seen = Set<String>()
        var next = payload.targets.filter { seen.insert($0.id).inserted }.map { Entry(target: $0) }
        next += entries.filter { !fresh.contains($0.id) }.map { Entry(target: $0.target, missing: true) }
        entries = next
        revision = payload.revision
        self.etag = etag
        fetchedAt = date
        unreachable = false
    }

    mutating func markUnchanged(at date: Date) {
        fetchedAt = date
        unreachable = false
    }

    mutating func markUnreachable() {
        unreachable = true
    }

    /// 界面上该怎么显示这个目标现在能不能用。
    func availability(of entry: Entry) -> ProviderTarget.Availability {
        if unreachable { return .init(state: "unavailable", code: "offline") }
        if entry.missing { return .init(state: "unavailable", code: "not_listed") }
        return entry.target.availability
    }

    func canOpen(_ entry: Entry) -> Bool {
        availability(of: entry).isReady && entry.target.knownKind != nil && entry.target.has(.screen)
    }
}

/// 目录快照的落盘：每个账户一个 JSON 文件。丢了无妨，下一次取目录就有了。
nonisolated struct ProviderCatalogCache: Sendable {
    let directory: URL

    init(directory: URL = ProviderLocalState.cacheDirectory) {
        self.directory = directory
    }

    private func file(_ accountID: UUID) -> URL {
        directory.appendingPathComponent("catalog-\(accountID.uuidString).json")
    }

    func load(_ accountID: UUID) -> ProviderCatalogSnapshot {
        guard let data = try? Data(contentsOf: file(accountID)),
              let snapshot = try? ProviderJSON.decoder().decode(ProviderCatalogSnapshot.self, from: data) else {
            return ProviderCatalogSnapshot()
        }
        return snapshot
    }

    func save(_ snapshot: ProviderCatalogSnapshot, for accountID: UUID) {
        guard let data = try? ProviderJSON.encoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(accountID), options: .atomic)
    }

    func remove(_ accountID: UUID) {
        try? FileManager.default.removeItem(at: file(accountID))
    }
}

nonisolated extension ProviderCatalogSnapshot {
    /// 取一次目录，返回并进去之后的快照。网络或 Provider 的暂时性错误只把快照标成连不上，不抛；
    /// 要用户处理的（授权没了、需要更新的 uTerm）照抛。
    ///
    /// 返回新值而不是原地改：调用方多半把快照放在被界面观察的属性里，原地改会让那个属性在等网络的
    /// 整段时间里处于独占访问中。
    func refreshed(using client: ProviderAccountClient, now: @Sendable () -> Date = { Date() }) async throws -> ProviderCatalogSnapshot {
        var next = self
        do {
            switch try await client.targets(ifNoneMatch: entries.isEmpty ? nil : etag) {
            case .notModified:
                next.markUnchanged(at: now())
            case .catalog(let payload, let etag):
                next.apply(payload, etag: etag, at: now())
            }
        } catch let error as ProviderError where error.isTransient {
            next.markUnreachable()
        }
        return next
    }
}
