import XCTest
@testable import uTerm

/// 被控端授权问谁：远控进程答了以它为准；不认得这条命令（旧版本）立刻退回本进程；没回话就隔一会儿再问，
/// 问不到再退回本进程。
@MainActor
final class RemoteHostPermissionSourceTests: XCTestCase {
    private let local = RemoteHostAgentPermissions(screenCapture: true, postEvents: true)

    func test_no_agent_uses_local_permissions() async {
        let result = await RemoteHostPermissionSource.current(agent: nil, local: { self.local })
        XCTAssertEqual(result, local)
    }

    func test_old_agent_that_rejects_the_command_falls_back_to_local_without_retrying() async {
        let agent = FakeAgentLink { _ in RemoteHostAgentCommandReply(ok: false, error: "远控进程不认得这个操作") }
        let result = await RemoteHostPermissionSource.current(agent: agent, retryDelay: .seconds(5), attempts: 3,
                                                              local: { self.local })
        XCTAssertEqual(result, local)
        XCTAssertEqual(agent.sent.count, 1, "旧版本回了话，不必再问")
    }

    func test_unreachable_agent_is_retried_then_answers() async {
        let answer = RemoteHostAgentPermissions(screenCapture: true, postEvents: false)
        var calls = 0
        let agent = FakeAgentLink { _ in
            calls += 1
            guard calls >= 3 else { return nil }
            return RemoteHostAgentCommandReply(data: RemoteHostAgentJSON.encode(answer))
        }
        let result = await RemoteHostPermissionSource.current(agent: agent, retryDelay: .milliseconds(10), attempts: 5,
                                                              local: { self.local })
        XCTAssertEqual(result, answer, "远控进程刚重启：等它连上再答，不拿 App 的结果顶替")
        XCTAssertEqual(calls, 3)
    }

    func test_agent_that_never_replies_times_out_and_falls_back_to_local() async {
        let agent = FakeAgentLink { _ in
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        let started = ContinuousClock.now
        let result = await RemoteHostPermissionSource.current(agent: agent, retryDelay: .milliseconds(10), attempts: 2,
                                                              replyTimeout: .milliseconds(100), local: { self.local })
        XCTAssertEqual(result, local)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "连接断掉时不等 send 自己的 130 秒")
    }

    func test_request_falls_back_to_local_when_agent_cannot_take_it() async {
        var localRequests = 0
        let agent = FakeAgentLink { _ in RemoteHostAgentCommandReply(ok: false, error: "远控进程不认得这个操作") }
        await RemoteHostPermissionSource.requestPostEvents(agent: agent, local: { localRequests += 1 })
        XCTAssertEqual(localRequests, 1)
        XCTAssertEqual(agent.sent.count, 1)
    }

    // MARK: - 各版本系统

    func test_control_permission_follows_the_system_version() {
        func permission(_ major: Int, _ minor: Int) -> SystemControlPermission {
            SystemControlPermission(version: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        XCTAssertEqual(permission(15, 7), .accessibility)
        XCTAssertEqual(permission(26, 6), .accessibility)
        XCTAssertEqual(permission(27, 0), .deviceControl)
        XCTAssertEqual(permission(27, 2), .deviceControl)
        XCTAssertEqual(permission(27, 3), .protectionOverride)
        XCTAssertEqual(permission(28, 0), .protectionOverride)
    }

    /// 四种组合都是 2026-12-24 在 27.3.1 上实测到的读数。
    func test_control_grant_does_not_trust_a_stale_preflight_or_a_partial_grant() {
        XCTAssertEqual(RemoteControlGrant(canPost: false, allApps: true, anyApp: true), .full, "跑着的进程里 preflight 仍是旧值")
        XCTAssertEqual(RemoteControlGrant(canPost: true, allApps: true, anyApp: true), .full)
        XCTAssertEqual(RemoteControlGrant(canPost: false, allApps: false, anyApp: true), .partial)
        XCTAssertEqual(RemoteControlGrant(canPost: false, allApps: false, anyApp: false), .none)
    }

    func test_control_grant_on_older_systems_only_trusts_preflight() {
        XCTAssertEqual(RemoteControlGrant(canPost: false, allApps: nil, anyApp: true), .none)
        XCTAssertEqual(RemoteControlGrant(canPost: true, allApps: nil, anyApp: false), .full)
    }

    /// 旧远控进程不带 `postEventsPartial`，照样解得开。
    func test_permissions_from_an_older_agent_still_decode() throws {
        let data = Data(#"{"screenCapture":true,"postEvents":false}"#.utf8)
        XCTAssertEqual(RemoteHostAgentJSON.decode(RemoteHostAgentPermissions.self, from: data),
                       RemoteHostAgentPermissions(screenCapture: true, postEvents: false))
    }
}

@MainActor
private final class FakeAgentLink: RemoteHostAgentLink {
    private let respond: @MainActor (RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply?
    private(set) var sent: [RemoteHostAgentCommand] = []

    init(_ respond: @escaping @MainActor (RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply?) {
        self.respond = respond
    }

    func post(_ command: RemoteHostAgentCommand) {
        sent.append(command)
    }

    func send(_ command: RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply? {
        sent.append(command)
        return await respond(command)
    }
}
