import AppKit
import MarkdownCore
import SwiftUI
import XCTest
@testable import uTerm

/// 打开会话记录，第一帧就是完整的（2026-12-20 用户报：每次进入都要重新渲染，工具行先是一排灰点、过一下才变成字）。
///
/// 灰点是核心给还没有尺寸的行内图画的占位（一个字号见方、带圆角，14pt 的看着就是圆点）。工具行、思考这些都是宿主画的行内图，
/// 尺寸、像素要等核心来要；之前是第一帧上了屏才去答，答了尺寸再画一帧、再答像素再画一帧，每次新建视图都走一遍。
@MainActor
final class AgentTranscriptFirstFrameTests: XCTestCase {
    /// 一步一句话、一次工具调用（中间隔着话，不折成一组）。
    private func items(_ steps: Range<Int>) -> [AgentTranscriptItem] {
        steps.flatMap { index in
            [AgentTranscriptItem(id: "a\(index)", kind: .assistantText("第 \(index) 步：看一下这个文件。")),
             AgentTranscriptItem(id: "t\(index)", kind: .toolCall(AgentToolCall(
                toolUseID: "t\(index)", name: "Bash", summary: "cat step-\(index).log",
                result: AgentToolResult(toolUseID: "t\(index)", content: AgentClippedText("ok", limit: 100), isError: false,
                                        imageCount: 0))))]
        }
    }

    private func makeView(width: CGFloat = 720) -> (view: AgentTranscriptMetalView, window: NSWindow) {
        let view = AgentTranscriptMetalView(frame: NSRect(x: 0, y: 0, width: width, height: 520))
        view.canvasLayer.framebufferOnly = false
        view.canvasLayer.keepsLastDrawable = true
        return (view, ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen))
    }

    private func shot(_ view: MarkdownDocumentView) throws -> MetalShot {
        try XCTUnwrap(MetalShot.ofFrameJustDrawn(view.canvasLayer))
    }

    /// 等图都答完、画面停下来。
    private func settled(_ view: MarkdownDocumentView) async throws -> MetalShot {
        try await Task.sleep(for: .milliseconds(400))
        await waitUntil { view.frameIsCurrent && !mdcore_wants_images(view.ctx) }
        return try shot(view)
    }

    /// 停到末尾打开（会话记录、聊天都是）：主线程上画的第一帧和停稳之后的一模一样，没有占位的灰点，也不再挪一下。
    func testOpeningAtTheEndDrawsToolRowsInTheFirstFrame() async throws {
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(0..<60)).rows)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        // 这里到读像素之间没有让出主线程：读到的就是随窗口一起上屏的那一帧。
        XCTAssertEqual(view.mainThreadFrames, 1, "还是只画一帧")
        let offset = view.scrollOffsetForTesting
        let first = try shot(view)

        let last = try await settled(view)
        XCTAssertGreaterThan(last.inkFraction(), 0.01, "得画出了字")
        XCTAssertTrue(first.looksSame(as: last), "第一帧和停稳之后的不一样")
        XCTAssertEqual(view.scrollOffsetForTesting, offset, accuracy: 0.5, "停稳的过程里没有挪动")
        XCTAssertTrue(view.isAtEnd)
    }

    /// 聊天（最后垫一点、裁掉页面底上的空，`trimsLastBlock`）：第一帧就停在裁过之后的底上，不先高一截再落下去。
    func testOpeningAChatIsInPlaceInTheFirstFrame() async throws {
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        view.trimsLastBlock = true
        view.keepsEndOnResize = true
        var edges = AgentTranscriptDocument.Edges()
        edges.bottom = AgentTranscriptArt(kind: .spacer, symbol: "", title: "")
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(0..<60)).rows, edges: edges)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        let offset = view.scrollOffsetForTesting
        let first = try shot(view)
        let last = try await settled(view)
        XCTAssertTrue(first.looksSame(as: last), "第一帧和停稳之后的不一样")
        XCTAssertEqual(view.scrollOffsetForTesting, offset, accuracy: 0.5, "停稳的过程里没有挪动")
    }

    /// 从搜索命中处打开（滚到中间那一条）：也是第一帧就画好。核心一部分一部分地排（五十几块一部分），命中的在一部分的头上、
    /// 中间、末尾都试。
    func testOpeningAtASearchHitDrawsToolRowsInTheFirstFrame() async throws {
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(0..<60)).rows)
        for hit in [12, 27, 30, 45] {
            let view = AgentTranscriptMetalView(frame: NSRect(x: 0, y: 0, width: 720, height: 520))
            view.canvasLayer.framebufferOnly = false
            view.canvasLayer.keepsLastDrawable = true
            view.artLookup = { document.art(forAddress: $0) }
            // 还没进窗口时换上、要滚到命中那一条：进了窗口第一次排版就停在那里。
            view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
            view.reveal(try XCTUnwrap(document.range(ofItem: "a\(hit)")))
            let window = ProbeWindow.make(contentRect: view.frame, contentView: view, placement: .transparentOnScreen)
            defer { window.orderOut(nil) }
            let first = try shot(view)
            let last = try await settled(view)
            XCTAssertTrue(first.looksSame(as: last), "命中第 \(hit) 步：第一帧和停稳之后的不一样")
        }
    }

    /// 会话开着时跳到没露过的地方（「跳到最新」、搜索里点另一处命中）：跳过去的那一帧就是完整的。
    func testJumpingToUnseenRowsDrawsThemAtOnce() async throws {
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        let document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(0..<200)).rows)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: false)
        _ = try await settled(view)
        let middle = try XCTUnwrap(document.range(ofItem: "a100"))
        for (name, jump) in [("末尾", { view.scrollToEnd() }), ("中间", { view.reveal(middle) })] {
            jump()
            let first = try shot(view)
            let last = try await settled(view)
            XCTAssertTrue(first.looksSame(as: last), "跳到\(name)：第一帧和停稳之后的不一样")
        }
        // 跳到过命中处再跳到末尾：停在末尾，不被拽回命中处。
        view.scrollToEnd()
        _ = try await settled(view)
        XCTAssertTrue(view.isAtEnd, "跳到末尾之后又被拽回了命中处")
    }

    /// 正开着的会话接上一次新的工具调用（实时跟随）：那一行和它的图在同一帧里出来，不先闪一个灰点。
    func testANewToolRowIsDrawnInItsFirstFrame() async throws {
        let (view, window) = makeView()
        defer { window.orderOut(nil) }
        var document = AgentTranscriptDocument(rows: AgentTranscriptLayout(items: items(0..<20)).rows)
        view.artLookup = { document.art(forAddress: $0) }
        view.setMarkdown(document.markdown, isNewDocument: true, scrollsToEnd: true)
        _ = try await settled(view)

        let change = try XCTUnwrap(document.update(rows: AgentTranscriptLayout(items: items(0..<21)).rows))
        view.replace(change.edit, announces: false)
        view.scrollToEnd()
        let first = try shot(view)
        let last = try await settled(view)
        XCTAssertTrue(first.looksSame(as: last), "新的一行第一帧和停稳之后的不一样")
    }

    /// 走 App 里的整条路（历史列表选中会话 → 记录挂上 → 第一页回来）：有字的第一帧就是完整的；换到另一份再回来也一样。
    func testEnteringASessionDrawsItCompleteAtOnce() async throws {
        typealias F = ClaudeSearchFixture
        func lines(_ tag: String) -> [String] {
            (0..<40).flatMap { turn in
                [ClaudeFixture.assistant(ClaudeFixture.toolUse(id: "t-\(tag)-\(turn)", name: "Bash",
                                                               input: #"{"command":"ls /tmp/\#(tag)/\#(turn)"}"#), uuid: "c-\(tag)-\(turn)"),
                 ClaudeFixture.user(content: #"[{"tool_use_id":"t-\#(tag)-\#(turn)","type":"tool_result","content":"ok","is_error":false}]"#,
                                    uuid: "r-\(tag)-\(turn)"),
                 ClaudeFixture.assistant(ClaudeFixture.textBlock("\(tag) 第 \(turn) 步做完了。"), uuid: "a-\(tag)-\(turn)")]
            }
        }
        let sftp = await F.host([(1, F.session(lines("one"), title: "第一份"), 60, F.project),
                                 (2, F.session(lines("two"), title: "第二份"), 120, F.project)])
        let model = AgentHistoryModel(source: ClaudeHistorySource(provider: sftp), preferredDirectory: F.directory,
                                      followsCurrentProject: false)
        await model.start()
        await waitUntil { model.visibleFiles.count == 2 }
        MarkdownDocumentMetalLayer.readableForTests = true
        defer { MarkdownDocumentMetalLayer.readableForTests = false }
        let rect = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let host = NSHostingView(rootView: AgentHistoryTranscriptStack(history: model, onResume: { _ in })
            .frame(width: rect.width, height: rect.height))
        host.frame = rect
        let window = ProbeWindow.make(contentRect: rect, contentView: host, placement: .transparentOnScreen)
        defer { window.orderOut(nil) }
        model.setTranscriptVisible(true)

        // 有字的第一帧（读取中那一行不算）：主线程这一轮画完、显示链接还没接着画的时候读回来。
        var first: (at: CFTimeInterval, shot: MetalShot)?
        var old: MarkdownDocumentView?
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_999_000) { _, _ in
            MainActor.assumeIsolated {
                guard first == nil, let view = host.metalDocuments().last, view !== old, view.sourceText.contains("步做完了") else { return }
                let now = CACurrentMediaTime()
                first = (try? self.shot(view)).map { (now, $0) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }

        let files = model.visibleFiles
        for (visit, file) in [files[0], files[1], files[0], files[1]].enumerated() {
            old = host.metalDocuments().last
            first = nil
            let start = CACurrentMediaTime()
            model.select(file)
            await waitUntil { first != nil }
            let opened = try XCTUnwrap(first, "第 \(visit + 1) 次进入没画出来")
            let view = try XCTUnwrap(host.metalDocuments().last)
            let last = try await settled(view)
            print(String(format: "[transcript-first-frame] 第 %d 次进入：选中→第一帧 %.1f ms，主线程上换文档加画这一帧 %.1f ms", visit + 1,
                         (opened.at - start) * 1000, view.updateDurations.max() ?? 0))
            XCTAssertGreaterThan(last.inkFraction(), 0.001, "得画出了字（过程收成了一行，字不多）")
            XCTAssertTrue(opened.shot.looksSame(as: last), "第 \(visit + 1) 次进入时第一帧没画全")
        }
    }
}
