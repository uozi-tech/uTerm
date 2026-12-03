import SwiftData
import XCTest
@testable import uTerm

/// `hosts-add` / `keys` 的行为闸：门禁、校验、同名拒绝、密钥解析（名字 / UUID / 指纹 / 歧义）、
/// 跳板机引用，以及「命令行不碰凭据」——建出来的主机不写任何密码，`keys` 不回私钥。
///
/// 内存 `ModelContainer`，钥匙串换成测试专用的 service，连接池用 `ControlHandlerTests.FakePool`（不建连接）。
@MainActor
final class ControlHostsAddHandlerTests: XCTestCase {

    private var container: ModelContainer!
    private var settings: ControlSettings!
    private var handler: ControlHandler!
    private var keychain: KeychainStore!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(
            for: ServerProfile.self, SSHKey.self, ServerGroup.self, VPNProfile.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "control-hosts-add-tests-\(UUID().uuidString)"))
        settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        handler = ControlHandler(
            settings: settings,
            modelContainer: container,
            forwardingCoordinator: ForwardingCoordinator(),
            pool: ControlHandlerTests.FakePool(),
            registry: TerminalSessionRegistry())
        keychain = KeychainStore(service: "com.uozi.uTerm.tests.hosts-add.\(UUID().uuidString)")
        ControlHandler.hostsAddKeychainForTesting = keychain
    }

    override func tearDown() async throws {
        ControlHandler.hostsAddKeychainForTesting = nil
        handler = nil
        try await super.tearDown()
    }

    // MARK: - 夹具

    @discardableResult
    private func makeKey(
        name: String,
        fingerprint: String = "SHA256:\(UUID().uuidString)",
        createdAt: Date = Date()
    ) -> SSHKey {
        let key = SSHKey()
        key.name = name
        key.fingerprint = fingerprint
        key.publicKey = "ssh-ed25519 AAAATEST \(name)"
        key.comment = name
        key.createdAt = createdAt
        container.mainContext.insert(key)
        try? container.mainContext.save()
        return key
    }

    @discardableResult
    private func makeProfile(name: String) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = name
        profile.host = "192.0.2.10"
        profile.username = "root"
        container.mainContext.insert(profile)
        try? container.mainContext.save()
        return profile
    }

    private func add(_ spec: ControlHostSpec) async -> ControlResponse {
        await handler.handle(ControlRequest(id: "t", action: .hostsAdd, profile: spec))
    }

    private func profiles() -> [ServerProfile] {
        (try? container.mainContext.fetch(FetchDescriptor<ServerProfile>())) ?? []
    }

    // MARK: - 门禁

    func testHostsAddNeedsTheMutationSwitch() async {
        settings.allowMutations = false
        let response = await add(ControlHostSpec(name: "web", address: "192.0.2.1", username: "ubuntu"))
        XCTAssertEqual(response.code, ControlErrorCode.mutations_disabled.rawValue)
        XCTAssertTrue(profiles().isEmpty)
    }

    func testKeysIsReadOnly() async {
        settings.allowMutations = false
        makeKey(name: "deploy")
        let response = await handler.handle(ControlRequest(action: .keys))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.keys?.map(\.name), ["deploy"])
    }

    // MARK: - 新建

    func testPrivateKeyHostIsSavedLikeTheForm() async throws {
        let key = makeKey(name: "gcp", fingerprint: "SHA256:abc")
        makeProfile(name: "existing")

        let response = await add(ControlHostSpec(
            name: " umail-gcp ", address: "34.92.238.35", port: 2222, username: "ubuntu",
            key: "gcp", group: "prod"))

        XCTAssertTrue(response.ok, response.message)
        let saved = try XCTUnwrap(profiles().first { $0.name == "umail-gcp" })
        XCTAssertEqual(saved.host, "34.92.238.35")
        XCTAssertEqual(saved.port, 2222)
        XCTAssertEqual(saved.username, "ubuntu")
        XCTAssertEqual(saved.authMethod, .privateKey, "给了 --key 就是私钥登录")
        XCTAssertEqual(saved.keyID, key.id)
        XCTAssertEqual(saved.group, "prod")
        XCTAssertFalse(saved.sftpOnly)
        XCTAssertGreaterThan(saved.sortOrder, 0, "和表单一样排到最后")
        let groups = try container.mainContext.fetch(FetchDescriptor<ServerGroup>())
        XCTAssertEqual(groups.map(\.name), ["prod"], "分组行和表单一样补建")
        XCTAssertEqual(response.hosts?.first?.id, saved.id.uuidString, "回新主机的 id")
        XCTAssertEqual(response.hosts?.first?.authMethod, "privateKey")
    }

    func testPasswordHostIsCreatedWithoutAnyPassword() async throws {
        let response = await add(ControlHostSpec(name: "nas", address: "nas.local", username: "admin"))

        XCTAssertTrue(response.ok, response.message)
        let saved = try XCTUnwrap(profiles().first)
        XCTAssertEqual(saved.authMethod, .password, "没给 --key 默认密码登录")
        XCTAssertEqual(saved.port, 22)
        XCTAssertNil(saved.keyID)
        XCTAssertNil(try keychain.load(profileID: saved.id, kind: .password), "命令行不写密码")
        XCTAssertNil(try keychain.load(profileID: saved.id, kind: .sudoPassword))
    }

    func testSFTPOnlyAndJumpHostAreApplied() async throws {
        let bastion = makeProfile(name: "bastion")
        let response = await add(ControlHostSpec(
            name: "inner", address: "10.0.0.5", username: "root", jumpHost: "bastion", sftpOnly: true))

        XCTAssertTrue(response.ok, response.message)
        let saved = try XCTUnwrap(profiles().first { $0.name == "inner" })
        XCTAssertTrue(saved.sftpOnly)
        XCTAssertEqual(saved.jumpHost?.id, bastion.id)
        XCTAssertEqual(response.hosts?.first?.jumpHost, "bastion")
    }

    // MARK: - 拒绝

    func testSameNameIsRejectedCaseInsensitively() async {
        let existing = makeProfile(name: "Prod-Web")
        let response = await add(ControlHostSpec(name: "prod-web", address: "192.0.2.2", username: "root"))

        XCTAssertEqual(response.code, ControlErrorCode.host_exists.rawValue)
        XCTAssertEqual(response.hosts?.map(\.id), [existing.id.uuidString], "带上撞名的那台")
        XCTAssertEqual(profiles().count, 1)
    }

    func testMissingFieldsAndBadAddressAreInvalid() async {
        for spec in [
            ControlHostSpec(name: "", address: "192.0.2.3", username: "root"),
            ControlHostSpec(name: "a", address: " ", username: "root"),
            ControlHostSpec(name: "a", address: "192.0.2.3", username: ""),
            ControlHostSpec(name: "a", address: "10.31.102", username: "root"),
            ControlHostSpec(name: "a", address: "192.0.2.3", port: 70000, username: "root"),
            ControlHostSpec(name: "a", address: "192.0.2.3", username: "root", auth: "certificate"),
        ] {
            let response = await add(spec)
            XCTAssertEqual(response.code, ControlErrorCode.invalid_request.rawValue, "\(spec)")
        }
        let missing = await handler.handle(ControlRequest(action: .hostsAdd))
        XCTAssertEqual(missing.code, ControlErrorCode.invalid_request.rawValue)
        XCTAssertTrue(profiles().isEmpty)
    }

    func testAuthAndKeyMustAgree() async {
        makeKey(name: "deploy")
        let noKey = await add(ControlHostSpec(name: "a", address: "192.0.2.4", username: "root", auth: "privateKey"))
        XCTAssertEqual(noKey.code, ControlErrorCode.invalid_request.rawValue, "私钥登录必须给密钥")
        let both = await add(ControlHostSpec(
            name: "a", address: "192.0.2.4", username: "root", auth: "password", key: "deploy"))
        XCTAssertEqual(both.code, ControlErrorCode.invalid_request.rawValue, "密码登录不收密钥")
        XCTAssertTrue(profiles().isEmpty)
    }

    func testUnknownJumpHostIsNotFound() async {
        let response = await add(ControlHostSpec(name: "a", address: "192.0.2.5", username: "root", jumpHost: "nope"))
        XCTAssertEqual(response.code, ControlErrorCode.host_not_found.rawValue)
        XCTAssertTrue(profiles().isEmpty)
    }

    // MARK: - 密钥解析

    func testKeyResolvesByUUIDAndFingerprintWhenNamesClash() async throws {
        let first = makeKey(name: "dmit", fingerprint: "SHA256:first")
        let second = makeKey(name: "dmit", fingerprint: "SHA256:second")

        let ambiguous = await add(ControlHostSpec(name: "a", address: "192.0.2.6", username: "root", key: "dmit"))
        XCTAssertEqual(ambiguous.code, ControlErrorCode.key_ambiguous.rawValue)
        XCTAssertEqual(Set(ambiguous.keys?.map(\.id) ?? []), [first.id.uuidString, second.id.uuidString])
        XCTAssertTrue(profiles().isEmpty)

        let byFingerprint = await add(ControlHostSpec(
            name: "a", address: "192.0.2.6", username: "root", key: "SHA256:second"))
        XCTAssertTrue(byFingerprint.ok, byFingerprint.message)
        let byUUID = await add(ControlHostSpec(
            name: "b", address: "192.0.2.7", username: "root", key: first.id.uuidString))
        XCTAssertTrue(byUUID.ok, byUUID.message)

        let saved = Dictionary(uniqueKeysWithValues: profiles().map { ($0.name, $0.keyID) })
        XCTAssertEqual(saved["a"], second.id)
        XCTAssertEqual(saved["b"], first.id)
    }

    func testUnknownKeyIsNotFound() async {
        makeKey(name: "deploy")
        let response = await add(ControlHostSpec(name: "a", address: "192.0.2.8", username: "root", key: "missing"))
        XCTAssertEqual(response.code, ControlErrorCode.key_not_found.rawValue)
        XCTAssertTrue(profiles().isEmpty)
    }

    // MARK: - keys

    func testKeysListsPublicMetadataNewestFirstWithUsage() async throws {
        let old = makeKey(name: "old", fingerprint: "SHA256:old", createdAt: Date(timeIntervalSince1970: 1))
        makeKey(name: "new", fingerprint: "SHA256:new", createdAt: Date(timeIntervalSince1970: 2))
        let user = makeProfile(name: "uses-old")
        user.authMethod = .privateKey
        user.keyID = old.id
        try container.mainContext.save()

        let response = await handler.handle(ControlRequest(action: .keys))

        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.keys?.map(\.name), ["new", "old"], "和密钥管理界面同序：新建的在前")
        let oldSnapshot = try XCTUnwrap(response.keys?.last)
        XCTAssertEqual(oldSnapshot.fingerprint, "SHA256:old")
        XCTAssertEqual(oldSnapshot.type, "ed25519")
        XCTAssertEqual(oldSnapshot.hostCount, 1)
        XCTAssertEqual(response.keys?.first?.hostCount, 0)

        // 线格式里没有任何私钥 / 口令字段。
        let json = String(decoding: try ControlProtocol.encode(response), as: UTF8.self)
        XCTAssertFalse(json.contains("privateKey\":"), json)
        XCTAssertFalse(json.contains("passphrase\":"), json)
    }

    func testKeysWhenEmpty() async {
        let response = await handler.handle(ControlRequest(action: .keys))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.keys, [])
    }

    // MARK: - 协议

    func testHostSpecRoundTrips() throws {
        let request = ControlRequest(
            action: .hostsAdd,
            profile: ControlHostSpec(name: "n", address: "h", port: 22, username: "u", auth: "privateKey",
                                     key: "k", group: "g", jumpHost: "j", sftpOnly: true))
        XCTAssertEqual(try JSONDecoder().decode(ControlRequest.self, from: JSONEncoder().encode(request)), request)
    }
}
