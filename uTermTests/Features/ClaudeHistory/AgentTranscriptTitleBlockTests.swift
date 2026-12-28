import AppKit
import XCTest
@testable import uTerm

/// 对话顶上的标题块：标题旁有「上下文」标记时，窄的格子里标题不能被定宽的标记压得只剩一两个字。
///
/// 2026-11-29 用户截图（iPhone 竖屏、英文界面）：标题挤成「Xı」，旁边「Updating」「Context 241K」两个标记完整显示。
/// 改法：一行放不下时标题独占第一行，标记挪到第二行开头（`AgentTranscriptTitleView`）。真窗口渲染、读字判定。
@MainActor
final class AgentTranscriptTitleBlockTests: XCTestCase {
    private let title = "Fix nginx upstream timeout"

    private func makeTranscript() async -> AgentTranscriptModel {
        let path = "/home/deploy/.claude/projects/-srv-app/\(ClaudeFixture.sessionID).jsonl"
        let usageLine = ClaudeFixture.assistant(ClaudeFixture.textBlock("Done."), uuid: "a-1")
            .replacingOccurrences(of: #""content":["#,
                                  with: #""usage":{"input_tokens":241000,"output_tokens":5},"content":["#)
        let sftp = MockSFTP()
        await sftp.setFile(path, data: ClaudeFixture.file([ClaudeFixture.userText("hi"), usageLine]), mtime: Date())
        let file = AgentHistorySessionFile(sessionID: ClaudeFixture.sessionID,
                                           project: AgentHistoryProject(id: "-srv-app", path: "/home/deploy/.claude/projects/-srv-app",
                                                                        modifiedAt: nil),
                                           path: path, size: 0, modifiedAt: Date())
        let transcript = AgentTranscriptModel(file: file, pager: ClaudeTranscriptPager(provider: sftp, path: path))
        while !transcript.reachedStart { await transcript.loadEarlier() }
        return transcript
    }

    private func renderedText(width: CGFloat, transcript: AgentTranscriptModel) async throws -> String {
        let metadata = AgentHistorySessionMetadata(title: title, isListed: true, lastDirectory: "/srv/app",
                                                   resumeDirectory: "/srv/app", gitBranch: "main", lastActivity: Date())
        let rect = NSRect(x: 0, y: 0, width: width, height: 80)
        let host = NSView(frame: rect)
        host.wantsLayer = true
        host.layer?.backgroundColor = .white
        host.appearance = NSAppearance(named: .aqua)
        let title = AgentTranscriptTitleView(transcript: transcript, metadata: { metadata })
        title.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(title)
        NSLayoutConstraint.activate([title.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8), title.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
                                     title.topAnchor.constraint(equalTo: host.topAnchor, constant: 8)])
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try? await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "title-block-\(Int(width))"
        attachment.lifetime = .keepAlways
        add(attachment)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("title-block-\(Int(width)).png")
        try? png.write(to: url)
        print("[title-block-png] \(url.path)")
        let text = await VisionTextProbe.text(png, languageCorrection: false)
        return try XCTUnwrap(text, "识别器超时")
    }

    func testNarrowTitleKeepsItsWordsBesideTheUsageBadge() async throws {
        let transcript = await makeTranscript()
        XCTAssertNotNil(transcript.latestUsage, "夹具要带一次用量，标题旁才有「上下文」标记")

        // 宽的：一行放下（标题、标记都在）。
        let wide = try await renderedText(width: 640, transcript: transcript)
        XCTAssertTrue(wide.contains("nginx upstream"), "宽的格子标题整句可读：\(wide)")

        // 窄的（iPhone 竖屏、两个标记都在时标题块只剩一百多点）：标题不能被标记挤得只剩几个字。
        let narrow = try await renderedText(width: 180, transcript: transcript)
        XCTAssertTrue(narrow.contains("nginx"), "窄的格子标题被标记挤掉了：\(narrow)")
        // 标记本身不读：灰底小字识别器常常读不出来。标记挪到第二行开头的样子见附件 title-block-180。
    }
}
