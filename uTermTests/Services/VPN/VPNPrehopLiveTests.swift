import Foundation
import os
import SwiftData
import UIPSecKit
import XCTest
@testable import uTerm

/// 前置 VPN 对着**真 strongSwan 网关**端到端跑：uTerm 的 `SSHClientFactory` → `VPNConnector.firstHop` →
/// 隧道表 → IPsec 隧道 → 网关后面只在内网的 sshd。四种 VPN 各连一次，主机名经 VPN 推下来的 DNS 解析；
/// 同一个 VPN 的两条连接共用一条隧道，最后一条断开后隧道自己断开。
///
/// 要 Docker，**默认跳过**。夹具在 uAppKit 的 `Tools/ipsec-e2e`（网关 + 内网 sshd），IKE 端口必须映射成 500 / 4500
/// （VPN 设置里没有端口）。跑法（用完 `docker compose -p uterm-ipsec-e2e … down`）：
///
/// ```
/// D=<uAppKit>/Tools/ipsec-e2e; $D/make-pki.sh $D/.pki
/// UIPSEC_IKE_PORT=500 UIPSEC_NATT_PORT=4500 docker compose -p uterm-ipsec-e2e -f $D/compose.yaml up -d --build --wait
/// TEST_RUNNER_UTERM_IPSEC_HOST=127.0.0.1 TEST_RUNNER_UTERM_IPSEC_PKI=$D/.pki xcodebuild test-without-building … \
///   -only-testing:uTermTests/VPNPrehopLiveTests
/// ```
///
/// 密钥经 `VPNConnector.keychainOverride` 给（不碰用户的钥匙串），主机密钥信任存内存库。
final class VPNPrehopLiveTests: XCTestCase {
    private struct Secrets: KeychainReading, Sendable {
        let values: [SecretKind: String]
        func load(profileID: UUID, kind: SecretKind) throws -> String? { values[kind] }
    }

    private var server = ""
    private var pki: URL!
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        let env = ProcessInfo.processInfo.environment
        guard let host = env["UTERM_IPSEC_HOST"], let pki = env["UTERM_IPSEC_PKI"] else {
            throw XCTSkip("没设 UTERM_IPSEC_HOST / UTERM_IPSEC_PKI，跳过真 IPsec 网关集成测试")
        }
        server = host
        self.pki = URL(fileURLWithPath: pki)
        container = try ModelContainer(
            for: ServerProfile.self, KnownHost.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    override func tearDown() async throws {
        VPNConnector.keychainOverride.withLock { $0 = nil }
        await IPSecTunnelRegistry.shared.closeAll()
        try await super.tearDown()
    }

    private func ca() throws -> Data { try Data(contentsOf: pki.appendingPathComponent("ca.der")) }

    /// 经 VPN 连内网 sshd、跑一条命令、断开。
    @discardableResult
    private func connect(through vpn: VPNSnapshot, secrets: [SecretKind: String],
                         host: String = "sshd.corp.test") async throws -> ConnectedClient {
        VPNConnector.keychainOverride.withLock { $0 = Secrets(values: secrets) }
        let profile = SSHConnection.ProfileSnapshot(host: host, port: 22, jumpHost: nil, vpn: vpn)
        let client = try await SSHClientFactory.connect(
            profile: profile, auth: .password(username: "tester", password: "tester-pass"), jumpHostAuth: nil,
            hostKeyVerifier: HostKeyVerifier(modelContainer: container), hostKeyApprover: { _ in true },
            approvesInteractively: false)
        // SSH_CONNECTION = 「客户端地址 端口 服务端地址 端口」：服务端是内网 sshd；网关把 VPN 客户端 NAT 成它的内网地址。
        let output = try await client.exec("echo \"$SSH_CONNECTION\"")
        let fields = output.split(separator: " ").map(String.init)
        XCTAssertEqual(fields.count, 4, output)
        XCTAssertEqual(fields.dropFirst(2).first, "172.30.0.10", "应连到网关后面的内网 sshd：\(output)")
        XCTAssertEqual(fields.first, "172.30.0.2", "应经 VPN 网关进来：\(output)")
        return client
    }

    func testSharedSecret() async throws {
        let vpn = VPNSnapshot(name: "psk", kind: .ikev2SharedSecret, server: server,
                              remoteIdentifier: "vpn.test", localIdentifier: "client@test")
        let client = try await connect(through: vpn, secrets: [.vpnSharedSecret: "uipsec-test-secret"])
        await client.close()
    }

    func testUsernamePassword() async throws {
        // 夹具的网关按 IKE 身份 `eap-user@test` 选配置，EAP 里的用户名才是 alice。
        let vpn = VPNSnapshot(name: "eap", kind: .ikev2Password, server: server, remoteIdentifier: "vpn.test",
                              localIdentifier: "eap-user@test", username: "alice", trustedCertificate: try ca())
        let client = try await connect(through: vpn, secrets: [.vpnPassword: "alice-pass"])
        await client.close()
    }

    func testClientCertificate() async throws {
        let p12 = try Data(contentsOf: pki.appendingPathComponent("client.p12"))
        let vpn = VPNSnapshot(name: "cert", kind: .ikev2Certificate, server: server, remoteIdentifier: "vpn.test",
                              trustedCertificate: try ca())
        let client = try await connect(through: vpn, secrets: [.vpnCertificate: p12.base64EncodedString(),
                                                               .vpnCertificatePassword: "p12-pass"])
        await client.close()
    }

    func testCiscoIPSec() async throws {
        let vpn = VPNSnapshot(name: "cisco", kind: .ciscoIPSec, server: server, localIdentifier: "uterm-group",
                              username: "bob")
        let client = try await connect(through: vpn, secrets: [.vpnSharedSecret: "cisco-group-secret",
                                                               .vpnPassword: "bob-pass"])
        await client.close()
    }

    /// 不认识的 CA 又没确认过指纹：报错，不直连。
    func testUntrustedServerCertificateFailsInsteadOfConnectingDirectly() async throws {
        let vpn = VPNSnapshot(name: "eap", kind: .ikev2Password, server: server, remoteIdentifier: "vpn.test",
                              localIdentifier: "eap-user@test", username: "alice")
        do {
            try await connect(through: vpn, secrets: [.vpnPassword: "alice-pass"])
            XCTFail("服务器证书不受信任却连上了")
        } catch {
            // SSH 层把拨号器的错误转成文字（`connectFailed`）：核对是这个 VPN 的「证书不受信任」那句。
            let expected = String(localized: "服务器证书不受信任：在 VPN 设置里点「测试连接」核对并信任它，或者导入签发它的根证书")
            XCTAssertTrue(error.localizedDescription.contains(expected), "应报证书不受信任，实际 \(error)")
            XCTAssertTrue(error.localizedDescription.contains("eap"), "应带 VPN 名字，实际 \(error)")
        }
    }

    /// 表单的「测试连接」：不认识的证书经确认框放行，回调拿到的指纹存进设置后，下次不再问。
    func testTesterAsksAboutUnknownCertificateAndPinnedFingerprintIsTrusted() async throws {
        let vpn = VPNSnapshot(name: "eap", kind: .ikev2Password, server: server, remoteIdentifier: "vpn.test",
                              localIdentifier: "eap-user@test", username: "alice")
        let secrets = Secrets(values: [.vpnPassword: "alice-pass"])
        let asked = OSAllocatedUnfairLock<[IKEv2CertificateProblem]>(initialState: [])
        let success = try await VPNTester.run(vpn, secrets: secrets) { problem in
            asked.withLock { $0.append(problem) }
            return true
        }
        XCTAssertTrue(success.virtualAddress.hasPrefix("10.99.0."), success.message)
        XCTAssertEqual(success.dnsServers, ["172.30.0.2"])
        let problem = try XCTUnwrap(asked.withLock { $0.first })
        XCTAssertNotNil(problem.untrustedReason)

        let pinned = VPNSnapshot(name: "eap", kind: .ikev2Password, server: server, remoteIdentifier: "vpn.test",
                                 localIdentifier: "eap-user@test", username: "alice",
                                 pinnedFingerprints: [problem.fingerprintKey])
        _ = try await VPNTester.run(pinned, secrets: secrets) { _ in
            XCTFail("确认过的证书不该再问")
            return false
        }
    }

    /// 两条连接共用一条隧道；最后一条断开、空闲到期后隧道断开，再连会建新的。
    func testConnectionsShareOneTunnelAndItClosesWhenIdle() async throws {
        let vpn = VPNSnapshot(name: "psk", kind: .ikev2SharedSecret, server: server,
                              remoteIdentifier: "vpn.test", localIdentifier: "client@test")
        let secrets: [SecretKind: String] = [.vpnSharedSecret: "uipsec-test-secret"]
        let first = try await connect(through: vpn, secrets: secrets)
        let second = try await connect(through: vpn, secrets: secrets, host: "172.30.0.10")
        let tunnel = try await IPSecTunnelRegistry.shared.tunnel(key: vpn.tunnelKey, idleTimeout: .seconds(1)) {
            XCTFail("已有隧道时不该再建")
            throw CancellationError()
        }
        await first.close()
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(tunnel.isClosed, "还有一条连接在用，隧道不该断")
        await second.close()
        // 空闲超时是建隧道时定的（30 秒）：等它到点。
        let deadline = Date().addingTimeInterval(45)
        while !tunnel.isClosed, Date() < deadline { try await Task.sleep(for: .milliseconds(500)) }
        XCTAssertTrue(tunnel.isClosed, "最后一条连接断开后隧道应自己断开")
    }

    /// 主机列表的在线圆点：经 VPN 的主机经隧道握手（隧道没建就先建）。内网 sshd 的 22 口在线，没人听的口离线。
    func testReachabilityProbeGoesThroughTunnel() async throws {
        VPNConnector.keychainOverride.withLock { $0 = Secrets(values: [.vpnSharedSecret: "uipsec-test-secret"]) }
        let vpn = VPNSnapshot(name: "psk", kind: .ikev2SharedSecret, server: server,
                              remoteIdentifier: "vpn.test", localIdentifier: "client@test")
        let open = await HostReachabilityMonitor.tcpProbe(HostEndpointKey(host: "172.30.0.10", port: 22, vpn: vpn))
        XCTAssertTrue(open, "内网 sshd 经隧道应握得上")
        let closed = await HostReachabilityMonitor.tcpProbe(HostEndpointKey(host: "172.30.0.10", port: 2222, vpn: vpn))
        XCTAssertFalse(closed, "没人听的口应判离线")
        // 隧道没了连接就会被「回前台」那一步丢掉，下一次探测自己新建。
        for _ in 0..<50 where await !IPSecTunnelRegistry.shared.closeIfIdle(key: vpn.tunnelKey) {
            try await Task.sleep(for: .milliseconds(100))
        }
        let reopened = await HostReachabilityMonitor.tcpProbe(HostEndpointKey(host: "172.30.0.10", port: 22, vpn: vpn))
        XCTAssertTrue(reopened, "丢掉旧隧道后应能新建一条再探")
        // 不断言「本机直连握不上」：开着 Surge 等 TUN 代理时，任何地址的 TCP 握手都会先被代理接下。
    }
}
