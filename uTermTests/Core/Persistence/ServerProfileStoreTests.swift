import XCTest
import SwiftData
@testable import uTerm

@MainActor
final class ServerProfileStoreTests: XCTestCase {
    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: ServerProfile.self, configurations: config)
        return ModelContext(container)
    }

    private func profile(_ name: String, group: String?, sortOrder: Int) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = name
        profile.host = "host-\(name)"
        profile.username = "root"
        profile.group = group
        profile.sortOrder = sortOrder
        return profile
    }

    func testNextSortOrderAppendsAfterExistingMax() throws {
        let context = try makeContext()
        context.insert(profile("a", group: nil, sortOrder: 2))
        context.insert(profile("b", group: "prod", sortOrder: 7))

        XCTAssertEqual(ServerProfileStore(context: context).nextSortOrder(), 8)
    }

    func testReorderVisibleReplacesOnlyFilteredSlotsAndCompactsGlobalOrder() throws {
        let context = try makeContext()
        let a = profile("a", group: nil, sortOrder: 0)
        let b = profile("b", group: "prod", sortOrder: 1)
        let c = profile("c", group: nil, sortOrder: 2)
        let d = profile("d", group: "prod", sortOrder: 3)
        [a, b, c, d].forEach { context.insert($0) }

        ServerProfileStore(context: context).reorderVisible([c, a], within: [a, b, c, d])

        let descriptor = FetchDescriptor<ServerProfile>(sortBy: [SortDescriptor(\.sortOrder)])
        let reordered = try context.fetch(descriptor)
        XCTAssertEqual(reordered.map(\.name), ["c", "b", "a", "d"])
        XCTAssertEqual(c.sortOrder, 0)
        XCTAssertEqual(b.sortOrder, 1)
        XCTAssertEqual(a.sortOrder, 2)
        XCTAssertEqual(d.sortOrder, 3)
    }

    // MARK: - delete

    func testDeleteCleansSecretsRulesAndJumpHostReferences() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: ServerProfile.self, ForwardingRule.self, configurations: config)
        let context = ModelContext(container)
        let keychain = KeychainStore(service: "com.uozi.uTerm.tests.serverprofilestore")

        let bastion = profile("bastion", group: nil, sortOrder: 0)
        let behind = profile("behind", group: nil, sortOrder: 1)
        let other = profile("other", group: nil, sortOrder: 2)
        let upstream = profile("upstream", group: nil, sortOrder: 3)
        behind.jumpHost = bastion
        bastion.jumpHost = upstream
        [bastion, behind, other, upstream].forEach { context.insert($0) }
        let ruleOfBastion = ForwardingRule()
        ruleOfBastion.serverID = bastion.id
        let ruleOfOther = ForwardingRule()
        ruleOfOther.serverID = other.id
        context.insert(ruleOfBastion)
        context.insert(ruleOfOther)
        try context.save()

        let bastionID = bastion.id
        let upstreamID = upstream.id
        defer {
            for id in [bastionID, upstreamID] {
                for kind in [SecretKind.password, .passphrase, .privateKey, .sudoPassword] {
                    try? keychain.delete(profileID: id, kind: kind)
                }
            }
        }
        for kind in [SecretKind.password, .passphrase, .privateKey, .sudoPassword] {
            try keychain.save("secret-\(kind.rawValue)", profileID: bastionID, kind: kind)
        }
        try keychain.save("upstream-pw", profileID: upstreamID, kind: .password)

        ServerProfileStore(context: context).delete(bastion, keychain: keychain)

        for kind in [SecretKind.password, .passphrase, .privateKey, .sudoPassword] {
            XCTAssertNil(try keychain.load(profileID: bastionID, kind: kind), "\(kind) 应被删")
        }
        // 被删主机自己的跳板机是一台正常服务器：它与它的密码都要保留。
        XCTAssertEqual(try keychain.load(profileID: upstreamID, kind: .password), "upstream-pw")
        XCTAssertNil(behind.jumpHost, "指向被删主机的跳板引用应置空")
        let names = try context.fetch(FetchDescriptor<ServerProfile>()).map(\.name).sorted()
        XCTAssertEqual(names, ["behind", "other", "upstream"])
        let rules = try context.fetch(FetchDescriptor<ForwardingRule>())
        XCTAssertEqual(rules.map(\.serverID), [other.id])
        XCTAssertFalse(context.hasChanges)
    }

    // MARK: - 同一个 id 的重复主机

    /// 实测（2026-12-02）：CloudKit 导入写进了两条 id 相同的「10.31.0.102」，欢迎窗口列表空出一行。
    /// 合并后每个 id 只剩一条，内容不丢，指向重复条目的跳板机引用改指新的那条。
    func testMergeDuplicateIDsLeavesOneProfilePerIDAndRepointsJumpHosts() throws {
        let context = try makeContext()
        let first = profile("10.31.0.102", group: nil, sortOrder: 19)
        first.port = 2222
        first.keyID = UUID()
        first.isPinned = true
        first.sftpOnly = true
        first.gatewayID = UUID()
        let clone = profile("10.31.0.102", group: nil, sortOrder: 19)
        clone.id = first.id
        clone.createdAt = first.createdAt
        clone.port = first.port
        clone.keyID = first.keyID
        clone.isPinned = true
        clone.sftpOnly = true
        clone.gatewayID = first.gatewayID
        let behind = profile("behind", group: "prod", sortOrder: 20)
        behind.jumpHost = clone
        [first, clone, behind].forEach { context.insert($0) }
        try context.save()
        let id = first.id
        let expectedKeyID = first.keyID
        let expectedGateway = first.gatewayID

        let merged = ServerProfileStore(context: context).mergeDuplicateIDs()

        XCTAssertEqual(merged, 1)
        let all = try context.fetch(FetchDescriptor<ServerProfile>())
        XCTAssertEqual(all.count, 2)
        let survivors = all.filter { $0.id == id }
        XCTAssertEqual(survivors.count, 1)
        let survivor = try XCTUnwrap(survivors.first)
        XCTAssertEqual(survivor.name, "10.31.0.102")
        XCTAssertEqual(survivor.port, 2222)
        XCTAssertEqual(survivor.keyID, expectedKeyID)
        XCTAssertEqual(survivor.gatewayID, expectedGateway)
        XCTAssertTrue(survivor.isPinned)
        XCTAssertTrue(survivor.sftpOnly)
        XCTAssertEqual(survivor.sortOrder, 19)
        XCTAssertEqual(behind.jumpHost?.id, id)
        XCTAssertTrue(behind.jumpHost === survivor, "跳板机引用应指向留下的那条")
        XCTAssertFalse(context.hasChanges)
    }

    /// 几条内容不同时取最近连接过的那条的内容（别的设备上刚改过、连过的是它）。
    func testMergeDuplicateIDsKeepsContentOfMostRecentlyConnected() throws {
        let context = try makeContext()
        let stale = profile("old-name", group: nil, sortOrder: 3)
        stale.lastConnectedAt = Date(timeIntervalSince1970: 1_000)
        let fresh = profile("new-name", group: "prod", sortOrder: 4)
        fresh.id = stale.id
        fresh.lastConnectedAt = Date(timeIntervalSince1970: 2_000)
        let never = profile("never", group: nil, sortOrder: 5)
        never.id = stale.id
        [stale, fresh, never].forEach { context.insert($0) }
        try context.save()

        ServerProfileStore(context: context).mergeDuplicateIDs()

        let all = try context.fetch(FetchDescriptor<ServerProfile>())
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.name, "new-name")
        XCTAssertEqual(all.first?.group, "prod")
        XCTAssertEqual(all.first?.sortOrder, 4)
        XCTAssertEqual(all.first?.lastConnectedAt, Date(timeIntervalSince1970: 2_000))
    }

    func testMergeDuplicateIDsWithoutDuplicatesTouchesNothing() throws {
        let context = try makeContext()
        let a = profile("a", group: nil, sortOrder: 0)
        let b = profile("b", group: nil, sortOrder: 1)
        [a, b].forEach { context.insert($0) }
        try context.save()
        let before = Set(try context.fetch(FetchDescriptor<ServerProfile>()).map(\.persistentModelID))

        XCTAssertEqual(ServerProfileStore(context: context).mergeDuplicateIDs(), 0)

        let after = Set(try context.fetch(FetchDescriptor<ServerProfile>()).map(\.persistentModelID))
        XCTAssertEqual(before, after)
        XCTAssertFalse(context.hasChanges)
    }

    /// 合并靠 `ServerProfile.copyContent(from:)` 逐个字段抄。给主机加了存储属性就要在那里一起抄，
    /// 否则合并会把新字段丢成默认值——这条把字段表钉死，加字段时它会红。
    func testCopyContentCoversEveryStoredProperty() {
        let entity = Schema([ServerProfile.self]).entities.first { $0.name == "ServerProfile" }
        let names = Set((entity?.attributes.map(\.name) ?? []) + (entity?.relationships.map(\.name) ?? []))
        XCTAssertEqual(names, [
            "id", "name", "host", "port", "username", "authMethodRaw", "keyID", "createdAt",
            "sortOrder", "group", "isPinned", "lastConnectedAt", "sftpOnly", "jumpHost", "gatewayID",
        ])
    }

    /// 列表兜底：同一个 id 只显示第一条（SwiftUI 按 id 认行，重复的那格会空着）。
    func testUniquedByIDKeepsFirstOccurrence() {
        let a = profile("a", group: nil, sortOrder: 0)
        let dup = profile("a-dup", group: nil, sortOrder: 1)
        dup.id = a.id
        let b = profile("b", group: nil, sortOrder: 2)

        XCTAssertEqual([a, dup, b].uniquedByID().map(\.name), ["a", "b"])
    }
}
