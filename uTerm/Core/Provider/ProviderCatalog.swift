import Foundation

/// 一个账户的目标目录，客户端自己留的那一份（协议第 4 节）。
///
/// **连不上不算删除**：取目录失败时留着上一次的目标，只标成不可用，否则 Provider 短暂出错一次，列表就空了又回来。
/// Provider 答回了一份目录而其中没有某个目标，才是它不再列出这个目标：那就不再显示。
nonisolated struct ProviderCatalogSnapshot: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable, Identifiable {
        var target: ProviderTarget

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

    /// 收下一份新目录：目标与顺序都以它为准，这次没出现的旧目标不再留。
    mutating func apply(_ payload: ProviderCatalogPayload, etag: String?, at date: Date) {
        var seen = Set<String>()
        entries = payload.targets.filter { seen.insert($0.id).inserted }.map { Entry(target: $0) }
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
        return entry.target.availability
    }

    /// 可用、且这个版本至少认识它的一种入口（屏幕、终端、文件，见 `ProviderTarget.entryPoints`）。
    func canOpen(_ entry: Entry) -> Bool {
        availability(of: entry).isReady && !entry.target.entryPoints.isEmpty
    }
}

nonisolated extension ProviderCatalogSnapshot {
    private struct StoredEntry: Decodable {
        var target: ProviderTarget
        var missing: Bool?
    }

    /// 2.9.0 把 Provider 不再列出的目标留在盘上、标成 `missing`。读旧文件时把它们丢掉：
    /// 目录没变（304）时不会走 `apply`，不丢的话它们会当成正常目标一直留在列表里。
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        revision = try box.decodeIfPresent(String.self, forKey: .revision)
        etag = try box.decodeIfPresent(String.self, forKey: .etag)
        fetchedAt = try box.decodeIfPresent(Date.self, forKey: .fetchedAt)
        entries = try (box.decodeIfPresent([StoredEntry].self, forKey: .entries) ?? [])
            .filter { $0.missing != true }
            .map { Entry(target: $0.target) }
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
    /// 要用户处理的（授权没了、需要更新的 uTerm、本机锁着）照抛。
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
        } catch let error as ProviderError where error.isTransient && error != .deviceLocked {
            next.markUnreachable()
        }
        return next
    }
}
