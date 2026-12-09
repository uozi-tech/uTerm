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

    /// 配对过的 Mac 上本来就装着 uTerm，状态栏转接和本机一样直接放，不问。以前在弹框里点过「不部署」的也不再算数：
    /// 配对的 Mac 没有主机设置页，点了拒绝就找不到地方改回来。
    func testPairedMacIsNeverAskedEvenAfterAnEarlierDecline() async {
        let id = UUID()
        XCTAssertNil(RemoteInstallHost(.pairedMac(id), name: "我的 Mac"))
        let center = makeCenter()
        center.store.record(false, .agentStatusLine, on: RemoteInstallHost(key: AgentHistoryPinHost.pairedMac(id).stored,
                                                                           name: "我的 Mac"))
        let approval = AgentHistoryConnection.statusLineInstallApproval(host: .pairedMac(id), name: "我的 Mac", consent: center)
        let allowed = await approval?()
        XCTAssertEqual(allowed, true, "配对的 Mac 不用问，也不认以前的拒绝")
        XCTAssertNil(center.pending, "没有弹框")
    }

    // MARK: - 拒绝与没问到

    /// 拒绝（要删掉主机上已有的）和没问到（什么都不能动）要分得清。
    func testDecideSeparatesDeclinedFromUnanswered() async throws {
        let center = makeCenter()
        let unanswered = await center.decide(.sessionHolder, on: host)
        XCTAssertNil(unanswered, "没有界面能弹：没问到")
        center.presenterAppeared()
        let asking = Task { await center.decide(.sessionHolder, on: self.host) }
        center.resolve(false, for: try await waitForPending(center))
        let declined = await asking.value
        XCTAssertEqual(declined, false)
        let cancelled = Task { await center.decide(.agentStatusLine, on: self.host) }
        _ = try await waitForPending(center)
        cancelled.cancel()
        let gone = await cancelled.value
        XCTAssertNil(gone, "取消了：没问到")
    }

    // MARK: - 主机设置

    /// 主机表单：打开时读出这台主机的选择，保存时只写改过的项，「安装前询问」= 忘掉；删主机时一起忘掉。
    func testHostFormLoadsSavesAndDeleteForgets() throws {
        let store = RemoteInstallConsentStore(defaults: defaults, key: "consent")
        let container = try ModelContainer(for: ServerProfile.self, ServerGroup.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = ModelContext(container)
        let profile = ServerProfile()
        profile.name = "web"
        profile.host = "web.example"
        profile.username = "root"
        context.insert(profile)
        try context.save()
        let consentHost = RemoteInstallHost.server(profile.id, name: "web")
        store.record(true, .agentStatusLine, on: consentHost)

        let keychain = KeychainStore(service: "com.uozi.uTerm.tests.installconsent")
        let original = HostDraft(from: profile, keychain: keychain, consentStore: store)
        XCTAssertEqual(original.installDecision(.agentStatusLine), .allow)
        XCTAssertEqual(original.installDecision(.sessionHolder), .ask)

        var edited = original
        edited.installDecisions[.sessionHolder] = .deny
        edited.installDecisions[.agentStatusLine] = .ask
        // 表单开着时在别处答过另一项：没改过的不能被写回旧值。
        try edited.save(original: original, to: profile, context: context, keychain: keychain, consentStore: store)
        XCTAssertEqual(store.decision(.sessionHolder, on: consentHost), false)
        XCTAssertNil(store.decision(.agentStatusLine, on: consentHost), "改回「安装前询问」= 下次重新问")

        ServerProfileStore(context: context).delete(profile, keychain: keychain, consentStore: store)
        XCTAssertNil(store.decision(.sessionHolder, on: consentHost), "删主机时一起忘掉")
    }

    func testUntouchedChoiceIsNotRewritten() throws {
        let store = RemoteInstallConsentStore(defaults: defaults, key: "consent")
        let container = try ModelContainer(for: ServerProfile.self, ServerGroup.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = ModelContext(container)
        let profile = ServerProfile()
        profile.host = "db.example"
        profile.username = "root"
        context.insert(profile)
        try context.save()
        let keychain = KeychainStore(service: "com.uozi.uTerm.tests.installconsent")
        let original = HostDraft(from: profile, keychain: keychain, consentStore: store)
        var edited = original
        edited.name = "db"
        // 表单开着时用户在弹框里答了：保存表单不能把它冲掉。
        let consentHost = RemoteInstallHost.server(profile.id, name: "db")
        store.record(true, .sessionHolder, on: consentHost)
        try edited.save(original: original, to: profile, context: context, keychain: keychain, consentStore: store)
        XCTAssertEqual(store.decision(.sessionHolder, on: consentHost), true)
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

    /// 拒绝了：加确认之前装过的状态栏转接从主机上删掉；没问到（nil）时什么都不动。
    func testDeclinedStatusLineIsRemovedAndUnansweredIsLeftAlone() async throws {
        let home = "/home/user"
        let settings = AgentStatusLineBridge.settingsPath(.claude, home: home)
        let script = AgentStatusLineBridge.scriptPath(home: home)
        for answer in [nil, false] as [Bool?] {
            let sftp = await Self.claudeHost()
            await sftp.setFile(settings, data: Data("{}".utf8), mtime: Date())
            await sftp.setFile(script, data: Data("#!/bin/sh".utf8), mtime: Date())
            let model = AgentHistoryModel(source: ClaudeHistorySource(provider: sftp),
                                          preferredDirectory: "/home/user/projects/demo")
            model.statusLineInstallApproval = { answer }
            await model.start()
            for _ in 0..<200 where model.hasMore { try await Task.sleep(for: .milliseconds(10)) }
            await model.prepareStatusLines()
            let removed = await sftp.removedFiles
            if answer == false {
                XCTAssertTrue(removed.contains(settings), "拒绝了：删掉已有的配置 \(removed)")
            } else {
                XCTAssertTrue(removed.isEmpty, "没问到：不动主机上的东西 \(removed)")
            }
            let writes = await sftp.wholeWriteCount
            XCTAssertEqual(writes, 0)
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

/// 会话保持进程在第一次接入前看用户的选择：拒绝过的不用、删掉；装着却没问过的补问；没装的等真要装时再问。
/// 主机是进程内测试服务端：exec 记下命令，「装没装」按开关答，接入命令按「没装」（127）答，shell 是回显（普通连接）。
final class HostHolderConsentFlowTests: XCTestCase {
    private final class Host: Sendable {
        let installed: Bool
        let commands = Mutex<[String]>([])
        init(installed: Bool) { self.installed = installed }
        func ran(_ fragment: String) -> Bool { commands.withLock { $0.contains { $0.contains(fragment) } } }
    }

    private final class Asks: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func bump() { count.withLock { $0 += 1 } }
    }

    private func connect(_ host: Host, consent: HostHolderConsent) async throws -> (PersistentSSHConnection, SSHTestServer) {
        let handler = SSHTestExecHandler { context in
            host.commands.withLock { $0.append(context.command) }
            if context.command == HostHolder.installedCommand {
                try await context.write(host.installed ? "yes\n" : "no\n")
                return .status(0)
            }
            if context.command == "uname -sm" {
                try await context.write("Darwin arm64\n")
                return .status(0)
            }
            if context.command.contains(" attach ") { return .status(HostHolder.ExitCode.notInstalled) }
            return .status(0)
        }
        let server = try await SSHTestServer.start(SSHTestServer.Configuration(authentication: .acceptAnyone, exec: handler))
        let container = try ModelContainer(
            for: KnownHost.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let backend = PersistentSSHConnection(
            profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: server.port, jumpHost: nil),
            auth: .password(username: "tester", password: "x"), jumpHostAuth: nil, installConsent: consent,
            hostKeyVerifier: HostKeyVerifier(modelContainer: container), hostKeyApprover: { _ in true })
        try await backend.connect()
        return (backend, server)
    }

    func testDeclinedHostUsesPlainConnectionAndRemovesTheHolder() async throws {
        let host = Host(installed: true)
        let (backend, server) = try await connect(host, consent: .denied)
        XCTAssertTrue(host.ran(HostHolder.uninstallCommand), "拒绝过：删掉主机上的保持进程")
        XCTAssertFalse(host.ran(" attach "), "不用保持进程")
        _ = try await server.waitForEvents(timeout: .seconds(10)) { $0.shellRequests == 1 }   // 走普通连接（shell 在后台开）
        await backend.close()
        await server.stop()
    }

    func testInstalledButNeverAskedIsAskedOnceAndDeclineRemovesIt() async throws {
        let host = Host(installed: true)
        let asks = Asks()
        let consent = HostHolderConsent(saved: { nil }, ask: { asks.bump(); return false })
        let (backend, server) = try await connect(host, consent: consent)
        XCTAssertEqual(asks.value, 1, "加确认之前装的：补问一次")
        XCTAssertTrue(host.ran(HostHolder.uninstallCommand))
        XCTAssertFalse(host.ran(" attach "))
        _ = try await server.waitForEvents(timeout: .seconds(10)) { $0.shellRequests == 1 }
        await backend.close()
        await server.stop()
    }

    /// 没问到（等回答时关了标签、弹框没弹出来）不是拒绝：主机上装着的不能删，这一次走普通连接。
    /// 之前「没问到」被当成拒绝：几个会话同时在等确认时关掉一个，就把主机上的保持进程删了。
    func testUnansweredAskLeavesTheInstalledHolderAlone() async throws {
        let host = Host(installed: true)
        let asks = Asks()
        let consent = HostHolderConsent(saved: { nil }, ask: { asks.bump(); return nil })
        let (backend, server) = try await connect(host, consent: consent)
        XCTAssertEqual(asks.value, 1)
        XCTAssertFalse(host.ran(HostHolder.uninstallCommand), "没问到不能删主机上的东西")
        XCTAssertFalse(host.ran(" attach "), "没同意就不用保持进程")
        _ = try await server.waitForEvents(timeout: .seconds(10)) { $0.shellRequests == 1 }
        await backend.close()
        await server.stop()
    }

    func testNotInstalledAndNeverAskedIsNotAskedUpFront() async throws {
        let host = Host(installed: false)
        let asks = Asks()
        let consent = HostHolderConsent(saved: { nil }, ask: { asks.bump(); return true })
        let (backend, server) = try await connect(host, consent: consent)
        // 没装：照常去接入（127）→ 要装时先只读看系统；这台用不了（Darwin），所以一次都不问、什么都不写。
        XCTAssertTrue(host.ran(" attach "))
        XCTAssertEqual(asks.value, 0, "装不了的主机不问")
        XCTAssertFalse(host.ran(HostHolder.uninstallCommand))
        XCTAssertFalse(host.ran("mkdir -p"), "不在主机上留东西")
        _ = try await server.waitForEvents(timeout: .seconds(10)) { $0.shellRequests == 1 }
        await backend.close()
        await server.stop()
    }
}
