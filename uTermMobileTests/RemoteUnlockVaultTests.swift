import XCTest
@testable import uTermMobile

/// 手机密码库的契约（界面解锁逻辑依赖这些行为）。真钥匙串 + Face ID 不在单测里跑，这里用内存实现核契约。
@MainActor
final class RemoteUnlockVaultTests: XCTestCase {
    func test_save_read_roundtrip_per_mac() async throws {
        let store = MemoryRemoteUnlockStore()
        let macA = UUID(), macB = UUID()
        XCTAssertFalse(store.hasPassword(forMac: macA))

        try store.save("pw-a", forMac: macA)
        try store.save("pw-b", forMac: macB)
        XCTAssertTrue(store.hasPassword(forMac: macA))

        let readA = try await store.password(forMac: macA, reason: "测试")
        let readB = try await store.password(forMac: macB, reason: "测试")
        XCTAssertEqual(readA, "pw-a")
        XCTAssertEqual(readB, "pw-b", "不同 Mac 的密码互不串台")
    }

    func test_remove_clears_password() async throws {
        let store = MemoryRemoteUnlockStore()
        let mac = UUID()
        try store.save("pw", forMac: mac)
        store.remove(forMac: mac)
        XCTAssertFalse(store.hasPassword(forMac: mac))
        let read = try await store.password(forMac: mac, reason: "测试")
        XCTAssertNil(read)
    }

    func test_read_missing_returns_nil() async throws {
        let store = MemoryRemoteUnlockStore()
        let read = try await store.password(forMac: UUID(), reason: "测试")
        XCTAssertNil(read)
    }

    /// 真钥匙串：存进去的绑 Face ID 的条目，`hasPassword` 必须查得到（且不弹验证）。曾因查询用了
    /// `kSecUseAuthenticationUISkip` 而把这类条目直接跳过，存了也显示「没存过」。
    func test_keychain_store_reports_saved_password() throws {
        let store = KeychainRemoteUnlockStore()
        let mac = UUID()
        defer { store.remove(forMac: mac) }
        do {
            try store.save("pw", forMac: mac)
        } catch {
            throw XCTSkip("这台设备 / 模拟器不能创建绑生物识别的钥匙串条目：\(RemoteUnlockVaultError.describe(error))")
        }
        XCTAssertTrue(store.hasPassword(forMac: mac))
        store.remove(forMac: mac)
        XCTAssertFalse(store.hasPassword(forMac: mac))
    }

    func test_read_surfaces_biometry_failure() async throws {
        let store = MemoryRemoteUnlockStore()
        let mac = UUID()
        try store.save("pw", forMac: mac)
        store.readError = RemoteUnlockVaultError.biometryUnavailable
        do {
            _ = try await store.password(forMac: mac, reason: "测试")
            XCTFail("生物识别失败时应抛错，而不是返回密码")
        } catch {
            // 预期
        }
    }
}

/// 内存实现：测试用，不碰钥匙串、不触发生物识别。
@MainActor
private final class MemoryRemoteUnlockStore: RemoteUnlockPasswordStore {
    private var passwords: [UUID: String] = [:]
    /// 模拟 Face ID 失败：置非 nil 时 `password(forMac:)` 抛这个错。
    var readError: Error?

    func password(forMac macID: UUID, reason: String) async throws -> String? {
        if let readError { throw readError }
        return passwords[macID]
    }

    func save(_ password: String, forMac macID: UUID) throws { passwords[macID] = password }
    func remove(forMac macID: UUID) { passwords[macID] = nil }
    func hasPassword(forMac macID: UUID) -> Bool { passwords[macID] != nil }
}
