import Foundation
import Observation

/// 欢迎页筛选、计数要读的主机字段，抄成值存着，主机没变就不再读 SwiftData。
///
/// 搜索框每按一键，侧栏计数和主机列表各要把全部主机过一遍；SwiftData 的属性读一次约 0.4 µs，再加
/// `localizedCaseInsensitiveContains`，2000 台时一键就是几十毫秒。抄成折叠过大小写的字符串后只剩字符串查找。
///
/// 什么时候重抄：主机增减、换序，或者读过的字段变了（`withObservationTracking`）。`version` 是给视图订阅的：
/// 用存着的值算的 body 没有读过主机的字段，靠它在字段变了之后重算。
@MainActor
@Observable
final class HostSearchIndex {
    struct Entry {
        let profile: ServerProfile
        let group: String
        let isPinned: Bool
        let lastConnectedAt: Date?
        /// 名称、端点、分组各自折叠过大小写，与 `folded(_:)` 过的搜索词比。
        fileprivate let haystacks: (name: String, endpoint: String, group: String)

        init(_ profile: ServerProfile) {
            self.profile = profile
            group = profile.group ?? ""
            isPinned = profile.isPinned
            lastConnectedAt = profile.lastConnectedAt
            haystacks = (HostSearchIndex.folded(profile.name), HostSearchIndex.folded(profile.displayEndpoint),
                         HostSearchIndex.folded(group))
        }

        /// `needle` 要先过 `HostSearchIndex.folded(_:)`。空串算命中。
        func contains(_ needle: String) -> Bool {
            needle.isEmpty || haystacks.name.contains(needle) || haystacks.endpoint.contains(needle)
                || haystacks.group.contains(needle)
        }
    }

    /// 与 `localizedCaseInsensitiveContains` 同一套规则：忽略大小写、按当前语言。
    nonisolated static func folded(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: .current)
    }

    private var version = 0
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var stale = StaleFlag()

    @ObservationIgnored private var copiedRevision = 0

    /// `profiles` 逐台对应的条目，同序。`revision` 变了就重抄（`ModelQuery.importRevision`：iCloud 导入的属性变化不走观察）。
    func entries(for profiles: [ServerProfile], revision: Int = 0) -> [Entry] {
        _ = version
        if !stale.isSet, copiedRevision == revision, entries.count == profiles.count,
           zip(entries, profiles).allSatisfy({ $0.profile === $1 }) { return entries }
        // 每次重抄换一面新的旗：上一轮登记的监听还在，它们再响也只立旧旗。
        let flag = StaleFlag()
        stale = flag
        copiedRevision = revision
        entries = withObservationTracking {
            profiles.map(Entry.init)
        } onChange: { [weak self] in
            // 字段即将变（还没变）：先立旗，下一次来取就重抄；再叫醒订阅的视图。
            flag.set()
            Task { @MainActor in self?.version &+= 1 }
        }
        return entries
    }

    /// `onChange` 不在主 actor 上，SwiftData 合并数据时也可能不在主线程。
    private nonisolated final class StaleFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}
