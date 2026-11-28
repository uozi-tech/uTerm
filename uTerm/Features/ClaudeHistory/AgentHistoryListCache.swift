import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 历史会话列表的缓存：同一台主机、同一组工具的列表再开一次（新开一个 Code 标签页、关了又开、开独立的历史窗口、
/// App 重开之后第一次打开）时，先把上一次列到的显示出来（`AgentHistoryModel.start`），后台再重列。
///
/// 内存里一份；磁盘上由每台主机一份本地 SQLite（WAL 模式）索引库承接（`AgentHistoryIndexStore`，存在
/// `Caches/AgentHistoryIndex/`，不进 iCloud、不进备份，系统空间紧时可以删）：
/// - 打开侧栏第一帧直接按「有效活跃时间（最后一条消息时间与实时活跃时间取大者）」降序读出，不再先按 mtime 切页再跳序；
/// - 每条信息都带着读它时那份文件的（路径、大小、修改时间），文件变了会重读，不会一直显示旧的；
/// - 持久化单调递增的 `liveActivity`，后台重列与 App 重开不会把刚跑完的会话掉回旧位置；
/// - 测试宿主里不读不写盘（它和正式版共用一个沙盒容器）。
@MainActor
final class AgentHistoryListCache {
    static let shared = AgentHistoryListCache(
        directory: TestHostEnvironment.isActive ? nil : AgentHistoryListCache.defaultDirectory)

    nonisolated struct Entry: Codable {
        var projects: [AgentHistoryProject]
        var availableTools: [AgentHistoryTool]
        var listedFiles: [AgentHistorySessionFile]
        var metadata: [String: AgentHistorySessionMetadata]
        var metadataKeys: [String: AgentHistorySessionFile.CacheKey]
        /// 当时列表显示到了几行（再开时至少读到这么多行，滚动位置附近的不至于先空着）。
        var shownRows: Int
        /// 单调递增的实时活跃时间（按记录路径）：正在干活或刚看完的会话在记录元数据追上之前保持位置。
        var liveActivity: [String: Date]

        init(projects: [AgentHistoryProject],
             availableTools: [AgentHistoryTool],
             listedFiles: [AgentHistorySessionFile],
             metadata: [String: AgentHistorySessionMetadata],
             metadataKeys: [String: AgentHistorySessionFile.CacheKey],
             shownRows: Int,
             liveActivity: [String: Date] = [:]) {
            self.projects = projects
            self.availableTools = availableTools
            self.listedFiles = listedFiles
            self.metadata = metadata
            self.metadataKeys = metadataKeys
            self.shownRows = shownRows
            self.liveActivity = liveActivity
        }

        private enum CodingKeys: String, CodingKey {
            case projects, availableTools, listedFiles, metadata, metadataKeys, shownRows, liveActivity
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            projects = try container.decode([AgentHistoryProject].self, forKey: .projects)
            availableTools = try container.decode([AgentHistoryTool].self, forKey: .availableTools)
            listedFiles = try container.decode([AgentHistorySessionFile].self, forKey: .listedFiles)
            metadata = try container.decode([String: AgentHistorySessionMetadata].self, forKey: .metadata)
            metadataKeys = try container.decode([String: AgentHistorySessionFile.CacheKey].self, forKey: .metadataKeys)
            shownRows = try container.decode(Int.self, forKey: .shownRows)
            liveActivity = try container.decodeIfPresent([String: Date].self, forKey: .liveActivity) ?? [:]
        }
    }

    /// 最多记几份（几台主机）。超了丢最久没用的（盘上的也是）。
    nonisolated static let capacity = AgentHistoryIndexStore.capacity
    /// 写盘前等多久（列完、列表多出行时会连着存好几次，合成一次事务写进 SQLite）。
    nonisolated static let writeDelay: Duration = .seconds(1)

    nonisolated static var defaultDirectory: URL? { AgentHistoryIndexStore.defaultDirectory }

    /// nil = 只在内存里。
    nonisolated let directory: URL?
    nonisolated private let indexStore: AgentHistoryIndexStore
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var pendingWrites: [String: Entry] = [:]
    private var writeTask: Task<Void, Never>?

    init(directory: URL?) {
        self.directory = directory
        self.indexStore = AgentHistoryIndexStore(directory: directory)
        guard directory != nil else { return }
        // 写盘是攒一秒才写：iOS 上一秒之内切出去，App 挂起、那一次就一直没写，盘上留着更早的一份（行少），下次打开先出
        // 一部分、再一行行冒出来（实机反馈）。退到后台、退出时当场写。
        #if canImport(UIKit)
        let names = [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification]
        #elseif canImport(AppKit)
        let names = [NSApplication.willTerminateNotification, NSApplication.didResignActiveNotification]
        #endif
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushNow() }
            }
        }
    }

    func entry(_ key: String) -> Entry? {
        guard let entry = entries[key] else { return nil }
        touch(key)
        return entry
    }

    /// 内存里没有时读盘上 SQLite 索引库（在后台线程读），读到了放进内存。没有、读不出来为 nil。
    func persistedEntry(_ key: String) async -> Entry? {
        if let entry = entry(key) { return entry }
        guard directory != nil else { return nil }
        let store = indexStore
        let decoded = await Task.detached(priority: .userInitiated) {
            store.load(key: key).map(Self.entry(from:))
        }.value
        // 读取的时候内存里可能已经有了更新的（这一趟重列列完了）：以内存的为准。
        if let current = entries[key] { return current }
        guard let decoded else { return nil }
        remember(key, decoded)
        return decoded
    }

    func store(_ key: String, _ entry: Entry) {
        remember(key, entry)
        guard directory != nil else { return }
        pendingWrites[key] = entry
        guard writeTask == nil else { return }
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.writeDelay)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    /// 当场把攒着的写下去（退到后台、退出时）：在这条线程上写进 SQLite，不等。
    func flushNow() {
        writeTask?.cancel()
        writeTask = nil
        let writes = pendingWrites
        pendingWrites = [:]
        guard directory != nil, !writes.isEmpty else { return }
        let snapshots = writes.mapValues(Self.snapshot(from:))
        indexStore.save(writes: snapshots, keepingKeys: order)
    }

    /// 把攒着的写下去（测试也直接调）。
    func flush() async {
        writeTask = nil
        let writes = pendingWrites
        pendingWrites = [:]
        guard directory != nil, !writes.isEmpty else { return }
        let snapshots = writes.mapValues(Self.snapshot(from:))
        let keep = order
        let store = indexStore
        await Task.detached(priority: .utility) {
            store.save(writes: snapshots, keepingKeys: keep)
        }.value
    }

    func removeAll() {
        writeTask?.cancel()
        writeTask = nil
        entries = [:]
        order = []
        pendingWrites = [:]
        indexStore.removeAll()
    }

    private func remember(_ key: String, _ entry: Entry) {
        entries[key] = entry
        touch(key)
        while order.count > Self.capacity { entries[order.removeFirst()] = nil }
    }

    private func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    nonisolated private static func snapshot(from entry: Entry) -> AgentHistoryIndexStore.Snapshot {
        AgentHistoryIndexStore.Snapshot(
            projects: entry.projects,
            availableTools: entry.availableTools,
            listedFiles: entry.listedFiles,
            metadata: entry.metadata,
            metadataKeys: entry.metadataKeys,
            liveActivity: entry.liveActivity,
            shownRows: entry.shownRows)
    }

    nonisolated private static func entry(from snapshot: AgentHistoryIndexStore.Snapshot) -> Entry {
        Entry(
            projects: snapshot.projects,
            availableTools: snapshot.availableTools,
            listedFiles: snapshot.listedFiles,
            metadata: snapshot.metadata,
            metadataKeys: snapshot.metadataKeys,
            shownRows: snapshot.shownRows,
            liveActivity: snapshot.liveActivity)
    }
}
