import Foundation
import NIOCore
import Synchronization
import SwiftData
import XCTest
import USSHTestServer
@testable import uTerm

/// 往主机上放任何东西之前都要用户确认（维护者定）：确认中心、会话保持进程的安装、状态栏转接各自守住这一条。
@MainActor
final class RemoteInstallConsentTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private let host = RemoteInstallHost(key: "server:test", name: "测试主机")

    override func setUp() async throws {
        try await super.setUp()
        suite = "RemoteInstallConsentTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func makeCenter() -> RemoteInstallConsentCenter {
        RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: defaults, key: "consent"))
    }

    /// 等确认中心把这一问排上来。
    private func waitForPending(_ center: RemoteInstallConsentCenter,
                                file: StaticString = #filePath, line: UInt = #line) async throws -> RemoteInstallRequest {
        for _ in 0..<200 {
            if let pending = center.pending { return pending }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("没排上确认", file: file, line: line)
        throw CancellationError()
    }

    // MARK: - 确认中心

    func testNobodyToAskMeansNoInstallAndNothingRemembered() async {
        let center = makeCenter()
        let allowed = await center.approve(.sessionHolder, on: host)
        XCTAssertFalse(allowed, "没有界面能弹框时不装")
        XCTAssertNil(center.store.decision(.sessionHolder, on: host), "没问到用户，不记，下次再问")
        XCTAssertNil(center.pending)
    }

    func testUserAnswerIsRememberedPerHostAndItem() async throws {
        let center = makeCenter()
        center.presenterAppeared()
        let asking = Task { await center.approve(.agentStatusLine, on: self.host) }
        let request = try await waitForPending(center)
        XCTAssertEqual(request.item, .agentStatusLine)
        XCTAssertEqual(request.host, host)
        center.resolve(true, for: request)
        let allowed = await asking.value
        XCTAssertTrue(allowed)
        XCTAssertNil(center.pending)

        // 记住了：再问不弹。
        let again = await center.approve(.agentStatusLine, on: host)
        XCTAssertTrue(again)
        XCTAssertNil(center.pending)
        // 另一样东西、另一台主机各问各的。
        XCTAssertNil(center.store.decision(.sessionHolder, on: host))
        XCTAssertNil(center.store.decision(.agentStatusLine, on: RemoteInstallHost(key: "server:other", name: "别的")))
    }

    func testDeclineIsRememberedToo() async throws {
        let center = makeCenter()
        center.presenterAppeared()
        let asking = Task { await center.approve(.sessionHolder, on: self.host) }
        center.resolve(false, for: try await waitForPending(center))
        let allowed = await asking.value
        XCTAssertFalse(allowed)
        XCTAssertEqual(center.store.decision(.sessionHolder, on: host), false)
        let again = await center.approve(.sessionHolder, on: host)
        XCTAssertFalse(again, "拒绝过的不再问")
        XCTAssertNil(center.pending)

        center.store.forget(host)
        XCTAssertNil(center.store.decision(.sessionHolder, on: host), "忘掉之后重新问")
    }

    func testSameQuestionFromSeveralPlacesIsAskedOnce() async throws {
        let center = makeCenter()
        center.presenterAppeared()
        let first = Task { await center.approve(.sessionHolder, on: self.host) }
        let request = try await waitForPending(center)
        let second = Task { await center.approve(.sessionHolder, on: self.host) }
        let other = Task { await center.approve(.agentStatusLine, on: self.host) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(center.pending?.id, request.id, "同一问并在一起，别的排在后面")

        center.resolve(true, for: request)
        let answers = await [first.value, second.value]
        XCTAssertEqual(answers, [true, true])
        let next = try await waitForPending(center)
        XCTAssertEqual(next.item, .agentStatusLine, "下一问接着弹")
        center.resolve(false, for: next)
        let otherAnswer = await other.value
        XCTAssertFalse(otherAnswer)
    }

    func testCancelledAskIsWithdrawnWithoutRemembering() async throws {
        let center = makeCenter()
        center.presenterAppeared()
        let asking = Task { await center.approve(.sessionHolder, on: self.host) }
        _ = try await waitForPending(center)
        asking.cancel()
        let allowed = await asking.value
        XCTAssertFalse(allowed)
        for _ in 0..<200 where center.pending != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(center.pending, "没人在等了，弹框撤掉")
        XCTAssertNil(center.store.decision(.sessionHolder, on: host))
    }

    func testPresentHandlerGetsEachQuestionOnce() async throws {
        let center = makeCenter()
        var shown: [RemoteInstallRequest] = []
        center.presentHandler = { shown.append($0) }
        let asking = Task { await center.approve(.sessionHolder, on: self.host) }
        let request = try await waitForPending(center)
        let joining = Task { await center.approve(.sessionHolder, on: self.host) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(shown.map(\.id), [request.id], "并进来的那一处不再弹一次")
        center.resolve(true, for: request)
        let answers = await [asking.value, joining.value]
        XCTAssertEqual(answers, [true, true])
    }

    func testLocalMacIsNeverAskedAndUnknownHostGetsNothing() async {
        XCTAssertNil(RemoteInstallHost(.local, name: "本机"))
        let center = makeCenter()
        let local = AgentHistoryConnection.statusLineInstallApproval(host: .local, name: "本机", consent: center)
        let localAllowed = await local?()
        XCTAssertEqual(localAllowed, true, "这台 Mac 自己不用问")
        XCTAssertNil(AgentHistoryConnection.statusLineInstallApproval(host: nil, name: "?", consent: center),
                     "不知道是哪台主机（记不住回答）就不放")
        let id = UUID()
        let server = AgentHistoryConnection.statusLineInstallApproval(host: .server(id), name: "srv", consent: center)
        center.store.record(true, .agentStatusLine, on: .server(id, name: "srv"))
        let serverAllowed = await server?()
        XCTAssertEqual(serverAllowed, true, "已保存的主机按 ID 记回答")
    }

    // MARK: - 设置里的重置

    /// 设置里列出记住的回答（带当时的主机名），逐条重置后那一样重新问，全部重置后都重新问。
    func testSettingsListShowsAndResetsAnswers() async throws {
        let center = makeCenter()
        // 名字都用拉丁字母：中文和拉丁字母谁在前随界面语言变。
        let host = RemoteInstallHost(key: "server:bravo", name: "Bravo")
        let other = RemoteInstallHost(key: "server:alpha", name: "Alpha")
        center.store.record(false, .sessionHolder, on: host)
        center.store.record(true, .agentStatusLine, on: host)
        center.store.record(true, .agentStatusLine, on: other)
        let list = RemoteInstallConsentList(store: center.store)
        XCTAssertEqual(list.entries.map(\.host.name), ["Alpha", "Bravo", "Bravo"], "按主机名排")
        XCTAssertEqual(list.entries.map(\.allowed), [true, false, true])

        let declined = try XCTUnwrap(list.entries.first { $0.item == .sessionHolder })
        list.reset(declined)
        XCTAssertEqual(list.entries.count, 2)
        XCTAssertNil(center.store.decision(.sessionHolder, on: host), "重置之后下次重新问")
        XCTAssertEqual(center.store.decision(.agentStatusLine, on: host), true, "同一台主机的别的回答不动")

        center.presenterAppeared()
        let asking = Task { await center.approve(.sessionHolder, on: host) }
        let request = try await waitForPending(center)
        XCTAssertEqual(request.item, .sessionHolder, "重置过的那一样又会问")
        center.resolve(true, for: request)
        _ = await asking.value

        list.reload()
        XCTAssertEqual(list.entries.count, 3)
        list.resetAll()
        XCTAssertTrue(list.entries.isEmpty)
        XCTAssertNil(center.store.decision(.agentStatusLine, on: other))
    }

    // MARK: - 状态栏转接

    /// 列完会话后：没同意就什么都不往主机上写，起会话的命令不带 --settings；同意了才装。
    func testStatusLineIsInstalledOnlyAfterConsent() async throws {
        for answer in [nil, false, true] as [Bool?] {
            let sftp = await Self.claudeHost()
            let model = AgentHistoryModel(source: ClaudeHistorySource(provider: sftp),
                                          preferredDirectory: "/home/user/projects/demo")
            let asked = AskCounter()
            if let answer {
                model.statusLineInstallApproval = {
                    asked.bump()
                    return answer
                }
            }
            await model.start()
            for _ in 0..<200 where model.hasMore { try await Task.sleep(for: .milliseconds(10)) }
            await model.prepareStatusLines()
            let writes = await sftp.wholeWriteCount
            let dirs = await sftp.createdDirs
            let file = try XCTUnwrap(model.visibleFiles.first)
            let command = try XCTUnwrap(model.resumeCommand(for: file)?.command)
            if answer == true {
                XCTAssertGreaterThan(writes, 0, "同意了才装")
                XCTAssertTrue(command.contains("--settings"))
            } else {
                XCTAssertEqual(writes, 0, "\(String(describing: answer))：没同意不写文件")
                XCTAssertTrue(dirs.isEmpty, "\(String(describing: answer))：没同意不建目录 \(dirs)")
                XCTAssertFalse(command.contains("--settings"))
            }
            XCTAssertEqual(asked.value, answer == nil ? 0 : 1, "一个列表只问一次")
        }
    }

    /// 主机上没有要装状态栏的工具的记录（只有 Codex）：不问。
    func testNoQuestionWhenNothingWouldBeInstalled() async {
        let codex = AgentHistoryFakeSource(tool: .codex, sessions: [
            .init(id: "c-1", projectID: "-p", resumeDirectory: "/p", title: "codex", modifiedAt: Date()),
        ])
        let model = AgentHistoryModel(source: codex, preferredDirectory: nil)
        let asked = AskCounter()
        model.statusLineInstallApproval = {
            asked.bump()
            return true
        }
        await model.start()
        await model.prepareStatusLines()
        XCTAssertEqual(asked.value, 0)
    }

    /// 有一个 Claude Code 项目、一份命令行起的记录的主机。
    private static func claudeHost() async -> MockSFTP {
        let root = "/home/user/.claude/projects", project = "-home-user-projects-demo"
        let session = "11111111-1111-1111-1111-111111111111"
        let data = ClaudeFixture.file([ClaudeFixture.userText("a"), ClaudeFixture.aiTitle("命令行")])
        let sftp = MockSFTP(tree: [
            root: [ClaudeFixture.entry(project, directory: true)],
            "\(root)/\(project)": [ClaudeFixture.entry("\(session).jsonl", size: UInt64(data.count),
                                                       mtime: Date(timeIntervalSince1970: 1))],
        ])
        await sftp.setFile("\(root)/\(project)/\(session).jsonl", data: data, mtime: Date(timeIntervalSince1970: 1))
        return sftp
    }
}

/// 会话保持进程的安装：先只读地看主机，能装才问，同意了才传。
final class HostHolderInstallConsentTests: XCTestCase {
    private final class Recorder: Sendable {
        let commands = Mutex<[String]>([])
        let uname: String
        init(uname: String) { self.uname = uname }
    }

    private func connect(_ recorder: Recorder) async throws -> (ConnectedClient, SSHTestServer) {
        let handler = SSHTestExecHandler { context in
            recorder.commands.withLock { $0.append(context.command) }
            if context.command == "uname -sm" {
                try await context.write(recorder.uname + "\n")
                return .status(0)
            }
            // 安装命令（`head -c <字节数>`）：收够字节，答一行 probe。客户端不发 EOF。
            let expected = Int(context.command.split(separator: " ").drop { $0 != "-c" }.dropFirst().first ?? "") ?? 0
            var received = 0
            for await chunk in context.stdin {
                received += chunk.readableBytes
                if received >= expected { break }
            }
            try await context.write(#"{"version":"\#(HostHolder.version)","protocol":\#(HostHolder.protocolVersion),"survivesLogout":"yes"}"# + "\n")
            return .status(0)
        }
        let server = try await SSHTestServer.start(SSHTestServer.Configuration(authentication: .acceptAnyone, exec: handler))
        let container = try ModelContainer(
            for: KnownHost.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let client = try await SSHClientFactory.connect(
            profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: server.port, jumpHost: nil),
            auth: .password(username: "tester", password: "unused"), jumpHostAuth: nil,
            hostKeyVerifier: HostKeyVerifier(modelContainer: container), hostKeyApprover: { _ in true })
        return (client, server)
    }

    /// 只带一份很小的「二进制」的临时包。
    private func bundleWithBinary() throws -> Bundle {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("holder-consent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let packed = try (Data("fake holder".utf8) as NSData).compressed(using: .lzma) as Data
        try packed.write(to: directory.appendingPathComponent("uterm-holder-linux-amd64.lzma"))
        return try XCTUnwrap(Bundle(url: directory))
    }

    func testDeclinedInstallWritesNothing() async throws {
        let recorder = Recorder(uname: "Linux x86_64")
        let (client, server) = try await connect(recorder)
        defer { Task { await client.close(); await server.stop() } }
        let asked = AskCounter()
        let outcome = await HostHolderInstaller.install(on: client, bundle: try bundleWithBinary()) {
            asked.bump()
            return false
        }
        XCTAssertEqual(outcome, .declined)
        XCTAssertEqual(asked.value, 1)
        XCTAssertEqual(recorder.commands.withLock { $0 }, ["uname -sm"], "不同意就只读了系统信息")
    }

    func testUnsupportedSystemIsNotAskedAndNotMarked() async throws {
        let recorder = Recorder(uname: "Darwin arm64")
        let (client, server) = try await connect(recorder)
        defer { Task { await client.close(); await server.stop() } }
        let asked = AskCounter()
        let outcome = await HostHolderInstaller.install(on: client, bundle: try bundleWithBinary()) {
            asked.bump()
            return true
        }
        guard case .unsupported = outcome else { return XCTFail("应当是用不了：\(outcome)") }
        XCTAssertEqual(asked.value, 0, "装不了的主机不问")
        XCTAssertEqual(recorder.commands.withLock { $0 }, ["uname -sm"], "也不在主机上留标记")
    }

    func testApprovedInstallUploads() async throws {
        let recorder = Recorder(uname: "Linux x86_64")
        let (client, server) = try await connect(recorder)
        defer { Task { await client.close(); await server.stop() } }
        let outcome = await HostHolderInstaller.install(on: client, bundle: try bundleWithBinary()) { true }
        XCTAssertEqual(outcome, .installed)
        let commands = recorder.commands.withLock { $0 }
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands.last, HostHolder.installCommand(byteCount: "fake holder".utf8.count))
    }
}

/// 问了几次（闭包里记、用例里读）。
private final class AskCounter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func bump() { count.withLock { $0 += 1 } }
}
