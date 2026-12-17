import CryptoKit
import Foundation
import XCTest
@testable import uTerm
@testable import USSHKit

/// 终端、文件、命令三种通道对着参考 Provider（`provider-testserver/`）走一遍：授权、取目录里的 `shell` 目标，
/// 经 `ProviderShell`（真的会话、路由）开终端打字看回显、断开后接回、跑命令拿退出码、传文件。
///
/// 默认跳过。配置与 `ProviderLinkInteropTests` 相同，经 `TEST_RUNNER_UTERM_PROVIDER_E2E`（xcodebuild 去掉
/// `TEST_RUNNER_` 前缀）交来 `{"mode": "…", "base": "http://127.0.0.1:…"}`；Provider 要开着 `-auto-approve`。
final class ProviderChannelInteropTests: XCTestCase {
    private struct Config: Decodable {
        var mode: String
        var base: String
    }

    private func makeShell() async throws -> (ProviderShell, ProviderAccountClient) {
        let raw = ProcessInfo.processInfo.environment["UTERM_PROVIDER_E2E"] ?? ""
        try XCTSkipIf(raw.isEmpty, "没有在跑的参考 Provider（UTERM_PROVIDER_E2E）")
        let config = try JSONDecoder().decode(Config.self, from: Data(raw.utf8))
        let endpoint = try XCTUnwrap(ProviderEndpoint(config.base, allowsLoopbackHTTP: true), config.base)
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let transport = ProviderURLSessionTransport()
        let info = ProviderClientInfo(deviceName: "channels-e2e", platform: "macos", appVersion: "0.0.0")
        let flow = try await ProviderAuthorization.begin(endpoint: endpoint, client: info, store: store, transport: transport,
                                                         preferEnclave: false)
        let account = try await within(30) { try await flow.waitForApproval() }
        let client = try XCTUnwrap(ProviderAccountClient(account: account, store: store, transport: transport, client: info))
        guard case .catalog(let payload, _) = try await client.targets() else { throw XCTSkip("没拿到目录") }
        let target = try XCTUnwrap(payload.targets.first { $0.has(.terminal) && $0.has(.files) && $0.has(.exec) },
                                   "参考 Provider 应当有一台终端、文件、命令都有的目标")
        print("channels-e2e: mode \(config.mode), target \(target.id)")
        return (ProviderShell(target: target, broker: client, idleTimeout: 5), client)
    }

    /// 从输出里等到某段文字。
    private func waitFor(_ text: String, in reader: ProviderOutputReader, seen: inout String) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !seen.contains(text) {
            guard Date() < deadline else { return XCTFail("没等到「\(text)」，收到的是：\(seen.suffix(400))") }
            switch await reader.next() {
            case .bytes(let data)?, .history(let data)?: seen += String(decoding: data, as: UTF8.self)
            case .other?: continue
            case nil: return XCTFail("输出流结束了，没等到「\(text)」")
            }
        }
    }

    func testTerminalEchoesReattachesAndTerminates() async throws {
        let (shell, _) = try await makeShell()
        let backend = shell.terminalBackend(options: .init(command: nil))
        await backend.resize(cols: 100, rows: 30)
        try await within(20) { try await backend.connect() }
        let terminal = try XCTUnwrap(backend.terminal)
        let reader = ProviderOutputReader(backend.outputItems)
        var seen = ""
        await backend.write(Data("echo uterm-$((40+2))\n".utf8))
        try await waitFor("uterm-42", in: reader, seen: &seen)

        // 断开、接回：断开期间的输出补上，按同一个编号。
        await backend.recheckAfterDisruption(lostInterface: true)
        var states = backend.reconnecting.makeAsyncIterator()
        _ = await states.next()
        let back = await states.next()
        XCTAssertEqual(back, false)
        XCTAssertEqual(backend.terminal, terminal)
        await backend.write(Data("echo again-$((1+1))\n".utf8))
        try await waitFor("again-2", in: reader, seen: &seen)

        await backend.close()
        await shell.close()
    }

    func testCommandsReportExitCodeAndSignals() async throws {
        let (shell, _) = try await makeShell()
        let exec = try XCTUnwrap(shell.exec)
        // 标准输出与标准错误是两条管道，彼此之间不保证先后；隔开一点再写第二段。
        let text = try await exec.exec("printf hello >&2; sleep 0.3; printf ' world'")
        XCTAssertEqual(text, "hello world")
        do {
            _ = try await exec.exec("echo partial; exit 3")
            XCTFail("非零退出应当抛错")
        } catch SSHCommandError.nonZeroExit(let status, let output) {
            XCTAssertEqual(status, .exited(3))
            XCTAssertEqual(String(buffer: output), "partial\n")
        }
        let echoed = try await exec.run("cat", stdin: Data("from-stdin".utf8)) { _ in }
        XCTAssertEqual(echoed, .exited(0))
        let killed = try await exec.run("kill -KILL $$") { _ in }
        XCTAssertEqual(killed, .signaled(SSHExitSignal(name: "KILL", coreDumped: false, message: "")))
        do {
            _ = try await exec.run("true", cwd: "/no/such/directory") { _ in }
            XCTFail("进不去的目录按没能起来处理")
        } catch {
            XCTAssertEqual((error as? ProviderChannelError).map { if case .startFailed(.exec, _) = $0 { true } else { false } }, true,
                           "\(error)")
        }
        await shell.close()
    }

    func testFilesRoundTrip() async throws {
        let (shell, _) = try await makeShell()
        let session = try await shell.sftp()
        let home = try await session.realPath(".")
        let directory = home + "/uterm-e2e-\(UUID().uuidString.prefix(8))"
        try await session.createDirectory(directory)
        var payload = Data(count: 8 * 1024 * 1024)
        payload.withUnsafeMutableBytes { raw in
            for index in stride(from: 0, to: raw.count, by: 997) { raw[index] = UInt8(truncatingIfNeeded: index) }
        }
        try await session.upload(data: payload, toRemotePath: directory + "/a.bin")
        let listed = try await session.list(path: directory)
        XCTAssertEqual(listed.map(\.name), ["a.bin"])
        let back = try await session.download(remotePath: directory + "/a.bin")
        XCTAssertEqual(SHA256.hash(data: back), SHA256.hash(data: payload))
        let uname = try await session.exec("uname")
        XCTAssertFalse(uname.isEmpty)
        try await session.removeFile(directory + "/a.bin")
        try await session.removeDirectory(directory)
        await session.close()
        await shell.close()
    }
}
