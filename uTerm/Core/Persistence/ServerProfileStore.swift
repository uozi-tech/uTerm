import Foundation
import SwiftData

/// ServerProfile ordering helpers. `sortOrder` is global, while grouped views
/// display a filtered slice of that global order.
@MainActor
struct ServerProfileStore {
    let context: ModelContext

    func nextSortOrder() -> Int {
        let profiles = (try? context.fetch(FetchDescriptor<ServerProfile>())) ?? []
        return (profiles.map(\.sortOrder).max() ?? -1) + 1
    }

    /// Reorders a visible filtered slice by replacing its original slots in
    /// the complete visible order, then compacts all profiles to 0...n.
    func reorderVisible(_ orderedVisible: [ServerProfile], within allProfiles: [ServerProfile]) {
        guard !orderedVisible.isEmpty else { return }
        let visibleIDs = Set(orderedVisible.map(\.id))
        var replacement = orderedVisible.makeIterator()
        var merged: [ServerProfile] = []

        for profile in allProfiles {
            if visibleIDs.contains(profile.id) {
                guard let next = replacement.next() else { return }
                merged.append(next)
            } else {
                merged.append(profile)
            }
        }

        guard replacement.next() == nil else { return }
        reorderAll(merged)
    }

    func reorderAll(_ ordered: [ServerProfile]) {
        var changed = false
        for (index, profile) in ordered.enumerated() where profile.sortOrder != index {
            profile.sortOrder = index
            changed = true
        }
        if changed { context.saveOrLog("调整主机顺序") }
    }

    /// 同一个 `id` 有几条主机时合成一条；返回合并了几个 `id`。启动时由 `StartupMaintenance` 跑。
    ///
    /// 来历（2026-12-02）：CloudKit 导入把同一台主机的两条记录（`id` 相同、CloudKit 记录不同）都写了进来，
    /// 前后差 10 ms。界面按 `id` 认行，欢迎窗口的列表因此空出一格。
    ///
    /// 不是「挑一条留下、删掉其余」：几台设备启动时各自合并，字段一模一样时各台没有一致的依据挑同一条，
    /// 各删各的就两条都没了。所以重复的**全部删掉、照内容新建一条**：两台同时合并最坏是又多出一条重复，
    /// 下次启动再合，不丢主机。内容取最近连接过的那条（都没连过取第一条）。钥匙串、转发规则按 `id` 关联，
    /// 不受影响；别的主机指向任一重复条目的 `jumpHost` 改指新建的那条。别走 `delete(_:)`：它会删掉按
    /// `id` 存的密码。
    @discardableResult
    func mergeDuplicateIDs() -> Int {
        let profiles = (try? context.fetch(FetchDescriptor<ServerProfile>())) ?? []
        let byID = Dictionary(grouping: profiles, by: \.id).filter { $0.value.count > 1 }
        guard !byID.isEmpty else { return 0 }

        for (id, copies) in byID {
            let source = copies.enumerated().max { a, b in
                let ta = a.element.lastConnectedAt ?? .distantPast
                let tb = b.element.lastConnectedAt ?? .distantPast
                return ta != tb ? ta < tb : a.offset > b.offset
            }!.element
            let merged = ServerProfile()
            merged.copyContent(from: source)
            if let jump = merged.jumpHost, copies.contains(where: { $0 === jump }) { merged.jumpHost = nil }
            context.insert(merged)
            for other in profiles where !copies.contains(where: { $0 === other }) {
                if let jump = other.jumpHost, copies.contains(where: { $0 === jump }) { other.jumpHost = merged }
            }
            for copy in copies { context.delete(copy) }
            AppLogger.info("合并重复主机 \(id.uuidString)：\(copies.count) 条 → 1 条", category: "sync")
        }
        context.saveOrLog("合并重复主机")
        return byID.count
    }

    /// 删除一台主机及其附属数据，两端共用：
    /// - 钥匙串里**本主机自己**的 password / passphrase / sudo 密码 / 旧版按 `profile.id` 存的 privateKey；
    /// - 按 serverID 关联的端口转发规则（不删会成无主孤儿）；
    /// - 其它主机里把它当跳板机的 `jumpHost` 引用显式置空（否则留下指向已删服务器的悬空引用）。
    ///
    /// `jumpHost` 是「引用一台已有服务器」，被引用者本身仍是正常服务器——故绝不删
    /// `profile.jumpHost` 或它的 secrets / 规则。关会话等界面收尾由调用方在调用前做。
    func delete(_ profile: ServerProfile, keychain: KeychainStore = KeychainStore(),
                consentStore: RemoteInstallConsentStore = RemoteInstallConsentStore()) {
        let id = profile.id
        for kind in [SecretKind.password, .passphrase, .privateKey, .sudoPassword] {
            try? keychain.delete(profileID: id, kind: kind)
        }
        ForwardingRuleStore(context: context).deleteAll(forServer: id)
        // 这台主机的「主机组件」选择（只存本机）一起忘掉。
        consentStore.forget(.server(id, name: profile.name))
        let profiles = (try? context.fetch(FetchDescriptor<ServerProfile>())) ?? []
        for other in profiles where other.id != id && other.jumpHost?.id == id {
            other.jumpHost = nil
        }
        context.delete(profile)
        context.saveOrLog("删除主机")
    }
}
