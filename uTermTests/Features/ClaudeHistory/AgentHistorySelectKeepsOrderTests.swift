import XCTest
@testable import uTerm

/// 侧栏里点一行，哪一行都不挪位置（用户报的：点了「过去 7 天」里的一行，它跳到上一次选中那行的正下方，每点一次挪一次）。
///
/// 起因：鼠标按下时先读着的那份（`AgentHistoryModel.prefetch`）第一页已经回来了，松手选中它时 `open` 先换了
/// `selectedFile`、还没换 `transcript` 就重排了一次列表；这一行「正开着的对话读到的时间」取的还是上一份对话的，
/// 于是和上一次选中的那行同一刻，排到它正下方。手写的假记录，`MockSFTP`。
@MainActor
final class AgentHistorySelectKeepsOrderTests: XCTestCase {
    private typealias F = ClaudeSearchFixture

    private static let fixedStamp = "2026-11-20T10:00:00.000Z"
    /// 第 1 份最新，往后一份比一份早一小时（消息时间与文件修改时间一致）。
    private static let newest = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 3 * 86_400).rounded(.down))
    private static func messageDate(_ index: Int) -> Date { newest.addingTimeInterval(TimeInterval(-index * 3_600)) }

    private func lines(_ index: Int) -> [String] {
        let stamp = Self.messageDate(index).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return (1...3).flatMap { turn in
            [ClaudeFixture.userText("会话 \(index) 的问题 \(turn)", uuid: "u-\(index)-\(turn)"),
             ClaudeFixture.assistant(ClaudeFixture.textBlock("会话 \(index) 的回答 \(turn)"), uuid: "a-\(index)-\(turn)")]
        }.map { $0.replacingOccurrences(of: Self.fixedStamp, with: stamp) }
    }

    private func makeModel(count: Int) async throws -> (model: AgentHistoryModel, sftp: MockSFTP, files: [AgentHistorySessionFile]) {
        let sessions = (1...count).map { index in
            (index: index, data: F.session(lines(index), title: "会话 \(index)"),
             age: Date().timeIntervalSince(Self.messageDate(index)), project: F.project)
        }
        let sftp = await F.host(sessions)
        let model = AgentHistoryModel(source: ClaudeHistorySource(provider: sftp), preferredDirectory: F.directory,
                                      followTiming: FollowClock().timing(), followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == count && !model.hasMore }
        let files = try (1...count).map { index in try XCTUnwrap(model.files.first { $0.path == F.path(index) }) }
        return (model, sftp, files)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 像真的点一下：按下（先读着），第一页读回来了才松手选中。
    private func click(_ file: AgentHistorySessionFile, in model: AgentHistoryModel) async {
        model.prefetch(file)
        await waitUntil { model.prefetchedPath == nil || model.prefetchedHasFirstPage }
        model.select(file)
    }

    private func order(_ model: AgentHistoryModel) -> [String] { model.visibleFiles.map(\.path) }

    private func dateGroups(_ model: AgentHistoryModel) -> [[String]] {
        model.groups(by: .date).map { $0.files.map(\.path) }
    }

    /// 上一次选中的比这一份新：点这一份，它不跟到上一份的正下方。
    func testClickingAnOlderRowDoesNotMoveItBelowThePreviouslySelectedRow() async throws {
        let (model, _, files) = try await makeModel(count: 4)
        let expected = files.map(\.path)
        XCTAssertEqual(order(model), expected, "按最后一条消息的时间，新的在前")
        let grouped = dateGroups(model)

        // 先开着最新的那份。
        model.select(files[0])
        let first = try XCTUnwrap(model.transcript)
        await waitUntil { first.hasFirstPage }
        XCTAssertEqual(order(model), expected)

        // 点第三份（按下时第一页已经读回来了）。
        await click(files[2], in: model)
        XCTAssertEqual(model.selectedFile?.path, files[2].path)
        XCTAssertEqual(order(model), expected, "松手那一下列表就不该动")
        XCTAssertEqual(model.lastActivity(of: files[2]), Self.messageDate(3), "这一行的时间还是它自己最后一条消息的")
        XCTAssertNil(model.liveActivity(of: files[2]))
        let third = try XCTUnwrap(model.transcript)
        await waitUntil { third.hasFirstPage }
        XCTAssertEqual(order(model), expected)
        XCTAssertEqual(dateGroups(model), grouped)
    }

    /// 来回点（没看过的、留着的、从旧到新、从新到旧）：每一下之后列表都和点之前一样。
    func testClickingAroundNeverReordersTheList() async throws {
        let (model, _, files) = try await makeModel(count: 6)
        let expected = files.map(\.path)
        let grouped = dateGroups(model)
        for index in [0, 3, 1, 5, 2, 4, 0, 5, 1, 3] {
            await click(files[index], in: model)
            XCTAssertEqual(order(model), expected, "点第 \(index + 1) 份的那一下")
            let transcript = try XCTUnwrap(model.transcript)
            await waitUntil { transcript.hasFirstPage }
            XCTAssertEqual(order(model), expected, "第 \(index + 1) 份读回来之后")
            XCTAssertEqual(dateGroups(model), grouped)
            for (position, file) in files.enumerated() {
                XCTAssertEqual(model.lastActivity(of: file), Self.messageDate(position + 1))
            }
        }
    }
}
