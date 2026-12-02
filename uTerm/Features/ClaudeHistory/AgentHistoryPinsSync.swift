import Foundation

/// 一台主机的置顶在同步里的样子：有序的条目 + 最后一次改动的时间。全取消了也留着（空数组 + 时间），
/// 别的设备据此把这台主机的置顶清掉。
nonisolated struct AgentHistoryPinHostState: Equatable, Sendable {
    var entries: [AgentHistoryPinEntry]
    /// nil = 这个功能之前存下的、还没同步过的置顶（没有时间可比，合并时和别的设备的并在一起，不整份丢）。
    var modifiedAt: Date?
}

/// 置顶同步的纯函数：按主机合并、Mac 自己（`.local`）和它的设备 ID 互换、iCloud 那份的编解码。能单独测。
nonisolated enum AgentHistoryPinSyncing {
    /// 按主机挑新的那份。一边没有就用另一边的；本机这份没有时间（功能之前存下的）就并在一起：
    /// 先放别的设备的顺序，再接上本机多出来的，记成 `now` 改的（之后会推出去）。时间一样时用 iCloud 那份。
    static func merge(local: [String: AgentHistoryPinHostState], remote: [String: AgentHistoryPinHostState],
                      now: Date, limit: Int = AgentHistoryPinning.limit) -> [String: AgentHistoryPinHostState] {
        var result = local
        for (host, theirs) in remote {
            guard let ours = local[host] else {
                result[host] = theirs
                continue
            }
            guard let ourDate = ours.modifiedAt else {
                let known = Set(theirs.entries.map(\.key))
                let union = theirs.entries + ours.entries.filter { !known.contains($0.key) }
                result[host] = AgentHistoryPinHostState(entries: Array(union.prefix(max(limit, 1))), modifiedAt: now)
                continue
            }
            if (theirs.modifiedAt ?? .distantPast) >= ourDate { result[host] = theirs }
        }
        // 只在本机、还没时间的：记成现在改的，推出去。
        for (host, ours) in result where ours.modifiedAt == nil {
            result[host]?.modifiedAt = now
        }
        return result
    }

    /// 推出去之前：本机记成 `local` 的那台（这台 Mac 自己）换成 `mac:<设备 ID>`——手机、别的 Mac 看这台 Mac 时按设备 ID 记。
    static func outbound(_ local: [String: AgentHistoryPinHostState],
                         selfDevice: UUID) -> [String: AgentHistoryPinHostState] {
        swap(local, from: AgentHistoryPinHost.local.stored, to: AgentHistoryPinHost.pairedMac(selfDevice).stored)
    }

    /// 收进来之后：写给本机设备 ID 的（别的设备看这台 Mac 时置顶的）换回 `local`。
    static func inbound(_ remote: [String: AgentHistoryPinHostState],
                        selfDevice: UUID) -> [String: AgentHistoryPinHostState] {
        swap(remote, from: AgentHistoryPinHost.pairedMac(selfDevice).stored, to: AgentHistoryPinHost.local.stored)
    }

    /// 两个名字都有（不该有）时留改得晚的那份。
    private static func swap(_ states: [String: AgentHistoryPinHostState], from: String,
                             to: String) -> [String: AgentHistoryPinHostState] {
        guard let moved = states[from] else { return states }
        var result = states
        result[from] = nil
        if let existing = result[to], (existing.modifiedAt ?? .distantPast) > (moved.modifiedAt ?? .distantPast) {
            return result
        }
        result[to] = moved
        return result
    }

    // MARK: 本机存储

    static func readLocal(from defaults: UserDefaults) -> [String: AgentHistoryPinHostState] {
        let entries = AgentHistoryPins.decode(defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessions))
        let modified = AgentHistoryPins.decodeModified(defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessionsModified))
        var result: [String: AgentHistoryPinHostState] = [:]
        for host in Set(entries.keys).union(modified.keys) {
            result[host] = AgentHistoryPinHostState(entries: entries[host] ?? [], modifiedAt: modified[host])
        }
        return result
    }

    static func writeLocal(_ states: [String: AgentHistoryPinHostState], to defaults: UserDefaults) {
        let modified = states.compactMapValues(\.modifiedAt)
        if modified.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.agentHistoryPinnedSessionsModified)
        } else if let data = try? JSONEncoder().encode(modified) {
            defaults.set(data, forKey: DefaultsKey.agentHistoryPinnedSessionsModified)
        }
        let entries = states.compactMapValues { $0.entries.isEmpty ? nil : $0.entries }
        if entries.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.agentHistoryPinnedSessions)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: DefaultsKey.agentHistoryPinnedSessions)
        }
    }

    // MARK: iCloud 那份

    /// iCloud 里一个键放全部主机：`{"主机": {"entries": [...], "modifiedAt": 时间}}`。键排序，内容一样时字节也一样。
    static func encodeRemote(_ states: [String: AgentHistoryPinHostState]) -> Data? {
        let wire = states.mapValues { WireHost(entries: $0.entries, modifiedAt: $0.modifiedAt ?? .distantPast) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(wire)
    }

    /// 坏掉的整份按空的算；认不出的条目（以后删掉的工具）只跳过那一条。
    static func decodeRemote(_ data: Data?) -> [String: AgentHistoryPinHostState] {
        guard let data, let wire = try? JSONDecoder().decode([String: LossyWireHost].self, from: data) else { return [:] }
        return wire.mapValues { AgentHistoryPinHostState(entries: $0.entries, modifiedAt: $0.modifiedAt) }
    }

    private struct WireHost: Encodable {
        let entries: [AgentHistoryPinEntry]
        let modifiedAt: Date
    }

    private struct LossyWireHost: Decodable {
        let entries: [AgentHistoryPinEntry]
        let modifiedAt: Date

        private enum CodingKeys: String, CodingKey { case entries, modifiedAt }
        private struct LossyEntry: Decodable {
            let entry: AgentHistoryPinEntry?
            init(from decoder: any Decoder) throws { entry = try? AgentHistoryPinEntry(from: decoder) }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            entries = try container.decode([LossyEntry].self, forKey: .entries).compactMap(\.entry)
            modifiedAt = try container.decode(Date.self, forKey: .modifiedAt)
        }
    }
}

/// 历史会话（Code 视图）的置顶经 iCloud KVS 在同一 Apple ID 的设备间同步（两端都跑这一份）。
///
/// 不放进 `SharedPreferencesSync`：那边是整值 last-write-wins，这里一个键里装着全部主机，整份覆盖的话
/// Mac 置顶一台、手机同时置顶另一台，总有一边被冲掉。这里按主机挑改得晚的那份（`AgentHistoryPinSyncing.merge`），
/// 收到的比本机旧（或者两边各改了不同的主机）就把合并后的再推回去，几轮后两端一致。
/// 不走局域网快通道：那边是 Mac 权威整份覆盖，置顶两端都会改，不合适；iCloud 一般几秒到几十秒就到。
///
/// 本机这份仍由 `AgentHistoryPins` 读写；这里只在两边之间搬。开着的列表听 `UserDefaults` 的变化重读，收到的立刻显示。
@MainActor
final class AgentHistoryPinsSync {
    static let live = AgentHistoryPinsSync()

    private let defaults: UserDefaults
    private let store: NSUbiquitousKeyValueStore
    private let selfDevice: () -> UUID
    private let now: () -> Date
    private var observers: [any NSObjectProtocol] = []
    /// 上次看过的本机两个键（没变就不重新解码——`UserDefaults` 的变化通知是整个 App 的，很频繁）。
    private var lastLocal: (Data?, Data?) = (nil, nil)
    private var isSyncing = false
    /// 本机改一次置顶会连写两个键：攒到下一轮主线程再合并，推出去的是写完的那份。
    private var pendingLocalSync = false
    private(set) var isStarted = false

    init(defaults: UserDefaults = .standard, store: NSUbiquitousKeyValueStore = .default,
         selfDevice: @escaping () -> UUID = { RemoteLocalDevice.id() }, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.store = store
        self.selfDevice = selfDevice
        self.now = now
    }

    /// App 启动入口。测试宿主和正式版共用设置和 iCloud 命名空间，在里面启动会把测试的置顶推到用户的设备上。
    func startForAppLaunch() {
        guard !TestHostEnvironment.isActive else { return }
        start()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main
        ) { [weak self] note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            guard keys.contains(DefaultsKey.agentHistoryPinnedSessions) else { return }
            MainActor.assumeIsolated { self?.sync(force: true) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleLocalSync() }
        })
        store.synchronize()
        sync(force: true)
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func scheduleLocalSync() {
        guard !pendingLocalSync else { return }
        pendingLocalSync = true
        Task { @MainActor [weak self] in
            self?.pendingLocalSync = false
            self?.sync(force: false)
        }
    }

    /// 合并一次：本机与 iCloud 按主机挑新的，本机变了写本机，iCloud 那份和合并结果不一样就推上去。
    /// `force` = iCloud 那边变了（或刚启动）；否则本机两个键没变就什么都不做。
    func sync(force: Bool) {
        guard !isSyncing else { return }
        let localRaw = (defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessions),
                        defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessionsModified))
        guard force || localRaw.0 != lastLocal.0 || localRaw.1 != lastLocal.1 else { return }
        isSyncing = true
        defer {
            isSyncing = false
            lastLocal = (defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessions),
                         defaults.data(forKey: DefaultsKey.agentHistoryPinnedSessionsModified))
        }

        let device = selfDevice()
        let local = AgentHistoryPinSyncing.readLocal(from: defaults)
        let remoteData = store.object(forKey: DefaultsKey.agentHistoryPinnedSessions) as? Data
        let remote = AgentHistoryPinSyncing.inbound(AgentHistoryPinSyncing.decodeRemote(remoteData), selfDevice: device)
        let merged = AgentHistoryPinSyncing.merge(local: local, remote: remote, now: now())
        if merged != local { AgentHistoryPinSyncing.writeLocal(merged, to: defaults) }

        let outbound = AgentHistoryPinSyncing.outbound(merged, selfDevice: device)
        guard !outbound.isEmpty, let data = AgentHistoryPinSyncing.encodeRemote(outbound), data != remoteData else { return }
        store.set(data, forKey: DefaultsKey.agentHistoryPinnedSessions)
        store.synchronize()
    }
}
