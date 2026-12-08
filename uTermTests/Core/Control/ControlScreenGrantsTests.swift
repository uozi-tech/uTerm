import XCTest
@testable import uTerm

/// 命令行操作远程 Mac 屏幕的授权：每次会话一问、批了复用、调用方换了重新问、各种结束条件、调用方识别。
/// 面板换成测试直接调 `respond`（假审批），不开窗口。
@MainActor
final class ControlScreenGrantsTests: XCTestCase {

    private final class ProcessTable: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [Int32: ControlProcessRecord] = [:]
        func set(_ record: ControlProcessRecord) { lock.lock(); rows[record.pid] = record; lock.unlock() }
        func remove(_ pid: Int32) { lock.lock(); rows[pid] = nil; lock.unlock() }
        func lookup(_ pid: Int32) -> ControlProcessRecord? { lock.lock(); defer { lock.unlock() }; return rows[pid] }
    }

    private let claude = ControlScreenCaller(pid: 500, name: "claude", startTime: 111, claimedName: nil)
    private let codex = ControlScreenCaller(pid: 600, name: "codex", startTime: 222, claimedName: "codex-agent")

    private func makeGrants(table: ProcessTable? = nil) -> (ControlScreenGrants, ProcessTable) {
        let table = table ?? ProcessTable()
        table.set(ControlProcessRecord(pid: 500, parent: 1, name: "claude", startTime: 111))
        table.set(ControlProcessRecord(pid: 600, parent: 1, name: "codex", startTime: 222))
        let grants = ControlScreenGrants()
        grants.processLookup = { table.lookup($0) }
        return (grants, table)
    }

    private func waitForPending(_ grants: ControlScreenGrants, count: Int = 1) async -> ControlScreenGrants.Request? {
        let deadline = Date().addingTimeInterval(3)
        while grants.requests.count < count {
            if Date() > deadline { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return grants.pending
    }

    private func requirePending(_ grants: ControlScreenGrants) async throws -> ControlScreenGrants.Request {
        let pending = await waitForPending(grants)
        return try XCTUnwrap(pending)
    }

    // MARK: 调用方识别

    func test_resolver_skips_shells_utermctl_and_interpreters() {
        let table = ProcessTable()
        for row in [
            ControlProcessRecord(pid: 40, parent: 30, name: "utermctl", startTime: 4),
            ControlProcessRecord(pid: 30, parent: 20, name: "zsh", startTime: 3),
            ControlProcessRecord(pid: 20, parent: 10, name: "node", startTime: 2),
            ControlProcessRecord(pid: 10, parent: 5, name: "claude", startTime: 1),
            ControlProcessRecord(pid: 5, parent: 1, name: "Terminal", startTime: 0),
        ] { table.set(row) }
        let caller = ControlScreenCallerResolver.resolve(pid: 40, claimedName: "my-bot") { table.lookup($0) }
        XCTAssertEqual(caller, ControlScreenCaller(pid: 10, name: "claude", startTime: 1, claimedName: "my-bot"))
    }

    func test_resolver_falls_back_to_topmost_transparent_process_and_handles_cycles() {
        let table = ProcessTable()
        table.set(ControlProcessRecord(pid: 40, parent: 30, name: "python3.12", startTime: 4))
        table.set(ControlProcessRecord(pid: 30, parent: 1, name: "-zsh", startTime: 3))
        XCTAssertEqual(ControlScreenCallerResolver.resolve(pid: 40, claimedName: nil) { table.lookup($0) }?.pid, 30)
        let loop = ProcessTable()
        loop.set(ControlProcessRecord(pid: 7, parent: 8, name: "bash", startTime: 1))
        loop.set(ControlProcessRecord(pid: 8, parent: 7, name: "sh", startTime: 1))
        XCTAssertNotNil(ControlScreenCallerResolver.resolve(pid: 7, claimedName: nil) { loop.lookup($0) })
        XCTAssertNil(ControlScreenCallerResolver.resolve(pid: 99, claimedName: nil) { _ in nil })
    }

    /// 2026-12-08 真机：Homebrew / npm 装的 Claude Code 的原生程序是 `…/claude-code/bin/claude.exe`，面板上显示成了「claude.exe」。
    func test_executable_name_drops_exe_suffix() {
        XCTAssertEqual(ControlScreenCallerResolver.executableName(
            "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe"), "claude")
        XCTAssertEqual(ControlScreenCallerResolver.executableName("/usr/local/bin/codex"), "codex")
        XCTAssertEqual(ControlScreenCallerResolver.executableName("/tmp/.exe"), ".exe")
    }

    func test_live_record_reads_this_process() throws {
        let record = try XCTUnwrap(ControlScreenCallerResolver.liveRecord(getpid()))
        XCTAssertEqual(record.pid, getpid())
        XCTAssertEqual(record.parent, getppid())
        XCTAssertFalse(record.name.isEmpty)
        XCTAssertGreaterThan(record.startTime, 0)
        XCTAssertNil(ControlScreenCallerResolver.liveRecord(0))
    }

    func test_unknown_peer_becomes_unknown_program() {
        let (grants, _) = makeGrants()
        let caller = grants.caller(peerPID: nil, claimedName: "  ")
        XCTAssertEqual(caller.pid, 0)
        XCTAssertNil(caller.claimedName)
        XCTAssertEqual(grants.caller(peerPID: 500, claimedName: nil).name, "claude")
    }

    // MARK: 批复

    func test_first_use_asks_and_approval_is_reused_by_the_same_caller() async throws {
        let (grants, _) = makeGrants()
        let waiting = Task { try await grants.authorize(macID: "mac-1", macName: "工作室", caller: self.claude) }
        let pending = try await requirePending(grants)
        XCTAssertEqual(pending.caller.name, "claude")
        XCTAssertEqual(pending.macName, "工作室")
        await grants.respond(pending.id, allow: true)
        let grant = try await waiting.value
        XCTAssertEqual(grant.caller, claude)
        XCTAssertNil(grants.pending)
        // 第二次直接过，不再问。
        let again = try await grants.authorize(macID: "mac-1", macName: "工作室", caller: claude)
        XCTAssertEqual(again.id, "mac-1")
        XCTAssertTrue(grants.requests.isEmpty)
    }

    func test_concurrent_requests_for_one_mac_ask_once() async throws {
        let (grants, _) = makeGrants()
        let first = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude) }
        let second = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude) }
        let pending = try await requirePending(grants)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(grants.requests.count, 1, "同一台 Mac 同时等着的只问一次")
        await grants.respond(pending.id, allow: true)
        _ = try await first.value
        _ = try await second.value
    }

    func test_denial_and_timeout_throw_distinct_codes() async throws {
        let (grants, _) = makeGrants()
        let denied = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude) }
        await grants.respond(try await requirePending(grants).id, allow: false)
        do {
            _ = try await denied.value
            XCTFail("应被拒")
        } catch {
            XCTAssertEqual((error as? ControlFailure)?.code, .authorization_denied)
        }
        XCTAssertTrue(grants.grants.isEmpty)

        grants.approvalTimeout = .milliseconds(60)
        do {
            _ = try await grants.authorize(macID: "mac-2", macName: "m2", caller: claude)
            XCTFail("应超时")
        } catch {
            XCTAssertEqual(error.code, .authorization_timeout)
        }
        XCTAssertTrue(grants.requests.isEmpty, "超时的请求从面板上撤掉")
    }

    func test_locked_app_must_be_unlocked_before_allow_takes_effect() async throws {
        let (grants, _) = makeGrants()
        var unlockResults = [false, true]
        grants.confirmUnlocked = { unlockResults.removeFirst() }
        let waiting = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude) }
        let pending = try await requirePending(grants)
        await grants.respond(pending.id, allow: true)
        XCTAssertNotNil(grants.pending, "解锁没过：请求还在，等再点一次")
        XCTAssertTrue(grants.grants.isEmpty)
        await grants.respond(pending.id, allow: true)
        _ = try await waiting.value
        XCTAssertEqual(grants.grants["mac-1"]?.caller, claude)
    }

    func test_another_caller_is_asked_again_and_replaces_the_grant() async throws {
        let (grants, _) = makeGrants()
        var ended: [(String, ControlScreenGrants.EndReason)] = []
        grants.onEnded = { ended.append(($0, $1)) }
        let first = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude) }
        await grants.respond(try await requirePending(grants).id, allow: true)
        _ = try await first.value

        let second = Task { try await grants.authorize(macID: "mac-1", macName: "m", caller: self.codex) }
        let pending = try await requirePending(grants)
        XCTAssertEqual(pending.caller.name, "codex", "换了程序来：不沿用 claude 的授权")
        XCTAssertEqual(pending.caller.claimedName, "codex-agent")
        XCTAssertEqual(grants.grants["mac-1"]?.caller, claude, "问的这会儿旧授权还在")
        await grants.respond(pending.id, allow: true)
        _ = try await second.value
        XCTAssertEqual(grants.grants["mac-1"]?.caller, codex)
        XCTAssertEqual(ended.map(\.1), [.callerGone])
    }

    // MARK: 结束

    func test_grant_ends_when_idle_caller_exits_released_or_stopped() async throws {
        let (grants, table) = makeGrants()
        var clock = Date(timeIntervalSince1970: 1000)
        grants.now = { clock }
        var ended: [ControlScreenGrants.EndReason] = []
        grants.onEnded = { _, reason in ended.append(reason) }
        func approve(_ mac: String) async throws {
            let task = Task { try await grants.authorize(macID: mac, macName: mac, caller: self.claude) }
            await grants.respond(try await requirePending(grants).id, allow: true)
            _ = try await task.value
        }

        try await approve("idle")
        clock += 14 * 60
        grants.touch("idle")
        clock += 14 * 60
        grants.expireStale()
        XCTAssertNotNil(grants.grants["idle"], "用过一次就重新算 15 分钟")
        clock += 15 * 60
        grants.expireStale()
        XCTAssertNil(grants.grants["idle"])

        try await approve("gone")
        table.set(ControlProcessRecord(pid: 500, parent: 1, name: "claude", startTime: 999))
        grants.expireStale()
        XCTAssertNil(grants.grants["gone"], "pid 被别的进程复用了（启动时刻不同）：当作调用方已经退出")
        table.set(ControlProcessRecord(pid: 500, parent: 1, name: "claude", startTime: 111))

        try await approve("released")
        grants.end("released", reason: .released)
        try await approve("stopped")
        grants.end("stopped", reason: .stoppedHere)
        try await approve("remote")
        grants.end("remote", reason: .stoppedOnMac)
        XCTAssertEqual(ended, [.idle, .callerGone, .released, .stoppedHere, .stoppedOnMac])
        XCTAssertTrue(grants.grants.isEmpty)

        // 结束之后再用：重新问。
        let again = Task { try await grants.authorize(macID: "released", macName: "r", caller: self.claude) }
        let reasked = await waitForPending(grants)
        XCTAssertNotNil(reasked)
        await grants.respond(try XCTUnwrap(grants.pending).id, allow: false)
        _ = try? await again.value
    }

    func test_waiting_posts_a_notice_to_the_cli() async throws {
        let (grants, _) = makeGrants()
        let context = ControlRequestContext(fileDescriptors: [], peerPID: 500)
        let task = Task {
            try await ControlRequestContext.$current.withValue(context) {
                try await grants.authorize(macID: "mac-1", macName: "m", caller: self.claude)
            }
        }
        let pending = try await requirePending(grants)
        let line = try XCTUnwrap(context.drainProgress())
        let body = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        XCTAssertEqual(body?["event"] as? String, "notice")
        XCTAssertEqual(body?["notice"] as? String, "awaiting_approval")
        XCTAssertNil(context.drainProgress(), "同一句提示只发一次")
        await grants.respond(pending.id, allow: true)
        _ = try await task.value
    }

    // MARK: 系统授权框的确认

    private func approveSession(_ grants: ControlScreenGrants, mac: String = "mac-1") async throws {
        let task = Task { try await grants.authorize(macID: mac, macName: "工作室", caller: self.claude) }
        await grants.respond(try await requirePending(grants).id, allow: true)
        _ = try await task.value
    }

    func test_consent_allow_lets_only_that_one_action_through() async throws {
        let (grants, _) = makeGrants()
        try await approveSession(grants)
        var unlockResults = [false]
        grants.confirmUnlocked = { unlockResults.isEmpty ? true : unlockResults.removeFirst() }
        let shot = Data("box".utf8)
        let context = ControlRequestContext(fileDescriptors: [], peerPID: 500)
        let waiting = Task {
            try await ControlRequestContext.$current.withValue(context) {
                try await grants.confirm(macID: "mac-1", macName: "工作室", caller: self.claude,
                                         action: "点按截图上的 (10, 20)", image: shot)
            }
        }
        let pending = try await requirePending(grants)
        XCTAssertEqual(pending.kind, .consent(action: "点按截图上的 (10, 20)", image: shot))
        XCTAssertEqual(pending.caller, claude)
        let line = try XCTUnwrap(context.drainProgress())
        let body = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        XCTAssertEqual(body?["notice"] as? String, "awaiting_consent")

        await grants.respond(pending.id, allow: true)
        XCTAssertNotNil(grants.pending, "应用锁没解开：确认不生效")
        await grants.respond(pending.id, allow: true)
        let outcome = try await waiting.value
        XCTAssertEqual(outcome, .allowed)
        XCTAssertNil(grants.pending)
        XCTAssertEqual(grants.grants["mac-1"]?.caller, claude, "确认不改会话的授权")

        // 下一个动作再问一次：确认不缓存。
        let next = Task {
            try await grants.confirm(macID: "mac-1", macName: "工作室", caller: self.claude, action: "按 return", image: nil)
        }
        let again = try await requirePending(grants)
        XCTAssertNotEqual(again.id, pending.id)
        XCTAssertEqual(again.kind, .consent(action: "按 return", image: nil))
        await grants.respond(again.id, allow: true)
        let nextOutcome = try await next.value
        XCTAssertEqual(nextOutcome, .allowed)
    }

    func test_consent_denial_and_timeout() async throws {
        let (grants, _) = makeGrants()
        try await approveSession(grants)
        let denied = Task {
            try await grants.confirm(macID: "mac-1", macName: "工作室", caller: self.claude, action: "a", image: nil)
        }
        await grants.respond(try await requirePending(grants).id, allow: false)
        do {
            _ = try await denied.value
            XCTFail("应被拒")
        } catch {
            XCTAssertEqual((error as? ControlFailure)?.code, .consent_denied)
            XCTAssertTrue((error as? ControlFailure)?.message.contains("不要自动重试") == true)
        }
        XCTAssertNotNil(grants.grants["mac-1"], "拒绝一个动作不收回会话的授权")

        grants.approvalTimeout = .milliseconds(60)
        do {
            _ = try await grants.confirm(macID: "mac-1", macName: "工作室", caller: claude, action: "a", image: nil)
            XCTFail("应超时")
        } catch {
            XCTAssertEqual(error.code, .authorization_timeout)
        }
        XCTAssertTrue(grants.requests.isEmpty, "超时的确认从面板上撤掉")
    }

    func test_consent_is_not_merged_with_a_session_request_and_ends_with_the_grant() async throws {
        let (grants, _) = makeGrants()
        try await approveSession(grants)
        let consent = Task {
            try await grants.confirm(macID: "mac-1", macName: "工作室", caller: self.claude, action: "a", image: nil)
        }
        _ = try await requirePending(grants)
        // 换了程序来要会话：不能搭确认那条请求的车。
        let session = Task { try await grants.authorize(macID: "mac-1", macName: "工作室", caller: self.codex) }
        let both = await waitForPending(grants, count: 2)
        XCTAssertNotNil(both)
        XCTAssertEqual(grants.requests.map(\.kind), [.consent(action: "a", image: nil), .session])

        grants.end("mac-1", reason: .stoppedHere)
        let ended = try await consent.value
        XCTAssertEqual(ended, .ended(.stoppedHere), "授权结束了，等着的确认作废")
        XCTAssertEqual(grants.requests.map(\.kind), [.session])
        await grants.respond(try XCTUnwrap(grants.pending).id, allow: false)
        _ = try? await session.value
    }

    // MARK: 允许并观看

    /// 「允许并观看」= 允许 + 叫开那台 Mac 的屏幕窗口旁观；「允许」不开。授权结束（任何原因）都通知旁观窗口。
    /// 确认系统授权框上的动作不看「观看」。
    func test_allow_and_watch_opens_the_screen_and_every_end_is_reported() async throws {
        let (grants, _) = makeGrants()
        var watched: [String] = []
        var ended: [String] = []
        grants.onWatch = { watched.append($0) }
        grants.onWatchEnded = { ended.append($0) }

        try await approveSession(grants, mac: "mac-1")
        XCTAssertEqual(watched, [], "点的是「允许」：不开窗口")

        let task = Task { try await grants.authorize(macID: "mac-2", macName: "书房", caller: self.claude) }
        await grants.respond(try await requirePending(grants).id, allow: true, watch: true)
        _ = try await task.value
        XCTAssertEqual(watched, ["mac-2"])
        XCTAssertEqual(grants.grants["mac-2"]?.caller, claude, "照样是一份普通的授权")

        // 应用锁没解开：不开窗口。
        grants.confirmUnlocked = { false }
        let locked = Task { try await grants.authorize(macID: "mac-3", macName: "客厅", caller: self.claude) }
        let pending = try await requirePending(grants)
        await grants.respond(pending.id, allow: true, watch: true)
        XCTAssertEqual(watched, ["mac-2"])
        grants.confirmUnlocked = { true }
        await grants.respond(pending.id, allow: false, watch: true)
        _ = try? await locked.value
        XCTAssertEqual(watched, ["mac-2"], "拒绝不开")

        // 确认系统授权框的动作：只放行动作，不开窗口。
        let consent = Task {
            try await grants.confirm(macID: "mac-2", macName: "书房", caller: self.claude, action: "a", image: nil)
        }
        await grants.respond(try await requirePending(grants).id, allow: true, watch: true)
        _ = try await consent.value
        XCTAssertEqual(watched, ["mac-2"])

        grants.end("mac-2", reason: .released)
        grants.end("mac-1", reason: .stoppedHere)
        grants.end("mac-1", reason: .stoppedHere)
        XCTAssertEqual(ended, ["mac-2", "mac-1"], "每份授权结束一次")
    }
}
