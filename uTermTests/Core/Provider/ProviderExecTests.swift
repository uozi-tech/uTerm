import Foundation
import NIOCore
import XCTest
@testable import uTerm
@testable import USSHKit

/// `exec-v1`（协议第 12 节）的客户端。
final class ProviderExecTests: XCTestCase {

    private func output(_ source: UInt8, _ text: String) -> Data {
        Data([source]) + Data(text.utf8)
    }

    private final class Chunks: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ProviderExecOutput] = []
        func add(_ item: ProviderExecOutput) { lock.withLock { items.append(item) } }
        var all: [ProviderExecOutput] { lock.withLock { items } }
    }

    func testRunSendsStartAndSeparatesStreamsAndReturnsExitCode() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        let chunks = Chunks()
        async let status = exec.run("ls -la", cwd: "/tmp") { chunks.add($0) }
        let start = await socket.expect("start")
        XCTAssertEqual(start["protocol"] as? Int, 1)
        XCTAssertEqual(start["command"] as? String, "ls -la")
        XCTAssertEqual(start["cwd"] as? String, "/tmp")
        XCTAssertEqual(start["stdin"] as? Bool, false)
        socket.feed(json: ["t": "hello"])
        socket.feed(output(1, "out"))
        socket.feed(output(2, "err"))
        socket.feed(json: ["t": "exit", "code": 3])
        socket.finish(code: 1000)
        let result = try await status
        XCTAssertEqual(result, .exited(3))
        XCTAssertEqual(chunks.all, [.stdout(Data("out".utf8)), .stderr(Data("err".utf8))])
    }

    func testKilledBySignal() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        async let status = exec.run("sleep 100") { _ in }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(json: ["t": "exit", "signal": "KILL"])
        let result = try await status
        XCTAssertEqual(result, .signaled(SSHExitSignal(name: "KILL", coreDumped: false, message: "")))
    }

    func testStdinIsSentInOrderThenEOF() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        async let status = exec.run("cat", stdin: Data("secret".utf8)) { _ in }
        let start = await socket.expect("start")
        XCTAssertEqual(start["stdin"] as? Bool, true)
        socket.feed(json: ["t": "hello"])
        let data = await socket.next()
        let eof = await socket.next()
        XCTAssertEqual(data.binary, Data("secret".utf8))
        XCTAssertEqual(eof.textFields?.type, "eof")
        socket.feed(json: ["t": "exit", "code": 0])
        let result = try await status
        XCTAssertEqual(result, .exited(0))
    }

    func testCancelSendsTermAndDisconnects() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        let running = Task { try await exec.run("tail -f /var/log/syslog") { _ in } }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(output(1, "line"))
        running.cancel()
        let signal = await socket.expect("signal")
        XCTAssertEqual(signal["name"] as? String, "TERM")
        try await within { await socket.waitClosed() }
        do {
            // 取消之后 `exitStatus()` 也要回来（以前读输出的迭代被取消后它永远等着，这条用例挂住整套测试）。
            _ = try await within { try await running.value }
            XCTFail("应当抛取消")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testExecFailedBeforeHelloIsReportedNotRetried() async throws {
        let socket = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.socket(socket)])
        let exec = ProviderExec(opener: opener)
        async let status = exec.run("nope") { _ in }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "unavailable", "code": "exec_failed", "message": "no shell"])
        socket.finish(code: 4500)
        do {
            _ = try await status
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .startFailed(.exec, detail: "no shell"))
        }
        XCTAssertEqual(opener.openCount, 1)
    }

    func testConnectionLostAfterStartBeforeHelloIsNotRetried() async throws {
        // `start` 已经发出去了：`hello` 可能只是丢在路上，命令也许已经在跑。再发一遍等于跑两次。
        for code in [nil, 4408, 4502, 1001] as [Int?] {
            let socket = ProviderChannelFakeSocket()
            let opener = ProviderChannelFakeOpener([.socket(socket), .socket(ProviderChannelFakeSocket())])
            let exec = ProviderExec(opener: opener)
            async let status = exec.run("rm -rf build") { _ in }
            _ = await socket.expect("start")
            if code == 4408 { socket.feed(json: ["t": "unavailable", "code": "client_timeout", "cause": "lifetime"]) }
            socket.finish(code: code)
            do {
                _ = try await status
                XCTFail("关闭码 \(String(describing: code)) 应当失败")
            } catch {
                XCTAssertEqual(error as? ProviderChannelError, .outcomeUnknown, "关闭码 \(String(describing: code))")
                XCTAssertTrue(SSHTransportFailure.isTransportFailure(error))
            }
            XCTAssertEqual(opener.openCount, 1, "关闭码 \(String(describing: code)) 不该重发命令")
        }
    }

    func testCredentialRejectedAfterStartRetriesOnce() async throws {
        // 4401：服务端明确说凭据不对，命令没起来，续了再发是安全的。
        let first = ProviderChannelFakeSocket()
        let second = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.socket(first), .socket(second)])
        let exec = ProviderExec(opener: opener)
        async let status = exec.run("true") { _ in }
        _ = await first.expect("start")
        first.finish(code: 4401)
        _ = await second.expect("start")
        second.feed(json: ["t": "hello"])
        second.feed(json: ["t": "exit", "code": 0])
        let result = try await status
        XCTAssertEqual(result, .exited(0))
        XCTAssertEqual(opener.renewCount, 1)
    }

    func testCredentialRejectedAtHandshakeRenewsOnceAndRetries() async throws {
        let socket = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.refuse(401), .socket(socket)])
        let exec = ProviderExec(opener: opener)
        async let status = exec.run("true") { _ in }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(json: ["t": "exit", "code": 0])
        let result = try await status
        XCTAssertEqual(result, .exited(0))
        XCTAssertEqual(opener.renewCount, 1)
        XCTAssertEqual(opener.openCount, 2)
    }

    func testDisconnectAfterStartIsNotRetried() async throws {
        let socket = ProviderChannelFakeSocket()
        let opener = ProviderChannelFakeOpener([.socket(socket)])
        let exec = ProviderExec(opener: opener)
        async let status = exec.run("make") { _ in }
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.finish(code: nil)
        do {
            _ = try await status
            XCTFail("应当失败")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .disconnected)
            XCTAssertTrue(SSHTransportFailure.isTransportFailure(error))
        }
        XCTAssertEqual(opener.openCount, 1, "命令起来之后断了不重发：再发一遍等于跑两次")
    }

    // MARK: - 与 SSH 同样的契约

    func testExecMergesOutputAndThrowsOnNonZeroExitLikeSSH() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        async let text = exec.exec("false")
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(output(1, "a"))
        socket.feed(output(2, "b"))
        socket.feed(json: ["t": "exit", "code": 1])
        do {
            _ = try await text
            XCTFail("非零退出应当抛错")
        } catch SSHCommandError.nonZeroExit(let status, let collected) {
            XCTAssertEqual(status, .exited(1))
            XCTAssertEqual(String(buffer: collected), "ab")
        }
    }

    func testExecReturnsMergedOutputOnSuccess() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        async let text = exec.exec("echo")
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(output(1, "hello "))
        socket.feed(output(2, "world"))
        socket.feed(json: ["t": "exit", "code": 0])
        let result = try await text
        XCTAssertEqual(result, "hello world")
    }

    func testExecOutputLimitTerminatesCommand() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        async let text = exec.exec("yes")
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(Data([1]) + Data(repeating: 0x79, count: 40_000))
        socket.feed(Data([1]) + Data(repeating: 0x79, count: 40_000))
        do {
            _ = try await text
            XCTFail("应当超限")
        } catch SSHCommandError.outputTooLarge(let limit) {
            XCTAssertEqual(limit, 64_000)
        }
        let signal = await socket.expect("signal")
        XCTAssertEqual(signal["name"] as? String, "TERM")
    }

    func testExecStreamingThrowsNonZeroExitAfterDeliveringOutput() async throws {
        let socket = ProviderChannelFakeSocket()
        let exec = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket)]))
        let chunks = Chunks()
        async let done: Void = exec.execStreaming("grep x", onOutput: { chunks.add(.stdout($0)) })
        _ = await socket.expect("start")
        socket.feed(json: ["t": "hello"])
        socket.feed(output(2, "warn"))
        socket.feed(json: ["t": "exit", "code": 2])
        do {
            try await done
            XCTFail("应当抛错")
        } catch SSHCommandError.nonZeroExit(let status, let collected) {
            XCTAssertEqual(status, .exited(2))
            XCTAssertEqual(collected.readableBytes, 0)
        }
        XCTAssertEqual(chunks.all, [.stdout(Data("warn".utf8))])
    }

    func testCommandTooLongIsRejectedLocally() async {
        let opener = ProviderChannelFakeOpener()
        let exec = ProviderExec(opener: opener)
        do {
            _ = try await exec.exec(String(repeating: "x", count: (1 << 20) + 1))
            XCTFail("应当拒绝")
        } catch {
            XCTAssertEqual(error as? ProviderChannelError, .commandTooLong)
        }
        XCTAssertEqual(opener.openCount, 0)
    }

    func testStartWithSudoSendsSudoFlagAndOmitsItByDefault() async throws {
        let socket1 = ProviderChannelFakeSocket()
        let exec1 = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket1)]))
        async let call1 = exec1.start("id", sudo: true)
        let start1 = await socket1.expect("start")
        XCTAssertEqual(start1["sudo"] as? Bool, true)
        socket1.feed(json: ["t": "hello"])
        _ = try await call1

        let socket2 = ProviderChannelFakeSocket()
        let exec2 = ProviderExec(opener: ProviderChannelFakeOpener([.socket(socket2)]))
        async let call2 = exec2.start("id")
        let start2 = await socket2.expect("start")
        XCTAssertNil(start2["sudo"], "默认不带 sudo 字段以保持线上兼容")
        socket2.feed(json: ["t": "hello"])
        _ = try await call2
    }
}
