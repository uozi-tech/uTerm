import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// Markdown 预览和会话记录滚到头不回弹（2026-12-12 用户要求「滚动弹簧效果关掉」）。
/// SwiftUI 的 `scrollBounceBehavior(.basedOnSize)` 只管内容不满一屏的时候，内容够长照样回弹，得改底下 NSScrollView 的弹性。
@MainActor
final class MarkdownScrollBounceTests: XCTestCase {
    private let size = NSSize(width: 480, height: 300)

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    /// 最外面那个滚动视图（代码块是嵌在里面横着滚的）。
    private func outerScroll<Content: View>(_ root: Content, settle: () async throws -> Void = {}) async throws -> NSScrollView {
        let host = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: host.frame, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        try await settle()
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if let scroll = scrollViews(in: host).first, scroll.verticalScrollElasticity == .none { return scroll }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(scrollViews(in: host).first, "要有滚动视图")
    }

    private var longDocument: String {
        (1...40).map { "## 第 \($0) 节\n\n这一段够长，让文档比视口高出好几屏。" }.joined(separator: "\n\n")
    }

    func test_markdown_preview_does_not_bounce() async throws {
        let scroll = try await outerScroll(MarkdownDocument(source: longDocument, style: .preview))
        XCTAssertGreaterThan(scroll.documentView?.frame.height ?? 0, size.height, "内容比视口高")
        XCTAssertEqual(scroll.verticalScrollElasticity, .none)
        XCTAssertEqual(scroll.horizontalScrollElasticity, .none)
    }

    func test_transcript_does_not_bounce() async throws {
        let path = "/home/user/.claude/projects/-home-user-projects-demo/\(ClaudeFixture.sessionID).jsonl"
        let lines = (0..<20).map {
            ClaudeFixture.assistant(ClaudeFixture.textBlock("第 \($0) 条回答。\n\n" + longDocument), uuid: "a-\($0)")
        }
        let sftp = MockSFTP()
        await sftp.setFile(path, data: ClaudeFixture.file(lines), mtime: Date())
        let file = AgentHistorySessionFile(
            sessionID: ClaudeFixture.sessionID,
            project: AgentHistoryProject(id: "-home-user-projects-demo", path: "/home/user/.claude/projects/-home-user-projects-demo",
                                         modifiedAt: nil),
            path: path, size: 0, modifiedAt: Date())
        let transcript = AgentTranscriptModel(file: file, pager: ClaudeTranscriptPager(provider: sftp, path: path))
        await transcript.loadEarlier()
        let scroll = try await outerScroll(AgentTranscriptPane(transcript: transcript, metadata: nil, canResume: false, onResume: {}))
        XCTAssertGreaterThan(scroll.documentView?.frame.height ?? 0, size.height, "内容比视口高")
        XCTAssertEqual(scroll.verticalScrollElasticity, .none)
        XCTAssertEqual(scroll.horizontalScrollElasticity, .none)
    }
}
