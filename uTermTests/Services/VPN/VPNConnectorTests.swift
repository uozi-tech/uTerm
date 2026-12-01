import XCTest
import UIPSecKit
@testable import uTerm

/// `VPNConnector.configuration`：由 VPN 设置 + 钥匙串组出协商参数。凭据不全一律报错（**绝不**退回不经 VPN 直连），
/// Cisco 的组名决定 Aggressive / Main Mode，EAP 的本机标识默认用用户名，确认过的指纹原样带上。
/// 服务器写 IP（保留网段），不碰 DNS；钥匙串用桩，不碰真钥匙串。
final class VPNConnectorTests: XCTestCase {
    private struct StubKeychain: KeychainReading, Sendable {
        var values: [SecretKind: String] = [:]
        var failure: KeychainError?
        func load(profileID: UUID, kind: SecretKind) throws -> String? {
            if let failure { throw failure }
            return values[kind]
        }
    }

    private func vpn(_ kind: VPNKind, localIdentifier: String = "", username: String = "",
                     pinned: Set<String> = []) -> VPNSnapshot {
        VPNSnapshot(name: "测试", kind: kind, server: "192.0.2.1", localIdentifier: localIdentifier,
                    username: username, pinnedFingerprints: pinned)
    }

    private func reason(of error: Error) -> VPNConnectError.Reason? { (error as? VPNConnectError)?.reason }

    // MARK: 缺凭据：报错，不直连

    func testMissingSharedSecretThrows() async {
        do {
            _ = try await VPNConnector.configuration(for: vpn(.ikev2SharedSecret), keychain: StubKeychain())
            XCTFail("没有共享密钥不该组出配置")
        } catch {
            guard case .missingCredential(.vpnSharedSecret) = reason(of: error) else {
                return XCTFail("应报缺共享密钥，实际 \(error)")
            }
        }
    }

    func testLockedKeychainIsReportedNotSkipped() async {
        let keychain = StubKeychain(failure: .unexpectedStatus(errSecInteractionNotAllowed))
        do {
            _ = try await VPNConnector.configuration(for: vpn(.ikev2SharedSecret), keychain: keychain)
            XCTFail("钥匙串读不出来不该组出配置")
        } catch {
            guard case .keychain = reason(of: error) else { return XCTFail("应报钥匙串错误，实际 \(error)") }
        }
    }

    func testPasswordVPNWithoutUsernameThrows() async {
        do {
            _ = try await VPNConnector.configuration(for: vpn(.ikev2Password),
                                                     keychain: StubKeychain(values: [.vpnPassword: "pw"]))
            XCTFail("没有用户名不该组出配置")
        } catch {
            guard case .missingUsername = reason(of: error) else { return XCTFail("应报缺用户名，实际 \(error)") }
        }
    }

    func testCiscoWithUsernameButNoPasswordThrows() async {
        do {
            _ = try await VPNConnector.configuration(for: vpn(.ciscoIPSec, localIdentifier: "staff", username: "alice"),
                                                     keychain: StubKeychain(values: [.vpnSharedSecret: "group-pass"]))
            XCTFail("填了 XAuth 用户名却没有密码不该组出配置")
        } catch {
            guard case .missingCredential(.vpnPassword) = reason(of: error) else {
                return XCTFail("应报缺密码，实际 \(error)")
            }
        }
    }

    func testCertificateVPNWithoutCertificateThrows() async {
        do {
            _ = try await VPNConnector.configuration(for: vpn(.ikev2Certificate), keychain: StubKeychain())
            XCTFail("没有客户端证书不该组出配置")
        } catch {
            guard case .missingCredential(.vpnCertificate) = reason(of: error) else {
                return XCTFail("应报缺证书，实际 \(error)")
            }
        }
    }

    // MARK: 组出的参数

    func testCiscoGroupNameSelectsAggressiveModeWithKeyID() async throws {
        let configuration = try await VPNConnector.configuration(
            for: vpn(.ciscoIPSec, localIdentifier: "staff", username: "alice"),
            keychain: StubKeychain(values: [.vpnSharedSecret: "group-pass", .vpnPassword: "pw"]))
        guard case .ikev1(let ikev1) = configuration else { return XCTFail("Cisco 应走 IKEv1") }
        XCTAssertEqual(ikev1.mode, .aggressive)
        XCTAssertEqual(ikev1.localID, IKEv2Identification(type: IKEv2Identification.keyID, data: Array("staff".utf8)))
        XCTAssertEqual(ikev1.presharedKey, Array("group-pass".utf8))
        XCTAssertEqual(ikev1.xauth?.username, "alice")
        XCTAssertEqual(ikev1.xauth?.password, "pw")
    }

    func testCiscoWithoutGroupUsesMainModeAndNoXAuth() async throws {
        let configuration = try await VPNConnector.configuration(
            for: vpn(.ciscoIPSec), keychain: StubKeychain(values: [.vpnSharedSecret: "s"]))
        guard case .ikev1(let ikev1) = configuration else { return XCTFail("Cisco 应走 IKEv1") }
        XCTAssertEqual(ikev1.mode, .main)
        XCTAssertNil(ikev1.xauth)
    }

    func testEAPLocalIdentifierDefaultsToUsername() async throws {
        let configuration = try await VPNConnector.configuration(
            for: vpn(.ikev2Password, username: "alice@example.com"),
            keychain: StubKeychain(values: [.vpnPassword: "pw"]))
        guard case .ikev2(let ikev2) = configuration else { return XCTFail("应走 IKEv2") }
        XCTAssertEqual(ikev2.localID, IKEv2Identification(text: "alice@example.com"))
        XCTAssertEqual(ikev2.serverName, "192.0.2.1")
        guard case .eapMSCHAPv2(let username, let password) = ikev2.authentication else {
            return XCTFail("应走 EAP-MSCHAPv2")
        }
        XCTAssertEqual(username, "alice@example.com")
        XCTAssertEqual(password, "pw")
    }

    func testPinnedFingerprintsAreCarried() async throws {
        let fingerprint = String(repeating: "ab", count: 32)
        let configuration = try await VPNConnector.configuration(
            for: vpn(.ikev2Password, username: "u", pinned: [fingerprint]),
            keychain: StubKeychain(values: [.vpnPassword: "pw"]))
        guard case .ikev2(let ikev2) = configuration else { return XCTFail("应走 IKEv2") }
        XCTAssertEqual(ikev2.serverTrust.pinnedFingerprints, [Array(repeating: 0xab, count: 32)])
    }

    func testHexRoundTrip() {
        XCTAssertEqual(VPNConnector.bytes(hex: "0aFF:10"), [0x0a, 0xff, 0x10])
        XCTAssertNil(VPNConnector.bytes(hex: "abc"))
        XCTAssertEqual(VPNConnector.hex([0x0a, 0xff]), "0aff")
    }
}
