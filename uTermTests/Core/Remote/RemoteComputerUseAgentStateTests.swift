import XCTest
@testable import uTerm

/// 远控进程把程序会话（`agentViewers`）经 XPC 状态镜像给 App，App 上的「停止」转回远控进程。
/// 状态只加可选字段：老的远控进程不报这一项时当作没有程序会话。
@MainActor
final class RemoteComputerUseAgentStateTests: XCTestCase {

    private final class RecordingAgentLink: RemoteHostAgentLink {
        private(set) var posted: [RemoteHostAgentCommand] = []
        func post(_ command: RemoteHostAgentCommand) { posted.append(command) }
        func send(_ command: RemoteHostAgentCommand) async -> RemoteHostAgentCommandReply? { nil }
    }

    private func makeServer() -> RemoteHostServer {
        RemoteHostServer(registry: TerminalSessionRegistry(),
                         identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                         localName: "测试 Mac", localID: UUID(), advertises: false)
    }

    func test_agent_viewers_survive_the_xpc_state_and_old_agents_report_none() throws {
        let connection = UUID()
        var state = RemoteHostAgentState()
        state.agentViewers = [.init(connection: connection, channel: 3, deviceName: "工作室 MacBook", agentName: "claude",
                                    canControl: true)]
        let decoded = try JSONDecoder().decode(RemoteHostAgentState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)

        let app = makeServer()
        app.applyAgentState(decoded)
        XCTAssertEqual(app.agentViewers, [RemoteHostServer.AgentViewer(connection: connection, channel: 3,
                                                                       deviceName: "工作室 MacBook", agentName: "claude",
                                                                       canControl: true)])
        XCTAssertEqual(app.agentState().agentViewers, state.agentViewers, "App 侧再打包也是同一份")

        // 老的远控进程：JSON 里根本没有 agentViewers。
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(RemoteHostAgentState())) as? [String: Any])
        old.removeValue(forKey: "agentViewers")
        let legacy = try JSONDecoder().decode(RemoteHostAgentState.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(legacy.agentViewers)
        app.applyAgentState(legacy)
        XCTAssertTrue(app.agentViewers.isEmpty)
    }

    func test_stop_in_the_app_is_forwarded_to_the_agent() throws {
        let app = makeServer()
        let link = RecordingAgentLink()
        app.agent = link
        let connection = UUID()
        app.endComputerUse(connection: connection, channel: 9)
        app.endComputerUse()
        XCTAssertEqual(link.posted.count, 2)
        guard case .endComputerUseSession(let sentConnection, let channel) = link.posted[0] else {
            return XCTFail("\(link.posted)")
        }
        XCTAssertEqual(sentConnection, connection)
        XCTAssertEqual(channel, 9)
        guard case .endComputerUse = link.posted[1] else { return XCTFail("\(link.posted)") }
    }

    func test_commands_round_trip_through_xpc_coding() throws {
        let connection = UUID()
        let data = try JSONEncoder().encode(RemoteHostAgentCommand.endComputerUseSession(connection: connection, channel: 4))
        guard case .endComputerUseSession(let decoded, 4) = try JSONDecoder().decode(RemoteHostAgentCommand.self, from: data) else {
            return XCTFail("解不回来")
        }
        XCTAssertEqual(decoded, connection)
    }
}
