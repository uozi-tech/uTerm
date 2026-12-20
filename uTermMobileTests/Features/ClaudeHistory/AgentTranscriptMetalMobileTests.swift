import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// iOS 的会话记录 Metal 宿主视图（`AgentTranscriptMetalView+iOS.swift`）：挂进窗口、喂一份记录，打开就停在末尾、
/// 画出了字（读回核心画的那一帧），读屏看得见各项、按下工具行就展开（元素表跟着多出展开的内容）。
@MainActor
final class AgentTranscriptMetalMobileTests: XCTestCase {
    private func items() -> [AgentTranscriptItem] {
        var items: [AgentTranscriptItem] = []
        for index in 0..<4 {
            items.append(AgentTranscriptItem(id: "u\(index)", kind: .userText("第 \(index) 个问题：这个函数做什么？")))
            let call = AgentToolCall(toolUseID: "t\(index)", name: "Bash", summary: "ls -la",
                                     result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("a\nb", limit: 100),
                                                             isError: false, imageCount: 0))
            items.append(AgentTranscriptItem(id: "t\(index)", kind: .toolCall(call)))
            items.append(AgentTranscriptItem(id: "a\(index)", kind: .assistantText("""
                ## 第 \(index) 段回答

                正文 **加粗**、`行内代码` 和 [链接](https://example.com)。

                ```swift
                let x = \(index)
                ```
                """)))
        }
        items.append(AgentTranscriptItem(id: "last", kind: .assistantText("最后一句回答 Zebra。")))
        return items
    }

    private final class Box {
        var document: AgentTranscriptDocument
        init(_ document: AgentTranscriptDocument) { self.document = document }
    }

    /// 读回核心最后画的那一帧，数不透明的像素（背景透明）。
    private func inkedPixels(_ layer: MarkdownDocumentMetalLayer) throws -> Int {
        var shot = try XCTUnwrap(MetalShot(layer), "核心没有取画面")
        for _ in 0..<40 where shot.inkFraction() == 0 {
            Thread.sleep(forTimeInterval: 0.05)
            shot = try XCTUnwrap(MetalShot(layer))
        }
        return Int((shot.inkFraction() * Double(shot.width * shot.height)).rounded())
    }

    /// 给人看的一张：画面垫上白底存成 PNG（`NSTemporaryDirectory()`，路径打在日志里）。
    private func saveShot(_ layer: MarkdownDocumentMetalLayer, name: String) throws {
        let image = try XCTUnwrap(MetalShot(layer)?.image(over: 255))
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name).png")
        try XCTUnwrap(UIImage(cgImage: image).pngData()).write(to: url)
        print("[metal-shot] \(url.path)")
    }

    /// 打开时第一帧就是完整的：工具行不先画成一排占位的灰点再换成字（2026-12-20 用户报，Mac 上的用例见
    /// `AgentTranscriptFirstFrameTests`）。
    func testOpeningDrawsToolRowsInTheFirstFrame() async throws {
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = false }
        let size = CGSize(width: 390, height: 700)
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        defer { window.isHidden = true }
        let view = AgentTranscriptMetalView(frame: CGRect(origin: .zero, size: size))
        host.view.addSubview(view)
        let items = (0..<60).flatMap { index in
            [AgentTranscriptItem(id: "a\(index)", kind: .assistantText("第 \(index) 步：看一下这个文件。")),
             AgentTranscriptItem(id: "t\(index)", kind: .toolCall(AgentToolCall(
                toolUseID: "t\(index)", name: "Bash", summary: "cat step-\(index).log",
                result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("ok", limit: 100), isError: false,
                                        imageCount: 0))))]
        }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items).rows)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        let first = try XCTUnwrap(MetalShot.ofFrameJustDrawn(view.canvasLayer), "挂上就该画了第一帧")
        try await Task.sleep(for: .milliseconds(500))
        await waitUntil { view.frameIsCurrent }
        let last = try XCTUnwrap(MetalShot.ofFrameJustDrawn(view.canvasLayer))
        XCTAssertTrue(view.isAtEnd, "打开没停在末尾")
        XCTAssertGreaterThan(last.inkFraction(), 0.005, "得画出了字")
        XCTAssertTrue(first.looksSame(as: last), "第一帧和停稳之后的不一样")
    }

    func testOpensAtEndDrawsAndVoiceOverExpandsARow() async throws {
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = false }
        let size = CGSize(width: 390, height: 700)
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        defer { window.isHidden = true }
        let view = AgentTranscriptMetalView(frame: CGRect(origin: .zero, size: size))
        host.view.addSubview(view)
        let box = Box(AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items()).rows))
        view.artLookup = { box.document.art(forAddress: $0) }
        view.accessibilityEntries = { box.document.accessibilityEntries() }
        view.onKey = { key in
            if let edit = box.document.toggle(key) { view.replace(edit) }
        }
        view.setMarkdown(box.document.markdown, isNewDocument: true, scrollsToEnd: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while view.firstFrameTime == nil || !view.frameIsCurrent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(view.firstFrameTime, "没画第一帧")
        XCTAssertTrue(view.isAtEnd, "打开没停在末尾")
        XCTAssertGreaterThan(try inkedPixels(view.canvasLayer), 2_000, "没画出字")

        try saveShot(view.canvasLayer, name: "transcript-metal-ios")

        let elements = view.accessibilityChildrenForTesting.compactMap { $0 as? UIAccessibilityElement }
        XCTAssertGreaterThanOrEqual(elements.count, 10, "读屏看不见记录的各项")
        let last = try XCTUnwrap(elements.last { ($0.accessibilityLabel ?? "").contains("Zebra") }, "最后一句读屏念不到")
        XCTAssertTrue(window.bounds.insetBy(dx: -1, dy: -1).intersects(window.convertFromScreenCoordinates(last.accessibilityFrame)),
                      "最后一句不在屏上：\(last.accessibilityFrame)")
        XCTAssertNotNil(elements.first { $0.accessibilityLabel == "你" && $0.accessibilityValue == "第 0 个问题：这个函数做什么？" })
        let tool = try XCTUnwrap(elements.first { $0.accessibilityTraits.contains(.button) && $0.accessibilityValue == nil })
        XCTAssertTrue(tool.accessibilityActivate())
        let after = view.accessibilityChildrenForTesting.compactMap { $0 as? UIAccessibilityElement }
        XCTAssertGreaterThan(after.count, elements.count, "展开后多出了内容")
        XCTAssertTrue(after.contains { $0 === tool })
        XCTAssertEqual(tool.accessibilityValue, "已展开")
        XCTAssertTrue(after.contains { ($0.accessibilityLabel ?? "").contains("$ ls -la") }, "展开的命令念得到")
    }
}

extension AgentTranscriptMetalMobileTests {
    /// 读回核心最后画的那一帧（BGRA，带不透明度）。
    private func frame(_ layer: MarkdownDocumentMetalLayer) throws -> (bytes: [UInt8], width: Int, height: Int) {
        let shot = try XCTUnwrap(MetalShot(layer), "核心没有取画面")
        return (shot.bytes, shot.width, shot.height)
    }

    /// 挂一个视图、喂一篇 Markdown，等第一帧画完。
    private func mounted(_ markdown: String, size: CGSize = CGSize(width: 390, height: 700), bottomInset: CGFloat = 0,
                         toEnd: Bool = false) async throws -> (UIWindow, AgentTranscriptMetalView) {
        MarkdownDocumentMetalLayer.readableForTests = true
        addTeardownBlock { @MainActor in MarkdownDocumentMetalLayer.readableForTests = false }
        let (window, host) = MobileProbeWindow.make(size: size, rootView: Color.clear)
        addTeardownBlock { @MainActor in window.isHidden = true }
        if bottomInset > 0 {
            host.safeAreaRegions = .all
            host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        }
        let view = AgentTranscriptMetalView(frame: CGRect(origin: .zero, size: size))
        host.view.addSubview(view)
        host.view.layoutIfNeeded()
        view.setMarkdown(markdown, isNewDocument: true, scrollsToEnd: toEnd)
        let deadline = ContinuousClock.now + .seconds(3)
        while view.firstFrameTime == nil || !view.frameIsCurrent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(200))
        return (window, view)
    }

    /// 整条是命令的气泡贴着字宽：一行画得下，右边比左边多空的不超过 5.5 点——核心在行尾也给代码留约 4 点、算进折不折行，
    /// 省不掉；再加多留的 1 点和取整。（改之前把行首那份也算了进去，多 8–9 点。）
    func testCommandBubbleFitsTheCommand() async throws {
        for command in ["go test ./internal/order/...", "/review", "ls -la", "npm run build"] {
            var labels = AgentTranscriptDocument.Labels.current
            labels.codeBubbleWidth = { AgentTranscriptArtDrawing.codeBubbleWidth($0, bodySize: AgentTranscriptMetalView(frame: .zero).bodySize) }
            let rows = AgentTranscriptLayout(items: [AgentTranscriptItem(id: "c", kind: .command(command))]).rows
            let (_, view) = try await mounted(AgentTranscriptDocument(rows: rows, labels: labels).markdown)
            let shot = try XCTUnwrap(MetalShot(view.canvasLayer)), scale = CGFloat(shot.width) / view.bounds.width
            let bubble = try XCTUnwrap(shot.bubble(scale: scale), "\(command)：没画出气泡")
            let left = bubble.left, right = bubble.right
            print(String(format: "[command-bubble] %@：高 %.1f 左 %.1f 右 %.1f", command, bubble.height, left, right))
            XCTAssertLessThan(bubble.height, view.bodySize * 1.6 * 2, "\(command)：折行了")
            XCTAssertLessThanOrEqual(right - left, 5.5, "\(command)：右边空多了，左 \(left) 右 \(right)")
            XCTAssertGreaterThanOrEqual(right - left, -1, "\(command)：右边不够空，左 \(left) 右 \(right)")
        }
    }

    /// 会话记录跟着「文字大小」，聊天是 15 按同样的比例放缩（出小数）：全部档位。
    private static let bodySizes: [CGFloat] = {
        let categories: [UIContentSizeCategory] = [.extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge,
                                                   .extraExtraExtraLarge, .accessibilityMedium, .accessibilityLarge,
                                                   .accessibilityExtraLarge, .accessibilityExtraExtraLarge,
                                                   .accessibilityExtraExtraExtraLarge]
        return Set(categories.flatMap { category in
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            return [MarkdownDocumentStyle.BodySize.dynamicType, .scaled(15)].map { size in
                var style = MarkdownDocumentStyle.transcript
                style.bodySize = size
                return style.bodySize(in: traits)
            }
        }).sorted()
    }()

    /// 气泡里会写的话：行内代码在句首、句中、句尾，挨着空格、汉字、全角标点；粗斜体、链接、列表、几行的；没有标记的长短句。
    private static let bubbleTexts = [
        "`ls -la` 看一下", "`ls -la`看一下", "看一下 `ls -la`", "看一下`ls -la`", "用 `go test` 和 `go vet`", "用`go test`和`go vet`",
        "先跑，`go vet`，再说", "（`go vet`）", "run `go test` and `go vet`", "改 `a。` 再看", "中文`代码。`后面", "`好。`", "a `b` c `d` e `f`",
        "**加粗** 和 `code`", "**`code`** 后面", "**先看 `日志。`**", "看 **粗。** `x`", "**整句加粗，结尾也是。**",
        "*slanted words in a longer sentence* 和 `x`", "[链接](https://example.com) 和 `x`", "改 `snake_case` 和 snake_case", "`👍` 和 👍 `x`", "***both slanted and bold words here*** `x`", "看 `a`\n`ls -la`", "看 `a`\n`b`\n`ls -la`", "看 a 文\n`ls -la` 再看", "汉字 a\n**`ls -la`** 再看", "有汉字。\n`ls -la`", "- 汉字\n`ls -la`",
        "- 跑 `go test`", "- `go test`", "1. 看 `日志。`", "- 一项\n  续行 `说明，`", "- 没有代码，有句号。",
        "第一行\n`go test` 在第二行的开头，长一些", "看 `a`\n再看 `先看日志。`",
        "好", "ok", "👍", "看一下 👨‍👩‍👧‍👦 这个", "AVAVA To Wa fifi ffl", "iiiiillll....", "app-3.service 重启了几次？", "const x = 1; // 数一下",
        "Überprüfung läuft", "ありがとう、確認します。", "감사합니다 확인할게요", "¿Qué pasó aquí?", "「引号」和（括号）——破折号……",
        "节点 3 的负载偏高，帮我看看日志，再 grep 一下 timeout，重启 app-3.service 之前先告诉我。",
        "The quick brown fox jumps over the lazy dog, then it runs away from the angry farmer.",
    ] + "。，！？；：）」".flatMap { ["看一下\($0)", "看 `ls`\($0)", "看 `ls\($0)`", "看 `先看日志\($0)`"] }

    /// 哪几条按算好的宽画会比放宽到底多折行：每条前后夹一个记号，比两种宽下记号之间的距离。一次只放一屏：没露出来的
    /// 核心只估个高度。
    private func wrapped(_ items: [(text: String, kind: AgentTranscriptItem.Kind)], size: CGFloat,
                         width: @escaping @Sendable (String) -> Int) async throws -> [String] {
        var early: [String] = []
        for start in stride(from: 0, to: items.count, by: 6) {
            early += try await wrappedOnOneScreen(Array(items[start..<min(start + 6, items.count)]), size: size, width: width)
        }
        return early
    }

    private func wrappedOnOneScreen(_ items: [(text: String, kind: AgentTranscriptItem.Kind)], size: CGFloat,
                                    width: @escaping @Sendable (String) -> Int) async throws -> [String] {
        func gaps(_ width: @escaping @Sendable (String) -> Int) async throws -> [CGFloat] {
            var style = MarkdownDocumentStyle.transcript
            style.bodySize = .points(size)
            style.columnWidth = nil
            var labels = AgentTranscriptDocument.Labels.current
            labels.bubbleWidth = width
            labels.codeBubbleWidth = width
            let rows = AgentTranscriptLayout(items: items.enumerated().flatMap { index, item in
                [AgentTranscriptItem(id: "m\(index)", kind: .assistantText("〖\(index)〗")), AgentTranscriptItem(id: "u\(index)", kind: item.kind)]
            } + [AgentTranscriptItem(id: "end", kind: .assistantText("〖\(items.count)〗"))]).rows
            let frame = CGRect(x: 0, y: 0, width: 2_700, height: 2_600)
            let (window, host) = MobileProbeWindow.make(size: frame.size, rootView: Color.clear)
            defer { MobileProbeWindow.close(window) }
            let view = AgentTranscriptMetalView(frame: frame, style: style)
            host.view.addSubview(view)
            host.view.layoutIfNeeded()
            view.setMarkdown(AgentTranscriptDocument(rows: rows, labels: labels).markdown, isNewDocument: true, scrollsToEnd: false)
            await waitUntil { view.frameIsCurrent }
            let marks = try (0...items.count).map { try XCTUnwrap(view.pageRectForTesting(ofText: "〖\($0)〗")).minY }
            XCTAssertLessThan(try XCTUnwrap(marks.last), view.bounds.height, "\(size) 号：一屏放不下")
            return zip(marks.dropFirst(), marks).map { $0 - $1 }
        }
        let fitted = try await gaps(width), loose = try await gaps { _ in 4_000 }
        return items.indices.filter { fitted[$0] > loose[$0] + 1 }.map { items[$0].text }
    }

    /// 你说的话的气泡贴着字宽，哪种写法、两端用得到的哪个字号都不该因此多折一行。
    func testUserBubblesDoNotWrapEarly() async throws {
        for size in Self.bodySizes {
            let early = try await wrapped(Self.bubbleTexts.map { ($0, .userText($0)) }, size: size) {
                AgentTranscriptArtDrawing.bubbleWidth($0, bodySize: size)
            }
            print(String(format: "[bubble-lines] %.2f 号：%d 条，多折行的：", size, Self.bubbleTexts.count), early)
            XCTAssertEqual(early, [], "\(size) 号")
        }
    }

    /// 命令的气泡宽里只多留 1 点：一样不能折。
    func testCommandBubblesStayOnOneLineAtEverySize() async throws {
        let commands = ["go test ./internal/order/...", "/review", "ls -la", "npm run build", "WWWWWWWW", "@mmmmmm%", "W @ % W",
                        "git commit -m 修登录超时", "说明：先看日志。", "echo 完成！", "（见上）", "「引用」", "看，", "echo 🚀 done 👨‍👩‍👧‍👦", "🎉",
                        "iiiiillll....", "a", "fi fl ffi => != ->", "kubectl -n prod rollout restart deployment/shop-api"]
        for size in Self.bodySizes {
            let early = try await wrapped(commands.map { ($0, .command($0)) }, size: size) {
                AgentTranscriptArtDrawing.codeBubbleWidth($0, bodySize: size)
            }
            print(String(format: "[command-lines] %.2f 号：多折行的：", size), early)
            XCTAssertEqual(early, [], "\(size) 号")
        }
    }

    /// 标题按对话的比例（2026-12-15 用户报偏大：核心自带一级是正文的 2 倍，iOS 上到了 34；12-16 又报偏大）：
    /// 一级标题那行字的高度约是正文的 1.25 倍。
    func testHeadingIsModestlyLargerThanBody() async throws {
        let (_, view) = try await mounted("# 一级标题一级标题\n\n正文正文正文正文\n")
        let (bytes, width, height) = try frame(view.canvasLayer)
        // 每一行像素有没有字（左边一段），连着有字的几行是一行字。
        var bands: [Range<Int>] = []
        var start: Int?
        for y in 0 ..< height {
            var inked = false
            for x in stride(from: 0, to: min(width, 1000), by: 2) where bytes[(y * width + x) * 4 + 3] > 60 {
                inked = true
                break
            }
            if inked, start == nil { start = y }
            if !inked, let s = start {
                bands.append(s ..< y)
                start = nil
            }
        }
        XCTAssertGreaterThanOrEqual(bands.count, 2, "没量到两行字：\(bands)")
        guard bands.count >= 2 else { return }
        let ratio = Double(bands[0].count) / Double(bands[1].count)
        print(String(format: "[transcript-heading] 一级标题 %d 像素 · 正文 %d 像素 · %.2f 倍", bands[0].count, bands[1].count, ratio))
        XCTAssertLessThan(ratio, 1.35, "一级标题太大")
        XCTAssertGreaterThan(ratio, 1.12, "一级标题看不出比正文大")
    }

    /// 表头的灰底一个色（2026-12-14 用户报：核心画表头是一块圆角加一块方的，半透明的灰两块叠的那一截深一档）。
    func testTableHeaderIsOneShade() async throws {
        let body = String(repeating: "x", count: 30)
        let (_, view) = try await mounted("开头\n\n| 表头 |\n|---:|\n| \(body) |\n| \(body) |\n")
        let (bytes, width, height) = try frame(view.canvasLayer)
        let scale = Double(width) / Double(view.bounds.width)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4 ..< (y * width + x) * 4 + 4]) }
        // 「开头」右边、表头的字左边（表头右对齐）：这一竖排从上往下第一个有墨的是表格的上边框，下面是空的灰底。
        let x = Int(80 * scale)
        var top: Int?
        for y in 0 ..< height where pixel(x, y)[3] > 0 {
            top = y
            break
        }
        let start = try XCTUnwrap(top, "没画出表格")
        // 边框下面 3 点（只有圆角那一块）和 20 点（两块重叠处）。
        let near = pixel(x, start + Int(3 * scale)), far = pixel(x, start + Int(20 * scale))
        XCTAssertGreaterThan(near[3], 0, "量到的不是表头的灰底")
        XCTAssertEqual(near, far, "表头上下两种灰")
    }

    /// 画布盖在滚动视图上、不跟着挪，落在整像素上（2026-12-14 用户报：滚动时字抖、发糊）。
    func testCanvasStaysPutWhileScrolling() async throws {
        let text = (0..<80).map { "第 \($0) 段：一些正文。" }.joined(separator: "\n\n")
        let (_, view) = try await mounted(text)
        let scroll = try XCTUnwrap(view.subviews.first { $0 is UIScrollView } as? UIScrollView)
        let canvas = try XCTUnwrap(view.subviews.first { $0.layer is MarkdownDocumentMetalLayer })
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentOffset.y + 333.37), animated: false)
        XCTAssertEqual(canvas.frame, view.bounds, "画布跟着滚动挪了")
    }

    /// 视图伸到 Home 条下面，滚到底时最后一行停在 Home 条上面（2026-12-14 用户报：底部莫名留白）。
    func testLastLineClearsTheHomeIndicator() async throws {
        let text = (0..<80).map { "第 \($0) 段：一些正文。" }.joined(separator: "\n\n") + "\n\n最后一句 Zebra。"
        let (_, view) = try await mounted(text, bottomInset: 34, toEnd: true)
        // 真机上系统自己还有一截 Home 条，加在一起。
        let inset = view.safeAreaInsets.bottom
        XCTAssertGreaterThanOrEqual(inset, 34)
        let canvas = try XCTUnwrap(view.subviews.first { $0.layer is MarkdownDocumentMetalLayer })
        XCTAssertEqual(canvas.frame.height, view.bounds.height, "画布要画满到底")
        XCTAssertTrue(view.isAtEnd)
        let scroll = try XCTUnwrap(view.subviews.first { $0 is UIScrollView } as? UIScrollView)
        let (bytes, width, height) = try frame(view.canvasLayer)
        // 最后一行的字在 Home 条上面：底下 34 点里没有墨，往上一截有。
        let scale = Double(height) / Double(view.bounds.height)
        func inked(_ fromPoint: Double, _ toPoint: Double) -> Bool {
            for y in Int(fromPoint * scale) ..< min(Int(toPoint * scale), height) {
                for x in stride(from: 0, to: width, by: 2) where bytes[(y * width + x) * 4 + 3] > 0 { return true }
            }
            return false
        }
        XCTAssertFalse(inked(view.bounds.height - inset, view.bounds.height), "最后一行压在 Home 条下面")
        XCTAssertTrue(inked(view.bounds.height - inset - 60, view.bounds.height - inset), "最后一行离 Home 条太远（底下留白）：\(scroll.contentOffset)")
    }
}

private extension UIWindow {
    func convertFromScreenCoordinates(_ rect: CGRect) -> CGRect {
        convert(rect, from: screen.coordinateSpace)
    }
}
