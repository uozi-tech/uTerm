import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 侧栏里在几份会话之间切来切去：看过的对话留着（`AgentHistoryModel.recentTranscripts`），切回来不重读；
/// 右边在新的一页读回来之前接着画上一份，不闪一下「读取中」（`AgentHistoryTranscriptStack`）。
/// 手写的假记录，`MockSFTP`。
@MainActor
final class AgentHistoryRecentTranscriptsTests: XCTestCase {
    private typealias F = ClaudeSearchFixture

    private func lines(_ index: Int, turns: Int = 3) -> [String] {
        (1...turns).flatMap { turn in
            [ClaudeFixture.userText("会话 \(index) 的问题 \(turn)", uuid: "u-\(index)-\(turn)"),
             ClaudeFixture.assistant(ClaudeFixture.textBlock("会话 \(index) 的回答 \(turn)"), uuid: "a-\(index)-\(turn)")]
        }
    }

    /// 一台主机上 `count` 份会话，编号小的更新。
    private func makeModel(count: Int) async throws -> (model: AgentHistoryModel, sftp: MockSFTP, files: [AgentHistorySessionFile]) {
        let sessions = (1...count).map { index in
            (index: index, data: F.session(lines(index), title: "会话 \(index)"), age: TimeInterval(index * 60), project: F.project)
        }
        let sftp = await F.host(sessions)
        let model = AgentHistoryModel(source: ClaudeHistorySource(provider: sftp), preferredDirectory: F.directory,
                                      followTiming: FollowClock().timing(), followsCurrentProject: false)
        await model.start()
        await waitUntil { model.files.count == count && !model.hasMore }
        let files = try (1...count).map { index in try XCTUnwrap(model.files.first { $0.path == F.path(index) }) }
        return (model, sftp, files)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 选中并等第一页读回来。
    @discardableResult
    private func open(_ file: AgentHistorySessionFile, in model: AgentHistoryModel) async throws -> AgentTranscriptModel {
        model.select(file)
        let transcript = try XCTUnwrap(model.transcript)
        await waitUntil { transcript.hasFirstPage }
        XCTAssertTrue(transcript.hasFirstPage)
        return transcript
    }

    // MARK: 留着看过的

    func testSwitchingBackReusesTheTranscriptWithoutReadingAgain() async throws {
        let (model, sftp, files) = try await makeModel(count: 2)
        let first = try await open(files[0], in: model)
        let count = first.items.count
        try await open(files[1], in: model)
        XCTAssertEqual(model.recentTranscriptCount, 1)
        await sftp.resetCallCounters()

        model.select(files[0])
        XCTAssertTrue(model.transcript === first, "切回来还是那一份")
        XCTAssertTrue(first.hasFirstPage, "内容已经在了，界面不用出「读取中」")
        XCTAssertEqual(first.items.count, count)
        XCTAssertEqual(model.recentTranscriptCount, 1, "刚切走的那份留下了，拿出来用的这份不再占一格")
        // 没露着（没人调 `setTranscriptVisible`）：不跟随，一次都不该读。
        try await Task.sleep(for: .milliseconds(50))
        let stats = await sftp.statCalls
        let reads = await sftp.rangeReads
        XCTAssertFalse(stats.contains(files[0].path), "切回来又 stat 了一次")
        XCTAssertFalse(reads.contains { $0.path == files[0].path }, "切回来又读了一遍")
    }

    func testReopenedTranscriptPicksUpWhatWasWrittenWhileAway() async throws {
        let (model, sftp, files) = try await makeModel(count: 2)
        let first = try await open(files[0], in: model)
        try await open(files[1], in: model)

        // 切走期间会话还在跑，又写了一条。
        var grown = F.session(lines(1), title: "会话 1")
        grown.append(Data((ClaudeFixture.userText("切走之后才写的", uuid: "u-late") + "\n").utf8))
        await sftp.setFile(files[0].path, data: grown, mtime: Date())

        model.setTranscriptVisible(true)
        model.select(files[0])
        XCTAssertTrue(model.transcript === first)
        await waitUntil { first.items.contains { $0.id.contains("u-late") || $0.plainText.contains("切走之后才写的") } }
        XCTAssertTrue(first.items.contains { $0.plainText.contains("切走之后才写的") }, "实时跟随把切走期间写的接上")
        XCTAssertTrue(first.followsTail, "切回来是从末尾看：新来的跟着滚，不出「有新消息」")
        XCTAssertFalse(first.hasNewBelow)
    }

    func testAFileThatGrewByMoreThanAPageIsReadAgainFromItsEnd() async throws {
        let (model, sftp, files) = try await makeModel(count: 2)
        let first = try await open(files[0], in: model)
        try await open(files[1], in: model)

        // 列表里这一份大了不止一页（切走期间写了很多）：接着旧的往后读要读很久，不如从末尾重读。
        let grownSize = files[0].size + UInt64(AgentTranscriptLimits.pageBytes) + 1
        await sftp.setTree([
            F.root: [ClaudeFixture.entry(F.project, directory: true, mtime: Date())],
            "\(F.root)/\(F.project)": [
                ClaudeFixture.entry("\(F.sessionID(1)).jsonl", size: grownSize, mtime: Date()),
                ClaudeFixture.entry("\(F.sessionID(2)).jsonl", size: files[1].size, mtime: files[1].modifiedAt),
            ],
        ])
        await model.reload()
        await waitUntil { model.files.first { $0.path == files[0].path }?.size == grownSize }
        let relisted = try XCTUnwrap(model.files.first { $0.path == files[0].path })
        XCTAssertEqual(relisted.size, grownSize)

        let reopened = try await open(relisted, in: model)
        XCTAssertFalse(reopened === first, "长了一页以上：重新从末尾读")
    }

    func testJumpToLatestAndHitsDoNotReuseKeptTranscripts() async throws {
        let (model, _, files) = try await makeModel(count: 2)
        // 从搜索命中处打开的那份停在命中那里：切走不留，切回来是从末尾打开的新的一份。
        let line = lines(1)[0]
        let hit = AgentHistorySearchHit(itemID: "missing", role: .user,
                                        snippet: AgentHistorySnippet(before: "", match: "问题", after: ""), timestamp: nil,
                                        anchor: AgentTranscriptAnchor(lineOffset: 0, lineLength: line.utf8.count))
        let metadata = try XCTUnwrap(model.metadata[files[0].path])
        model.openHit(hit, in: AgentHistorySearchSession(file: files[0], metadata: metadata, hits: [hit], hasMoreHits: false))
        let atHit = try XCTUnwrap(model.transcript)
        XCTAssertTrue(atHit.opensAtHit)
        await waitUntil { atHit.hasFirstPage }
        try await open(files[1], in: model)
        XCTAssertEqual(model.recentTranscriptCount, 0, "从命中处打开的不留")
        let fromEnd = try await open(files[0], in: model)
        XCTAssertFalse(fromEnd === atHit)
        XCTAssertFalse(fromEnd.opensAtHit)

        // 「跳到最新」（会话跑完时也调它）是要重读：不拿留着的，也不把正开着的这份留下再拿回来。
        model.jumpToLatest()
        let latest = try XCTUnwrap(model.transcript)
        XCTAssertFalse(latest === fromEnd)
        await waitUntil { latest.hasFirstPage }
        XCTAssertTrue(latest.hasFirstPage)

        // 会话跑完之后的「重新从末尾读」（iOS 先取消选中再 `reopen`）：留着的那份不接着用。
        model.select(nil)
        XCTAssertEqual(model.recentTranscriptCount, 2)
        model.reopen(files[0])
        XCTAssertFalse(model.transcript === latest)
        XCTAssertEqual(model.recentTranscriptCount, 1, "只剩另一份会话的")
    }

    func testKeepsOnlyTheMostRecentFew() async throws {
        let limit = AgentTranscriptLimits.keptTranscripts
        let (model, _, files) = try await makeModel(count: limit + 3)
        var opened: [AgentTranscriptModel] = []
        for file in files { opened.append(try await open(file, in: model)) }
        XCTAssertEqual(model.recentTranscriptCount, limit, "正开着的那份不算，之前的只留最近 \(limit) 份")

        // 最早看的两份已经丢了，切回去是新读的；刚看过的还在。
        let oldest = try await open(files[0], in: model)
        XCTAssertFalse(oldest === opened[0])
        model.select(files[limit + 1])
        XCTAssertTrue(model.transcript === opened[limit + 1])
    }

    func testDeletedSessionIsNotKept() async throws {
        let (model, _, files) = try await makeModel(count: 2)
        try await open(files[0], in: model)
        try await open(files[1], in: model)
        XCTAssertEqual(model.recentTranscriptCount, 1)
        try await model.delete(files[0])
        XCTAssertEqual(model.recentTranscriptCount, 0, "删掉的会话，留着的对话一起丢")
    }

    // MARK: 少读、早读

    func testOpeningAsksForTheSizeAndTheLastChunkInOneCall() async throws {
        let (model, sftp, files) = try await makeModel(count: 2)
        await sftp.resetCallCounters()
        try await open(files[0], in: model)
        let path = files[0].path
        let tails = await sftp.tailReads.filter { $0 == path }.count
        let stats = await sftp.statCalls.filter { $0 == path }.count
        let reads = await sftp.rangeReads.filter { $0.path == path }.count
        XCTAssertEqual(tails, 1, "大小和最后一块一起要（SSH 上并成两次往返）")
        XCTAssertEqual(stats, 1, "第一页不该再单独取一次属性")
        XCTAssertEqual(reads, 1, "最后一块读过了，第一页不该再读一遍")
    }

    func testPressingARowStartsReadingAndSelectingItUsesThatRead() async throws {
        let (model, sftp, files) = try await makeModel(count: 3)
        let first = try await open(files[0], in: model)
        await sftp.resetCallCounters()

        // 按下、还没松手：选中的和右边的都不变，但已经在读了。
        model.prefetch(files[1])
        XCTAssertEqual(model.prefetchedPath, files[1].path)
        XCTAssertTrue(model.transcript === first)
        XCTAssertEqual(model.selectedFile?.path, files[0].path)
        for _ in 0..<300 {
            if await sftp.tailReads.contains(files[1].path) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(30))

        // 松手选中它：就是按下时读的那一份，不再读第二遍。
        model.select(files[1])
        let second = try XCTUnwrap(model.transcript)
        XCTAssertNil(model.prefetchedPath)
        await waitUntil { second.hasFirstPage }
        XCTAssertTrue(second.hasFirstPage)
        let tails = await sftp.tailReads.filter { $0 == files[1].path }.count
        XCTAssertEqual(tails, 1)
        XCTAssertTrue(second.items.contains { $0.plainText.contains("会话 2 的回答 3") })
    }

    func testPressingIsIgnoredForOpenOrKeptSessionsAndDroppedWhenAnotherIsSelected() async throws {
        let (model, sftp, files) = try await makeModel(count: 3)
        try await open(files[0], in: model)
        try await open(files[1], in: model)
        await sftp.resetCallCounters()

        model.prefetch(files[1])
        XCTAssertNil(model.prefetchedPath, "正开着的不用读")
        model.prefetch(files[0])
        XCTAssertNil(model.prefetchedPath, "留着的不用读")

        // 按在第三份上，却选了第一份（拖走了、松在别处）：先读着的那份不要了，也没动选中和列表。
        model.prefetch(files[2])
        XCTAssertEqual(model.prefetchedPath, files[2].path)
        XCTAssertNil(model.liveActivity(of: files[2]))
        model.select(files[0])
        XCTAssertNil(model.prefetchedPath)
        XCTAssertEqual(model.selectedFile?.path, files[0].path)
    }

    // MARK: 右边不闪

    func testCodeTabKeepsThePreviousPageWhileARecordIsStillReading() async throws {
        let (model, sftp, files) = try await makeModel(count: 1)
        await sftp.holdStat(files[0].path)
        model.select(files[0])
        let reading = try XCTUnwrap(model.transcript)
        XCTAssertFalse(reading.hasFirstPage)
        let run = UUID()
        func shown(_ target: CodeTabModel.Detail, presented: CodeTabModel.Detail?, waitedOut: ObjectIdentifier? = nil,
                   drawable: Bool = true) -> CodeTabModel.Detail {
            CodeTabDetailHold.shown(target: target, presented: presented, transcript: model.transcript,
                                    waitedOut: waitedOut, canStillDraw: { _ in drawable })
        }
        XCTAssertEqual(shown(.transcript, presented: .terminal(run)), .terminal(run), "记录还在读：接着画终端")
        XCTAssertEqual(shown(.transcript, presented: .console(run)), .console(run))
        XCTAssertEqual(shown(.transcript, presented: .empty), .empty)
        XCTAssertEqual(shown(.transcript, presented: nil), .transcript, "刚打开标签页：没有上一页可垫")
        XCTAssertEqual(shown(.transcript, presented: .transcript), .transcript, "记录之间切换由对话那一层自己垫")
        XCTAssertEqual(shown(.transcript, presented: .terminal(run), drawable: false), .transcript, "终端已经拿掉了")
        XCTAssertEqual(shown(.transcript, presented: .terminal(run), waitedOut: ObjectIdentifier(reading)), .transcript,
                       "等过头了：露出「读取中」")
        XCTAssertEqual(shown(.terminal(run), presented: .console(run)), .terminal(run), "只在换成记录时垫")
        XCTAssertEqual(shown(.empty, presented: .terminal(run)), .empty)

        await sftp.releaseStat(files[0].path)
        await waitUntil { reading.hasFirstPage }
        XCTAssertEqual(shown(.transcript, presented: .terminal(run)), .transcript, "第一页回来了")
    }

    func testHoldsThePreviousTranscriptOnlyWhileTheNewOneIsStillReading() async throws {
        let (model, sftp, files) = try await makeModel(count: 2)
        let first = try await open(files[0], in: model)
        typealias Stack = AgentHistoryTranscriptStack
        XCTAssertFalse(Stack.holds(presented: nil, current: first, waitedOut: nil), "第一次选：没有上一份可垫")
        XCTAssertFalse(Stack.holds(presented: first, current: first, waitedOut: nil))

        await sftp.holdStat(files[1].path)
        model.select(files[1])
        let second = try XCTUnwrap(model.transcript)
        XCTAssertTrue(Stack.holds(presented: first, current: second, waitedOut: nil), "新的还在读：接着画上一份")
        XCTAssertFalse(Stack.holds(presented: first, current: second, waitedOut: ObjectIdentifier(second)),
                       "等过头了：照常露出「读取中」")
        await sftp.releaseStat(files[1].path)
        await waitUntil { second.hasFirstPage }
        XCTAssertFalse(Stack.holds(presented: first, current: second, waitedOut: nil), "第一页回来了：换成新的")

        // 读失败的不垫着：要让人看到错误和「重试」。
        await sftp.setStatError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "连接已断开"]))
        model.jumpToLatest()
        let failed = try XCTUnwrap(model.transcript)
        await waitUntil { failed.errorMessage != nil }
        XCTAssertFalse(Stack.holds(presented: second, current: failed, waitedOut: nil))
    }

    /// 挂真的视图：读第一页之前 Metal 记录里只有最上那一行省略号（读屏念不出东西），所以「记录里有没有读屏念得出的项」
    /// 就是「画的是不是一份有内容的对话」。
    func testDetailKeepsShowingContentAcrossAFastSwitchAndShowsLoadingAfterTheHoldLimit() async throws {
        let (model, sftp, files) = try await makeModel(count: 3)
        try await open(files[0], in: model)
        let rect = NSRect(x: 0, y: 0, width: 760, height: 560)
        let host = NSHostingView(rootView: AgentHistoryTranscriptStack(history: model, onResume: { _ in })
            .frame(width: rect.width, height: rect.height))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        func showsContent() -> Bool {
            guard let view = host.firstScrollView()?.superview as? AgentTranscriptMetalView else { return false }
            return view.accessibilityChildrenForTesting.contains { $0 is NSAccessibilityElement }
        }
        func settle() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        settle()
        try await Task.sleep(for: .milliseconds(50))
        settle()
        XCTAssertTrue(showsContent(), "第一份对话挂上了")

        // 换一份，第一页还没回来：右边还是有内容的那份，不是「读取中」。
        await sftp.holdStat(files[1].path)
        model.select(files[1])
        let second = try XCTUnwrap(model.transcript)
        settle()
        XCTAssertFalse(second.hasFirstPage)
        XCTAssertTrue(showsContent(), "新的一页没回来就换成了「读取中」：会闪")

        // 很快回来了：直接换成新的那份。
        await sftp.releaseStat(files[1].path)
        await waitUntil { second.hasFirstPage }
        settle()
        try await Task.sleep(for: .milliseconds(50))
        settle()
        XCTAssertTrue(showsContent())

        // 读得慢（超过 `holdLimit`）：不一直停在旧的上面，露出「读取中」；回来之后照常显示。
        await sftp.holdStat(files[2].path)
        model.select(files[2])
        let third = try XCTUnwrap(model.transcript)
        settle()
        XCTAssertTrue(showsContent())
        try await Task.sleep(for: AgentHistoryTranscriptStack.holdLimit + .milliseconds(250))
        settle()
        XCTAssertFalse(showsContent(), "等过头了还垫着旧的：用户以为点了没反应")
        await sftp.releaseStat(files[2].path)
        await waitUntil { third.hasFirstPage }
        settle()
        try await Task.sleep(for: .milliseconds(50))
        settle()
        XCTAssertTrue(showsContent())

        // 切回看过的那份：内容当场就在。
        model.select(files[0])
        settle()
        try await Task.sleep(for: .milliseconds(50))
        settle()
        XCTAssertTrue(showsContent())
        XCTAssertTrue(try XCTUnwrap(model.transcript).hasFirstPage)
    }
}
