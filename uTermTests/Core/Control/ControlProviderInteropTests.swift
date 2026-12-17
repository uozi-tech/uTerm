import CryptoKit
import Darwin
import SwiftData
import XCTest
@testable import uTerm

/// 命令行对着参考 Provider（`provider-testserver/`）端到端走一遍：真的设备授权、目录、`ProviderShell`、连接池的
/// 生产建连（`ControlConnectionPool.Connector.live`），从 `ControlHandler` 进去。
///
/// 默认跳过。配置同 `ProviderChannelInteropTests`：`TEST_RUNNER_UTERM_PROVIDER_E2E`（xcodebuild 去掉 `TEST_RUNNER_`
/// 前缀）交来 `{"mode": "gateway", "base": "http://127.0.0.1:…"}`；Provider 要开着 `-auto-approve`，最好再给 `-home`
/// 一个临时目录（用例在它的主目录下建、删文件）。
///
/// `mac …` 的那一组断言（`MacFileChecks`）对两种后端各跑一遍：配对过的 Mac（进程内的 `RemoteFileService`，不跳过）
/// 与 Provider 的目标（`ControlProviderFiles`，要参考 Provider）。
@MainActor
final class ControlProviderInteropTests: XCTestCase {
    private struct Config: Decodable {
        var mode: String
        var base: String
    }

    private struct StubKeychain: KeychainReading {
        func load(profileID: UUID, kind: SecretKind) throws -> String? { kind == .password ? "pw" : nil }
    }

    /// `--mac` 只认一个名字，交出给定的文件通道。
    private final class OneMac: ControlRemoteMacs {
        let session: ControlMacSession
        init(_ session: ControlMacSession) { self.session = session }
        func snapshots(session: UUID?) -> [ControlMacSnapshot] { [] }
        func provider(for needle: String, session: UUID?) async throws(ControlFailure) -> ControlMacSession {
            guard needle == self.session.name else { throw ControlFailure(code: .host_not_found, message: needle) }
            return self.session
        }
        func finished(_ session: ControlMacSession) {}
        func release(_ needle: String?) -> Int { 0 }
    }

    private struct Rig {
        let handler: ControlHandler
        let directory: ProviderDirectory
        let pool: ControlConnectionPool
        let container: ModelContainer
        let registry: TerminalSessionRegistry
        /// 参考 Provider 里终端、文件、命令都有的那个目标的名字。
        let shellName: String
    }

    /// 窗口那头开出来的窗格（用例结束时放掉）。
    private final class Panes: @unchecked Sendable {
        var items: [PaneModel] = []
    }

    private func makeRig(macs: (any ControlRemoteMacs)? = nil) async throws -> Rig {
        let raw = ProcessInfo.processInfo.environment["UTERM_PROVIDER_E2E"] ?? ""
        try XCTSkipIf(raw.isEmpty, "没有在跑的参考 Provider（UTERM_PROVIDER_E2E）")
        let config = try JSONDecoder().decode(Config.self, from: Data(raw.utf8))
        let endpoint = try XCTUnwrap(ProviderEndpoint(config.base, allowsLoopbackHTTP: true), config.base)
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let transport = ProviderURLSessionTransport()
        let info = ProviderClientInfo(deviceName: "cli-e2e", platform: "macos", appVersion: "0.0.0")
        let flow = try await ProviderAuthorization.begin(endpoint: endpoint, client: info, store: store, transport: transport,
                                                         preferEnclave: false)
        _ = try await within(30) { try await flow.waitForApproval() }
        let suite = "control-provider-e2e-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("control-provider-e2e-\(UUID().uuidString)"))
        let directory = ProviderDirectory(store: store, cache: cache, transport: transport, defaults: defaults,
                                          authenticator: nil)
        await directory.refresh(force: true)
        let shell = try XCTUnwrap(directory.sections.flatMap(\.rows).first {
            $0.target.has(.terminal) && $0.target.has(.files) && $0.target.has(.exec)
        }, "参考 Provider 应当有一台终端、文件、命令都有的目标")
        let container = try ModelContainer(
            for: ServerProfile.self, KnownHost.self, QuickCommand.self, QuickCommandRun.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        let pool = ControlConnectionPool()
        let registry = TerminalSessionRegistry()
        let handler = ControlHandler(settings: settings, modelContainer: container, forwardingCoordinator: ForwardingCoordinator(),
                                     pool: pool, registry: registry, macs: macs,
                                     providers: ControlProviders(directory: directory,
                                                                 enrollment: ProviderEnrollment(directory: directory)))
        HostConnectionSpec.keychainOverride = StubKeychain()
        addTeardownBlock {
            await pool.disconnectAll()
            await MainActor.run { HostConnectionSpec.keychainOverride = nil }
        }
        return Rig(handler: handler, directory: directory, pool: pool, container: container, registry: registry,
                   shellName: shell.target.name)
    }

    private func call(_ rig: Rig, _ action: ControlAction, host: String? = nil,
                      _ configure: (inout ControlRequest) -> Void = { _ in }) async -> ControlResponse {
        var request = ControlRequest(id: UUID().uuidString, action: action, host: host)
        configure(&request)
        return await rig.handler.handle(request)
    }

    private func transfer(_ rig: Rig, _ request: ControlRequest, fd: Int32) async -> ControlResponse {
        let context = ControlRequestContext(fileDescriptors: [fd])
        let response = await ControlRequestContext.$current.withValue(context) { await rig.handler.handle(request) }
        context.closeUntaken()
        return response
    }

    // MARK: - hosts / run / run-many

    func testHostsRunAndRunManyMixedWithAnSSHHost() async throws {
        let rig = try await makeRig()
        let profile = ServerProfile()
        profile.name = "dead-ssh"
        profile.host = "127.0.0.1"
        profile.port = 1   // 没人听：SSH 那台一定连不上
        profile.username = "nobody"
        profile.authMethod = .password
        rig.container.mainContext.insert(profile)
        try rig.container.mainContext.save()

        let hosts = await call(rig, .hosts)
        XCTAssertTrue(hosts.ok, hosts.message)
        let listed = try XCTUnwrap(hosts.hosts)
        XCTAssertEqual(listed.first?.name, "dead-ssh")
        let shell = try XCTUnwrap(listed.first { $0.name == rig.shellName })
        XCTAssertEqual(shell.kind, "provider")
        XCTAssertEqual(shell.available, true)
        XCTAssertTrue(listed.contains { $0.kind == "provider" && $0.available == false }, "不可用的目标也列出来，带原因")

        let run = await call(rig, .run, host: rig.shellName) { $0.command = "echo hi; echo oops >&2; exit 3" }
        XCTAssertTrue(run.ok, run.message)
        XCTAssertEqual(run.result?.exitCode, 3)
        XCTAssertTrue(run.result?.output.contains("hi") == true && run.result?.output.contains("oops") == true,
                      run.result?.output ?? "")

        let mixed = await call(rig, .runMany) {
            $0.hosts = ["dead-ssh", rig.shellName]
            $0.command = "echo mixed"
        }
        XCTAssertEqual(mixed.code, ControlErrorCode.run_partial_failure.rawValue, mixed.message)
        XCTAssertEqual(mixed.results?.map(\.host), ["dead-ssh", rig.shellName])
        XCTAssertEqual(mixed.results?.first?.errorCode, ControlErrorCode.connect_failed.rawValue)
        XCTAssertEqual(mixed.results?.last?.output, "mixed")
        XCTAssertEqual(mixed.results?.last?.exitCode, 0)
    }

    func testTimeoutKillsTheWholeProcessGroup() async throws {
        let rig = try await makeRig()
        let marker = Int.random(in: 30_000..<40_000)
        let stuck = await call(rig, .run, host: rig.shellName) {
            // 后台再起一个：进程组里的都要收掉。
            $0.command = "sleep \(marker) & echo started; sleep \(marker + 1)"
            $0.timeoutSeconds = 2
        }
        XCTAssertEqual(stuck.code, ControlErrorCode.command_timeout.rawValue, stuck.message)
        XCTAssertEqual(stuck.results?.first?.killed, true)
        XCTAssertEqual(stuck.results?.first?.output, "started")

        let check = await call(rig, .run, host: rig.shellName) {
            $0.command = "pgrep -f 'sleep (\(marker)|\(marker + 1))' || echo none"
        }
        XCTAssertEqual(check.result?.output, "none", "超时之后进程组里一个都不剩")
    }

    /// 等到 `check` 成立（每次都是一条真的命令），最多 `seconds` 秒。
    private func eventually(_ seconds: Double = 15, _ check: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    func testCancelledRunStopsTheCommandOnTheTarget() async throws {
        let rig = try await makeRig()
        let marker = Int.random(in: 40_000..<50_000)
        func running() async -> Bool {
            let probe = await call(rig, .run, host: rig.shellName) {
                $0.command = "pgrep -f 'sleep \(marker)' >/dev/null && echo yes || echo no"
            }
            return probe.result?.output == "yes"
        }
        // 客户端断开时 `ControlServer` 取消处理它的任务：这里直接取消。
        let task = Task { await call(rig, .run, host: rig.shellName) {
            $0.command = "sleep \(marker)"
            $0.timeoutSeconds = 600
        } }
        let started = await eventually { await running() }
        XCTAssertTrue(started, "命令应当已经在目标上跑起来")
        task.cancel()
        _ = await task.value
        let stopped = await eventually { await !running() }
        XCTAssertTrue(stopped, "取消之后目标上的命令要真的没了")
    }

    // MARK: - terminal open / wait / read / send

    func testTerminalOpenWaitReadAndSendThroughAProviderPane() async throws {
        let rig = try await makeRig()
        let panes = Panes()
        let directory = rig.directory
        let registry = rig.registry
        // 窗口那头：和终端窗口里一样的窗格，按主机编号连 Provider 的目标。
        registry.openTerminal = { hostID in
            let pane = PaneModel(serverProfileID: hostID)
            pane.registrar = TerminalSessionRegistrar(registry: registry, windowID: UUID(),
                                                      windowKind: TerminalWindowKind.workspace)
            panes.items.append(pane)
            Task { await pane.connect(provider: directory) }
            return pane.id
        }
        addTeardownBlock { await MainActor.run { panes.items.forEach { $0.dispose() } } }

        let opened = await call(rig, .terminalOpen, host: rig.shellName) { $0.command = "echo opened-$((20+22)); exit 7" }
        XCTAssertTrue(opened.ok, opened.message)
        let terminal = try XCTUnwrap(opened.terminals?.first?.id, opened.message)
        XCTAssertEqual(panes.items.first?.serverProfileID,
                       rig.directory.sections.flatMap(\.rows).first { $0.target.name == rig.shellName }?.hostID,
                       "窗口那头拿到的是目标的主机编号")

        let waited = await call(rig, .terminalWait) {
            $0.terminal = terminal
            $0.waitSeconds = 30
        }
        XCTAssertEqual(waited.run?.state, "finished", waited.message)
        XCTAssertEqual(waited.run?.exitCode, 7)
        XCTAssertTrue(waited.run?.output?.contains("opened-42") == true, waited.run?.output ?? "")

        let read = await call(rig, .terminalRead) { $0.terminal = terminal }
        XCTAssertTrue(read.screen?.lines.contains { $0.contains("opened-42") } == true, "\(read.screen?.lines ?? [])")
        // 2026-12-17 用户截图：包在命令前后的 printf 标记露在屏幕上（对面的 PTY 按 80 列起，本端屏幕是 120 列，回显对不上）。
        XCTAssertFalse(read.screen?.lines.contains { $0.contains("6973") || $0.contains("printf") } == true,
                       "屏幕上只该有命令本身：\(read.screen?.lines ?? [])")

        let sent = await call(rig, .terminalSend) {
            $0.terminal = terminal
            $0.text = "echo sent-$((1+1))"
            $0.enter = true
        }
        XCTAssertTrue(sent.ok, sent.message)
        let echoed = await eventually {
            let screen = await call(rig, .terminalRead) { $0.terminal = terminal }
            return screen.screen?.lines.contains { $0.contains("sent-2") && !$0.contains("$((") } == true
        }
        XCTAssertTrue(echoed, "注入的命令在 Provider 的终端里跑了")
    }

    // MARK: - sftp

    func testSFTPListsAndMovesABigFileInParallelWithResume() async throws {
        let rig = try await makeRig()
        let name = "cli-e2e-\(UUID().uuidString.prefix(8)).bin"
        let size = 24 << 20
        var payload = Data(count: size)
        payload.withUnsafeMutableBytes { raw in
            for index in stride(from: 0, to: raw.count, by: 4093) { raw[index] = UInt8(truncatingIfNeeded: index / 7) }
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try payload.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }

        let upload = open(local.path, O_RDONLY)
        let put = await transfer(rig, ControlRequest(id: "put", action: .sftpPut, host: rig.shellName, path: name, parallel: 8),
                                 fd: upload)
        XCTAssertTrue(put.ok, put.message)
        XCTAssertEqual(put.transfer?.totalBytes, Int64(size))
        XCTAssertEqual(put.transfer?.channels, ProviderHostRoute.maxSFTPChannels, "按协议保证的路数收敛")

        let ls = await call(rig, .sftpLs, host: rig.shellName)
        XCTAssertTrue(ls.entries?.contains { $0.name == name } == true, ls.message)

        let back = local.appendingPathExtension("back")
        defer { try? FileManager.default.removeItem(at: back) }
        let download = open(back.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        let get = await transfer(rig, ControlRequest(id: "get", action: .sftpGet, host: rig.shellName, path: name, parallel: 4),
                                 fd: download)
        XCTAssertTrue(get.ok, get.message)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: back)), SHA256.hash(data: payload))

        // 续传：后一半弄坏，只补那一段。
        let half = size / 2
        let handle = try FileHandle(forWritingTo: back)
        try handle.seek(toOffset: UInt64(half))
        try handle.write(contentsOf: Data(count: size - half))
        try handle.close()
        let again = open(back.path, O_RDWR)
        let resumed = await transfer(rig, ControlRequest(id: "resume", action: .sftpGet, host: rig.shellName, path: name,
                                                         ranges: [ControlByteRange(offset: Int64(half), length: Int64(size - half))],
                                                         parallel: 4), fd: again)
        XCTAssertTrue(resumed.ok, resumed.message)
        XCTAssertEqual(resumed.transfer?.bytes, Int64(size - half))
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: back)), SHA256.hash(data: payload))

        let removed = await call(rig, .sftpRm, host: rig.shellName) { $0.path = name }
        XCTAssertTrue(removed.ok, removed.message)
    }

    // MARK: - mac …（两种后端同一组断言）

    func testMacActionsOnAProviderTarget() async throws {
        let probe = try await makeRig()
        let target = try XCTUnwrap(probe.handler.providerHosts(probe.handler.dependencies!).first { $0.name == probe.shellName })
        let session = try await probe.handler.providerMacSession(target, probe.handler.dependencies!)
        let rig = try await makeRig(macs: OneMac(session))
        try await MacFileChecks(handler: rig.handler, mac: session.name,
                                root: "~/mac-e2e-\(UUID().uuidString.prefix(8))").run()
    }

    func testMacActionsOnAPairedMac() async throws {
        let container = try ModelContainer(for: ServerProfile.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true,
                                                                                                        cloudKitDatabase: .none))
        let suite = "control-paired-e2e-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = ControlSettings(defaults: defaults)
        settings.isEnabled = true
        settings.allowMutations = true
        // 被控端那一份，在进程里直接跑（配对过的 Mac 上辅助程序做的就是它）。
        let provider = RemoteMacFileProvider(send: { request, body, _ in
            let packed = RemoteFileCodec.packRequest(request, body: body, compress: false)
            let (reply, data) = try RemoteFileCodec.unpackReply(RemoteFileService.handle(packed))
            if let error = reply.error { throw error }
            return (reply, data)
        })
        let session = ControlMacSession(id: UUID().uuidString, name: "studio", provider: provider)
        let handler = ControlHandler(settings: settings, modelContainer: container, forwardingCoordinator: ForwardingCoordinator(),
                                     pool: ControlConnectionPool(), registry: TerminalSessionRegistry(), macs: OneMac(session))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mac-e2e-\(UUID().uuidString.prefix(8))").path
        try await MacFileChecks(handler: handler, mac: "studio", root: root).run()
    }
}

/// `mac …` 的一组断言：只经命令行动作建、读、改、删，不碰本机文件系统，所以对哪种后端都一样。
@MainActor
private struct MacFileChecks {
    let handler: ControlHandler
    let mac: String
    let root: String

    private func call(_ action: ControlAction, path: String? = nil,
                      _ configure: (inout ControlRequest) -> Void = { _ in }) async -> ControlResponse {
        var request = ControlRequest(id: UUID().uuidString, action: action, path: path)
        request.mac = ControlMacArguments(target: mac)
        configure(&request)
        return await handler.handle(request)
    }

    /// 在 git 仓库里，搜内容、只找文件默认跳过 `.gitignore` 忽略的；`noIgnore` 时不跳过。后端的环境里跑不了 git 时
    /// 两边都退回按目录名跳过，这一段不成立，跳过。
    private func checkGitIgnore() async throws {
        let repo = root + "/repo"
        _ = await call(.macMkdir, path: repo)
        for (name, text) in [(".gitignore", "secret.txt\n"), ("keep.txt", "needle here\n"), ("secret.txt", "needle here\n")] {
            let written = await call(.macWrite, path: repo + "/" + name) { $0.text = text }
            XCTAssertTrue(written.ok, written.message)
        }
        let initialised = await call(.macRun, path: repo) { $0.command = "git init -q . && git ls-files -co --exclude-standard" }
        guard initialised.result?.exitCode == 0, initialised.result?.output.contains("keep.txt") == true else {
            print("MacFileChecks: 这个后端的环境里跑不了 git，跳过 .gitignore 那几条")
            return
        }
        let grep = await call(.macGrep, path: repo) { $0.mac?.pattern = "needle" }
        XCTAssertEqual(grep.mac?.matches?.map(\.path), ["keep.txt"], "按 .gitignore 跳过 secret.txt")
        let everything = await call(.macGrep, path: repo) {
            $0.mac?.pattern = "needle"
            $0.mac?.options = [RemoteFileOption.noIgnore]
        }
        XCTAssertEqual(Set(everything.mac?.matches?.map(\.path) ?? []), ["keep.txt", "secret.txt"])
        let files = await call(.macFind, path: repo) {
            $0.mac?.pattern = "*.txt"
            $0.mac?.options = [RemoteFileOption.files]
        }
        XCTAssertEqual(files.mac?.found?.map(\.path), ["keep.txt"])
    }

    func run() async throws {
        let source = "import Foundation\nfunc alpha() {}\nfunc beta() {}\n"
        let made = await call(.macMkdir, path: root + "/src") { $0.mac?.options = [RemoteFileOption.parents] }
        XCTAssertTrue(made.ok, made.message)
        let created = await call(.macWrite, path: root + "/src/a.swift") { $0.text = source }
        XCTAssertTrue(created.ok, created.message)
        XCTAssertEqual(created.mac?.sha256, SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined())

        let ls = await call(.macLs, path: root + "/src")
        XCTAssertTrue(ls.ok, ls.message)
        XCTAssertEqual(ls.entries?.map(\.name), ["a.swift"])

        let stat = await call(.macStat, path: root + "/src/a.swift")
        XCTAssertEqual(stat.stat?.size, 49)
        XCTAssertEqual(stat.stat?.kind, "file")

        let cat = await call(.macCat, path: root + "/src/a.swift")
        XCTAssertEqual(cat.file?.text, source)

        let lines = await call(.macRead, path: root + "/src/a.swift") {
            $0.mac?.startLine = 2
            $0.mac?.endLine = 2
        }
        XCTAssertEqual(lines.mac?.text, "func alpha() {}\n")
        XCTAssertEqual(lines.mac?.totalLines, 3)
        XCTAssertEqual(lines.mac?.count, 1)

        let bytes = await call(.macRead, path: root + "/src/a.swift") {
            $0.mac?.offset = 7
            $0.mac?.length = 10
        }
        XCTAssertEqual(bytes.file?.text, "Foundation")

        // 两种后端的正则方言不同（ICU / ERE），断言只用两边都一样的写法。
        let grep = await call(.macGrep, path: root) {
            $0.mac?.pattern = "func [a-z]+"
            $0.mac?.context = 1
        }
        XCTAssertTrue(grep.ok, grep.message)
        XCTAssertEqual(grep.mac?.matches?.map(\.line), [2, 3])
        XCTAssertEqual(grep.mac?.matches?.first?.path, "src/a.swift")
        XCTAssertEqual(grep.mac?.matches?.first?.before, ["import Foundation"])
        XCTAssertEqual(grep.mac?.matches?.first?.after, ["func beta() {}"])
        XCTAssertEqual(grep.mac?.count, 1)

        // ICU 才有的写法（\w、\b）：两种后端用同一份匹配代码，结果一样。
        let icu = await call(.macGrep, path: root) { $0.mac?.pattern = "\\bfunc \\w+\\(\\)" }
        XCTAssertEqual(icu.mac?.matches?.map(\.line), [2, 3], icu.message)
        let caseless = await call(.macGrep, path: root) {
            $0.mac?.pattern = "ALPHA"
            $0.mac?.options = [RemoteFileOption.ignoreCase]
        }
        XCTAssertEqual(caseless.mac?.matches?.map(\.text), ["func alpha() {}"])

        let none = await call(.macGrep, path: root) { $0.mac?.pattern = "nothing-matches-this" }
        XCTAssertTrue(none.ok, none.message)
        XCTAssertEqual(none.mac?.matches?.count, 0)

        let find = await call(.macFind, path: root) { $0.mac?.pattern = "*.swift" }
        XCTAssertEqual(find.mac?.found?.map(\.path), ["src/a.swift"])

        let tree = await call(.macTree, path: root)
        XCTAssertTrue(tree.mac?.text?.contains("└── src/") == true, tree.mac?.text ?? "")
        XCTAssertTrue(tree.mac?.text?.contains("a.swift") == true)

        let hash = await call(.macHash, path: root + "/src/a.swift")
        XCTAssertEqual(hash.mac?.sha256, created.mac?.sha256)

        let missing = await call(.macStat, path: root + "/nope")
        XCTAssertEqual(missing.code, ControlErrorCode.file_not_found.rawValue)

        let note = root + "/note.txt"
        let written = await call(.macWrite, path: note) { $0.text = "one two\n" }
        XCTAssertTrue(written.ok, written.message)
        let again = await call(.macWrite, path: note) { $0.text = "clobber" }
        XCTAssertEqual(again.code, ControlErrorCode.file_exists.rawValue, "默认只肯新建")
        let forced = await call(.macWrite, path: note) {
            $0.text = "one two three\n"
            $0.force = true
        }
        XCTAssertTrue(forced.ok, forced.message)

        let stale = await call(.macEdit, path: note) {
            $0.mac?.oldText = "two"
            $0.mac?.newText = "2"
            $0.mac?.ifMatch = written.mac?.sha256
        }
        XCTAssertFalse(stale.ok, "ifMatch 对不上就不改")
        let edited = await call(.macEdit, path: note) {
            $0.mac?.oldText = "two"
            $0.mac?.newText = "2"
            $0.mac?.ifMatch = forced.mac?.sha256
        }
        XCTAssertTrue(edited.ok, edited.message)
        XCTAssertEqual(edited.mac?.count, 1)
        let reread = await call(.macCat, path: note)
        XCTAssertEqual(reread.file?.text, "one 2 three\n")

        let run = await call(.macRun, path: root) { $0.command = "cat note.txt; exit 4" }
        XCTAssertTrue(run.ok, run.message)
        XCTAssertEqual(run.result?.exitCode, 4)
        XCTAssertEqual(run.result?.output, "one 2 three\n")
        XCTAssertEqual(run.result?.host, mac)

        // 输出超过上限时留结尾。
        let long = await call(.macRun, path: root) {
            $0.command = "seq 1 3000"
            $0.maxBytes = 100
        }
        let all = (1...3000).map(String.init).joined(separator: "\n") + "\n"
        XCTAssertEqual(long.result?.output, String(decoding: Data(all.utf8).suffix(100), as: UTF8.self))
        XCTAssertEqual(long.result?.truncated, true)

        try await checkGitIgnore()

        let stuck = await call(.macRun, path: root) {
            $0.command = "echo started; sleep 30"
            $0.timeoutSeconds = 1
        }
        XCTAssertEqual(stuck.code, ControlErrorCode.command_timeout.rawValue, stuck.message)
        XCTAssertEqual(stuck.results?.first?.killed, true)

        let removed = await call(.macRm, path: root) { $0.mac?.options = [RemoteFileOption.recursive] }
        XCTAssertTrue(removed.ok, removed.message)
        let gone = await call(.macStat, path: root)
        XCTAssertEqual(gone.code, ControlErrorCode.file_not_found.rawValue)
    }
}
