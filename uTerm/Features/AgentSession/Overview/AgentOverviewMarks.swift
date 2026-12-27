import Foundation
import Observation

/// 一台主机上看过哪些结果、标了哪些已解决。只存这台设备（`DefaultsKey.agentOverviewMarks`），不同步，也不碰会话本身。
/// 键是「工具:会话 ID」，不存标题和内容。几个窗口用同一份（`shared`）。
@MainActor
@Observable
final class AgentOverviewMarks {
    nonisolated struct Mark: Codable, Equatable, Sendable {
        /// 看到哪一次的结果。
        var seen: Date?
        /// 什么时候标的已解决；之后又有动静就不算了。
        var resolved: Date?

        var latest: Date { max(seen ?? .distantPast, resolved ?? .distantPast) }
    }

    /// 每台主机至多记这么多，超了丢最久没动过的。
    nonisolated static let limit = 500

    private(set) var marks: [String: Mark] = [:]
    /// 从什么时候开始记：在这之前就有的结果都算看过，升级上来不会全变成未读。
    let since: Date
    @ObservationIgnored private let host: String
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    /// 测试宿主和正式版共用一份偏好，不往里写。
    @ObservationIgnored private let persists: Bool

    init(host: AgentHistoryPinHost, defaults: UserDefaults, now: @escaping () -> Date = Date.init) {
        self.host = host.stored
        self.defaults = defaults
        self.now = now
        persists = defaults !== UserDefaults.standard || !TestHostEnvironment.isActive
        if let stored = defaults.object(forKey: DefaultsKey.agentOverviewSince) as? Date { since = stored } else {
            since = now()
            if persists { defaults.set(since, forKey: DefaultsKey.agentOverviewSince) }
        }
        marks = Self.load(from: defaults)[self.host] ?? [:]
    }

    private static var instances: [String: AgentOverviewMarks] = [:]

    static func shared(_ host: AgentHistoryPinHost, defaults: UserDefaults) -> AgentOverviewMarks {
        let key = "\(ObjectIdentifier(defaults)) \(host.stored)"
        if let known = instances[key], known.defaults === defaults { return known }
        let made = AgentOverviewMarks(host: host, defaults: defaults)
        instances[key] = made
        return made
    }

    func isUnread(_ key: String, resultAt: Date?) -> Bool {
        guard let resultAt else { return false }
        return Self.isAfter(resultAt, marks[key]?.seen ?? since)
    }

    func isResolved(_ key: String, activity: Date?) -> Bool {
        guard let resolved = marks[key]?.resolved else { return false }
        return activity.map { !Self.isAfter($0, resolved) } ?? true
    }

    func markSeen(_ key: String, resultAt: Date?) {
        guard let resultAt, isUnread(key, resultAt: resultAt) else { return }
        change(key) { $0.seen = resultAt }
    }

    /// `activity`：它最后一次有动静的时间，主机的钟可能比这台设备快。
    func setResolved(_ key: String, _ isResolved: Bool, activity: Date?) {
        change(key) { $0.resolved = isResolved ? max(now(), activity ?? .distantPast) : nil }
    }

    /// 同一个时刻从 `agentd` 和从记录里读到的精度不一样，差不到一秒的算同一次。
    private nonisolated static func isAfter(_ date: Date, _ mark: Date) -> Bool { date.timeIntervalSince(mark) > 1 }

    private func change(_ key: String, _ edit: (inout Mark) -> Void) {
        var mark = marks[key] ?? Mark()
        edit(&mark)
        guard mark != marks[key] ?? Mark() else { return }
        marks[key] = mark == Mark() ? nil : mark
        if marks.count > Self.limit, let oldest = marks.min(by: { $0.value.latest < $1.value.latest })?.key { marks[oldest] = nil }
        guard persists else { return }
        // 别的主机的照原样写回去。
        var all = Self.load(from: defaults)
        all[host] = marks.isEmpty ? nil : marks
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: DefaultsKey.agentOverviewMarks) }
    }

    private static func load(from defaults: UserDefaults) -> [String: [String: Mark]] {
        defaults.data(forKey: DefaultsKey.agentOverviewMarks).flatMap { try? JSONDecoder().decode([String: [String: Mark]].self, from: $0) } ?? [:]
    }
}
