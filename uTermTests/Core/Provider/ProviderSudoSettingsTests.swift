import XCTest
@testable import uTerm

/// Provider 账户的「命令行自动 sudo」：用哪个密码、跟着账户存与删、读不出来时不当成没有。存储是内存里的，不碰真实钥匙串。
final class ProviderSudoSettingsTests: XCTestCase {

    private let shell = UUID()
    private let build = UUID()

    func testTargetPasswordWinsOverTheAccountDefault() {
        var settings = ProviderSudoSettings()
        XCTAssertNil(settings.password(for: shell), "什么都没填：只试免密 sudo")

        settings.sharedPassword = "shared"
        settings.setOwnPassword("own", for: build)
        XCTAssertEqual(settings.password(for: shell), "shared")
        XCTAssertEqual(settings.password(for: build), "own")

        settings.setOwnPassword("", for: build)
        XCTAssertNil(settings.ownPassword(for: build), "清空等于没填")
        XCTAssertEqual(settings.password(for: build), "shared")

        settings.sharedPassword = ""
        XCTAssertNil(settings.password(for: shell), "空的默认密码不算")
    }

    func testGrantIsPerTarget() {
        var settings = ProviderSudoSettings()
        settings.setAllowed(true, for: shell)
        XCTAssertTrue(settings.allows(shell))
        XCTAssertFalse(settings.allows(build))
        settings.setAllowed(false, for: shell)
        XCTAssertFalse(settings.allows(shell))
        XCTAssertTrue(settings.isEmpty)
    }

    func testSettingsAreStoredWithTheAccountAndRemovedWithIt() throws {
        let storage = RemoteMemoryStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        XCTAssertEqual(try store.sudoSettings(for: account.id), ProviderSudoSettings())

        try store.updateSudoSettings(for: account.id) { settings in
            settings.setAllowed(true, for: shell)
            settings.setOwnPassword("own", for: shell)
            settings.sharedPassword = "shared"
        }
        let saved = try store.sudoSettings(for: account.id)
        XCTAssertTrue(saved.allows(shell))
        XCTAssertEqual(saved.password(for: shell), "own")
        XCTAssertEqual(saved.password(for: build), "shared")
        XCTAssertNotNil(try storage.load("elevation." + account.id.uuidString), "和密钥、令牌一样进这个账户的存储")

        try store.remove(account.id)
        XCTAssertNil(try storage.load("elevation." + account.id.uuidString), "移除账户时一起删掉")
        XCTAssertEqual(try store.sudoSettings(for: account.id), ProviderSudoSettings())
    }

    func testUpdatingARemovedAccountLeavesNothingBehind() throws {
        let storage = RemoteMemoryStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        try store.remove(account.id)
        try store.updateSudoSettings(for: account.id) { $0.sharedPassword = "orphan" }
        XCTAssertNil(try storage.load("elevation." + account.id.uuidString))
    }

    func testClearingEverythingDeletesTheEntry() throws {
        let storage = RemoteMemoryStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        try store.updateSudoSettings(for: account.id) { $0.setAllowed(true, for: shell) }
        try store.updateSudoSettings(for: account.id) { $0.setAllowed(false, for: shell) }
        XCTAssertNil(try storage.load("elevation." + account.id.uuidString))
    }

    /// 读不出来要抛错（命令行据此报 `sudo_password_unavailable`），不能当成空的；锁着时改也要失败，不能拿空的写回去。
    func testUnreadableSettingsThrowInsteadOfLookingEmpty() throws {
        let storage = ProviderLockableStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        try store.updateSudoSettings(for: account.id) { $0.setAllowed(true, for: shell) }

        storage.setLocked("elevation.")
        XCTAssertThrowsError(try store.sudoSettings(for: account.id))
        XCTAssertThrowsError(try store.updateSudoSettings(for: account.id) { $0.sharedPassword = "x" })

        storage.setLocked(nil)
        XCTAssertTrue(try store.sudoSettings(for: account.id).allows(shell), "锁着时的修改没有落下，原来的还在")
        XCTAssertNil(try store.sudoSettings(for: account.id).shared)
    }

    /// 存的那条坏了：读照样报错，但界面里重新保存一次能把它改好。
    func testADamagedEntryCanBeOverwritten() throws {
        let storage = RemoteMemoryStorage()
        let (store, account) = try ProviderTestFixture.authorizedStore(storage: storage)
        try storage.save(Data("not json".utf8), account: "elevation." + account.id.uuidString)
        XCTAssertThrowsError(try store.sudoSettings(for: account.id))

        try store.updateSudoSettings(for: account.id) { $0.setAllowed(true, for: shell) }
        XCTAssertTrue(try store.sudoSettings(for: account.id).allows(shell))
    }
}
