import AppKit
import MarkdownCore
import Metal
import SwiftUI
import XCTest
@testable import uTerm

/// 文件预览（`MarkdownDocument` → `MarkdownDocumentView`，markdown-core 画成一个 Metal 文档）：文档里的图、
/// 改字时的增量更新、选字拷贝（跨段、跨列表项，列表和表格拷出来的样子）、链接（点了打开、悬停是手形）、右键菜单、
/// 读屏、代码块的语法高亮、流式接字时不闪空。画面读回核心画的那一帧（透明底，`readableForTests`）。
/// 选字、链接、表格、流式这几条是从旧的 SwiftUI 渲染器的用例（连选文本、链接手形的那两份，已随旧渲染器删除）照行为改写过来的。
@MainActor
final class MarkdownDocumentTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        try await super.tearDown()
    }

    private func document(_ source: String, size: NSSize = NSSize(width: 640, height: 700),
                          appearance: NSAppearance.Name = .aqua, style: MarkdownDocumentStyle = .preview,
                          images: MarkdownImageSource? = nil) -> MarkdownDocumentView {
        let view = MarkdownDocumentView(frame: NSRect(origin: .zero, size: size), style: style)
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        view.imageSource = images
        let window = ProbeWindow.make(contentRect: view.frame, styleMask: [.borderless], contentView: view,
                                      placement: .offScreen)
        window.appearance = NSAppearance(named: appearance)
        windows.append(window)
        view.setMarkdown(source, isNewDocument: true, scrollsToEnd: false)
        return view
    }

    /// 画面的像素（BGRA，预乘）。
    private struct Frame {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        /// 一个点多少像素。
        let scale: CGFloat

        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let i = (y * width + x) * 4
            return (Int(bytes[i + 2]), Int(bytes[i + 1]), Int(bytes[i]), Int(bytes[i + 3]))
        }

        /// 不透明、颜色在 `hex` 附近的像素。
        func count(_ hex: UInt32, tolerance: Int = 24) -> Int {
            var n = 0
            for y in 0..<height {
                for x in 0..<width where matches(pixel(x, y), hex, tolerance) { n += 1 }
            }
            return n
        }

        /// 不透明、颜色在 `hex` 附近的那一块的外框（点）。
        func bounds(of hex: UInt32, tolerance: Int = 24) -> CGRect? {
            var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
            for y in 0..<height {
                for x in 0..<width where matches(pixel(x, y), hex, tolerance) {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= 0 else { return nil }
            return CGRect(x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
                          width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
        }

        private func matches(_ p: (r: Int, g: Int, b: Int, a: Int), _ hex: UInt32, _ tolerance: Int) -> Bool {
            p.a == 255 && abs(p.r - Int((hex >> 16) & 0xFF)) <= tolerance
                && abs(p.g - Int((hex >> 8) & 0xFF)) <= tolerance && abs(p.b - Int(hex & 0xFF)) <= tolerance
        }
    }

    private func frame(_ view: MarkdownDocumentView) throws -> Frame {
        let layer = view.canvasLayer
        let texture = try XCTUnwrap(layer.lastDrawable?.texture, "核心没有取画面")
        let device = try XCTUnwrap(layer.device)
        let rowBytes = texture.width * 4
        let buffer = try XCTUnwrap(device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                  destinationBytesPerImage: rowBytes * texture.height)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let bytes = Array(UnsafeBufferPointer(start: buffer.contents().bindMemory(to: UInt8.self, capacity: rowBytes * texture.height),
                                              count: rowBytes * texture.height))
        return Frame(bytes: bytes, width: texture.width, height: texture.height,
                     scale: CGFloat(texture.width) / view.bounds.width)
    }

    /// 等画面满足条件（图是异步读的，核心要了尺寸再要像素，要好几帧）。
    private func waitForFrame(_ view: MarkdownDocumentView, timeout: TimeInterval = 5,
                              until done: (Frame) -> Bool) async throws -> Frame {
        let deadline = Date().addingTimeInterval(timeout)
        var last: Frame?
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard view.frameIsCurrent, view.canvasLayer.lastDrawable != nil else { continue }
            let shot = try frame(view)
            last = shot
            if done(shot) { return shot }
        }
        return try XCTUnwrap(last, "没画出画面")
    }

    private static func picture(_ size: CGSize, red: CGFloat = 1, green: CGFloat = 0, blue: CGFloat = 0) -> MarkdownPicture {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return MarkdownPicture(image: context.makeImage()!)
    }

    // MARK: 图

    /// 太高的图按比例缩到 520 点高（同改前的预览），图框贴着缩小后的图，右边不留底色（2026-11-27 用户报过的那一条）。
    func testTallImageScalesToMaxHeightWithNothingBesideIt() async throws {
        let view = document("![tall](img/tall.png)", size: NSSize(width: 900, height: 800), images: { address in
            address == "img/tall.png" ? Self.picture(CGSize(width: 400, height: 1_000)) : nil
        })
        let shot = try await waitForFrame(view) { $0.count(0xFF0000) > 1_000 }
        let red = try XCTUnwrap(shot.bounds(of: 0xFF0000), "图没画出来")
        XCTAssertEqual(red.height, 520, accuracy: 2, "高过 520 的按比例缩")
        XCTAssertEqual(red.width, 208, accuracy: 2, "宽跟着高一起缩")
        let besideX = Int((red.maxX + 40) * shot.scale), midY = Int(red.midY * shot.scale)
        XCTAssertEqual(shot.pixel(besideX, midY).a, 0, "图右边不该有填充")
    }

    /// 小图不放大。
    func testSmallImageKeepsItsSize() async throws {
        let view = document("Badge: ![b](b.png)", images: { _ in Self.picture(CGSize(width: 90, height: 20), red: 0, green: 0.5) })
        let shot = try await waitForFrame(view) { $0.count(0x008000) > 100 }
        let badge = try XCTUnwrap(shot.bounds(of: 0x008000, tolerance: 10))
        XCTAssertEqual(badge.width, 90, accuracy: 2)
        XCTAssertEqual(badge.height, 20, accuracy: 2)
    }

    /// 没有图片来源（控制台的附件）、来源给不出（读不到、不在同一台主机上）：画核心的小方框，页面照常排。
    func testMissingImagesStayPlaceholders() async throws {
        var asked: [String] = []
        let view = document("Before\n\n![gone](missing.png)\n\nAfter", images: { address in
            asked.append(address)
            return nil
        })
        let shot = try await waitForFrame(view) { _ in !asked.isEmpty }
        XCTAssertEqual(asked, ["missing.png"], "地址原样交给来源，只问一次")
        XCTAssertEqual(shot.count(0xFF0000), 0)
        // 同一篇、图读到了（400×1000，缩到 520 高）：页面高出一截。读不到的不占那块地方。
        let loaded = document("Before\n\n![gone](missing.png)\n\nAfter", size: NSSize(width: 640, height: 200),
                              images: { _ in Self.picture(CGSize(width: 400, height: 1_000)) })
        _ = try await waitForFrame(loaded) { $0.count(0xFF0000) > 1_000 }
        let placeholder = document("Before\n\n![gone](missing.png)\n\nAfter", size: NSSize(width: 640, height: 200))
        _ = try await waitForFrame(placeholder) { _ in true }
        XCTAssertGreaterThan(loaded.pageFrame.height - placeholder.pageFrame.height, 400, "读不到的图不占图的地方")
    }

    // MARK: 还没排版就要滚

    /// 还没上屏（没排过版）时记下要滚到哪，上屏那一次排版才滚：命中那一段比标题要紧，标题比末尾要紧，和叫的先后无关；
    /// 同一篇换了字、要停到末尾，也不盖掉还没滚的那一段；换成另一篇才作废。
    func testPendingScrollsKeepTheirOrder() throws {
        let source = (1...80).map { "## 第 \($0) 节\n\n正文第 \($0) 段。" }.joined(separator: "\n\n")
        func range(_ text: String, in source: String) throws -> Range<Int> {
            let found = try XCTUnwrap(source.range(of: text))
            let start = source.utf8.distance(from: source.startIndex, to: found.lowerBound)
            return start..<start + text.utf8.count
        }
        let section = try range("正文第 40 段。", in: source)
        enum Landing: Equatable { case top, end, section40, heading10 }
        func landing(_ view: MarkdownDocumentView, in source: String) throws -> Landing? {
            let y = view.scrollOffsetForTesting, height = view.bounds.height
            let middle = try XCTUnwrap(view.pageRectForTesting(ofText: "正文第 40 段。"))
            let heading = try XCTUnwrap(view.pageRectForTesting(ofText: "## 第 10 节"))
            if abs(middle.midY - (y + height / 2)) < 30 { return .section40 }
            if abs(heading.minY - y) < 30 { return .heading10 }
            if view.isAtEnd { return .end }
            return abs(y - view.pageFrame.minY) < 1 ? .top : nil
        }
        let cases: [(String, Landing, (MarkdownDocumentView) throws -> Void)] = [
            ("什么都没叫", .top, { _ in }),
            ("末尾", .end, { $0.scrollToEnd() }),
            ("标题，再末尾", .heading10, { $0.scrollToHeading(9); $0.scrollToEnd() }),
            ("末尾，再标题", .heading10, { $0.scrollToEnd(); $0.scrollToHeading(9) }),
            ("命中，再末尾", .section40, { $0.reveal(section); $0.scrollToEnd() }),
            ("命中，再标题", .section40, { $0.reveal(section); $0.scrollToHeading(9) }),
            ("标题，再命中", .section40, { $0.scrollToHeading(9); $0.reveal(section) }),
            ("命中，再换字停到末尾", .section40, {
                $0.reveal(section)
                $0.setMarkdown("前面接了一段。\n\n" + source, isNewDocument: false, scrollsToEnd: true)
            }),
            ("命中，再换成另一篇", .top, {
                $0.reveal(section)
                $0.setMarkdown("另一篇。\n\n" + source, isNewDocument: true, scrollsToEnd: false)
            }),
        ]
        for (name, expected, act) in cases {
            let size = NSSize(width: 600, height: 400)
            let view = MarkdownDocumentView(frame: NSRect(origin: .zero, size: size), style: .preview)
            view.setMarkdown(source, isNewDocument: true, scrollsToEnd: false)
            try act(view)
            let window = ProbeWindow.make(contentRect: view.frame, styleMask: [.borderless], contentView: view, placement: .offScreen)
            windows.append(window)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(try landing(view, in: source), expected, "\(name)，停在 \(view.scrollOffsetForTesting)")
        }
    }

    // MARK: 改字

    /// 「编辑」那一面连着改字：最多每 100 ms 交一次核心，停下来时交最后那一版；读者的位置不动。
    func testEditsAreThrottledAndEndOnTheLatestText() async throws {
        let state = PreviewSource(text: (1...60).map { "## 第 \($0) 节\n\n正文第 \($0) 段。" }.joined(separator: "\n\n"))
        let control = MarkdownDocumentControl()
        let size = NSSize(width: 600, height: 400)
        let host = NSHostingView(rootView: PreviewHost(state: state, control: control).frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: host.frame, styleMask: [.borderless], contentView: host, placement: .offScreen)
        windows.append(window)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(control.view)
        try await Task.sleep(for: .milliseconds(200))
        control.scrollToHeading(30)
        try await Task.sleep(for: .milliseconds(200))
        let reading = view.scrollOffsetForTesting
        XCTAssertGreaterThan(reading, 500)

        let original = state.text
        for step in 1...5 {
            state.text = original + "\n\n改到第 \(step) 版"
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(view.sourceText.hasSuffix("改到第 5 版"), "100 ms 内连着改的不是每一版都交")
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, !view.sourceText.hasSuffix("改到第 5 版") {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(view.sourceText.hasSuffix("改到第 5 版"), "停下来后交最后那一版")
        XCTAssertEqual(view.scrollOffsetForTesting, reading, accuracy: 2, "改了文末，读者的位置不动")
    }

    // MARK: 选字、读屏

    func testSelectAllCopiesTheTextWithoutMarks() throws {
        let view = document("# Title\n\nSome **bold** text and a [link](https://example.com).\n\n- one\n- two")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-md-doc-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        view.selectAll(nil)
        view.copy(nil)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(copied.contains("Some bold text and a link."), copied)
        XCTAssertFalse(copied.contains("**"), copied)
    }

    /// 没有读屏分项时整篇的字是一个元素（核心没有标题、列表的结构可给，不假装有）。
    func testWholeDocumentIsOneAccessibilityElement() throws {
        let view = document("# Title\n\nBody **text**.")
        let children = view.accessibilityChildrenForTesting
        XCTAssertEqual(children.count, 1)
        let element = try XCTUnwrap(children.first as? NSAccessibilityElement)
        let value = try XCTUnwrap(element.accessibilityValue() as? String)
        XCTAssertTrue(value.contains("Title"), value)
        XCTAssertTrue(value.contains("Body text."), value)
        XCTAssertNotEqual(element.accessibilityFrame(), .zero, "框是视口")
    }

    // MARK: 代码块的语法高亮

    /// 代码块按编辑器的那一套颜色上色（深色、浅色各一套，`SyntaxColorRole`），文件预览与会话记录都是。
    func testCodeBlocksAreHighlightedInBothAppearances() async throws {
        let source = "```swift\nlet value = \"a long string literal here\"\n```"
        for (appearance, dark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false)] {
            let view = document(source, appearance: appearance, style: .transcript)
            let string = dark ? SyntaxColorRole.string.hex.dark : SyntaxColorRole.string.hex.light
            let keyword = dark ? SyntaxColorRole.keyword.hex.dark : SyntaxColorRole.keyword.hex.light
            let shot = try await waitForFrame(view) { $0.count(string, tolerance: 16) > 20 }
            XCTAssertGreaterThan(shot.count(string, tolerance: 16), 20, "字符串没上色（\(appearance.rawValue)）")
            XCTAssertGreaterThan(shot.count(keyword, tolerance: 16), 5, "关键字没上色（\(appearance.rawValue)）")
        }
    }

    // MARK: 选字、链接、菜单（照旧渲染器的用例改写）

    private func drag(in view: MarkdownDocumentView, from start: NSPoint, to end: NSPoint) throws {
        let page = try XCTUnwrap(view.firstScrollView()?.documentView)
        let window = try XCTUnwrap(view.window)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: page.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        page.mouseDown(with: event(.leftMouseDown, start))
        page.mouseDragged(with: event(.leftMouseDragged, end))
        page.mouseUp(with: event(.leftMouseUp, end))
    }

    private func copied(_ view: MarkdownDocumentView) throws -> String {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("uterm-md-doc-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.pasteboard = pasteboard
        view.copy(nil)
        return try XCTUnwrap(pasteboard.string(forType: .string), "没拷出字")
    }

    /// 一次拖选能跨段落、跨列表项（从列表项拖进下一段也行），拷出来是纯文字。
    func testDragSelectsAcrossParagraphsAndListItems() async throws {
        let view = document("First paragraph alpha.\n\n- item one\n- item two\n\nLast paragraph omega.")
        _ = try await waitForFrame(view) { _ in true }
        let first = try XCTUnwrap(view.pageRectForTesting(ofText: "First paragraph"))
        let item = try XCTUnwrap(view.pageRectForTesting(ofText: "item two"))
        let last = try XCTUnwrap(view.pageRectForTesting(ofText: "Last paragraph"))
        try drag(in: view, from: NSPoint(x: first.minX + 1, y: first.midY), to: NSPoint(x: last.minX + 60, y: last.midY))
        let across = try copied(view)
        XCTAssertTrue(across.contains("alpha") && across.contains("item one") && across.contains("item two")
                      && across.contains("Last"), across)
        XCTAssertFalse(across.contains("**") || across.contains("- item"), "拷出来带了 Markdown 标记：\(across)")

        try drag(in: view, from: NSPoint(x: item.minX + 30, y: item.midY), to: NSPoint(x: last.minX + 60, y: last.midY))
        let fromItem = try copied(view)
        XCTAssertTrue(fromItem.contains("two") && fromItem.contains("Last"), fromItem)
        XCTAssertFalse(fromItem.contains("alpha"), fromItem)
    }

    /// 表格在选区里拷成一行一行、格子之间制表符（粘进表格软件各归各格），前后的段落、列表照旧各自成行
    /// （核心补丁 #6；2026-12-19 之前连着表格外面的字一起选时一格一行）。
    func testCopiedTablesAndListsKeepTheirOrder() throws {
        let view = document("| Name | Value |\n|---|---|\n| cpu | 43% |\n| mem | 33% |\n\n- one\n- two")
        view.selectAll(nil)
        let text = try copied(view)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines.prefix(3), ["Name\tValue", "cpu\t43%", "mem\t33%"], text)
        XCTAssertEqual(lines.dropFirst(3).map { $0.trimmingCharacters(in: .whitespaces) }, ["one", "two"], text)
        XCTAssertFalse(text.contains("|") || text.contains("---"), "拷出来带了表格的标记：\(text)")
    }

    func testCopyingATableBetweenParagraphs() throws {
        let view = document(Self.tableBetweenParagraphs)
        view.selectAll(nil)
        XCTAssertEqual(try copied(view), "Before.\nName\tValue\ncpu\t\nmem\t33%\nAfter.", "空格子也占一个制表符")
    }

    /// 一头在表里：拷到（从）那一整行，和画面上的高亮一致。
    func testCopyingIntoAndOutOfATableTakesWholeRows() throws {
        let view = document(Self.tableBetweenParagraphs)
        let before = try XCTUnwrap(view.pageRectForTesting(ofText: "Before"))
        let after = try XCTUnwrap(view.pageRectForTesting(ofText: "After"))
        let table = try XCTUnwrap(view.pageRectForTesting(ofText: "Name"))
        let middle = NSPoint(x: table.minX + 20, y: table.midY)
        try drag(in: view, from: NSPoint(x: before.minX + 1, y: before.midY), to: middle)
        XCTAssertEqual(try copied(view), "Before.\nName\tValue\ncpu\t")
        try drag(in: view, from: middle, to: NSPoint(x: after.minX + 300, y: after.midY))
        XCTAssertEqual(try copied(view), "cpu\t\nmem\t33%\nAfter.")
    }

    private static let tableBetweenParagraphs = "Before.\n\n| Name | Value |\n|---|---|\n| cpu | |\n| mem | 33% |\n\nAfter."

    /// 整篇只有一张表时全选、只拖表里的几格、一格里选几个字。
    func testCopyingInsideOneTable() throws {
        let view = document("| Name | Value |\n|---|---|\n| cpu | 43% |\n| mem | 33% |")
        view.selectAll(nil)
        XCTAssertEqual(try copied(view), "Name\tValue\ncpu\t43%\nmem\t33%\n")
        let table = try XCTUnwrap(view.pageRectForTesting(ofText: "Name"))
        let row = table.height / 3, x = table.minX + 20
        try drag(in: view, from: NSPoint(x: x, y: table.midY), to: NSPoint(x: x, y: table.midY + row))
        XCTAssertEqual(try copied(view), "cpu\nmem\n", "只拖了第一列的两格")
        // 一格里：从格子左边拖到右边一点，是这一格的一段字。
        try drag(in: view, from: NSPoint(x: table.minX + 14, y: table.midY), to: NSPoint(x: table.minX + 26, y: table.midY))
        let part = try copied(view)
        XCTAssertTrue(!part.isEmpty && part.count < 3 && "cpu".contains(part), part)
    }

    /// 点链接交给 `onLink`（原样的目标）；指针在链接上是手形，在字上是竖线。
    func testClickingALinkOpensItAndTheHandShowsOverIt() async throws {
        let view = document("Read [the guide](https://example.com/guide) before you start.")
        _ = try await waitForFrame(view) { _ in true }
        var opened: [String] = []
        view.onLink = { opened.append($0) }
        let line = try XCTUnwrap(view.pageRectForTesting(ofText: "Read"))
        // 「the guide」在「Read 」后面：沿着这一行找到链接的那一段（核心说那里是链接）。
        var linkPoint: NSPoint?
        for x in stride(from: line.minX, to: line.minX + 300, by: 2) where linkPoint == nil {
            let point = NSPoint(x: x, y: line.midY)
            view.hoverForTesting(at: point)
            if NSCursor.current == NSCursor.pointingHand { linkPoint = point }
        }
        let point = try XCTUnwrap(linkPoint, "指针在链接上不是手形")
        view.hoverForTesting(at: NSPoint(x: line.minX + 2, y: line.midY))
        XCTAssertEqual(NSCursor.current, NSCursor.iBeam, "指针在字上不是竖线")
        try drag(in: view, from: point, to: point)
        XCTAssertEqual(opened, ["https://example.com/guide"])
    }

    /// 选着字时右键只有「拷贝」；没选字、用处也没给菜单时右键没有菜单（菜单交给外面）。
    func testContextMenuOnlyWithASelection() throws {
        let view = document("Some text here.")
        let line = try XCTUnwrap(view.pageRectForTesting(ofText: "Some"))
        XCTAssertNil(view.contextMenuForTesting(at: NSPoint(x: line.minX + 4, y: line.midY)))
        view.selectAll(nil)
        let menu = try XCTUnwrap(view.contextMenuForTesting(at: NSPoint(x: line.minX + 4, y: line.midY)))
        XCTAssertEqual(menu.items.map(\.title), [String(localized: "拷贝")])
    }

    /// 流式接字（每次只换末尾，同聊天的流式）：每一帧都画着字，上面已经有的那几行一个像素都不动。
    func testStreamingAppendsWithoutBlankFramesOrMovingTheTextAbove() async throws {
        // 量「上面那几行」用一块不是最后的（核心把文档末尾的空行算进最后一块，它的框会盖到接上来的字）。
        let view = document("# Streaming\n\nThis line is already here and stays put.\n\nSo does this one.\n\n")
        let first = try await waitForFrame(view) { $0.count(0x000000, tolerance: 120) > 200 }
        let band = Int(try XCTUnwrap(view.pageRectForTesting(ofText: "This line")).maxY * first.scale)
        func top(_ frame: Frame) -> ArraySlice<UInt8> { frame.bytes[0 ..< min(band, frame.height) * frame.width * 4] }
        let still = top(first)
        var blanks = 0, moved = 0, sampled = 0
        for step in 0 ..< 40 {
            let end = view.sourceText.utf8.count
            view.replace(start: end, end: end, with: step % 8 == 7 ? "word\n\n" : "word ")
            try await Task.sleep(for: .milliseconds(20))
            guard view.frameIsCurrent, view.canvasLayer.lastDrawable != nil else { continue }
            let shot = try frame(view)
            sampled += 1
            if shot.count(0x000000, tolerance: 120) < 200 { blanks += 1 }
            if top(shot) != still { moved += 1 }
        }
        print("[md-stream] 读到 \(sampled) / 40 帧，空的 \(blanks)，上面动了 \(moved)")
        XCTAssertGreaterThanOrEqual(sampled, 25, "没读到几帧，等于没测")
        XCTAssertEqual(blanks, 0, "流式接字时有 \(blanks) 帧是空的")
        XCTAssertEqual(moved, 0, "流式接字时上面那几行动了 \(moved) 次")
    }

    func testSyntaxPaletteFillsTheCoreRolesFromTheEditorColors() {
        var style = mdcore_style()
        MarkdownSyntaxPalette.fill(&style, dark: true)
        let colors = withUnsafeBytes(of: style.code) { Array($0.bindMemory(to: mdcore_color.self)) }
        XCTAssertEqual(colors.count, MarkdownSyntaxPalette.roles.count)
        for (color, role) in zip(colors, MarkdownSyntaxPalette.roles) {
            let hex = role.hex.dark
            XCTAssertEqual([color.r, color.g, color.b, color.a],
                           [UInt8(hex >> 16 & 0xFF), UInt8(hex >> 8 & 0xFF), UInt8(hex & 0xFF), 255])
        }
    }
}

@MainActor @Observable
private final class PreviewSource {
    var text: String
    init(text: String) { self.text = text }
}

private struct PreviewHost: View {
    let state: PreviewSource
    let control: MarkdownDocumentControl

    var body: some View {
        MarkdownDocument(source: state.text, documentID: "notes.md", style: .preview, control: control)
    }
}
