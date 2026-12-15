import Foundation
import Security

/// 一组经 iCloud 钥匙串同步的条目（同一 Apple ID 的设备都看得到）。只放能给自己其他设备的东西，私钥不放这里。
nonisolated protocol RemoteSyncedStorage: Sendable {
    func loadAll() -> [Data]
    /// 同 `loadAll`，但分得清「一条都没有」（空数组）和「读失败」（抛出）。写在协议里：经 `any RemoteSyncedStorage`
    /// 调用时要走到钥匙串那份实现，只放在扩展里会被静态派发到默认实现、把读失败吞成空数组。
    func loadAllOrThrow() throws -> [Data]
    func save(_ data: Data, account: String) throws
    func delete(account: String) throws
    /// 删掉这个 service 下的每一条（退役的名册用）。一条都没有不算错。
    func deleteAll() throws
}

nonisolated extension RemoteSyncedStorage {
    /// 默认实现：读不会失败的存储（内存、叠加层）直接用 `loadAll`。
    func loadAllOrThrow() throws -> [Data] { loadAll() }
}

/// 经 iCloud 钥匙串同步的存储（中继配置用）：设备首次解锁后可读，Mac 锁屏时远控服务仍要读得到。
///
/// 读、删一律用 `kSecAttrSynchronizableAny`（见 `KeychainStore.baseQuery` 的说明）。
nonisolated struct RemoteKeychainSyncedStorage: RemoteSyncedStorage {
    private let service: String

    init(service: String) {
        self.service = service
    }

    private var base: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
    }

    func loadAll() -> [Data] {
        (try? loadAllOrThrow()) ?? []
    }

    /// 同 `loadAll`，但分得清「一条都没有」（空数组）和「读失败」（抛出）。
    func loadAllOrThrow() throws -> [Data] {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        return result as? [Data] ?? []
    }

    func save(_ data: Data, account: String) throws {
        try delete(account: account)
        var add = base
        add[kSecAttrAccount as String] = account
        add[kSecAttrSynchronizable as String] = kCFBooleanTrue
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecValueData as String] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    func delete(account: String) throws {
        var query = base
        query[kSecAttrAccount as String] = account
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }

    func deleteAll() throws {
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }
}

/// 测试用的内存实现。
nonisolated final class RemoteMemorySyncedStorage: RemoteSyncedStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    init() {}

    func loadAll() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return items.keys.sorted().compactMap { items[$0] }
    }

    func save(_ data: Data, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        items[account] = data
    }

    func delete(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        items[account] = nil
    }

    func deleteAll() throws {
        lock.lock()
        defer { lock.unlock() }
        items.removeAll()
    }
}
