import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// Metal 记录（`AgentTranscriptMetalMessages`）的周边，同现在的记录：从搜索命中处打开停在命中那一条、垫上底色、底下有
/// 「加载更晚的消息」；顶上「加载更早的消息」读到头就没了；停在底上跟着新内容走，往上翻了来新内容亮「有新消息」，
/// 自己滚回底就消掉。经真的模型（假 SFTP 上的 Claude 记录）和 `AgentTranscriptPane` 挂上。
@MainActor
final class AgentTranscriptMetalSurroundingsTests: XCTestCase {
    private let root = "/home/user/.claude/projects"
    private let project = "-home-user-projects-demo"
    private var path: String { "\(root)/\(project)/\(ClaudeFixture.sessionID).jsonl" }

    private func turn(_ index: Int, outputBytes: Int = 0, question: String? = nil) -> [String] {
        var lines = [ClaudeFixture.userText(question ?? "第 \(index) 个问题：这一步为什么报错？", uuid: "u-\(index)")]
        let answer = "## 第 \(index) 轮\n\n" + String(repeating: "先确认是哪一步失败的，再看日志和权限。", count: 10)
        lines.append(ClaudeFixture.assistant(ClaudeFixture.textBlock(answer) + ","
            + ClaudeFixture.toolUse(id: "t-\(index)", name: "Bash", input: #"{"command":"ls -la"}"#), uuid: "a-\(index)"))
        let output = "ok\n" + String(repeating: "-rw-r--r-- 1 deploy deploy 0 app.log\n", count: outputBytes / 38)
        lines.append(ClaudeFixture.toolResult(id: "t-\(index)", text: output))
        return lines
    }

    private var file: AgentHistorySessionFile {
        AgentHistorySessionFile(sessionID: ClaudeFixture.sessionID,
                                project: AgentHistoryProject(id: project, path: "\(root)/\(project)", modifiedAt: nil),
                                path: path, size: 0, modifiedAt: Date())
    }

    private func mount(_ transcript: AgentTranscriptModel) async throws -> (NSWindow, AgentTranscriptMetalView, NSScrollView) {
        let rect = NSRect(x: 0, y: 0, width: 760, height: 620)
        let host = NSHostingView(rootView: AgentTranscriptPane(transcript: transcript, metadata: nil, canResume: false,
                                                               onResume: {}))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        // 等到文档挂上、排好、画出第一帧（不是等固定时间：进程里第一次挂 Metal 文档要 750–870ms，之后 20–40ms，
        // 2026-12-19 在本分支与分支起点 255b9e516 各量 16 次，分布一样）。
        await waitUntil(.seconds(10)) {
            host.layoutSubtreeIfNeeded()
            guard let view = host.firstScrollView()?.superview as? AgentTranscriptMetalView else { return false }
            return view.hasDocument && view.firstFrameTime != nil
        }
        let scroll = try XCTUnwrap(host.firstScrollView(), "10 秒内没挂上记录")
        let view = try XCTUnwrap(scroll.superview as? AgentTranscriptMetalView, "挂上的不是 Metal 记录")
        return (window, view, scroll)
    }

    private func wheel(_ delta: Int) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
        return NSEvent(cgEvent: cg)!
    }

    private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// 从搜索命中处打开：命中那一条在视口里、垫了底色；后面还没读完，底下是「加载更晚的消息」。
    func testOpensAtSearchHitWithItMarked() async throws {
        let hitText = "命中的就是这一句"
        var lines: [String] = []
        for index in 0..<60 { lines += turn(index, outputBytes: 4_000) }
        let hitIndex = lines.count
        lines += turn(60, question: hitText)
        for index in 61..<160 { lines += turn(index, outputBytes: 4_000) }
        let offset = lines[..<hitIndex].reduce(0) { $0 + $1.utf8.count + 1 }
        let anchor = AgentTranscriptAnchor(lineOffset: UInt64(offset), lineLength: lines[hitIndex].utf8.count)
        let sftp = MockSFTP()
        await sftp.setFile(path, data: ClaudeFixture.file(lines), mtime: Date())
        let transcript = AgentTranscriptModel(file: file, pager: ClaudeTranscriptPager(provider: sftp, path: path, anchor: anchor),
                                              opensAt: "\(offset).0")
        await transcript.loadEarlier()
        XCTAssertTrue(transcript.items.contains { $0.kind == .userText(hitText) }, "命中的那一条没读进来")
        XCTAssertFalse(transcript.reachedEnd, "夹具要让后面还有没读的")

        let (window, view, scroll) = try await mount(transcript)
        defer { window.orderOut(nil) }
        await waitUntil { view.markFrameForTesting != nil }
        var mark = try XCTUnwrap(view.markFrameForTesting, "命中那一条没垫底色")
        var visible = scroll.documentVisibleRect
        print("[metal-surroundings] 命中处 \(mark)，视口 \(visible)")
        XCTAssertTrue(visible.contains(NSPoint(x: mark.midX, y: mark.minY + 8)), "命中那一条不在视口里")

        // 往后读一页：视口不被拽到底，命中那一条放回视口中间（第一页里它后面没几行，之前放不到中间）。
        await transcript.loadLater()
        try await Task.sleep(for: .milliseconds(400))
        mark = try XCTUnwrap(view.markFrameForTesting, "往后读了一页，底色没了")
        visible = scroll.documentVisibleRect
        print("[metal-surroundings] 往后读一页后：命中处 \(mark)，视口 \(visible)，页面 \(view.pageFrame)")
        XCTAssertFalse(view.isAtEnd, "往后读了一页被拽到了底")
        XCTAssertEqual(mark.midY, visible.midY, accuracy: 24, "命中那一条不在视口中间（上面的行排准后被挤开了）")
        XCTAssertTrue(view.sourceText.contains(AgentHistoryText.loadLater), "底下没有「加载更晚的消息」")
        XCTAssertTrue(view.sourceText.contains("加载更早的消息"), "顶上没有「加载更早的消息」")
    }

    /// 顶上「加载更早的消息」：读到开头就没了，第一条消息排在最上面。
    func testLoadEarlierRowGoesAwayAtTheStart() async throws {
        var lines: [String] = []
        for index in 0..<120 { lines += turn(index, outputBytes: 4_000) }
        let sftp = MockSFTP()
        await sftp.setFile(path, data: ClaudeFixture.file(lines), mtime: Date())
        let transcript = AgentTranscriptModel(file: file, pager: ClaudeTranscriptPager(provider: sftp, path: path))
        await transcript.loadEarlier()
        XCTAssertFalse(transcript.reachedStart, "夹具要分成几页读")
        let (window, view, _) = try await mount(transcript)
        defer { window.orderOut(nil) }
        XCTAssertTrue(view.sourceText.hasPrefix("![加载更早的消息](uterm-art:"), String(view.sourceText.prefix(120)))
        XCTAssertTrue(view.isAtEnd, "打开停在最后一条")

        while !transcript.reachedStart { await transcript.loadEarlier() }
        await waitUntil { view.sourceText.hasPrefix("> ") }
        XCTAssertFalse(view.sourceText.contains("加载更早的消息"), "读到头了还在")
        XCTAssertTrue(view.sourceText.hasPrefix("> "), "第一条（你说的话）排在最上面：\(view.sourceText.prefix(80))")
    }

    /// 停在底上：新内容来了跟着到底。往上翻了：不动，亮「有新消息」；自己滚回底，跟着走、提示消掉。
    func testFollowsTheTailOrShowsNewMessages() async throws {
        var lines: [String] = []
        for index in 0..<30 { lines += turn(index) }
        let sftp = MockSFTP()
        await sftp.setFile(path, data: ClaudeFixture.file(lines), mtime: Date())
        let transcript = AgentTranscriptModel(file: file, pager: ClaudeTranscriptPager(provider: sftp, path: path))
        while !transcript.reachedStart { await transcript.loadEarlier() }
        let (window, view, scroll) = try await mount(transcript)
        defer { window.orderOut(nil) }
        XCTAssertTrue(view.isAtEnd)

        func append(_ index: Int) async throws {
            var data = try await sftp.readRange(path, offset: 0, length: Int.max / 2)
            data.append(ClaudeFixture.file(turn(index)))
            await sftp.setFile(path, data: data, mtime: Date())
            await transcript.followOnce()
        }

        try await append(30)
        await waitUntil { view.sourceText.contains("第 30 轮") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(view.isAtEnd, "停在底上的跟着新内容到底")
        XCTAssertFalse(transcript.hasNewBelow)

        // 往上翻一截。
        for _ in 0..<6 {
            scroll.scrollWheel(with: wheel(300))
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertFalse(view.isAtEnd)
        XCTAssertFalse(transcript.followsTail, "往上翻了还在跟")
        let top = scroll.documentVisibleRect.minY

        try await append(31)
        await waitUntil { view.sourceText.contains("第 31 轮") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(transcript.hasNewBelow, "没亮「有新消息」")
        XCTAssertFalse(view.isAtEnd, "往上翻着被拽到了底")
        XCTAssertEqual(scroll.documentVisibleRect.minY, top, accuracy: 2, "往上翻着的视口动了")

        // 自己滚回底。
        for _ in 0..<40 where !view.isAtEnd {
            scroll.scrollWheel(with: wheel(-400))
            try await Task.sleep(for: .milliseconds(16))
        }
        XCTAssertTrue(view.isAtEnd)
        XCTAssertTrue(transcript.followsTail, "回到底了还不跟")
        XCTAssertFalse(transcript.hasNewBelow, "回到底了提示还在")
    }
}
