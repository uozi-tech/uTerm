import XCTest
import SwiftData
@testable import uTerm

/// `VPNDraft`（两端共用的 VPN 表单草稿）与 `VPNProfileStore.delete`：各种类缺什么、只存用得到的密钥、
/// 只改名字不让隧道重建、换种类删掉旧密钥、删 VPN 时清掉主机引用与钥匙串。
/// 内存容器（`cloudKitDatabase: .none`）+ 独立测试钥匙串。
@MainActor
final class VPNDraftTests: XCTestCase {
    private let keychain = KeychainStore(service: "com.uozi.uTerm.tests.vpndraft")
    private var touchedIDs: [UUID] = []

    override func tearDown() async throws {
        for id in touchedIDs {
            for kind in SecretKind.vpnKinds { try? keychain.delete(profileID: id, kind: kind) }
        }
        touchedIDs = []
        try await super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Schema(ModelRegistry.types), configurations: config)
        return ModelContext(container)
    }

    private func pskDraft() -> VPNDraft {
        var d = VPNDraft()
        d.name = "  机房  "
        d.server = " vpn.example.com "
        d.sharedSecret = "psk"
        return d
    }

    // MARK: 校验

    func testMissingFieldPerKind() {
        var d = pskDraft()
        XCTAssertNil(d.missingField)
        d.sharedSecret = ""
        XCTAssertNotNil(d.missingField)

        d.kind = .ikev2Password
        d.username = "alice"
        XCTAssertNotNil(d.missingField, "EAP 要密码")
        d.password = "pw"
        XCTAssertNil(d.missingField)

        d.kind = .ikev2Certificate
        XCTAssertNotNil(d.missingField, "证书 VPN 要导入证书")
        d.certificate = Data([1, 2, 3])
        XCTAssertNil(d.missingField)

        d.kind = .ciscoIPSec
        d.sharedSecret = "group"
        d.password = ""
        XCTAssertNotNil(d.missingField, "填了 XAuth 用户名就要密码")
        d.username = ""
        XCTAssertNil(d.missingField, "不填用户名就不做 XAuth")
    }

    func testSecretsOnlyIncludeWhatTheKindUses() {
        var d = pskDraft()
        d.password = "left-over"
        d.certificate = Data([1])
        XCTAssertEqual(d.secrets, [.vpnSharedSecret: "psk"])

        d.kind = .ikev2Certificate
        d.certificatePassword = "p12"
        XCTAssertEqual(d.secrets, [.vpnCertificate: Data([1]).base64EncodedString(), .vpnCertificatePassword: "p12"])
    }

    /// 用户名密码那种：共享密钥选填，填了就保存、服务器改用共享密钥证明自己（不再要服务器证书那一节）。
    func testPasswordKindTakesOptionalGatewaySecret() {
        var d = pskDraft()
        d.kind = .ikev2Password
        d.username = "alice"
        d.password = "pw"
        d.sharedSecret = ""
        XCTAssertNil(d.missingField, "共享密钥是选填")
        XCTAssertTrue(d.serverUsesCertificate)
        XCTAssertEqual(d.secrets, [.vpnPassword: "pw"])
        d.sharedSecret = "gw"
        XCTAssertFalse(d.serverUsesCertificate)
        XCTAssertEqual(d.secrets, [.vpnPassword: "pw", .vpnSharedSecret: "gw"])
    }

    // MARK: 保存

    func testCreateNormalizesAndStoresSecret() throws {
        let context = try makeContext()
        let saved = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(saved.id)
        XCTAssertEqual(saved.name, "机房")
        XCTAssertEqual(saved.server, "vpn.example.com")
        XCTAssertEqual(saved.kind, .ikev2SharedSecret)
        XCTAssertEqual(try keychain.load(profileID: saved.id, kind: .vpnSharedSecret), "psk")

        let second = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(second.id)
        XCTAssertGreaterThan(second.sortOrder, saved.sortOrder)
    }

    func testRenameKeepsTunnelButServerChangeReplacesIt() throws {
        let context = try makeContext()
        let saved = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(saved.id)
        saved.modifiedAt = Date(timeIntervalSince1970: 1)
        let original = VPNDraft(from: saved, keychain: keychain)

        var renamed = original
        renamed.name = "新名字"
        try renamed.save(original: original, to: saved, context: context, keychain: keychain)
        XCTAssertEqual(saved.name, "新名字")
        XCTAssertEqual(saved.modifiedAt, Date(timeIntervalSince1970: 1), "只改名字不该让旧隧道作废")

        var moved = renamed
        moved.server = "vpn2.example.com"
        try moved.save(original: renamed, to: saved, context: context, keychain: keychain)
        XCTAssertGreaterThan(saved.modifiedAt, Date(timeIntervalSince1970: 1), "改了服务器要换新隧道")

        var rekeyed = VPNDraft(from: saved, keychain: keychain)
        let before = saved.modifiedAt
        let base = rekeyed
        rekeyed.sharedSecret = "new-psk"
        try rekeyed.save(original: base, to: saved, context: context, keychain: keychain)
        XCTAssertGreaterThan(saved.modifiedAt, before, "改了密钥也要换新隧道")
        XCTAssertEqual(try keychain.load(profileID: saved.id, kind: .vpnSharedSecret), "new-psk")
    }

    func testSwitchingKindDeletesSecretsTheNewKindDoesNotUse() throws {
        let context = try makeContext()
        let saved = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(saved.id)
        let original = VPNDraft(from: saved, keychain: keychain)

        var eap = original
        eap.kind = .ikev2Password
        eap.username = "alice"
        eap.password = "pw"
        // 用户名密码那种的共享密钥是选填（拨号网关用），表单里清空了就从钥匙串删掉。
        eap.sharedSecret = ""
        try eap.save(original: original, to: saved, context: context, keychain: keychain)

        XCTAssertEqual(saved.kind, .ikev2Password)
        XCTAssertNil(try keychain.load(profileID: saved.id, kind: .vpnSharedSecret))
        XCTAssertEqual(try keychain.load(profileID: saved.id, kind: .vpnPassword), "pw")
    }

    func testSaveIntoDeletedTargetDoesNothing() throws {
        let context = try makeContext()
        let saved = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(saved.id)
        context.delete(saved)
        try context.save()
        XCTAssertNil(try pskDraft().save(original: nil, to: saved, context: context, keychain: keychain))
    }

    // MARK: 删除

    func testDeleteClearsHostReferencesAndSecrets() throws {
        let context = try makeContext()
        let vpn = try XCTUnwrap(pskDraft().save(original: nil, to: nil, context: context, keychain: keychain))
        touchedIDs.append(vpn.id)
        let host = ServerProfile()
        host.name = "k3s"
        host.vpnID = vpn.id
        let other = ServerProfile()
        other.name = "direct"
        context.insert(host)
        context.insert(other)
        try context.save()
        XCTAssertEqual(VPNSnapshot.forHost(host)?.id, vpn.id)

        VPNProfileStore(context: context).delete(vpn, keychain: keychain)

        XCTAssertNil(host.vpnID)
        XCTAssertNil(other.vpnID)
        XCTAssertNil(VPNSnapshot.forHost(host))
        XCTAssertNil(try keychain.load(profileID: vpn.id, kind: .vpnSharedSecret))
        XCTAssertTrue(VPNProfileStore(context: context).all().isEmpty)
    }

    func testHostReferencingMissingVPNConnectsWithoutOne() throws {
        let context = try makeContext()
        let host = ServerProfile()
        host.vpnID = UUID()
        context.insert(host)
        try context.save()
        XCTAssertNil(SSHConnection.ProfileSnapshot(host).vpn)
    }

    func testTunnelKeyChangesWithModifiedAt() {
        let id = UUID()
        let a = VPNSnapshot(id: id, name: "a", kind: .ciscoIPSec, server: "x", modifiedAt: Date(timeIntervalSince1970: 1))
        let b = VPNSnapshot(id: id, name: "b", kind: .ciscoIPSec, server: "x", modifiedAt: Date(timeIntervalSince1970: 1))
        let c = VPNSnapshot(id: id, name: "a", kind: .ciscoIPSec, server: "x", modifiedAt: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(a.tunnelKey, b.tunnelKey)
        XCTAssertNotEqual(a.tunnelKey, c.tunnelKey)
    }
}
