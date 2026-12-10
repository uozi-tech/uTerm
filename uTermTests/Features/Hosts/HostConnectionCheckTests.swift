import XCTest
import SwiftData
import USSHTestServer
@testable import uTerm
@testable import USSHKit

/// 主机表单「测试连接」认证之后开的那条通道：仅 SFTP 的主机开 SFTP，不去试 exec。
///
/// 服务端是进程内的测试服务端，配成仅 SFTP 主机的样子：exec 一律失败（默认的「找不到命令」127），只挂 SFTP 子系统。
/// 回归：之前不管主机勾没勾「仅 SFTP」都 `exec("true")`，这类主机测试连接必报 exec 通道失败。
final class HostConnectionCheckTests: XCTestCase {

    private var fileSystem: SFTPLocalFileSystem!
    private var server: SSHTestServer!
    private var connected: ConnectedClient?

    override func setUp() async throws {
        try await super.setUp()
        fileSystem = try SFTPLocalFileSystem.makeTemporary(prefix: "uterm-connection-check")
        var configuration = SSHTestServer.Configuration(authentication: .acceptAnyone)
        configuration.serveSFTP(fileSystem: fileSystem)
        server = try await SSHTestServer.start(configuration)
        let verifier = HostKeyVerifier(modelContainer: try ModelContainer(
            for: KnownHost.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
        connected = try await SSHClientFactory.connect(
            profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: server.port, jumpHost: nil),
            auth: .password(username: "tester", password: "unused"),
            jumpHostAuth: nil, hostKeyVerifier: verifier, hostKeyApprover: { _ in true })
    }

    override func tearDown() async throws {
        await connected?.close()
        await server?.stop()
        try? fileSystem?.removeRoot()
        connected = nil
        server = nil
        fileSystem = nil
        try await super.tearDown()
    }

    func testSFTPOnlyHostPassesWithoutExec() async throws {
        let connected = try XCTUnwrap(connected)
        try await HostConnectionCheck.verifyChannel(on: connected, sftpOnly: true)
        let commands = server.events.execCommands
        XCTAssertTrue(commands.isEmpty, "仅 SFTP 的主机不该去开 exec：\(commands)")
    }

    func testOrdinaryHostStillRequiresExec() async throws {
        let connected = try XCTUnwrap(connected)
        do {
            try await HostConnectionCheck.verifyChannel(on: connected, sftpOnly: false)
            XCTFail("服务端不给 exec，普通主机的测试连接不该报成功")
        } catch {}
        XCTAssertEqual(server.events.execCommands, ["true"])
    }
}
