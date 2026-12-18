import UPaneGroups
import XCTest
@testable import uTerm

/// 本机终端窗口里的文件标签：⌘ 点的 Markdown 开在终端旁边，能改、自动保存、关前先存（同 SSH 终端窗口）。
/// 文件读写走注入的 `MockSFTP`（正式走辅助程序，见 `RemoteMacFileProvider.localShellAgent`），不起真 shell。
@MainActor
final class LocalShellFileTabTests: XCTestCase {
    private var mock: MockSFTP!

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

    /// 用户报的：在 Code 标签页里跑着的 Claude Code 里 ⌘ 点 Markdown 还是交给了 App。Code 标签页里的 shell 也要接上，
    /// 开在 Code 标签页旁边，焦点留在 Code 标签页上。
    func testShellsRunningInsideTheCodeTabOpenFilesBesideIt() async throws {
        let model = makeModel()
        let codeID = model.openCodeTab(directory: "/Users/me/repo")
        let code = try XCTUnwrap(model.tabs.pane(codeID)?.payload.codeTab)
        let run = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/Users/me/repo"))
        let pane = try XCTUnwrap(model.pane(run.id))
        let handler = try XCTUnwrap(pane.session.onFilePreviewRequest, "Code 标签页里的 shell 接好了打开文件的入口")

        handler("/Users/me/repo/plan.md")

        try await waitUntil("开在旁边") { !self.fileTabs(model).isEmpty }
        let file = try XCTUnwrap(fileTabs(model).first)
        XCTAssertNotEqual(model.tabs.locate(file.id)?.groupID, model.tabs.locate(codeID)?.groupID,
                          "不和 Code 标签页挤在同一组")
        XCTAssertEqual(model.active?.id, codeID, "焦点留在 Code 标签页")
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
        let first = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/Users/me/repo")).id
        let second = try XCTUnwrap(code.startNewSession(tool: .claude, command: "claude", directory: "/Users/me/repo")).id
        code.selectRun(first)
        model.codeTabShowsSession(code, codePane: codeID)
        return (codeID, code, first, second)
    }

    private func show(_ run: UUID, in code: CodeTabModel, codeID: UUID, model: LocalShellWindowModel) {
        code.selectRun(run)
        model.codeTabShowsSession(code, codePane: codeID)
    }

    func testCodeTabShowsOnlyTheFilesTheDisplayedSessionOpened() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: first)
        let plan = try XCTUnwrap(fileTabs(model).first)

        show(second, in: code, codeID: codeID, model: model)
        XCTAssertEqual(visibleFiles(model), [], "换到另一个会话：前一个会话开的文件收起来")
        XCTAssertEqual(model.tabs.activeTab?.groups.groupCount, 1, "Code 标签页占满")
        XCTAssertTrue(model.filePreviewModel.owns(try XCTUnwrap(plan.payload.fileBuffer).id), "收起不是关掉：文档还在")

        await model.openFile("/Users/me/repo/next.md", besidePane: second)
        XCTAssertEqual(visibleFiles(model), ["/Users/me/repo/next.md"], "这个会话开的不顶替前一个会话的")

        show(first, in: code, codeID: codeID, model: model)
        XCTAssertEqual(visibleFiles(model), ["/Users/me/repo/plan.md"], "切回来：它开的那一格回到右边")
        XCTAssertEqual(fileTabs(model).first?.id, plan.id, "原样放回，不重开")
        XCTAssertEqual(model.active?.id, codeID, "焦点留在 Code 标签页")

        code.showNewSessionPage()
        model.codeTabShowsSession(code, codePane: codeID)
        XCTAssertEqual(visibleFiles(model), [], "右边不是哪个会话时一个都不放")
    }

    func testASessionThatIsNotDisplayedOpensItsFileHidden() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)

        await model.openFile("/Users/me/repo/plan.md", besidePane: second)
        XCTAssertEqual(visibleFiles(model), [], "右边显示着别的会话：不挤到它旁边")

        try await mock.write("/Users/me/repo/plan.md", data: Data("# Plan v2".utf8))
        await model.openFile("/Users/me/repo/plan.md", besidePane: second)
        show(second, in: code, codeID: codeID, model: model)
        XCTAssertEqual(visibleFiles(model), ["/Users/me/repo/plan.md"], "再开同一个文件：重读收着的那一格，不另开")
        XCTAssertEqual(fileTabs(model).first?.payload.fileBuffer?.text, "# Plan v2")

        await model.openFile("/Users/me/repo/next.md", besidePane: first)
        show(first, in: code, codeID: codeID, model: model)
        XCTAssertEqual(visibleFiles(model), ["/Users/me/repo/next.md"])
        show(second, in: code, codeID: codeID, model: model)
        XCTAssertEqual(visibleFiles(model), ["/Users/me/repo/plan.md"], "另一个会话开的没顶掉它的")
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

    func testMovingASessionToItsOwnTabTakesItsFilesAlong() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: first)
        show(second, in: code, codeID: codeID, model: model)

        model.moveCodeRunToTab(first, fromCodeTab: codeID)

        XCTAssertEqual(model.tabs.locate(try XCTUnwrap(fileTabs(model).first).id)?.tab.id,
                       model.tabs.locate(first)?.tab.id, "收着的文件跟着会话到它自己的标签里")
        model.codeTabShowsSession(code, codePane: codeID)
        XCTAssertEqual(model.tabs.locate(codeID)?.tab.groups.groupCount, 1)
    }

    /// 「移到终端窗口」：Code 窗口里的会话挪成最近用过的终端窗口的一个标签（同一个 shell，不重开），它开的文件跟着过去
    ///（显示着的、收着的），Code 窗口里不再有它；一个终端窗口都没有时交给新开的那一扇（`TerminalTabHub` 的拖出）。
    func testMovingASessionToTheTerminalWindowTakesItsFilesAlong() async throws {
        let codeWindow = TerminalWindowModel(local: makeModel(), role: .code(.local))
        let terminal = TerminalWindowModel(local: makeModel())
        let other = TerminalWindowModel()
        let router = CodeWindowRouter()
        router.terminalWindows = { [codeWindow, terminal, other] }
        codeWindow.sendTabToTerminalWindow = { router.sendToTerminalWindow($0, from: codeWindow) }
        defer {
            codeWindow.dispose(registry: nil, windowID: nil)
            terminal.dispose(registry: nil, windowID: nil)
            other.dispose(registry: nil, windowID: nil)
        }
        let model = codeWindow.local
        let existing = terminal.local.addTab()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: first)
        let buffer = try XCTUnwrap(fileTabs(model).first?.payload.fileBuffer)
        show(second, in: code, codeID: codeID, model: model)

        XCTAssertTrue(model.moveCodeRunToTab(first, fromCodeTab: codeID))

        XCTAssertEqual(code.runs.map(\.id), [second])
        XCTAssertNil(model.pane(first), "Code 窗口里不再有它")
        XCTAssertEqual(model.tabs.tabs.count, 1, "Code 窗口里只剩 Code")
        XCTAssertEqual(codeWindow.strip.activeID, codeWindow.codeTabID, "Code 窗口停在 Code 上")
        let moved = try XCTUnwrap(terminal.local.pane(first), "到了最近用过的终端窗口（跳过 Code 窗口自己）")
        XCTAssertFalse(moved.isDisposed, "同一个 shell")
        XCTAssertEqual(terminal.local.tabs.tabs.map(\.id).first, terminal.local.tabs.tabID(ofPane: existing),
                       "排在原有标签后面")
        XCTAssertEqual(terminal.strip.activeID, terminal.local.tabs.tabID(ofPane: first), "切到它")
        let file = try XCTUnwrap(terminal.local.tabs.panes.first { $0.payload.fileBuffer != nil })
        XCTAssertEqual(terminal.local.tabs.locate(file.id)?.tab.id, terminal.local.tabs.locate(first)?.tab.id,
                       "收着的文件跟着会话过去")
        XCTAssertTrue(terminal.local.filePreviewModel.owns(buffer.id))
        XCTAssertFalse(model.filePreviewModel.owns(buffer.id))
        XCTAssertTrue(other.isEmpty, "别的终端窗口不动")
    }

    func testFilesOfAnEndedSessionAreReleased() async throws {
        let model = makeModel()
        let (codeID, code, first, second) = try codeTabWithTwoSessions(model)
        await model.openFile("/Users/me/repo/plan.md", besidePane: first)
        let buffer = try XCTUnwrap(fileTabs(model).first?.payload.fileBuffer)
        show(second, in: code, codeID: codeID, model: model)

        _ = code.detach(first)?.dispose()
        model.codeTabShowsSession(code, codePane: codeID)

        XCTAssertFalse(model.filePreviewModel.owns(buffer.id), "会话没了：收着的文件放掉")
        XCTAssertTrue(model.filePaneOwners.parkedPanes.isEmpty)
    }
}
