import Foundation

/// 免费体验期：首次启动起 `lengthDays` 天全部功能可用，不用订阅；结束后回到订阅门禁（`SubscriptionStore`）。
/// 商店里的两档订阅都不带推介优惠，免费体验只有这一段：由 App 自己计时，不经 App Store、到期不扣费。
///
/// 开始时间重装不重置：记在 iCloud 钥匙串里（`keychainService`），每台设备一条，判定取所有条目里最早的，
/// 同一 Apple ID 的几台设备算同一段。本机另记一份（偏好），钥匙串读不出来时用它。
nonisolated enum FreeTrial {
    static let lengthDays = 14
    /// 最后这几天在主机页提示一次。
    static let reminderDays = 3
    /// 钥匙串服务名不跟 bundle id 走（改了等于给所有人重发一段）。
    static let keychainService = "com.uozi.uTerm.subscription.trial"
    /// 钥匙串里那一条的「见过的最晚时间」隔这么久才跟一次，免得每次回前台都改写同步条目。
    static let syncedSeenInterval: TimeInterval = day

    private static let day: TimeInterval = 86_400

    enum State: Equatable, Sendable {
        case active(daysLeft: Int)
        case ended
        /// 开始时间这次读不出来（钥匙串读失败，本机也没有记录）：不拦，也不新发一段，下次再判。
        case undetermined

        var allowsUse: Bool { self != .ended }
    }

    /// 一台设备的记录。`device` 是这次安装随机取的编号，重装会换；旧的那条留着，开始时间靠它延续。
    struct Record: Codable, Equatable, Sendable {
        var device: String
        var startedAt: Date
        /// 见过的最晚时间：判定时用它和当前时间里较大的，把时钟拨回去不会多出几天。
        var lastSeen: Date
    }

    /// 剩余天数向上取整：还剩不到一天也算 1 天。
    static func state(startedAt: Date, now: Date) -> State {
        let remaining = startedAt.addingTimeInterval(Double(lengthDays) * day).timeIntervalSince(now)
        guard remaining > 0 else { return .ended }
        return .active(daysLeft: min(lengthDays, Int((remaining / day).rounded(.up))))
    }

    /// 主机页的提示：只在最后几天出现，关掉后当天不再出现。
    static func showsReminder(state: State?, dismissedAt: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        guard case .active(let daysLeft) = state, daysLeft <= reminderDays else { return false }
        guard let dismissedAt else { return true }
        return !calendar.isDate(dismissedAt, inSameDayAs: now)
    }
}

extension FreeTrial.State {
    /// 调试开关 `-UTermTrialOverride active|ended|<剩余天数>`。
    nonisolated init?(override value: String?) {
        guard let value = value?.lowercased() else { return nil }
        switch value {
        case "active": self = .active(daysLeft: FreeTrial.lengthDays)
        case "ended": self = .ended
        default:
            guard let days = Int(value) else { return nil }
            self = days > 0 ? .active(daysLeft: min(days, FreeTrial.lengthDays)) : .ended
        }
    }
}

/// 读写记录并判定。时钟和两处存储都是注入的，逻辑本身不碰钥匙串。
nonisolated struct FreeTrialTracker: Sendable {
    var now: @Sendable () -> Date
    /// iCloud 钥匙串里的全部条目。读失败要抛出来，不能当成「一条都没有」。
    var readSynced: @Sendable () throws -> [Data]
    var writeSynced: @Sendable (_ data: Data, _ account: String) throws -> Void
    var readLocal: @Sendable () -> Data?
    var writeLocal: @Sendable (Data) -> Void

    /// App 用的那一份：iCloud 钥匙串 + 本机偏好。
    static func live() -> FreeTrialTracker {
        // 经 `RemoteLocalState` 取：测试宿主里是内存存储，不碰正式版的钥匙串（`RemoteLocalStateLintTests` 拦直接用钥匙串的写法）。
        let keychain = RemoteLocalState.syncedStorage(service: FreeTrial.keychainService)
        return FreeTrialTracker(
            now: { Date() },
            readSynced: { try keychain.loadAllOrThrow() },
            writeSynced: { try keychain.save($0, account: $1) },
            readLocal: { UserDefaults.standard.data(forKey: DefaultsKey.freeTrialLocalRecord) },
            writeLocal: { UserDefaults.standard.set($0, forKey: DefaultsKey.freeTrialLocalRecord) })
    }

    func evaluate() -> FreeTrial.State {
        let now = now()
        let local = readLocal().flatMap(Self.decode)
        let synced = try? readSynced().compactMap(Self.decode)
        // 两处都没读到东西、而且钥匙串是读失败：可能是用过的人重装后钥匙串暂时不可读，不能当成第一次。
        if synced == nil, local == nil { return .undetermined }

        let known = (synced ?? []) + (local.map { [$0] } ?? [])
        let record = FreeTrial.Record(device: local?.device ?? UUID().uuidString,
                                      startedAt: known.map(\.startedAt).min() ?? now,
                                      lastSeen: max(now, known.map(\.lastSeen).max() ?? now))
        if record != local, let data = try? JSONEncoder().encode(record) { writeLocal(data) }
        if let synced, Self.needsSyncedWrite(record, existing: synced.first { $0.device == record.device }),
           let data = try? JSONEncoder().encode(record) {
            try? writeSynced(data, record.device)
        }
        return FreeTrial.state(startedAt: record.startedAt, now: record.lastSeen)
    }

    private static func decode(_ data: Data) -> FreeTrial.Record? {
        try? JSONDecoder().decode(FreeTrial.Record.self, from: data)
    }

    private static func needsSyncedWrite(_ record: FreeTrial.Record, existing: FreeTrial.Record?) -> Bool {
        guard let existing else { return true }
        return existing.startedAt != record.startedAt
            || record.lastSeen.timeIntervalSince(existing.lastSeen) >= FreeTrial.syncedSeenInterval
    }
}
