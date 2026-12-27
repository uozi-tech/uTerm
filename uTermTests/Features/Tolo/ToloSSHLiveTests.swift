import Darwin
import SwiftData
import XCTest
@testable import uTerm

/// SSH 主机上的 Tolo 从装到移除走一遍：真的 SSH、连接器和后端，断网的容器，假的 Claude。
/// 由 `scripts/tolo-ssh-live/run.py` 跑；平时跳过。
@MainActor
final class ToloSSHLiveTests: XCTestCase {
    private var values: [String: String] = [:]
    private var known: ModelContainer!
    private var suite = ""
    private var consent: RemoteInstallConsentCenter!
    private var asked: [RemoteInstallRequest] = []
    private let id = UUID()
    private var api: API!

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TOLO_LIVE_SSH"] != nil else { throw XCTSkip("由 scripts/tolo-ssh-live/run.py 跑") }
        values = environment
        known = try ModelContainer(for: ServerProfile.self, KnownHost.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        suite = "ToloSSHLiveTests-\(UUID().uuidString)"
        consent = RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: UserDefaults(suiteName: suite)!))
        consent.presentHandler = { [unowned self] request in
            asked.append(request)
            Task { @MainActor in self.consent.resolve(true, for: request) }
        }
        api = try await API(origin: URL(string: try value("ORIGIN"))!, key: try value("KEY"))
    }

    override func tearDown() async throws { if !suite.isEmpty { UserDefaults().removePersistentDomain(forName: suite) } }

    private func value(_ name: String) throws -> String { try XCTUnwrap(values["TOLO_LIVE_" + name]) }

    private func hosts(_ folder: String) throws -> ToloSSHHosts {
        let folder = URL(fileURLWithPath: try value(folder)), manifest = try XCTUnwrap(ToloHostPackage.manifest(in: folder))
        let server = ToloLogin.Server(origin: api.origin, key: try value("KEY")), port = Int(try value("SSH"))!, runtime = UInt16(try value("RUNTIME"))!
        let verifier = HostKeyVerifier(modelContainer: known)
        return ToloSSHHosts(environment: .init(
            server: ToloServerClient(connect: { server }),
            connect: { [trusts] _ in
                let gate = ClaudeHistoryHostKeyGate()
                do {
                    return try await SSHClientFactory.connect(profile: SSHConnection.ProfileSnapshot(host: "127.0.0.1", port: port, jumpHost: nil),
                                                              auth: .password(username: "dev", password: "dev"), jumpHostAuth: nil, hostKeyVerifier: verifier,
                                                              hostKeyApprover: trusts.isFirst ? Self.trustsAll : gate.approver)
                } catch {
                    guard gate.wasChallenged else { throw error }
                    throw ToloSSHHost.Problem(message: "key")
                }
            },
            consent: consent, target: { .server($0, name: "web-1") }, manifest: manifest,
            binary: { ToloHostPackage.binary($0, manifest: manifest, in: folder) },
            openRuntime: { AgentdSocket(try Self.dial(runtime)) }, defaults: UserDefaults(suiteName: suite)!, idle: {},
            retryDelays: [.milliseconds(300), .seconds(1), .seconds(2), .seconds(2)]))
    }

    private nonisolated static var trustsAll: @Sendable (HostKeyChallenge) async -> Bool { { _ in true } }
    private final class Trust: @unchecked Sendable { var isFirst = true }
    private let trusts = Trust()

    func testTheWholeWay() async throws {
        let clock = ContinuousClock()
        var begin = clock.now
        func say(_ what: String) { print("[tolo-live] \(what)：\(clock.now - begin)"); begin = clock.now }

        // MARK: 装
        let hosts = try hosts("FIRST")
        let before = try await control("sh ls -A ~ | sort | tr '\\n' ' '")
        hosts.use(id)
        let host = try XCTUnwrap(hosts.host(id))
        try await wait("装好并接上", 60, { "\(host.phase)" }) { host.phase == .connected }
        say("装好并接上")
        XCTAssertEqual(asked.map(\.item), [.toloConnector])
        XCTAssertTrue(asked[0].message.contains(".tolo-connect"))
        trusts.isFirst = false
        let modes = try await control("sh cd ~/.tolo-connect && stat -c '%a %n' . tolo-connect runtime.json server.sock | tr '\\n' ' '")
        XCTAssertEqual(modes, "700 . 700 tolo-connect 600 runtime.json 600 server.sock ")
        let command = try await control("sh cat /proc/[0-9]*/cmdline /proc/[0-9]*/environ 2>/dev/null | tr '\\0' '\\n'")
        let token = try await control("sh grep -o '[0-9a-f]\\{64\\}' ~/.tolo-connect/runtime.json")
        XCTAssertEqual(token.trimmingCharacters(in: .whitespacesAndNewlines).count, 64)
        XCTAssertFalse(command.contains(token.trimmingCharacters(in: .whitespacesAndNewlines)), "令牌不在命令行、环境变量里")

        // MARK: 开会话
        var computer = ""
        try await wait("主机在 Tolo 里上线", 30) { [self] in
            guard let found = try await api.computers().first(where: { $0.name == "web-1" && $0.providers?.contains("claude") == true }) else { return false }
            computer = found.id
            return found.sshHost == true
        }
        let mine = try await api.computers().first { $0.name != "web-1" }
        XCTAssertNotNil(mine)
        XCTAssertNil(mine?.sshHost, "这台 Mac 自己不标")
        let project = try await api.project(on: computer, path: "/home/dev/work")
        let hello = try await api.session(on: computer, project: project)
        try await api.send("TAG-one hello", to: hello)
        try await wait("答复", 30) { [self] in let last = try await api.last(hello); return last.role == "assistant" && last.status == "completed" }
        say("开会话、第一句")

        // MARK: 断线：任务照做，审批停着
        let long = try await api.session(on: computer, project: project), asks = try await api.session(on: computer, project: project)
        try await api.send("TAG-two SLOW 8", to: long)
        try await api.send("TAG-ap ASK approved", to: asks)
        try await wait("停在审批上", 20) { [self] in try await api.approval(asks) != nil }
        _ = try await control("cut")
        try await wait("发现断了", 60, { "\(host.phase)" }) { host.phase != .connected }
        say("断线到发现")
        try await wait("接回来", 60, { "\(host.phase)" }) { host.phase == .connected }
        say("重连")
        try await wait("断线期间的任务补回来", 60) { [self] in let last = try await api.last(long); return last.role == "assistant" && last.status == "completed" }
        let still = try await control("sh test -e ~/work/approved && echo ran || echo waiting")
        XCTAssertEqual(still, "waiting\n", "没人批就不执行")
        let approval = try await api.approval(asks)
        try await api.accept(try XCTUnwrap(approval), in: asks)
        try await wait("批准后做完", 30) { [self] in let last = try await api.last(asks); return last.role == "assistant" && last.status == "completed" }
        let ran = try await control("sh test -e ~/work/approved && echo ran || echo waiting")
        XCTAssertEqual(ran, "ran\n")
        XCTAssertEqual(asked.count, 1, "重连不再问")
        say("补回结果、批准")

        // MARK: 更新：在跑的先用着，用户点了才换
        await hosts.disconnect(id)
        let newer = try self.hosts("SECOND")
        newer.use(id)
        let updated = try XCTUnwrap(newer.host(id))
        try await wait("先用旧的", 30, { "\(updated.phase)" }) { updated.phase == .connected }
        XCTAssertTrue(updated.isUpdateWaiting)
        let old = try await control("sh ~/.tolo-connect/tolo-connect --version")
        try await updated.updateNow()
        try await wait("换上", 60, { "\(updated.phase)" }) { updated.phase == .connected && !updated.isUpdateWaiting }
        let new = try await control("sh ~/.tolo-connect/tolo-connect --version")
        XCTAssertNotEqual(old, new)
        try await api.send("TAG-three again", to: hello)
        try await wait("原来的会话接着用", 40) { [self] in
            let last = try await api.last(hello)
            return last.status == "completed" && last.text.contains("remembers=[TAG-one]")
        }
        say("更新 \(old.trimmingCharacters(in: .whitespacesAndNewlines)) → \(new.trimmingCharacters(in: .whitespacesAndNewlines))")

        // MARK: 主机密钥变了就停
        _ = try await control("newkey")
        _ = try await control("cut")
        try await wait("停下", 60, { "\(updated.phase)" }) { updated.phase == .failed("key") }
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(updated.phase, .failed("key"), "不自己再去连")
        do { try await newer.remove(id, revokeOnly: false); XCTFail("密钥没核对过，不该在主机上做任何事") } catch {}
        let kept = try await control("sh test -e ~/.tolo-connect/tolo-connect && echo kept")
        XCTAssertEqual(kept, "kept\n")
        say("换密钥后停下")

        // MARK: 只在本机撤销：令牌马上作废
        try await newer.remove(id, revokeOnly: true)
        let left = try await api.computers().map(\.name)
        XCTAssertFalse(left.contains("web-1"))
        let refused = try await api.runtimeStatus(token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(refused, 401)

        // 用户核对过新的密钥之后再用：重新问、重新配对，再正常移除。
        try known.mainContext.delete(model: KnownHost.self)
        try known.mainContext.save()
        trusts.isFirst = true
        newer.use(id)
        let again = try XCTUnwrap(newer.host(id))
        try await wait("再接上", 60, { "\(again.phase)" }) { again.phase == .connected }
        XCTAssertEqual(asked.count, 2, "撤销过，重新问")
        let fresh = try await control("sh grep -o '[0-9a-f]\\{64\\}' ~/.tolo-connect/runtime.json")
        XCTAssertNotEqual(fresh, token)
        say("撤销后重新配对")
        try await newer.remove(id, revokeOnly: false)
        let after = try await control("sh ls -A ~ | sort | tr '\\n' ' '")
        XCTAssertEqual(after.replacingOccurrences(of: ".fakeclaude ", with: ""), before.replacingOccurrences(of: ".fakeclaude ", with: ""), "主机上只剩原来的")
        let running = try await control("sh cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' ' ' | grep -c '[t]olo-connect --worker'")
        XCTAssertEqual(running, "0\n")
        let computers = try await api.computers().map(\.name)
        XCTAssertFalse(computers.contains("web-1"))
        XCTAssertFalse(newer.isKnown(id))
        say("移除")
    }

    // MARK: 帮手

    private nonisolated static func dial(_ port: UInt16) throws -> FileHandle {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        (address.sin_family, address.sin_port, address.sin_addr.s_addr) = (sa_family_t(AF_INET), port.bigEndian, inet_addr("127.0.0.1"))
        let ok = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { close(descriptor); throw POSIXError(.ECONNREFUSED) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// 请外面那个脚本做的事。
    private func control(_ line: String) async throws -> String {
        let socket = AgentdSocket(try Self.dial(UInt16(try value("CONTROL"))!))
        socket.send(Data(line.utf8))
        var reply = Data()
        while let bytes = await socket.read() { reply.append(bytes) }
        return String(decoding: reply, as: UTF8.self)
    }

    private struct TimedOut: Error {}

    private func wait(_ what: String, _ seconds: Double, _ state: () -> String = { "" }, until done: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try await !done() {
            guard Date() < deadline else { XCTFail("没有等到：\(what) \(state())"); throw TimedOut() }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 用户在网页里做的那些。
    @MainActor
    private final class API {
        struct Computer: Decodable { let id, name: String; let providers: [String]?; let sshHost: Bool? }
        struct Message: Decodable {
            struct Part: Decodable { let text: String? }
            let role: String, status: String?, content: String?, parts: [Part]?
            var text: String { (parts ?? []).compactMap(\.text).joined() + (content ?? "") }
        }
        let origin: URL
        private let session = URLSession(configuration: .ephemeral)

        init(origin: URL, key: String) async throws {
            self.origin = origin
            struct Ticket: Decodable { let ticket: String }
            let ticket: Ticket = try await call("POST", "/api/auth/local/ticket", headers: ["Authorization": "Bearer " + key])
            _ = try await session.data(from: URL(string: "/api/auth/local?ticket=" + ticket.ticket, relativeTo: origin)!)
        }

        func computers() async throws -> [Computer] { try await call("GET", "/api/runtimes") }

        func project(on computer: String, path: String) async throws -> String {
            struct Request: Decodable { let status: String; let projectId: String? }
            let client = UUID().uuidString
            var made: Request = try await call("POST", "/api/project-requests?wait=1", ["clientId": client, "runtimeId": computer, "mode": "existing", "path": path, "name": ""])
            while made.status == "pending" { made = try await call("GET", "/api/project-requests/\(client)?wait=1") }
            return try XCTUnwrap(made.projectId, made.status)
        }

        func session(on computer: String, project: String) async throws -> String {
            struct Session: Decodable { let id: String }
            let made: Session = try await call("POST", "/api/sessions", ["title": "s", "agentId": "claude", "projectId": project, "runtimeId": computer])
            return made.id
        }

        /// 答复是一直开着的事件流：收下了就行，不等它结束。
        func send(_ text: String, to id: String) async throws {
            let (bytes, response) = try await session.bytes(for: try request("POST", "/api/sessions/\(id)/messages", ["content": text], ["X-Tolo-Request-ID": UUID().uuidString]))
            bytes.task.cancel()
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func last(_ id: String) async throws -> Message {
            struct Page: Decodable { let messages: [Message] }
            let page: Page = try await call("GET", "/api/sessions/\(id)/messages?limit=50")
            return try XCTUnwrap(page.messages.last)
        }

        func approval(_ id: String) async throws -> String? {
            struct Reply: Decodable { struct Approval: Decodable { let id: String }; let approval: Approval? }
            let reply: Reply = try await call("GET", "/api/sessions/\(id)/approval")
            return reply.approval?.id
        }

        func accept(_ approval: String, in id: String) async throws {
            let (_, status) = try await raw("POST", "/api/sessions/\(id)/approvals/\(approval)", ["decision": "accept"])
            XCTAssertTrue((200..<300).contains(status), "\(status)")
        }

        func runtimeStatus(token: String) async throws -> Int {
            try await raw("GET", "/api/runtime/project-requests", headers: ["Authorization": "Bearer " + token]).1
        }

        private func call<Reply: Decodable>(_ method: String, _ path: String, _ body: [String: String]? = nil, headers: [String: String] = [:]) async throws -> Reply {
            let (data, status) = try await raw(method, path, body, headers: headers)
            do { return try JSONDecoder().decode(Reply.self, from: data) } catch {
                XCTFail("\(method) \(path) \(status) \(String(decoding: data.prefix(300), as: UTF8.self))")
                throw error
            }
        }

        private func request(_ method: String, _ path: String, _ body: [String: String]?, _ headers: [String: String]) throws -> URLRequest {
            var request = URLRequest(url: URL(string: path, relativeTo: origin)!, timeoutInterval: 40)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            if let body { request.httpBody = try JSONEncoder().encode(body) }
            return request
        }

        private func raw(_ method: String, _ path: String, _ body: [String: String]? = nil, headers: [String: String] = [:]) async throws -> (Data, Int) {
            let (data, response) = try await session.data(for: try request(method, path, body, headers))
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
}
