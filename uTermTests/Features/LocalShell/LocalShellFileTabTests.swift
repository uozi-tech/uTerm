import UPaneGroups
import XCTest
@testable import uTerm

/// 本机终端窗口里的文件标签：⌘ 点的 Markdown 开在终端旁边，能改、自动保存、关前先存（同 SSH 终端窗口）。
/// 文件读写走注入的 `MockSFTP`（正式走辅助程序，见 `RemoteMacFileProvider.localShellAgent`），不起真 shell。
@MainActor
final class LocalShellFileTabTests: XCTestCase {
    private var mock: MockSFTP!
    private let agentd = FakeAgentd()

    override func setUp() async throws {
        try await super.setUp()
        mock = MockSFTP()
        await mock.setFile("/Users/me/repo/plan.md", data: Data("# Plan".utf8), mtime: Date(timeIntervalSince1970: 1_000))
        await mock.setFile("/Users/me/repo/next.md", data: Data("# Next".utf8), mtime: Date(timeIntervalSince1970: 1_000))
    }

    private func makeModel() -> LocalShellWindowModel {
        let mock = mock!
        let model = LocalShellWindowModel(fileProvider: { mock }, startShell: { _ in })
        model.filePreviewModel.isAutosaveEnabled = { true }
        return model
    }

    private func fileTabs(_ model: LocalShellWindowModel) -> [UPaneTab<LocalShellPane>] {
        model.tabs.panes.filter { $0.payload.fileBuffer != nil }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 3, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            if Date() > deadline { return XCTFail("等不到：\(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testOpensBesideTheTerminalAndKeepsFocusOnIt() async throws {
        let model = makeModel()
        let shell = model.addTab()

        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)

        XCTAssertEqual(model.tabs.tabs.count, 1, "不开新标签")
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 2, "在终端所在的标签里往右分出一格")
        let file = try XCTUnwrap(fileTabs(model).first)
        XCTAssertTrue(file.isTransient, "临时标签，下一个会顶替它")
        XCTAssertEqual(file.payload.fileBuffer?.text, "# Plan")
        XCTAssertNotEqual(model.tabs.locate(file.id)?.groupID, model.tabs.locate(shell)?.groupID)
        XCTAssertEqual(model.active?.id, shell, "焦点留在发起的终端上")
        XCTAssertEqual(model.focusedSessionID, shell)

        await model.openFile("/Users/me/repo/next.md", besidePane: shell)
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 2, "那一格是临时的：顶替它，不再分")
        XCTAssertEqual(fileTabs(model).map { $0.payload.fileBuffer?.remotePath }, ["/Users/me/repo/next.md"], "顶替上一个")
    }

    /// 2026-12-04 用户报：控制台里的图片点开交给了系统的「预览」。图片附件走同一个「开在旁边」（`ConsoleFileOpening`），
    /// 开出来的是预览区的图片（`ImageBody` 画 `imageData`），不是当文本读出来的一屏乱码。
    func testAnImageOpensBesideTheTerminalAsAnImage() async throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let path = "/Users/me/Library/console/files/0a1b2c3d4e5f-settings-dark.png"
        await mock.setFile(path, data: png, mtime: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(ConsoleFileOpening.target(for: URL(fileURLWithPath: path), opensInApp: true), .inApp(path))
        let model = makeModel()
        let shell = model.addTab()

        await model.openFile(path, besidePane: shell)

        let buffer = try XCTUnwrap(fileTabs(model).first?.payload.fileBuffer)
        XCTAssertEqual(buffer.kind, .image)
        XCTAssertEqual(buffer.imageData, png)
        XCTAssertEqual(buffer.imageSize, CGSize(width: 4, height: 3))
        XCTAssertEqual(buffer.text, "", "不当文本读")
        XCTAssertEqual(model.active?.id, shell, "焦点留在发起的那一格上")
    }

    func testFileTabsAreNotShellsAndStayOutOfTheHeldLayout() async throws {
        let model = makeModel()
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)
        let file = try XCTUnwrap(fileTabs(model).first)

        XCTAssertFalse(file.payload.isTerminal)
        XCTAssertEqual(model.panes.map(\.id), [shell], "文件标签不算 shell")
        XCTAssertNil(LocalShellWindowModel.layoutTabID(file), "不写进保持进程的布局")
        XCTAssertNil(LocalShellWindowModel.heldSessionID(file), "手机远控的标签顺序里没有它")
        XCTAssertEqual(file.payload.defaultTitle, "plan.md")
        model.tabs.activatePane(file.id)
        XCTAssertNil(model.focusedSessionID, "前台是文件标签时没有聚焦的会话")
    }

    func testDirectoriesAndMissingPathsDoNotOpen() async throws {
        let model = makeModel()
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/missing.md", besidePane: shell)
        await model.openFile("/Users/me/repo", besidePane: shell)
        XCTAssertTrue(fileTabs(model).isEmpty)
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 1)
    }

    /// 用户报的：Claude Code 在仓库根目录跑、计划写在 `.claude/worktrees/<名字>/` 里，⌘ 点回复里的相对路径
    /// 按当前目录拼出来不存在。到 worktree 里找到了就开那一份。
    func testMissingPathOpensTheCopyInAClaudeWorktree() async throws {
        await mock.setTree(["/Users/me/repo/.claude/worktrees": [
            RemoteEntry(name: "custody-nodes", posixPermissions: 0o040755, size: nil, modifiedAt: nil),
        ]])
        let inWorktree = "/Users/me/repo/.claude/worktrees/custody-nodes/docs/plans/custody-nodes.md"
        await mock.setFile(inWorktree, data: Data("# Custody".utf8), mtime: Date(timeIntervalSince1970: 1_000))
        let model = makeModel()
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/docs/plans/custody-nodes.md", besidePane: shell)
        XCTAssertEqual(fileTabs(model).map { $0.payload.fileBuffer?.remotePath }, [inWorktree])
        XCTAssertEqual(fileTabs(model).first?.payload.fileBuffer?.text, "# Custody")
    }

    func testOpeningAnOpenFileAgainReloadsIt() async throws {
        let model = makeModel()
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)
        try await mock.write("/Users/me/repo/plan.md", data: Data("# Plan v2".utf8))
        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)
        XCTAssertEqual(fileTabs(model).count, 1)
        XCTAssertEqual(fileTabs(model).first?.payload.fileBuffer?.text, "# Plan v2", "程序刚改过：重读")
    }

    func testEditsAutosaveToTheFile() async throws {
        let model = makeModel()
        model.filePreviewModel.autosaveDelay = .milliseconds(40)
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)
        let buffer = try XCTUnwrap(fileTabs(model).first?.payload.fileBuffer)

        buffer.applyEdit("# Plan edited")

        try await waitUntil("自动保存写回") {
            String(decoding: try await self.mock.read("/Users/me/repo/plan.md"), as: UTF8.self) == "# Plan edited"
        }
    }

    func testClosingAFileTabSavesFirstAndReleasesTheDocument() async throws {
        let model = makeModel()
        model.filePreviewModel.autosaveDelay = .seconds(60)   // 还没到点，关标签时要自己先存
        let shell = model.addTab()
        await model.openFile("/Users/me/repo/plan.md", besidePane: shell)
        let file = try XCTUnwrap(fileTabs(model).first)
        let buffer = try XCTUnwrap(file.payload.fileBuffer)

        buffer.applyEdit("# Plan v3")
        model.requestClose(file.id)

        try await waitUntil("存完并关掉") { model.tabs.pane(file.id) == nil }
        let written = String(decoding: try await mock.read("/Users/me/repo/plan.md"), as: UTF8.self)
        XCTAssertEqual(written, "# Plan v3")
        XCTAssertFalse(model.filePreviewModel.owns(buffer.id), "关掉后文档也释放了")
        XCTAssertNotNil(model.tabs.pane(shell), "终端不受影响")
    }

    func testShellTabsRouteFilePreviewRequestsBesideThemselves() async throws {
        let model = makeModel()
        let shell = model.addTab()
        let session = try XCTUnwrap(model.tabs.pane(shell)?.payload.session)
        let handler = try XCTUnwrap(session.onFilePreviewRequest, "shell 标签接好了打开文件的入口")

        handler("/Users/me/repo/plan.md")

        try await waitUntil("开在旁边") { !self.fileTabs(model).isEmpty }
        XCTAssertEqual(model.active?.id, shell)
    }

    // MARK: 文件格跟着会话走（2026-12-11 用户报：右侧预览窗口要与 Session 绑定，不要跨 session）

    private func visibleFiles(_ model: LocalShellWindowModel) -> [String?] {
        fileTabs(model).map { $0.payload.fileBuffer?.remotePath }
    }

    /// Code 标签页里开两个会话（视图在右边换会话时调 `codeTabShowsSession`，这里直接调）。
    private func codeTabWithTwoSessions(_ model: LocalShellWindowModel) throws
        -> (codeID: UUID, code: CodeTabModel, first: UUID, second: UUID) {
        let codeID = model.openCodeTab(directory: "/Users/me/repo")
        let code = try XCTUnwrap(model.tabs.pane(codeID)?.payload.codeTab)
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { [agentd] in try agentd.connect() }),
                                        use: { _ in .free }, defaults: .standard)
        // 打了字的会话切走也留着。
        let chats = try (0..<2).map { _ in try XCTUnwrap(code.startChat(tool: .claude, in: "/Users/me/repo")) }
        for chat in chats { chat.draft = "想一想" }
        let first = chats[0].id, second = chats[1].id
        code.selectChat(first)
        model.codeTabShowsSession(code, codePane: codeID)
        return (codeID, code, first, second)
    }

    private func show(_ run: UUID, in code: CodeTabModel, codeID: UUID, model: LocalShellWindowModel) {
        code.selectChat(run)
        model.codeTabShowsSession(code, codePane: codeID)
    }

    private func panelFiles(_ code: CodeTabModel) -> [String] { code.panel.files.list(of: code.displayedSessionID).map(\.remotePath) }

    /// Code 里打开的文件在右侧面板的「文件」标签里，跟着会话走。
    func testCodeShowsOnlyTheFilesTheDisplayedSessionOpened() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: codeID)
        XCTAssertEqual(panelFiles(code), ["/Users/me/repo/plan.md"])
        XCTAssertTrue(code.panel.isShown)
        XCTAssertEqual(code.panel.tab, .files, "切到「文件」")
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 1, "不另分一格")
        let plan = try XCTUnwrap(code.panel.files.current(of: first))
        XCTAssertEqual(model.activeFileBufferID, plan.id, "⌘S 存它")
        XCTAssertNil(model.panelFile(focusedOnly: true), "焦点不在文件里：⌘W 不关它")

        show(second, in: code, codeID: codeID, model: model)
        XCTAssertEqual(panelFiles(code), [], "换到另一个会话：前一个会话开的收起来")
        XCTAssertTrue(model.filePreviewModel.owns(plan.id), "收起不是关掉：文档还在")
        await model.openFile("/Users/me/repo/next.md", besidePane: codeID)
        XCTAssertEqual(panelFiles(code), ["/Users/me/repo/next.md"], "不顶替前一个会话的")

        show(first, in: code, codeID: codeID, model: model)
        XCTAssertEqual(panelFiles(code), ["/Users/me/repo/plan.md"])
        XCTAssertEqual(code.panel.files.current(of: first)?.id, plan.id, "原样还在，不重开")

        try await mock.write("/Users/me/repo/plan.md", data: Data("# Plan v2".utf8))
        await model.openFile("/Users/me/repo/plan.md", besidePane: codeID)
        XCTAssertEqual(code.panel.files.current(of: first)?.text, "# Plan v2", "再开一次：重读")

        await model.openFile("/Users/me/repo/next.md", besidePane: codeID)
        XCTAssertEqual(panelFiles(code), ["/Users/me/repo/next.md"], "只是看看的就地顶掉")
        XCTAssertFalse(model.filePreviewModel.owns(plan.id))
        model.closePanelFile(try XCTUnwrap(code.panel.files.current(of: first)), in: code)
        XCTAssertEqual(panelFiles(code), [])
    }

    func testEditedFilesInThePanelAreKept() async throws {
        let model = makeModel()
        model.filePreviewModel.autosaveDelay = .seconds(60)
        let (codeID, code, first, _) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: codeID)
        let plan = try XCTUnwrap(code.panel.files.current(of: first))
        plan.applyEdit("# 改过")
        await model.openFile("/Users/me/repo/next.md", besidePane: codeID)
        XCTAssertEqual(panelFiles(code), ["/Users/me/repo/plan.md", "/Users/me/repo/next.md"], "改过没存的不顶掉")
        XCTAssertEqual(code.panel.files.current(of: first)?.remotePath, "/Users/me/repo/next.md")
        code.panel.files.select(plan.id, owner: first)
        model.closePanelFile(plan, in: code)
        try await waitUntil("存完并关掉") { self.panelFiles(code) == ["/Users/me/repo/next.md"] }
        let written = String(decoding: try await mock.read("/Users/me/repo/plan.md"), as: UTF8.self)
        XCTAssertEqual(written, "# 改过")
    }

    func testSplitShellsEachKeepTheirOwnPreview() async throws {
        let model = makeModel()
        let left = model.addTab()
        model.splitActivePane(direction: .horizontal)
        let right = try XCTUnwrap(model.panes.map(\.id).first { $0 != left })

        await model.openFile("/Users/me/repo/plan.md", besidePane: left)
        await model.openFile("/Users/me/repo/next.md", besidePane: right)
        XCTAssertEqual(Set(visibleFiles(model)), ["/Users/me/repo/plan.md", "/Users/me/repo/next.md"],
                       "另一个终端开的不顶替这个终端的")

        await mock.setFile("/Users/me/repo/third.md", data: Data("# Third".utf8), mtime: Date(timeIntervalSince1970: 1_000))
        await model.openFile("/Users/me/repo/third.md", besidePane: left)
        XCTAssertEqual(Set(visibleFiles(model)), ["/Users/me/repo/third.md", "/Users/me/repo/next.md"],
                       "顶替的是自己临时打开的那一格")
    }

    func testFilesOfAnEndedSessionAreReleased() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: codeID)
        let buffer = try XCTUnwrap(code.panel.files.current(of: first))
        show(second, in: code, codeID: codeID, model: model)

        code.endChat(first)
        model.codeTabShowsSession(code, codePane: codeID)
        XCTAssertFalse(model.filePreviewModel.owns(buffer.id), "会话没了：它开的文件放掉")

        await model.openFile("/Users/me/repo/next.md", besidePane: codeID)
        let next = try XCTUnwrap(code.panel.files.current(of: second))
        model.close(codeID)
        XCTAssertFalse(model.filePreviewModel.owns(next.id), "Code 关掉：都放掉")
    }
}
