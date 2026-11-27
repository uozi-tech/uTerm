import AppKit
import SwiftUI
import XCTest
@testable import uTerm

final class MarkdownOutlineTests: XCTestCase {
    func testCollectsTopLevelHeadingsWithBlockIndex() {
        let entries = MarkdownOutline.entries(in: """
        # uTerm

        intro

        ## 终端

        - item
          ## not a section

        > ## quoted

        ### 细节 `code` **bold**
        """)

        XCTAssertEqual(entries, [
            .init(blockIndex: 0, level: 1, title: "uTerm"),
            .init(blockIndex: 2, level: 2, title: "终端"),
            .init(blockIndex: 5, level: 3, title: "细节 code bold"),
        ])
    }

    func testSkipsEmptyHeadings() {
        XCTAssertEqual(MarkdownOutline.entries(in: "#\n\ntext\n\n##   \n"), [])
    }

    func testIndentStartsFromShallowestLevel() {
        let entries = MarkdownOutline.entries(in: "## A\n\n### B\n\n## C\n\n#### D\n")
        XCTAssertEqual(entries.map { MarkdownOutline.indent(of: $0, in: entries) }, [0, 1, 0, 2])
    }
}

/// 大纲点了标题，预览真的滚过去；目标在「继续渲染」后面时先放开再滚。
@MainActor
final class MarkdownOutlineJumpTests: XCTestCase {
    func testJumpScrollsPreviewToHeading() async throws {
        let source = Self.document(sections: 40)
        let target = try XCTUnwrap(MarkdownOutline.entries(in: source).last)
        let offset = try await scrollOffsetAfterJump(source: source, initialLimit: .max, to: target.blockIndex)
        XCTAssertGreaterThan(offset, 1_000, "没有滚到最后一节")
    }

    func testJumpPastRenderedWindowExpandsThenScrolls() async throws {
        let source = Self.document(sections: 40)
        let target = try XCTUnwrap(MarkdownOutline.entries(in: source).last)
        // 首屏只挂 10 块，最后一节在「继续渲染」后面。
        XCTAssertGreaterThan(target.blockIndex, 10)
        let offset = try await scrollOffsetAfterJump(source: source, initialLimit: 10, to: target.blockIndex)
        XCTAssertGreaterThan(offset, 1_000, "没有放开后面的块再滚过去")
    }

    private func scrollOffsetAfterJump(source: String, initialLimit: Int, to index: Int) async throws -> CGFloat {
        let state = JumpState()
        let size = NSSize(width: 600, height: 400)
        let host = NSHostingView(rootView: JumpHost(source: source, initialLimit: initialLimit, state: state)
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }

        try await Task.sleep(for: .milliseconds(300))
        let scrollView = try XCTUnwrap(Self.scrollView(in: host))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 1)

        state.jump = MarkdownJump(blockIndex: index)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            if scrollView.contentView.bounds.origin.y > 1_000 { break }
        }
        return scrollView.contentView.bounds.origin.y
    }

    private static func document(sections: Int) -> String {
        (1...sections).map { "## 第 \($0) 节\n\n正文第 \($0) 段，撑一点高度。\n\n- 一\n- 二\n" }
            .joined(separator: "\n")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews {
            if let found = scrollView(in: sub) { return found }
        }
        return nil
    }
}

@MainActor @Observable
private final class JumpState {
    var jump: MarkdownJump?
}

private struct JumpHost: View {
    let source: String
    let initialLimit: Int
    let state: JumpState

    var body: some View {
        MarkdownRenderer(source: source, initialBlockLimit: initialLimit, jump: state.jump)
    }
}

/// 顶栏（路径 + 大纲按钮 + 切换）和大纲弹层的样子。截图给人看（按需）：`TEST_RUNNER_UTERM_STYLE_SHOTS=1`，图挂成 XCTest 附件。
@MainActor
final class MarkdownHeaderSnapshotTests: XCTestCase {
    func testSnapshot() async throws {
        guard (ProcessInfo.processInfo.environment["UTERM_STYLE_SHOTS"] ?? "").isEmpty == false else {
            throw XCTSkip("设置 UTERM_STYLE_SHOTS=1 才拍")
        }
        let source = """
        # uTerm：Mac 和 iPhone 上的服务器工作台

        uTerm 今天正式公开了。

        ## 终端

        ### 分屏与标签页

        ## 文件

        ## 远程控制 `Mac`
        """
        let buffer = FileBuffer(remotePath: "/Users/someone/Documents/notes/uterm-intro.md", kind: .markdown)
        buffer.text = source
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await shot(MarkdownBody(buffer: buffer).frame(width: 720, height: 220),
                           size: NSSize(width: 720, height: 220), appearance: appearance, name: "md-header-\(name)")
            try await shot(MarkdownOutlineList(entries: MarkdownOutline.entries(in: source)) { _ in }
                               .background(Color(nsColor: .windowBackgroundColor)),
                           size: NSSize(width: 300, height: 200), appearance: appearance, name: "md-outline-\(name)")
        }
    }

    private func shot(_ view: some View, size: NSSize, appearance: NSAppearance.Name, name: String) async throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        window.appearance = NSAppearance(named: appearance)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let attachment = XCTAttachment(data: try XCTUnwrap(rep.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = "\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
