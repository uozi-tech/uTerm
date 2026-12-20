import Foundation

/// 用户添加的一个 Provider，以及这台设备在它那里的授权状态。
///
/// 只存在本机：不进 SwiftData（免得为它动 CloudKit schema），不随 iCloud 同步——每台设备各自授权，
/// Provider 那边一台一台地撤销。
nonisolated struct ProviderAccount: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    /// `ProviderEndpoint.text`。
    var baseURL: String
    /// Provider 在 `meta` 里报的名字。
    var name: String
    /// 这台设备在这个 Provider 那里的编号，添加时随机生成。
    var deviceID: String
    /// 批准这台设备的那个账户的显示名。
    var accountName: String?
    var tokenID: String?
    var accessTokenExpiresAt: Date?
    var refreshTokenExpiresAt: Date?
    /// 正在进行的那次刷新的 `Idempotency-Key`。新令牌存好之后才清掉：应答丢了、或存之前进程没了，
    /// 下次拿同一个刷新令牌、同一个键重发，Provider 仍会给一对可用的令牌，不会把这台设备锁在外面。
    var pendingRefreshKey: String?
    var addedAt: Date

    var endpoint: ProviderEndpoint? { ProviderEndpoint(baseURL, allowsLoopbackHTTP: ProviderLocalState.isIsolated) }
    var host: String { endpoint?.host ?? baseURL }
    var isAuthorized: Bool { tokenID != nil }
}

nonisolated struct ProviderTokenSecrets: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
}

/// Provider 落在本机的状态从哪儿读写。测试宿主与正式版同一个钥匙串访问组、同一个容器，所以测试里一律换成
/// 内存里的存储和临时目录，和 `RemoteLocalState` 一个道理。
nonisolated enum ProviderLocalState {
    static let isIsolated = TestHostEnvironment.isActive

    /// 账户名单、每个账户的密钥与令牌。只限本机、不同步。
    static let secrets: any RemoteSecretStorage = isIsolated
        ? RemoteMemoryStorage()
        : RemoteKeychainStorage(service: "com.uozi.uTerm.provider")

    /// 目录快照放哪儿。
    static let cacheDirectory: URL = {
        let root = isIsolated
            ? FileManager.default.temporaryDirectory.appendingPathComponent("uTerm.tests.provider-\(UUID().uuidString)")
            : (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
        return root.appendingPathComponent("Provider", isDirectory: true)
    }()
}

/// 账户名单与每个账户的秘密。线程安全；同一个进程里只该有一份（`ProviderAccountStore.shared`），
/// 两份各自读改写名单会互相覆盖。
nonisolated final class ProviderAccountStore: @unchecked Sendable {
    static let shared = ProviderAccountStore(storage: ProviderLocalState.secrets)

    private let storage: any RemoteSecretStorage
    private let lock = NSLock()

    private static let listAccount = "accounts"
    private static func keyAccount(_ id: UUID) -> String { "key." + id.uuidString }
    private static func tokenAccount(_ id: UUID) -> String { "tokens." + id.uuidString }

    init(storage: any RemoteSecretStorage) {
        self.storage = storage
    }

    func accounts() -> [ProviderAccount] {
        (try? lock.withLock { try loadList() }) ?? []
    }

    func account(_ id: UUID) -> ProviderAccount? {
        accounts().first { $0.id == id }
    }

    /// 同 `account(_:)`，但钥匙串读不出来时抛它的错误，不当成没有这个账户。
    func storedAccount(_ id: UUID) throws -> ProviderAccount? {
        try lock.withLock { try loadList() }.first { $0.id == id }
    }

    /// 新增或整条替换。
    func save(_ account: ProviderAccount) throws {
        try lock.withLock {
            var list = try loadList()
            if let index = list.firstIndex(where: { $0.id == account.id }) {
                list[index] = account
            } else {
                list.append(account)
            }
            try storeList(list)
        }
    }

    /// 读出最新的一条再改，避免拿着旧副本把别处刚写的字段盖掉。账户已被移除时什么都不做。
    @discardableResult
    func update(_ id: UUID, _ change: (inout ProviderAccount) -> Void) throws -> ProviderAccount? {
        try lock.withLock {
            var list = try loadList()
            guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
            change(&list[index])
            try storeList(list)
            return list[index]
        }
    }

    /// 连同它的密钥与令牌一起删。
    func remove(_ id: UUID) throws {
        try lock.withLock {
            try storeList(try loadList().filter { $0.id != id })
            try storage.delete(Self.keyAccount(id))
            try storage.delete(Self.tokenAccount(id))
        }
    }

    /// 没有返回 nil；有、但此刻读不出来（设备锁着、存的东西坏了）时抛错。
    func key(for id: UUID) throws -> (any ProviderDeviceKey)? {
        guard let stored = try lock.withLock({ try storage.load(Self.keyAccount(id)) }) else { return nil }
        return try ProviderDeviceKeys.restore(stored)
    }

    func saveKey(_ key: any ProviderDeviceKey, for id: UUID) throws {
        try lock.withLock { try storage.save(key.stored, account: Self.keyAccount(id)) }
    }

    /// 同 `key(for:)`。
    func tokens(for id: UUID) throws -> ProviderTokenSecrets? {
        guard let data = try lock.withLock({ try storage.load(Self.tokenAccount(id)) }) else { return nil }
        return try JSONDecoder().decode(ProviderTokenSecrets.self, from: data)
    }

    /// 先存令牌、再改名单里的到期时刻与 `tokenID`，并在同一步里清掉 `pendingRefreshKey`：
    /// 顺序反过来的话，中途被打断会留下「名单说有新令牌、钥匙串里还是旧的」。
    func saveTokens(_ pair: ProviderTokenPair, for id: UUID) throws {
        try lock.withLock {
            var list = try loadList()
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            let secrets = ProviderTokenSecrets(accessToken: pair.accessToken, refreshToken: pair.refreshToken)
            try storage.save(try JSONEncoder().encode(secrets), account: Self.tokenAccount(id))
            list[index].tokenID = pair.tokenId
            list[index].accessTokenExpiresAt = pair.accessTokenExpiresAt
            list[index].refreshTokenExpiresAt = pair.refreshTokenExpiresAt
            if let name = pair.accountName, !name.isEmpty { list[index].accountName = name }
            list[index].pendingRefreshKey = nil
            try storeList(list)
        }
    }

    /// 授权没了：令牌删掉，账户与密钥留着，重新授权时沿用同一个 `deviceID` 的话 Provider 认得出是同一台。
    func clearTokens(for id: UUID) throws {
        try lock.withLock {
            var list = try loadList()
            try storage.delete(Self.tokenAccount(id))
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            list[index].tokenID = nil
            list[index].accessTokenExpiresAt = nil
            list[index].refreshTokenExpiresAt = nil
            list[index].pendingRefreshKey = nil
            try storeList(list)
        }
    }

    /// 读不出来时抛错，不当成空的：改名单的几处拿空名单写回去会把账户全抹掉。
    private func loadList() throws -> [ProviderAccount] {
        guard let data = try storage.load(Self.listAccount) else { return [] }
        return (try? ProviderJSON.decoder().decode([ProviderAccount].self, from: data)) ?? []
    }

    private func storeList(_ list: [ProviderAccount]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try storage.save(try encoder.encode(list), account: Self.listAccount)
    }
}
