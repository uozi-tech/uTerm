import XCTest
@testable import uTerm

/// 侧栏按最后一条消息的时间排，不按文件修改时间（实机「排序很乱」：Claude Code 往结束了的会话末尾补写簿记行，
/// 本机最近改过的 58 份里 33 份修改时间比最后一条消息晚 10 分钟以上，最多 258 小时）。
@MainActor
final class AgentHistoryActivityOrderTests: XCTestCase {
    /// 消息行之后补写的簿记行（有的还带时间，`queue-operation` 晚了 890 小时）不算活跃。
    func testScanTakesTheLastMessageNotTrailingBookkeeping() throws {
        let lines = [
            #"{"type":"user","message":{"role":"user","content":"修侧栏"},"uuid":"u1","timestamp":"2026-11-16T00:00:00.000Z","sessionId":"s"}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"好"}],"model":"m"},"uuid":"a1","timestamp":"2026-11-16T00:06:00.000Z","sessionId":"s"}"#,
            #"{"type":"system","subtype":"stop_hook_summary","timestamp":"2026-11-16T00:06:01.000Z","sessionId":"s"}"#,
            #"{"type":"last-prompt","lastPrompt":"修侧栏","sessionId":"s"}"#,
            #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-23T00:00:00.000Z","sessionId":"s"}"#,
            #"{"type":"cost-state","totalCostUSD":1.2,"sessionId":"s"}"#,
        ]
        let scan = ClaudeSessionScan.scan(Data((lines.joined(separator: "\n") + "\n").utf8),
                                          dropsLeadingPartial: false, dropsTrailingPartial: false)
        XCTAssertEqual(scan.lastMessageTimestamp, ClaudeTimestamp.parse("2026-11-16T00:06:00.000Z"))
        // 旧的取法（最后一个带时间的行）会拿到簿记行的时间。
        XCTAssertEqual(scan.lastTimestamp, ClaudeTimestamp.parse("2026-12-23T00:00:00.000Z"))
    }

    /// 修改时间新、最后一条消息旧的（被补写过）排在后面；行上写的时间和先后对得上。
    func testListOrdersByLastMessageTime() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [
            // 十天前聊的，今天被补写了一行簿记。
            .init(id: "old", projectID: "-p", resumeDirectory: "/p", title: "十天前", modifiedAt: now,
                  lastMessageAt: now.addingTimeInterval(-10 * 86_400)),
            .init(id: "recent", projectID: "-p", resumeDirectory: "/p", title: "一小时前",
                  modifiedAt: now.addingTimeInterval(-3_600)),
            .init(id: "yesterday", projectID: "-p", resumeDirectory: "/p", title: "昨天",
                  modifiedAt: now.addingTimeInterval(-86_400)),
        ])
        let model = AgentHistoryModel(source: source, preferredDirectory: nil)
        await model.start()
        for _ in 0..<200 where model.visibleFiles.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        let ordered = AgentHistoryListing.orderedByActivity(model.visibleFiles, activity: model.lastActivity(of:))
        XCTAssertEqual(ordered.map(\.sessionID), ["recent", "yesterday", "old"])
        let old = try XCTUnwrap(model.visibleFiles.first { $0.sessionID == "old" })
        XCTAssertEqual(model.lastActivity(of: old), now.addingTimeInterval(-10 * 86_400))
    }
}

/// 侧栏一行上跑着的会话怎么标（用户要的：同 Claude Code Desktop）：运行中一个灰色的呼吸灯（名字不动），
/// 等人处理时黄点，出错一个警示图标；空闲、已完成、已结束、没报过状态的什么都不画。收起的组标题只有人等着时画黄点。
@MainActor
final class AgentHistoryRunIndicatorTests: XCTestCase {
    private func program(_ state: ProgramState, kind: ProgramBlockKind? = nil) -> CodeRunStatus {
        .program(ProgramStatusRecord(state: state, kind: kind, app: "claude-code"))
    }

    func testOnlyBlockedSessionsGetTheDot() {
        XCTAssertEqual(AgentHistoryRunIndicator(program(.working)), .working, "运行中：灰色呼吸灯")
        if case .needsInput(let record) = AgentHistoryRunIndicator(program(.blocked, kind: .permission)) {
            XCTAssertEqual(record.statusLabel, String(localized: "等待确认"))
        } else {
            XCTFail("等人处理：黄点")
        }
        if case .error = AgentHistoryRunIndicator(program(.error)) {} else { XCTFail("出错：警示图标") }
        for quiet in [program(.idle), program(.done), CodeRunStatus.ended, CodeRunStatus.unreported] {
            XCTAssertEqual(AgentHistoryRunIndicator(quiet), AgentHistoryRunIndicator.none, "\(quiet) 不画任何东西")
        }
    }

    func testCollapsedGroupOnlyShowsTheDotWhenSomeoneWaits() {
        XCTAssertNil(CodeRunGroupMark([program(.working), program(.idle), .unreported])?.waitingRecord,
                     "没人等：收起的组标题上不画点")
        XCTAssertEqual(CodeRunGroupMark([program(.working), program(.blocked, kind: .question)])?.waitingRecord?.state,
                       .blocked)
    }
}
