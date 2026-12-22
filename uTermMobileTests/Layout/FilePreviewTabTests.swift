import UIKit
import XCTest
@testable import uTermMobile

/// 终端里的程序请求预览的文件（OSC 6975）：预览标签放在哪一格、键盘焦点留在哪，以及内容怎么解码。只动模型，不建连接。
@MainActor
final class FilePreviewTabTests: XCTestCase {

    private func term(_ host: ServerProfile) -> TermTab {
        MobileFakeTerminal.tab(host: host, .idle).0
    }

    private func preview(_ host: ServerProfile, _ path: String = "/srv/plan.md", owner: TermTab? = nil,
                         provider: MobileFakeSFTPProvider = MobileFakeSFTPProvider(entries: 0)) -> FilePreviewTab {
        FilePreviewTab(host: host, owner: owner?.id, controller: MobileFilePreviewController(path: path) { provider })
    }

    func testPreviewSplitsOffASecondPaneAndKeepsFocusOnTheTerminal() throws {
        let ws = MobileWorkspace()
        let host = ServerProfile()
        let shell = term(host)
        ws.open(.terminal(shell))
        let terminalPane = ws.focusedPaneID

        let p = preview(host)
        ws.placePreview(p, beside: shell)

        XCTAssertTrue(ws.isSplit)
        XCTAssertEqual(ws.focusedPaneID, terminalPane, "键盘留在终端那一格")
        XCTAssertEqual(ws.activeTab?.id, shell.id)
        let other = try XCTUnwrap(ws.panes.first { $0.id != terminalPane })
        XCTAssertEqual(other.tabIDs, [p.id])
        XCTAssertEqual(other.activeID, p.id)
    }

    func testPreviewGoesToTheOtherPaneWhenAlreadySplit() throws {
        let ws = MobileWorkspace()
        let host = ServerProfile()
        let shell = term(host)
        ws.open(.terminal(shell))
        let terminalPane = ws.focusedPaneID
        ws.split()
        let files = FileTab(host: host)
        ws.open(.files(files))
        ws.activate(shell.id)

        let p = preview(host)
        ws.placePreview(p, beside: shell)

        XCTAssertEqual(ws.panes.count, 2, "两格封顶，不再拆")
        XCTAssertEqual(ws.focusedPaneID, terminalPane)
        let other = try XCTUnwrap(ws.panes.first { $0.id != terminalPane })
        XCTAssertEqual(other.tabIDs, [files.id, p.id])
        XCTAssertEqual(other.activeID, p.id, "预览带到那一格的前台")
    }

    func testExistingPreviewIsReusedAndMovedOutOfTheTerminalPane() throws {
        let ws = MobileWorkspace()
        let host = ServerProfile()
        let shell = term(host)
        ws.open(.terminal(shell))
        let terminalPane = ws.focusedPaneID
        let p = preview(host, owner: shell)
        ws.placePreview(p, beside: shell)
        // 用户把预览拖回了终端那一格。
        ws.move(p.id, toPane: terminalPane)
        ws.activate(shell.id)
        XCTAssertFalse(ws.isSplit)

        XCTAssertTrue(ws.existingPreview(for: shell) === p)
        ws.placePreview(p, beside: shell)

        XCTAssertTrue(ws.isSplit)
        XCTAssertEqual(ws.tabs.count, 2, "不再开第二个预览标签")
        XCTAssertEqual(ws.focusedPaneID, terminalPane)
        XCTAssertEqual(ws.panes.first { $0.id != terminalPane }?.activeID, p.id)
    }

    /// 2026-12-11 用户报：预览要与会话绑定，不跨会话。同一台主机的两个终端各有各的预览标签。
    func testEachTerminalHasItsOwnPreviewEvenOnTheSameHost() {
        let ws = MobileWorkspace()
        let host = ServerProfile()
        let first = term(host), second = term(host)
        ws.open(.terminal(first))
        ws.open(.terminal(second))
        let p = preview(host, owner: first)
        ws.placePreview(p, beside: first)

        XCTAssertTrue(ws.existingPreview(for: first) === p)
        XCTAssertNil(ws.existingPreview(for: second), "另一个终端不复用它的预览")
    }

    func testOpeningAHostReusesItsFilesTabNotThePreview() {
        let ws = MobileWorkspace()
        let host = ServerProfile()
        let shell = term(host)
        ws.open(.terminal(shell))
        ws.placePreview(preview(host), beside: shell)
        XCTAssertNil(ws.existing(host: host.persistentModelID, kind: .sftp), "预览标签不是文件浏览标签")
    }

    func testWorkspaceWiresTerminalRequests() {
        let ws = MobileWorkspace()
        let shell = term(ServerProfile())
        var requested: [String] = []
        ws.onFilePreviewRequest = { tab, path in
            XCTAssertTrue(tab === shell)
            requested.append(path)
        }
        ws.open(.terminal(shell))
        shell.controller.onFilePreviewRequest?("/srv/plan.md")
        XCTAssertEqual(requested, ["/srv/plan.md"])
    }

    // MARK: 内容

    func testLoadsMarkdownTextAndImages() async throws {
        let provider = MobileFakeSFTPProvider(entries: 0)
        try await provider.seedFile("/plan.md", data: Data("# Plan".utf8))
        try await provider.seedFile("/main.go", data: Data("package main".utf8))
        try await provider.seedFile("/blob.txt", data: Data([0x41, 0x00, 0x42]))
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 3)).image { _ in }.pngData())
        try await provider.seedFile("/shot.png", data: png)
        let controller = MobileFilePreviewController(path: "/plan.md") { provider }

        controller.reload()
        try await waitUntilLoaded(controller)
        guard case .loaded(.markdown(let md)) = controller.phase else { return XCTFail("\(controller.phase)") }
        XCTAssertEqual(md, "# Plan")

        controller.show("/main.go")
        try await waitUntilLoaded(controller)
        guard case .loaded(.text(let code, let highlighted)) = controller.phase else { return XCTFail("\(controller.phase)") }
        XCTAssertEqual(code, "package main")
        XCTAssertNotNil(highlighted, "认得语言的源码按语言高亮")

        controller.show("/shot.png")
        try await waitUntilLoaded(controller)
        guard case .loaded(.image(let image)) = controller.phase else { return XCTFail("\(controller.phase)") }
        XCTAssertEqual(image.size.width * image.scale, 4 * UIScreen.main.scale, accuracy: 0.5)

        controller.show("/blob.txt")
        try await waitUntilLoaded(controller)
        guard case .failed = controller.phase else { return XCTFail("二进制内容不当文本显示") }

        controller.close()
    }

    func testOnlyRegularFilesAreOpened() async throws {
        let provider = MobileFakeSFTPProvider(entries: 0)
        try await provider.createDirectory("/proj")
        try await provider.seedFile("/proj/plan.md", data: Data("# Plan".utf8))
        let controller = MobileFilePreviewController(path: "/proj/plan.md") { provider }

        let file = await controller.isOpenableFile("/proj/plan.md")
        let directory = await controller.isOpenableFile("/proj")
        let missing = await controller.isOpenableFile("/proj/nope.md")
        XCTAssertTrue(file)
        XCTAssertFalse(directory, "目录不开预览标签")
        XCTAssertFalse(missing, "正文里像路径的词：不存在就不开")
        controller.close()
    }

    func testMarkdownImagesComeFromTheSameHost() async throws {
        let provider = MobileFakeSFTPProvider(entries: 0)
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 4, height: 3)).image { _ in }.pngData())
        for dir in ["/proj", "/proj/docs", "/proj/docs/img"] { try await provider.createDirectory(dir) }
        try await provider.seedFile("/proj/docs/plan.md", data: Data("![chart](img/chart.png)".utf8))
        try await provider.seedFile("/proj/docs/img/chart.png", data: png)
        try await provider.seedFile("/proj/shared.png", data: png)
        let controller = MobileFilePreviewController(path: "/proj/docs/plan.md") { provider }

        let relative = try await controller.markdownImage("img/chart.png")
        XCTAssertEqual(relative.size.width * relative.scale, 4 * UIScreen.main.scale, accuracy: 0.5)
        _ = try await controller.markdownImage("../shared.png?raw=1")
        do {
            _ = try await controller.markdownImage("https://example.com/x.png")
            XCTFail("网址不读")
        } catch MobileFilePreviewController.MarkdownImageError.notOnThisHost {}
        do {
            _ = try await controller.markdownImage("missing.png")
            XCTFail("不存在的图")
        } catch {}
        controller.close()
    }

    func testMarkdownImagesAreCheckedBeforeReading() async throws {
        let provider = MobileFakeSFTPProvider(entries: 0)
        for dir in ["/proj", "/proj/img.png"] { try await provider.createDirectory(dir) }
        try await provider.seedFile("/proj/plan.md", data: Data("# Plan".utf8))
        try await provider.seedFile("/proj/notes.png", data: Data("not an image".utf8))
        let controller = MobileFilePreviewController(path: "/proj/plan.md") { provider }

        do {
            _ = try await controller.markdownImage("img.png")
            XCTFail("目录不读")
        } catch MobileFilePreviewController.MarkdownImageError.notAFile {}
        do {
            _ = try await controller.markdownImage("notes.png")
            XCTFail("解不开的不当图")
        } catch MobileFilePreviewController.MarkdownImageError.undecodable {}

        for i in 0..<(MobileFilePreviewController.maxMarkdownImages - 2) {
            _ = try? await controller.markdownImage("missing-\(i).png")
        }
        do {
            _ = try await controller.markdownImage("one-more.png")
            XCTFail("一篇文档最多读这么多张")
        } catch MobileFilePreviewController.MarkdownImageError.tooManyImages {}
        controller.close()
    }

    /// 很长的日志：按行交给懒加载的列表，不整篇塞进一个 `Text`（几 MB 排版能卡好几秒）。
    /// 长日志：一行不少，一打开只排看得见的那一屏；短文本也是同一个视图。
    func testLongTextKeepsEveryLineAndLaysOutOnlyTheVisiblePart() async throws {
        let count = 20_001
        let log = (0..<count).map { "line \($0)" }.joined(separator: "\n")
        let phase = await MobileFilePreviewController.phase(for: Data(log.utf8), path: "/var/log/app.log")
        guard case .loaded(.text(let text, highlighted: nil)) = phase else { return XCTFail("\(phase)") }
        XCTAssertEqual(text, log)

        let view = FilePreviewTextUIView()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        view.show(text, highlighted: nil, font: .monospacedSystemFont(ofSize: 12.5, weight: .regular))
        view.layoutIfNeeded()
        XCTAssertEqual(view.text, log)
        XCTAssertGreaterThan(view.contentSize.height, CGFloat(count) * 10, "整篇都滚得到")
        let layout = try XCTUnwrap(view.textLayoutManager, "掉回 TextKit 1 就会整篇排版")
        var laidOut = 0
        layout.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
            if fragment.state == .layoutAvailable { laidOut += 1 }
            return true
        }
        XCTAssertLessThan(laidOut, 1_000, "只排看得见的那一屏")

        let short = await MobileFilePreviewController.phase(for: Data("a\nb".utf8), path: "/srv/a.txt")
        guard case .loaded(.text("a\nb", highlighted: nil)) = short else { return XCTFail("\(short)") }
    }

    /// 长行不折：内容宽到放得下最长的一行，横着滚。
    func testLongLinesScrollSidewaysInsteadOfWrapping() {
        let view = FilePreviewTextUIView()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        let font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.show((0..<200).map { "\($0) " + String(repeating: "x", count: 120) }.joined(separator: "\n"),
                  highlighted: nil, font: font)
        view.layoutIfNeeded()
        XCTAssertGreaterThan(view.contentSize.width, 120 * 7)
        var lines = 0
        view.textLayoutManager?.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) { fragment in
            lines += 1
            XCTAssertEqual(fragment.textLineFragments.count, 1, "一行折成了几行")
            return lines < 100
        }
        XCTAssertEqual(lines, 100)
    }

    /// 压缩成一行的 JSON：切成几段画，拷出来还是原样。滚到底看得见结尾。
    func testOneHugeLineIsFoldedForDrawingButCopiesIntact() throws {
        let font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let json = "[" + (0..<4_000).map { "{\"id\":\($0),\"名\":\"😀\"}" }.joined(separator: ",") + "]"
        let folded = FilePreviewTextUIView.foldingLongLines(NSAttributedString(string: json + "\nshort"), columns: 600)
        let longest = folded.string.split(separator: "\n").map(\.utf16.count).max()
        XCTAssertLessThanOrEqual(try XCTUnwrap(longest), 602)
        XCTAssertEqual(FilePreviewTextUIView.unfolded(folded), json + "\nshort")

        let view = FilePreviewTextUIView()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        view.show(json, highlighted: nil, font: font)
        for _ in 0..<20 {
            view.contentOffset = CGPoint(x: 0, y: max(0, view.contentSize.height - view.bounds.height))
            view.layoutIfNeeded()
        }
        let end = try XCTUnwrap(view.position(from: view.endOfDocument, offset: -1))
        let caret = view.caretRect(for: end)
        XCTAssertTrue((view.bounds.minY...view.bounds.maxY).contains(caret.midY), "\(caret) 不在 \(view.bounds) 里")
    }

    /// 图片适应格子：大图缩小到格子里（等比），格子还没量出来时按原尺寸。
    func testImageFitsThePane() {
        let fitted = FilePreviewImageFit.size(of: CGSize(width: 4096, height: 2048),
                                              in: CGSize(width: 424, height: 824), inset: 12)
        XCTAssertEqual(fitted, CGSize(width: 400, height: 200))
        XCTAssertEqual(FilePreviewImageFit.size(of: CGSize(width: 10, height: 10), in: .zero, inset: 12),
                       CGSize(width: 10, height: 10))
    }

    private func waitUntilLoaded(_ controller: MobileFilePreviewController) async throws {
        for _ in 0..<200 {
            if case .loading = controller.phase {
                try await Task.sleep(for: .milliseconds(10))
            } else {
                return
            }
        }
        XCTFail("一直在加载")
    }
}
