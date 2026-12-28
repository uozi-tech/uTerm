import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 预览的大纲：标题由 markdown-core 给（`mdcore_outline`），挑进大纲的规则同改前（swift-markdown 解析那一版）：
/// 只要顶层的标题（列表、引用里的不算），空标题不列，缩进从最大的那一级算起。
@MainActor
final class MarkdownOutlineTests: XCTestCase {
    private func outline(_ source: String) -> [MarkdownOutline.Entry] {
        let view = MarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), style: .preview)
        view.setMarkdown(source, isNewDocument: true, scrollsToEnd: false)
        return MarkdownOutline.entries(from: view.headings, source: view.sourceText)
    }

    func testCollectsTopLevelHeadingsWithTheirCoreIndex() {
        let entries = outline("""
        # uTerm

        intro

        ## 终端

        - item
          ## not a section

        > ## quoted

        ### 细节 `code` **bold**
        """)

        // 第 2、3 个标题在列表、引用里：不进大纲，但照样占着核心的顺序号（跳过去按它）。
        XCTAssertEqual(entries, [
            .init(index: 0, level: 1, title: "uTerm"),
            .init(index: 1, level: 2, title: "终端"),
            .init(index: 4, level: 3, title: "细节 code bold"),
        ])
    }

    func testSetextHeadingsCountButListItemsUnderlinedDoNot() {
        let entries = outline("""
        Title
        =====

        Part
        ----

        - item
        """)
        XCTAssertEqual(entries.map(\.title), ["Title", "Part"])
        XCTAssertEqual(entries.map(\.level), [1, 2])
    }

    func testSkipsEmptyHeadings() {
        XCTAssertEqual(outline("#\n\ntext\n\n##   \n"), [])
    }

    func testIndentStartsFromShallowestLevel() {
        let entries = outline("## A\n\n### B\n\n## C\n\n#### D\n")
        XCTAssertEqual(entries.map { MarkdownOutline.indent(of: $0, in: entries) }, [0, 1, 0, 2])
    }

    func testFrontMatterIsNotAHeading() {
        XCTAssertEqual(outline("---\ntitle: x\n---\n\n# Real\n").map(\.title), ["Real"])
    }

    /// 文内链接的锚点照 GitHub 的规则：小写、去标点、空格换 `-`，重名的加 `-1`。所有标题都算。
    func testAnchorsFollowGitHubSlugs() {
        let view = MarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), style: .preview)
        view.setMarkdown("# Getting Started!\n\n## 安装 uTerm\n\n## FAQ\n\n## FAQ\n", isNewDocument: true, scrollsToEnd: false)
        let headings = view.headings
        XCTAssertEqual(MarkdownOutline.heading(forAnchor: "getting-started", in: headings), 0)
        XCTAssertEqual(MarkdownOutline.heading(forAnchor: "安装-uterm", in: headings), 1)
        XCTAssertEqual(MarkdownOutline.heading(forAnchor: "%E5%AE%89%E8%A3%85-uterm", in: headings), 1)
        XCTAssertEqual(MarkdownOutline.heading(forAnchor: "faq", in: headings), 2)
        XCTAssertEqual(MarkdownOutline.heading(forAnchor: "faq-1", in: headings), 3)
        XCTAssertNil(MarkdownOutline.heading(forAnchor: "nope", in: headings))
    }
}

/// 预览里点链接：网页交给系统，`#锚点` 跳到标题，别的不动。
final class MarkdownDocumentLinkTests: XCTestCase {
    private let headings = [MarkdownCoreHandle.Heading(index: 0, level: 1, line: 1, title: "Intro"),
                            MarkdownCoreHandle.Heading(index: 1, level: 2, line: 3, title: "Next Step")]

    func testWebLinksOpenAnchorsJumpOthersStay() {
        XCTAssertEqual(MarkdownDocumentLink.action(for: "https://example.com/a", headings: { self.headings }),
                       .open(URL(string: "https://example.com/a")!))
        XCTAssertEqual(MarkdownDocumentLink.action(for: "mailto:a@example.com", headings: { self.headings }),
                       .open(URL(string: "mailto:a@example.com")!))
        XCTAssertEqual(MarkdownDocumentLink.action(for: "#next-step", headings: { self.headings }), .heading(1))
        XCTAssertEqual(MarkdownDocumentLink.action(for: "#missing", headings: { self.headings }), .none)
        XCTAssertEqual(MarkdownDocumentLink.action(for: "docs/other.md", headings: { self.headings }), .none)
        XCTAssertEqual(MarkdownDocumentLink.action(for: "file:///etc/passwd", headings: { self.headings }), .none)
        XCTAssertEqual(MarkdownDocumentLink.action(for: "ssh://host", headings: { self.headings }), .none)
    }
}

/// 大纲点了标题，预览真的滚过去（标题停在视口顶上）。
@MainActor
final class MarkdownOutlineJumpTests: XCTestCase {
    func testJumpScrollsPreviewToHeading() async throws {
        let source = (1...40).map { "## 第 \($0) 节\n\n正文第 \($0) 段，撑一点高度。\n\n- 一\n- 二\n" }.joined(separator: "\n")
        let control = MarkdownDocumentControl()
        let size = NSSize(width: 600, height: 400)
        let host = NSHostingView(rootView: MarkdownDocument(source: source, style: .preview, control: control)
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(control.view)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(view.scrollOffsetForTesting, view.pageFrame.minY, accuracy: 1, "新开的文档在顶上")

        let target = try XCTUnwrap(control.outline.last)
        XCTAssertEqual(target.title, "第 40 节")
        control.scrollToHeading(target.index)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, view.scrollOffsetForTesting < 1_000 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(view.scrollOffsetForTesting, 1_000, "没有滚到最后一节")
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
        let view = MarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), style: .preview)
        view.setMarkdown(source, isNewDocument: true, scrollsToEnd: false)
        let entries = MarkdownOutline.entries(from: view.headings, source: source)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await shot(MarkdownBody(buffer: buffer).frame(width: 720, height: 220),
                           size: NSSize(width: 720, height: 220), appearance: appearance, name: "md-header-\(name)")
            try await shot(AppKitHost { MarkdownOutlineList(entries: entries) { _ in } }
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
