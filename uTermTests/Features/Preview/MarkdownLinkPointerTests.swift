import AppKit
import Markdown
import SwiftUI
import XCTest
@testable import uTerm

/// Markdown 正文里的链接悬停换手形光标（用户报过两次：控制台聊天里的网址悬停不换）。钉住三件事：链接那几段被标出来、
/// 画的时候记下的位置正好是链接那一截（不是整段）、可选中的文字里鼠标在链接上时 SwiftUI 选中的指针样式是手形，
/// 而点按照常落到文字上。
@MainActor
final class MarkdownLinkPointerTests: XCTestCase {
    private func paragraph() -> AttributedString {
        var link = AttributedString("https://github.com/0xJacky/nginx-ui")
        link.link = URL(string: "https://github.com/0xJacky/nginx-ui")
        return AttributedString("两个 advisory 都贴了评论：") + link + AttributedString(" 之后再看")
    }

    func test_only_paragraphs_with_links_are_tracked() {
        XCTAssertTrue(MarkdownLinkText.hasLinks(paragraph()))
        XCTAssertFalse(MarkdownLinkText.hasLinks(AttributedString("没有链接的一段")))
    }

    func test_renderer_records_where_the_link_is_drawn() throws {
        let box = MarkdownLinkRects()
        let view = MarkdownLinkText.text(paragraph())
            .font(.system(size: 14))
            .fixedSize()
            .textRenderer(MarkdownLinkRenderer(box: box))
        let renderer = ImageRenderer(content: view)
        let image = try XCTUnwrap(renderer.nsImage)
        let width = image.size.width

        XCTAssertFalse(box.rects.isEmpty, "画的时候记下了链接的位置")
        let link = box.rects.reduce(CGRect.null) { $0.union($1) }
        XCTAssertGreaterThan(link.minX, 40, "前面那段中文不算链接")
        XCTAssertLessThan(link.maxX, width - 20, "后面那段也不算")
        XCTAssertTrue(box.contains(CGPoint(x: link.midX, y: link.midY)))
        XCTAssertFalse(box.contains(CGPoint(x: 5, y: link.midY)), "悬停在前面的字上：不换光标")
    }
}

extension MarkdownLinkPointerTests {
    /// 拼出来的 `Text` 排的就是原文（插值的键不进文案目录、不被翻译）。
    func test_composed_text_reads_as_the_original() throws {
        let box = MarkdownLinkRects()
        let plain = ImageRenderer(content: Text(paragraph()).font(.system(size: 14)).fixedSize())
        let marked = ImageRenderer(content: MarkdownLinkText.text(paragraph()).font(.system(size: 14)).fixedSize()
            .textRenderer(MarkdownLinkRenderer(box: box)))
        let a = try XCTUnwrap(plain.nsImage), b = try XCTUnwrap(marked.nsImage)
        XCTAssertEqual(a.size.width, b.size.width, accuracy: 0.5, "和一整段 Text 排得一样宽")
        XCTAssertEqual(a.size.height, b.size.height, accuracy: 0.5)
    }
}

/// 可选中的文字（`.textSelection(.enabled)`）。SwiftUI 在文字最里层挂了 I 形指针，里层优先，
/// 在外面挂 `pointerStyle` 换不掉：第一次修只钉了链接的位置，到了控制台里光标还是不变。
extension MarkdownLinkPointerTests {
    private static let size = CGSize(width: 400, height: 60)

    private func host(hovering: Bool = true, opened: @escaping (URL) -> Void = { _ in }) async throws -> (NSWindow, NSView) {
        // 一块一个 `Text` 的那一套（文件预览、流式的侧栏对话）。控制台的消息现在排在文本视图里
        // （`MarkdownSelectableText`），链接的光标、点按由 `NSTextView` 管，见 `MarkdownSelectableTextTests`。
        let document = Markdown.Document(parsing: "两个评论：https://github.com/0xJacky/nginx-ui 之后再看")
        let root = MarkdownBlocks(document: document, style: .console)
            .font(.system(size: ConsoleMarkdown.fontSize))
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { opened($0); return .handled })
            .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        let view = NSHostingView(rootView: root)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: Self.size), contentView: view,
                                      key: true,
                                      placement: .transparentOnScreen(cursorAt: hovering
                                          ? NSPoint(x: 150, y: Self.size.height - 9) : ProbeWindow.mouseBlindOrigin))
        window.isReleasedWhenClosed = false
        try await Task.sleep(for: .milliseconds(600))
        guard hovering else { return (window, view) }
        let probe = try XCTUnwrap(window as? ProbeWindow.Unconstrained)
        ProbeWindow.deliverRestingCursor(probe)
        for _ in 0..<20 where !hasPointerView(view) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(hasPointerView(view), "鼠标进到这一段：挂上换光标的那一层")
        MarkdownLinkPointerView.eventType = { .mouseMoved }
        for _ in 0..<5 {
            ProbeWindow.deliverRestingCursor(probe)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(hasPointerView(view), "停在链接上：那一层认领了鼠标，不会因此被拿掉")
        }
        MarkdownLinkPointerView.eventType = { NSApp.currentEvent?.type }
        return (window, view)
    }

    private func hasPointerView(_ view: NSView) -> Bool {
        view is MarkdownLinkPointerView || view.subviews.contains(where: hasPointerView)
    }

    private func event(_ type: NSEvent.EventType, x: CGFloat, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: Self.size.height - 9), modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 0))
    }

    /// 鼠标移到这里时 SwiftUI 选中的指针样式（`PointerBridge` 的内部状态：测试宿主不是前台 App，系统光标不会真的变）。
    private func pointer(x: CGFloat, window: NSWindow, view: NSView) throws -> String {
        let bridge = view.trackingAreas.compactMap { $0.owner as? NSObject }
            .first { String(describing: type(of: $0)).contains("PointerBridge") }
        guard let bridge else { throw XCTSkip("这个系统上 SwiftUI 换了管指针的办法") }
        MarkdownLinkPointerView.eventType = { .mouseMoved }
        defer { MarkdownLinkPointerView.eventType = { NSApp.currentEvent?.type } }
        bridge.perform(NSSelectorFromString("mouseMoved:"), with: try event(.mouseMoved, x: x, in: window))
        guard let state = Mirror(reflecting: bridge).children.first(where: { $0.label == "currentStyleResponder" }) else {
            throw XCTSkip("这个系统上 SwiftUI 换了管指针的办法")
        }
        var value: Any = state.value
        while [.optional, .enum].contains(Mirror(reflecting: value).displayStyle) {
            guard let inner = Mirror(reflecting: value).children.first?.value else { return "none" }
            value = inner
        }
        let style = try XCTUnwrap(Mirror(reflecting: value).children.first { $0.label == "style" })
        return String(describing: style.value)
    }

    /// 那一层是 NSView：鼠标不在的段落不挂，大文档才不会多出上万个。
    func test_paragraphs_without_the_mouse_have_no_pointer_view() async throws {
        let (window, view) = try await host(hovering: false)
        defer { window.close() }
        XCTAssertFalse(hasPointerView(view))
    }

    func test_selectable_text_shows_the_hand_over_the_link_only() async throws {
        let (window, view) = try await host()
        defer { window.close() }
        XCTAssertTrue(try pointer(x: 10, window: window, view: view).contains("horizontalText"), "前面的字：照常是 I 形")
        XCTAssertTrue(try pointer(x: 150, window: window, view: view).contains("link"), "链接上：手形")
        XCTAssertTrue(try pointer(x: 340, window: window, view: view).contains("horizontalText"), "后面的字：照常是 I 形")
    }

    /// 换光标不拦点按：链接照常点得开、按在链接上也能开始选字（点按落在文字上，不落在换光标的那一层）。
    func test_clicks_and_scrolling_go_to_the_text() async throws {
        let (window, view) = try await host()
        defer { window.close() }
        defer { MarkdownLinkPointerView.eventType = { NSApp.currentEvent?.type } }
        let point = NSPoint(x: 150, y: view.isFlipped ? 9 : Self.size.height - 9)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .rightMouseDown, .scrollWheel, .pressure] {
            MarkdownLinkPointerView.eventType = { type }
            XCTAssertFalse(view.hitTest(point) is MarkdownLinkPointerView, "\(type) 落在文字上")
        }
    }

    func test_link_still_opens_when_clicked() async throws {
        var opened: [URL] = []
        let (window, _) = try await host { opened.append($0) }
        defer { window.close() }
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try event(type, x: 150, in: window), atStart: false)
            try await Task.sleep(for: .milliseconds(80))
        }
        for _ in 0..<20 where opened.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/0xJacky/nginx-ui"])
    }
}
