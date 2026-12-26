#if os(macOS)
import Darwin
import Foundation
@preconcurrency import Network
import XCTest
@testable import uTerm

/// `RemoteProviderHostBridge` 与 `RemoteHostServer` 的临时 Provider 会话联调：
/// - `bridge.json` 0600 写入与停机清理；
/// - `GET /v1/status` Bearer 鉴权与身份字段；
/// - `POST /v1/sessions` 预登记后，经局域网 TCP 与 `GET /v1/relay`（`Upgrade: uterm-remote-v1`）免审批握手；
/// - 绝不污染服务端与客户端的 `trustedPeers`，且 `allowShell == false` 拒绝新建终端。
@MainActor
final class RemoteProviderHostBridgeTests: XCTestCase {
    private final class EmptySessions: RemoteHostSessions {
        var terminalEngine: String { TerminalEngineVersion.current }
        func orderedSessions() -> [RemoteHostSessionEntry] { [] }
        func observe(_ observer: RemoteHostSessionObserver) {}
        func stopObserving() {}
        func attach(_ request: RemoteHostAttachRequest) async -> Result<any RemoteHostTerminalAttachment, RemoteHostAttachError> {
            .failure(.unavailable)
        }
        func requestClose(sessionID: UUID) async -> Bool { false }
        func requestArrange(order: [UUID]) async {}
        func waitUntilRestored() async {}
    }

    func testDefaultBridgeDirectoryIsOutsideSandboxContainer() {
        let dir = RemoteProviderHostBridge.defaultBridgeDirectory()
        XCTAssertTrue(dir.path.hasSuffix("/Library/Application Support/uTerm/ProviderBridge"), "unexpected path: \(dir.path)")
        XCTAssertFalse(dir.path.contains("/Library/Containers/"), "must not reside inside App Sandbox container: \(dir.path)")
    }

    func testBridgeStatusSessionGrantLANAndRelayHandshakeAndIsolation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uterm-provider-bridge-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverIdentity = RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage())
        let server = RemoteHostServer(
            sessions: EmptySessions(),
            identity: serverIdentity,
            localName: "Bridge-Test-Mac",
            localID: UUID(),
            advertises: false,
            desktopEnvironment: .disabled,
            providerBridgeDirectory: tempDir
        )
        server.start(customPort: 0)
        defer { server.stop() }

        let deadline = ContinuousClock.now + .seconds(5)
        while server.port == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let listenPort = try XCTUnwrap(server.port, "server listener did not bind")
        let bridgeFile = tempDir.appendingPathComponent("bridge.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: bridgeFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        let bridgeJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: bridgeFile)) as? [String: Any]
        )
        let bridgePort = try XCTUnwrap(bridgeJSON["port"] as? Int)
        let bridgeToken = try XCTUnwrap(bridgeJSON["token"] as? String)
        XCTAssertGreaterThan(bridgePort, 0)
        XCTAssertGreaterThanOrEqual(bridgeToken.count, 64)

        // 1. /v1/status requires Bearer auth.
        let unauth = try await httpRequest(port: bridgePort, method: "GET", path: "/v1/status", token: nil, body: nil)
        XCTAssertEqual(unauth.status, 401)

        let statusResp = try await httpRequest(port: bridgePort, method: "GET", path: "/v1/status", token: bridgeToken, body: nil)
        XCTAssertEqual(statusResp.status, 200)
        let statusObj = try XCTUnwrap(JSONSerialization.jsonObject(with: statusResp.body) as? [String: Any])
        let macIDString = try XCTUnwrap(statusObj["macId"] as? String)
        let macKeyBase64 = try XCTUnwrap(statusObj["publicKey"] as? String)
        let macID = try XCTUnwrap(UUID(uuidString: macIDString))
        let macKey = try XCTUnwrap(Data(base64Encoded: macKeyBase64))
        XCTAssertEqual(statusObj["tcpPort"] as? Int, Int(listenPort))
        XCTAssertEqual(statusObj["activeSessions"] as? Int, 0)
        XCTAssertEqual(macID, server.localID)
        XCTAssertEqual(macKey.count, 32)

        // 2. Register ephemeral Provider session grant (view-only, no shell).
        let tokenData = Data((0..<16).map { UInt8($0 + 1) })
        let grantBody = try JSONSerialization.data(withJSONObject: [
            "sessionId": "rs_bridge_1",
            "token": tokenData.base64EncodedString(),
            "privilege": "view",
            "allowShell": false,
            "expiresAt": Date().addingTimeInterval(300).timeIntervalSince1970,
        ])
        let grantResp = try await httpRequest(port: bridgePort, method: "POST", path: "/v1/sessions",
                                              token: bridgeToken, body: grantBody)
        XCTAssertEqual(grantResp.status, 200)

        // 3. Connect ephemeral client over LAN TCP.
        let lanIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let expectedPeer = RemotePeer(id: macID, name: "Bridge-Test-Mac", publicKey: macKey, pairedAt: Date())
        let lanClient = RemoteMacClient(
            macName: "Bridge-Test-Mac",
            endpoint: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: listenPort)!),
            identity: lanIdentity,
            expectedPeer: expectedPeer
        )
        lanClient.persistsPairedPeer = false
        lanClient.persistentPairingToken = tokenData
        defer { lanClient.disconnect() }

        await lanClient.connect()
        XCTAssertEqual(lanClient.state, .connected, "LAN ephemeral Provider handshake should succeed without approval")
        XCTAssertTrue(server.pairingRequests.isEmpty)
        XCTAssertTrue(server.trustedPeers.isEmpty, "ephemeral Provider grant must never enter server.trustedPeers")
        XCTAssertTrue(lanIdentity.trustedPeers().isEmpty, "ephemeral client must never persist paired peer")

        // 刚完成握手的 Provider 连接在开流预解锁窗口（15 秒内）即计入 activeSessions，让外部解锁插件可先于首帧采集放行。
        let activeStatusResp = try await httpRequest(port: bridgePort, method: "GET", path: "/v1/status", token: bridgeToken, body: nil)
        XCTAssertEqual(activeStatusResp.status, 200)
        let activeStatusObj = try XCTUnwrap(JSONSerialization.jsonObject(with: activeStatusResp.body) as? [String: Any])
        XCTAssertEqual(activeStatusObj["activeSessions"] as? Int, 1)

        // allowShell == false refuses openLocalShell.
        do {
            _ = try await lanClient.openLocalShell(directory: nil)
            XCTFail("allowShell == false must refuse openLocalShell")
        } catch {
            // Expected rejection.
        }

        // 4. Connect a second ephemeral client via GET /v1/relay (Upgrade: uterm-remote-v1).
        let relayIdentity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let relayClient = RemoteMacClient(
            macName: "Bridge-Test-Mac",
            endpoint: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: 1)!),
            identity: relayIdentity,
            expectedPeer: expectedPeer
        )
        relayClient.persistsPairedPeer = false
        relayClient.persistentPairingToken = tokenData
        relayClient.updateRoutes(endpoint: nil, internetDialer: { _ in
            let transport = try Self.dialBridgeRelay(port: bridgePort, token: bridgeToken)
            return RemoteDialedPath(transport: transport, handshakeKeys: nil, path: .relay)
        })
        defer { relayClient.disconnect() }

        await relayClient.connect()
        XCTAssertEqual(relayClient.state, .connected, "Relay upgrade handshake should succeed with same session token")
        XCTAssertEqual(relayClient.path, .relay)
        XCTAssertTrue(server.pairingRequests.isEmpty)
        XCTAssertTrue(server.trustedPeers.isEmpty)
        XCTAssertTrue(relayIdentity.trustedPeers().isEmpty)

        // 5. Stop server -> bridge.json removed.
        lanClient.disconnect()
        relayClient.disconnect()
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: bridgeFile.path))
    }

    private func httpRequest(port: Int, method: String, path: String, token: String?, body: Data?) async throws -> (status: Int, body: Data) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(resp as? HTTPURLResponse)
        return (http.statusCode, data)
    }

    private nonisolated static func dialBridgeRelay(port: Int, token: String) throws -> RemotePOSIXSocketTransport {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            throw POSIXError(.ECONNREFUSED)
        }
        let upgrade = "GET /v1/relay HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nConnection: Upgrade\r\nUpgrade: uterm-remote-v1\r\n\r\n"
        let bytes = Array(upgrade.utf8)
        let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == bytes.count else {
            Darwin.close(fd)
            throw POSIXError(.EPIPE)
        }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        let sep = Data([13, 10, 13, 10])
        while buf.range(of: sep) == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else {
                Darwin.close(fd)
                throw POSIXError(.ECONNRESET)
            }
            buf.append(chunk, count: n)
        }
        let range = buf.range(of: sep)!
        let header = String(data: buf[..<range.upperBound], encoding: .utf8) ?? ""
        guard header.contains(" 101 ") else {
            Darwin.close(fd)
            throw RemoteProtocolError.closed
        }
        return RemotePOSIXSocketTransport(fd: fd, initialBuffer: Data(buf[range.upperBound...]))
    }
}
#endif
