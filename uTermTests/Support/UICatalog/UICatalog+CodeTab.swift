import Foundation
import SwiftUI
import UDesignKit
import XCTest
import UPaneGroups
@testable import uTerm

/// Code 窗口（每台主机一扇，`CodeWindowView`）：标题栏「Code · 主机」，下面左边一直在的会话侧栏（置顶、分组；一组里混着
/// 几种工具时行上写工具名），右边看记录或者接着聊，没有标签条。
/// 数据是内存里的假数据源（`AgentHistoryFakeSource`），Claude Code 与 Codex 混排，内容全是手写的；执行程序是假的。
@MainActor
extension UICatalog {
    static var codeTab: [UICatalogEntry] {
        let src = "uTerm/Features/ClaudeHistory/Views/CodeTabView.swift"
        let page = "uTerm/Features/ClaudeHistory/Views/CodeTabNewSessionPage.swift"
        let window = "uTerm/Features/CodeWindow/CodeWindowView.swift"
        let chat = "uTerm/Features/AgentSession/Views/AgentdSessionView.swift"
        let process = "uTerm/Features/ClaudeHistory/Views/AgentProcessViews.swift"
        let panel = "uTerm/Features/ClaudeHistory/Views/CodePanel.swift"
        let size = CGSize(width: 1180, height: 760)
        let localSize = CGSize(width: 1100, height: 700)
        let minimum = CGSize(width: CodeWindowView.minimumWidth, height: CodeWindowView.minimumHeight)
        return [
            // 按项目分组：同一个目录下 Claude Code 与 Codex 的会话在一组里，行上第二行最前面写工具名；只有一种工具的组不写。
            // 没有置顶：顶上不多出东西。记录下面就是输入框，直接说话就能续接。
            UICatalogEntry("Code 窗口/SSH 主机", source: window, symbol: "CodeWindowView", size: size) { stage in
                try await codeTabRender(stage, .init())
            },
            // 置顶了两个（一个 Codex、一个 Claude Code）：最上面一组「置顶」，原来那几组里不再出现；组里混着两种工具，写工具名。
            UICatalogEntry("Code 窗口/SSH 主机_置顶", source: src, symbol: "AgentHistorySessionList", size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(pinned: ["x-502", "c-nginx"])))
            },
            // 拖动中（拍成静态）：还没有置顶的会话时，列表顶上出一条「拖到这里置顶」，悬在上面时高亮。
            UICatalogEntry("Code 窗口/SSH 主机_拖到置顶", source: src, symbol: "AgentHistoryPinDropStrip", size: size) { stage in
                try await codeTabRender(stage, .init(pinDrag: ("c-blog", .pin(index: 0))))
            },
            // 拖动中（拍成静态）：在「置顶」一组里把第一个拖到最后，被拖的那一行藏起来、后面的往上补，最后一格是浅灰空档。
            UICatalogEntry("Code 窗口/SSH 主机_置顶组内拖动", source: src, symbol: "AgentHistoryPinShift",
                           size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(pinned: ["c-page", "x-502", "c-nginx"]),
                                                     pinDrag: ("c-page", .pin(index: 2))))
            },
            UICatalogEntry("Code 窗口/SSH 主机_按工具分组", source: src, symbol: "AgentHistorySessionList", size: size) { stage in
                try await codeTabRender(stage, .init(grouping: .tool))
            },
            // 这台主机上只有 Claude Code：不出工具标记、「工具」分组和「显示」。
            UICatalogEntry("Code 窗口/SSH 主机_只有一种工具", source: src, symbol: "CodeTabView", size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(tools: [.claude])))
            },
            // 主会话派出三个任务：侧栏里缩进在它下面，行尾是工具与状态；右边派活的地方是任务卡，最下面是一个任务的审批。
            UICatalogEntry("Code 窗口/本机_主会话_任务与审批", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .tasks))
            },
            // 点开一个任务：看得到过程，能说话；顶上能回主会话。
            // 过程：进行中（做完的并成一句，五种状态的子代理）；一轮结束后收成一行，后台还有活时输入框上面有一条。
            UICatalogEntry("Code 窗口/本机_会话_过程_进行中", source: process, symbol: "AgentLiveRows", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .working))
            },
            UICatalogEntry("Code 窗口/本机_会话_过程_结束", source: process, symbol: "AgentBackgroundBar", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .finished))
            },
            UICatalogEntry("Code 窗口/本机_会话_过程_展开", source: process, symbol: "AgentProcessSteps", size: CGSize(width: 620, height: 760)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(ProcessSample().padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(UD.bg)))
            },
            UICatalogEntry("Code 窗口/本机_会话_过程_展开_窄", source: process, symbol: "AgentProcessSteps", size: CGSize(width: 330, height: 760)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(ProcessSample().padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(UD.bg)))
            },
            // 模型按钮：没选、选了、实际用的不一样、不分强度、问不到，和两份菜单；窄的时候强度还看得到。
            UICatalogEntry("Code 窗口/模型和强度", source: "uTerm/Features/AgentSession/Views/AgentTurnMenus.swift", symbol: "AgentTurnModelMenu", size: CGSize(width: 620, height: 760)) { stage in
                let s = try stage.session()
                let sample = await ModelSample.make()
                return UICatalogRender(s.wrap(sample.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(UD.bg)))
            },
            // 审批卡：能放行一个会话的、规则很长的、能写意见退回的计划；在重试的那一行。
            UICatalogEntry("Code 窗口/本机_会话_审批", source: chat, symbol: "AgentApprovalCard", size: CGSize(width: 620, height: 860)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(ApprovalSample().padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(UD.bg)))
            },
            UICatalogEntry("Code 窗口/本机_会话_审批_窄", source: chat, symbol: "AgentApprovalCard", size: CGSize(width: 330, height: 1000)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(ApprovalSample().padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(UD.bg)))
            },
            // 右侧面板：这个项目的会话和派出的任务；窄窗口里浮在对话上；bot 没派过任务、打开的文件。
            UICatalogEntry("Code 窗口/本机_面板_会话", source: panel, symbol: "CodePanelContainer", size: CGSize(width: 1240, height: 800), live: true) { stage in
                try await localCodeTabRender(stage, .init(panel: .sessions, chat: .tasks))
            },
            // 右侧开着一个派出的任务：和普通会话一样能用，中间的主会话不动；子代理没有输入框，等它批准的卡在下面。
            UICatalogEntry("Code 窗口/本机_面板_任务", source: panel, symbol: "CodePanelChatPage", size: CGSize(width: 1360, height: 800), live: true) { stage in
                try await localCodeTabRender(stage, .init(panel: .task, chat: .tasks))
            },
            UICatalogEntry("Code 窗口/本机_面板_子代理", source: panel, symbol: "CodePanelAgentPage", size: CGSize(width: 1240, height: 800), live: true) { stage in
                try await localCodeTabRender(stage, .init(panel: .agent, chat: .working))
            },
            UICatalogEntry("Code 窗口/本机_面板_浮层", source: panel, symbol: "CodePanelContainer", size: CGSize(width: 860, height: 720)) { stage in
                // 对话是 Metal 画的，截图时最后贴上去，会盖住浮层：右边用一个空会话。
                try await localCodeTabRender(stage, .init(panel: .sessions, startsBlank: true, chat: .tasks))
            },
            UICatalogEntry("Code 窗口/bot_面板_没有任务", source: panel, symbol: "CodePanelContainer", size: CGSize(width: 1240, height: 800)) { stage in
                let fixture = try ConsoleCatalogFixture()
                fixture.markRunning()
                return try await localCodeTabRender(stage, .init(panel: .sessions, selects: false, consoles: fixture, showsConsole: fixture.selected))
            },
            UICatalogEntry("Code 窗口/bot_面板_文件", source: panel, symbol: "CodePanelContainer", size: CGSize(width: 1240, height: 800), live: true) { stage in
                let fixture = try ConsoleCatalogFixture()
                fixture.markRunning()
                return try await localCodeTabRender(stage, .init(panelFile: ("/Users/demo/code/shop-api/plan.md", "# 上线计划\n\n1. 先在测试环境跑一遍迁移\n2. 观察十分钟\n3. 再上生产\n\n| 步骤 | 谁 |\n|---|---|\n| 迁移 | 甲 |\n"),
                                                                 selects: false, consoles: fixture, showsConsole: fixture.selected))
            },
            UICatalogEntry("Code 窗口/会话总览_各种行", source: "uTerm/Features/AgentSession/Overview/AgentOverviewList.swift", symbol: "AgentOverviewList",
                           size: CGSize(width: 330, height: 900)) { stage in
                let s = try stage.session()
                let sample = try await OverviewSample.make(defaults: s.defaults)
                return UICatalogRender(s.wrap(sample.background(UD.card)))
            },
            // 在卡片上点的几下、自己写的答复、改过的话：过程里写成人话；最上面一条是找不到卡片的，展开看原文。
            UICatalogEntry("Code 窗口/后台命令的输出", source: "uTerm/Features/ClaudeHistory/Views/AgentRunOutputView.swift", symbol: "AgentRunOutputView",
                           size: CGSize(width: 420, height: 760)) { stage in UICatalogRender(try stage.session().wrap(RunOutputSample().padding(16).background(UD.card))) },
            UICatalogEntry("设置/终端/后台程序", source: "uTerm/Features/Settings/Views/AgentdDaemonGroup.swift", symbol: "AgentdDaemonGroup",
                           size: CGSize(width: 640, height: 290)) { stage in UICatalogRender(try stage.session().wrap(DaemonGroupSample().padding(16).background(UD.card))) },
            UICatalogEntry("设置/终端/内嵌 Tolo 的后台", source: "uTerm/Features/Tolo/ToloDaemonGroup.swift", symbol: "ToloDaemonGroup",
                           size: CGSize(width: 640, height: 420)) { stage in UICatalogRender(try stage.session().wrap(ToloDaemonGroupSample().padding(16).background(UD.card))) },
            UICatalogEntry("主机/详情/Tolo", source: "uTerm/Features/Tolo/SSH/ToloHostControl.swift", symbol: "ToloHostControl",
                           size: CGSize(width: 320, height: 720)) { stage in UICatalogRender(try stage.session().wrap(ToloHostSample().padding(16).background(UD.panel))) },
            UICatalogEntry("Code 窗口/点过的卡片", source: "uTerm/Features/AgentSession/AgentSentText.swift", symbol: "AgentSentNote",
                           size: CGSize(width: 460, height: 900), live: true) { stage in
                let s = try stage.session()
                let sample = try await PressesSample.make()
                return UICatalogRender(s.wrap(sample.background(UD.card)))
            },
            UICatalogEntry("Code 窗口/本机_任务", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .task))
            },
            // Agent 提问：单选、多选，也能自己写。
            UICatalogEntry("Code 窗口/本机_会话_提问", source: chat, symbol: "AgentdQuestionCard", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .question))
            },
            // 计划模式：计划在卡片里，输入框下面写着模型、强度和「计划模式」。
            UICatalogEntry("Code 窗口/本机_会话_计划", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .plan))
            },
            // 和执行程序断开：顶上一条原因和「重新连接」，做到一半的留着。
            UICatalogEntry("Code 窗口/本机_会话_排队与附件", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .queued))
            },
            UICatalogEntry("Code 窗口/本机_会话_断开", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .disconnected))
            },
            // 什么都没选：右边是「新会话」起始页（目录选择器、几种工具可选、开始）。
            UICatalogEntry("Code 窗口/SSH 主机_新会话起始页", source: page, symbol: "CodeTabNewSessionPage",
                           size: size) { stage in
                try await codeTabRender(stage, .init(selects: false))
            },
            // 这台主机上跑不了会话：写着原因，给一个「打开终端」。
            UICatalogEntry("Code 窗口/SSH 主机_新会话起始页_跑不了", source: page, symbol: "CodeTabNewSessionPage",
                           size: size) { stage in
                try await codeTabRender(stage, .init(selects: false, chat: .unavailable))
            },
            // 只有一种工具：不出工具选择，开始按钮上写明是哪种。
            UICatalogEntry("Code 窗口/SSH 主机_新会话起始页_一种工具", source: page, symbol: "CodeTabNewSessionPage",
                           size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(tools: [.claude]), selects: false))
            },
            // 打开它的终端不知道目录（没有 OSC 7）：目录选择器上写「选择一个目录」，开始按钮灰着、下面说明。
            UICatalogEntry("Code 窗口/SSH 主机_新会话起始页_没有目录", source: page, symbol: "CodeTabNewSessionPage",
                           size: size) { stage in
                try await codeTabRender(stage, .init(selects: false, directory: .some(nil)))
            },
            // SSH 主机上「选择文件夹…」：输入路径的小面板，核对不过的那一句。
            UICatalogEntry("Code 窗口/SSH 主机_输入路径", source: page, symbol: "CodeTabPathSheet",
                           size: CGSize(width: 420, height: 170)) { stage in
                let s = try stage.session()
                let entry = AgentHistoryPathEntry(text: "~/shop-api/docs",
                                                  problem: .missing(UICatalogCodeMode.shop + "/docs"))
                return UICatalogRender(s.wrap(CodeTabPathSheet(entry: entry, connection: nil, onChoose: { _ in },
                                                               onCancel: {})))
            },
            UICatalogEntry("Code 窗口/SSH 主机_输入路径_空", source: page, symbol: "CodeTabPathSheet",
                           size: CGSize(width: 420, height: 170)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(CodeTabPathSheet(entry: AgentHistoryPathEntry(), connection: nil,
                                                               onChoose: { _ in }, onCancel: {})))
            },
            // 搜「订单」：Codex 那一种假设不能在主机上搜，结果上方说一句。
            UICatalogEntry("Code 窗口/SSH 主机_搜索结果", source: src, symbol: "AgentHistorySearchResults", size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(search: "订单", codexSearches: false)))
            },
            // 窗口能缩到的最小：放得下侧栏加右边的对话。
            UICatalogEntry("Code 窗口/SSH 主机_最小窗口", source: window, symbol: "CodeWindowView", size: minimum) { stage in
                try await codeTabRender(stage, .init())
            },
            UICatalogEntry("Code 窗口/SSH 主机_侧栏收起", source: src, symbol: "CodeTabRail", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(sidebarHidden: true))
            },
            // 这台 Mac 的 Code 窗口：列这台 Mac 上的记录；侧栏顶上是控制台（这里一个都没有）。
            UICatalogEntry("Code 窗口/本机", source: window, symbol: "CodeWindowView", size: localSize) { stage in
                try await localCodeTabRender(stage, .init())
            },
            UICatalogEntry("Code 窗口/本机_置顶", source: window, symbol: "CodeWindowView", size: localSize) { stage in
                try await localCodeTabRender(stage, .init(fixtures: .init(pinned: ["c-login", "c-dots"])))
            },
            UICatalogEntry("Code 窗口/本机_新会话起始页", source: page, symbol: "CodeTabNewSessionPage",
                           size: localSize) { stage in
                try await localCodeTabRender(stage, .init(selects: false))
            },
            // Code 窗口最小尺寸下的起始页。
            UICatalogEntry("Code 窗口/本机_新会话起始页_最小窗口", source: page, symbol: "CodeTabNewSessionPage",
                           size: minimum) { stage in
                try await localCodeTabRender(stage, .init(selects: false))
            },
            // Code 窗口的最小尺寸：侧栏照常在左边。
            UICatalogEntry("Code 窗口/本机_最小窗口", source: window, symbol: "CodeWindowView",
                           size: minimum, live: true) { stage in
                try await localCodeTabRender(stage, .init())
            },
            // 最小尺寸下收起侧栏：一条窄轨，点开盖在右边上面。
            UICatalogEntry("Code 窗口/本机_最小窗口_侧栏展开", source: src, symbol: "CodeTabBrowser",
                           size: minimum, live: true) { stage in
                try await localCodeTabRender(stage, .init(sidebarHidden: true,
                                                          overlay: true))
            },
            // 独立的历史会话窗口（只剩老版本配对的 Mac 还开它，它不报 Code）：同一套列表与对话。
            UICatalogEntry("历史会话/多种工具", source: "uTerm/Features/ClaudeHistory/Views/ClaudeHistoryWindow.swift",
                           symbol: "ClaudeHistoryWindowView", size: CGSize(width: 1100, height: 720)) { stage in
                let s = try stage.session()
                let server = s.host("prod-web-01")
                let history = await UICatalogCodeMode.model(.init())
                let windowID = ClaudeHistoryWindowID(host: .server(server.id), directory: UICatalogCodeMode.shop)
                let window = ClaudeHistoryWindowModel(windowID: windowID, hostName: server.name, history: history)
                return UICatalogRender(s.wrap(ClaudeHistoryWindowView(windowID: windowID, catalogModel: window)))
            },
        ]
    }

    struct CodeTabSetup {
        /// 右侧面板打开着哪个标签。
        var panel: PanelStage?
        /// 右边是一个还没说话的新会话。
        var startsBlank = false
        /// 「文件」标签里开着这个（路径 → 内容）。
        var panelFile: (path: String, text: String)?
        var fixtures = UICatalogCodeMode.Setup()
        var grouping: AgentHistoryGrouping = .project
        var selects = true
        var sidebarHidden = false
        var overlay = false
        /// 摆成「正拖着这个会话（会话 ID）、落在这里」的样子。
        var pinDrag: (session: String, target: AgentHistoryPinDrop)?
        /// Code「新会话」的目录；nil = 照默认（项目 shop-api），`.some(nil)` = 不知道。
        var directory: String?? = nil
        /// 本机 Code 侧栏顶上的控制台（假的，见 `UICatalog+Console`）；nil = 一个控制台都没有。
        var consoles: ConsoleCatalogFixture? = nil
        /// 右边显示这个控制台（`consoles` 里的 id）。
        var showsConsole: UUID?
        /// 会话经 `agentd` 跑，执行程序是假的。
        var chat = ChatStage.offered
    }

    enum PanelStage {
        case sessions
        /// 派出的任务，和另外几个标签；`agent`：看着一个子代理。
        case task, agent
    }

    enum ChatStage {
        /// 这台主机上跑不了。
        case unavailable
        /// 还没说话：看着一份记录。
        case offered
        /// 主会话派出了任务，其中一个等审批。
        case tasks
        /// 看着其中一个任务。
        case task
        /// 停在提问上。
        case question
        /// 正忙：插进去一条、排着两条，输入框里带着附件。
        case queued
        /// 计划写好了，等用户同意。
        case plan
        /// 和执行程序断开。
        case disconnected
        /// 正在做：几个子代理各种状态。
        case working
        /// 做完了，后台还有两个在跑。
        case finished
    }

    /// 接着选中的那份记录说一句，照着协议演到 `stage` 那一步。
    private static func prepareChat(_ code: CodeTabModel, _ stage: ChatStage, defaults: UserDefaults) async {
        code.openTerminal = { _ in }
        code.chatHost = nil // 不碰真的执行程序。
        guard stage != .unavailable else { return }
        let agentd = FakeAgentd()
        agentd.capabilities += [AgentdWire.queueCapability, AgentdWire.attachmentsCapability, AgentdWire.turnOptionsCapability]
        // 「断开」那一张：之后再连也连不上，不然标签页一出来就自己接上了。
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: {
            guard agentd.connections == 0 || stage != .disconnected else { throw AgentdWire.Failure.disconnected }
            return try agentd.connect()
        })
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, use: { _ in .free }, defaults: defaults)
        func settle(_ done: () -> Bool) async {
            for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
        }
        guard stage != .offered, let file = code.history?.selectedFile,
              await code.continueRecord(file, prompt: "把连接池上限调到 20；慢查询和部署脚本分给别的模型同时看。", options: .init(approvalMode: .auto)),
              let chat = code.chats.first else { return }
        await settle { agentd.methods.contains("turn.send") }
        let edit = FakeAgentd.tool(["id": "1", "name": "Edit", "status": "completed", "input": ["file_path": "internal/db/pool.go"],
                                    "fileChanges": [["path": "internal/db/pool.go", "diff": "-\tdb.SetMaxOpenConns(5)\n+\tdb.SetMaxOpenConns(20)"]]], id: "b")
        if stage == .queued {
            let shot: [String: Any] = ["attachmentId": "f1", "name": "慢查询截图.png", "path": "/data/慢查询截图.png"]
            agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("先改连接池的上限。", id: "a"), edit, FakeAgentd.text("再看慢查询。", id: "c")]])
            agentd.send("turn.steered", data: ["messageId": "m0", "prompt": "上限先用 20，不要更大", "afterPart": "b"])
            agentd.send("queue.updated", data: ["queue": [["messageId": "m1", "prompt": "顺便看看这张截图里的查询", "attachments": [shot]],
                                                          ["messageId": "m2", "prompt": "最后跑一遍测试"]]])
            chat.draft = "还有这两个文件"
            chat.draftFiles = [.init(name: "schema.sql", content: .file(URL(fileURLWithPath: "/tmp/schema.sql"))),
                               .init(name: "录屏.mov", content: .file(URL(fileURLWithPath: "/tmp/录屏.mov")))]
            return await settle { chat.queued.count == 2 }
        }
        if stage == .working || stage == .finished {
            let now = Date()
            func ago(_ seconds: Double) -> String { now.addingTimeInterval(-seconds).formatted(.iso8601) }
            func tool(_ id: String, _ name: String, _ status: String, _ more: [String: Any]) -> [String: Any] {
                FakeAgentd.tool(["id": id, "name": name, "status": status, "startedAt": ago(100), "completedAt": ago(97)].merging(more) { $1 }, id: id)
            }
            let agents: [(String, String, [String: Any])] = [
                ("查登录接口的 500", "running", ["step": "运行测试 internal/auth", "startedAt": ago(83)]),
                ("给证书签发加测试", "running", ["step": "", "startedAt": ago(64)]),
                ("核对数据库迁移", "completed", ["startedAt": ago(90), "completedAt": ago(31)]),
                ("更新部署脚本", "failed", ["summary": "没有权限写 deploy/", "startedAt": ago(80), "completedAt": ago(40)]),
                ("整理发布说明", "interrupted", ["startedAt": ago(70), "completedAt": ago(20)]),
            ]
            var parts = [FakeAgentd.text("先看现状，再分头做。", id: "a"), tool("r1", "Read", "completed", ["input": ["file_path": "internal/auth/login.go"]]),
                         tool("r2", "Bash", "completed", ["command": "go vet ./...", "exitCode": 1, "output": "vet: undefined: Token"]),
                         tool("r3", "SendMessage", "completed", ["input": ["to": "reviewer", "summary": "先看登录接口", "message": "先看登录接口"]])]
            parts += agents.indices.map { index in
                FakeAgentd.tool(["id": "c\(index)", "name": "Agent", "category": "agent", "itemType": "subagent", "status": "completed",
                                 "input": ["description": agents[index].0, "prompt": "找出原因，给出改法，不要改表结构。"]], id: "c\(index)")
            }
            agentd.send("background.updated", data: ["tasks": agents.indices.map { index in
                ["id": "g\(index)", "toolCallId": "c\(index)", "kind": "subagent", "description": agents[index].0, "status": agents[index].1,
                 "prompt": "找出原因，给出改法，不要改表结构。"].merging(agents[index].2) { $1 }
            }])
            if stage == .working {
                parts.append(tool("run", "Bash", "running", ["command": "go test ./internal/auth -run TestLogin", "startedAt": ago(12), "completedAt": NSNull()]))
                agentd.send("turn.updated", data: ["parts": parts])
                agentd.send("approval.requested", data: ["approvalId": "p", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "git push origin fix/login", "subagentId": "g1"]]])
                return await settle { !chat.approvals.isEmpty && chat.background.count == 5 }
            }
            parts.append(FakeAgentd.text("登录接口的 500 是令牌过期后没有判空，已经改好。证书签发的测试和部署脚本还在后台做，做完我会接着说。", id: "z"))
            agentd.send("turn.finished", data: ["status": "completed", "startedAt": ago(102), "finishedAt": ago(0), "transcript": ["parts": parts]])
            return await settle { !chat.isBusy && chat.background.count == 5 }
        }
        if stage == .plan {
            chat.options = .init(model: "opus", effort: "high", approvalMode: .ask, isPlanning: true)
            agentd.send("approval.requested", data: ["approvalId": "p", "request": ["kind": "plan_confirmation", "params": [
                "plan": "1. 把连接池上限改成 20\n2. 给 `created_at` 加索引\n3. 跑一遍测试"]]])
            return await settle { !chat.approvals.isEmpty }
        }
        if stage == .question || stage == .disconnected {
            agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("先改连接池的上限。", id: "a"), edit]])
            await settle { chat.turns.last?.transcript.items.count == 2 }
            guard stage == .question else {
                agentd.disconnect()
                return await settle { chat.isEnded }
            }
            agentd.send("approval.requested", data: ["approvalId": "q", "request": ["kind": "question", "params": ["questions": [
                ["id": "1", "question": "测试跑哪一套数据库？", "options": [
                    ["label": "SQLite", "description": "快，和线上不完全一样"], ["label": "Postgres 容器", "description": "和线上一致，要先起容器"]]],
                ["id": "2", "question": "还要顺便做什么？", "multiSelect": true, "options": [["label": "补索引"], ["label": "更新文档"]]],
            ]]]])
            return await settle { !chat.approvals.isEmpty }
        }

        func task(_ id: String, _ title: String, _ status: String, _ more: [String: Any]) -> [String: Any] {
            FakeAgentd.task(id, session: "t" + id, status: status, more.merging(["title": title, "directory": file.project.directory ?? chat.directory]) { $1 })
        }
        let tasks = [
            task("a1", "查订单列表的慢查询", "running", ["branch": "agent/slow-orders-a1"]),
            task("b2", "检查部署脚本", "completed", ["provider": "claude", "model": "haiku"]),
            task("c3", "补登录超时的测试", "queued", ["model": "gpt-6.3-astra"]),
        ]
        for item in tasks {
            let id = item["sessionId"] as! String
            agentd.send("session.added", session: id, data: FakeAgentd.state(id, provider: item["provider"] as! String, ["task": item]))
        }
        agentd.send("turn.updated", data: ["parts": [FakeAgentd.text("连接池我来改，另外两件事和测试分给别的会话。", id: "a"), edit] + tasks.map { item in
            FakeAgentd.tool(["id": item["taskId"]!, "name": "mcp__agentd_tasks__dispatch_task", "status": "completed",
                             "output": #"{"taskId":"\#(item["taskId"]!)"}"#], id: "d-\(item["taskId"]!)")
        }])
        agentd.send("turn.finished", data: ["status": "completed", "transcript": ["parts": [FakeAgentd.text("连接池我来改，另外两件事和测试分给别的会话。", id: "a"), edit] + tasks.map { item in
            FakeAgentd.tool(["id": item["taskId"]!, "name": "mcp__agentd_tasks__dispatch_task", "status": "completed",
                             "output": #"{"taskId":"\#(item["taskId"]!)"}"#], id: "d-\(item["taskId"]!)")
        }]])
        agentd.send("turn.started", session: "ta1", turn: "x", data: ["prompt": "订单列表接口很慢。找出原因，给出改法，不要改表结构。"])
        agentd.send("turn.updated", session: "ta1", turn: "x", data: ["parts": [
            FakeAgentd.text("`ListOrders` 按 `created_at` 排序，没有索引可用。先看一下执行计划。", id: "a"),
        ]])
        agentd.send("approval.requested", session: "ta1", turn: "x", data: ["approvalId": "p", "request": [
            "kind": "approval", "method": "item/commandExecution/requestApproval",
            "params": ["command": "psql shop -c 'EXPLAIN ANALYZE SELECT * FROM orders ORDER BY created_at DESC LIMIT 50'"]]])
        await settle { code.chats.contains { !$0.approvals.isEmpty } && !chat.isBusy }
        if stage == .task, let running = chat.tasks.first { code.selectChat(running.id) }
    }

    /// SSH 主机（prod-web-01）的 Code 窗口。
    static func codeTabRender(_ stage: UICatalogStage, _ setup: CodeTabSetup) async throws -> UICatalogRender {
        let s = try stage.session()
        let server = s.host("prod-web-01")
        s.defaults.set(setup.grouping.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        let host = CodeWindowHost.server(server.id)
        let window = TerminalWindowModel(role: .code(host))
        let workspace = window.ssh
        workspace.bindDefaultServer(id: server.id, title: server.name)
        let codeID = workspace.openCodeTab(serverID: server.id, hostName: server.name,
                                           directory: setup.directory ?? UICatalogCodeMode.shop)
        guard let code = workspace.terminalTabs.pane(codeID)?.payload.codeTab else { throw CancellationError() }
        var fixtures = setup.fixtures
        fixtures.pinDefaults = s.defaults
        await prepare(code, setup, fixtures: fixtures, home: UICatalogCodeMode.sshRoot)
        await prepareChat(code, setup.chat, defaults: s.defaults)
        let view = s.wrap(CodeWindowView(windowID: CodeWindowID(host: host), catalogModel: window))
        return UICatalogRender(view, cleanup: {
            AgentHistoryPinDragModel.catalogPreset = nil
            window.dispose(registry: nil, windowID: nil)
        })
    }

    /// 这台 Mac 的 Code 窗口。
    static func localCodeTabRender(_ stage: UICatalogStage, _ setup: CodeTabSetup) async throws -> UICatalogRender {
        let s = try stage.session()
        s.defaults.set(setup.grouping.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        let files = MockSFTP()
        let window = TerminalWindowModel(local: LocalShellWindowModel(fileProvider: { files }, startShell: { _ in }), role: .code(.local))
        let model = window.local
        let consoles = try setup.consoles ?? ConsoleCatalogFixture(empty: true)
        CodeTabBots.catalog = consoles.bots
        let codeID = model.openCodeTab(directory: UICatalogCodeMode.localShop)
        guard let code = model.tabs.pane(codeID)?.payload.codeTab else { throw CancellationError() }
        var fixtures = setup.fixtures
        fixtures.root = UICatalogCodeMode.localRoot
        fixtures.pinDefaults = s.defaults
        // 本机最近待过的目录换成假的（真的那份是这台 Mac 上的路径）。
        code.recentDirectories = { [UICatalogCodeMode.localHome + "/notes", UICatalogCodeMode.localHome + "/Downloads"] }
        await prepare(code, setup, fixtures: fixtures, home: UICatalogCodeMode.localHome)
        if let console = setup.showsConsole { code.selectBot(console) }
        await prepareChat(code, setup.chat, defaults: s.defaults)
        if let file = setup.panelFile {
            await files.setFile(file.path, data: Data(file.text.utf8), mtime: Date(timeIntervalSince1970: 1_000))
            await model.openFile(file.path, besidePane: codeID)
        }
        if setup.startsBlank { code.startChat(tool: .claude, in: UICatalogCodeMode.localShop) }
        if let stage = setup.panel, let scope = { code.bots = consoles.bots; return code.panelScope }() {
            if stage != .sessions {
                for path in ["internal/db/pool.go", "docs/plan.md"] { code.panel.select(.file("/Users/demo/code/shop-api/" + path), in: scope) }
                for chat in code.chats where chat.task != nil { code.panel.select(code.panelItem(of: chat), in: scope) }
            }
            let main = code.chats.first { $0.task == nil }, task = code.chats.first { $0.task != nil && !$0.approvals.isEmpty } ?? code.chats.first { $0.task != nil }
            let item: CodePanelItem? = switch stage {
            case .sessions: .sessions
            case .task: task.map(code.panelItem(of:))
            case .agent: main.map { CodePanelItem(kind: .agent, ref: "g1", session: code.panelRef(of: $0), name: "给证书签发加测试") }
            }
            if let item { code.panel.catalogOpen(item, in: scope) }
        }
        let view = s.wrap(CodeWindowView(windowID: CodeWindowID(host: .local), catalogModel: window))
        return UICatalogRender(view, cleanup: {
            AgentHistoryPinDragModel.catalogPreset = nil
            CodeTabBots.catalog = nil
            consoles.cleanup()
            window.dispose(registry: nil, windowID: nil)
        })
    }

    /// 装上假数据的连接，选好右边显示什么。
    private static func prepare(_ code: CodeTabModel, _ setup: CodeTabSetup, fixtures: UICatalogCodeMode.Setup, home: String) async {
        var fixtures = fixtures
        fixtures.selects = setup.selects
        let history = await UICatalogCodeMode.model(fixtures)
        code.install(AgentHistoryConnection(history: history, home: home))
        AgentHistoryPinDragModel.catalogPreset = setup.pinDrag.flatMap { drag in
            history.files.first { $0.sessionID == drag.session }.map { (AgentHistoryPinKey($0), drag.target) }
        }
        code.sidebarHidden = setup.sidebarHidden
        code.sidebarOverlayShown = setup.overlay
    }
}

@MainActor
enum UICatalogCodeMode {
    struct Setup {
        var grouping: AgentHistoryGrouping = .project
        var tools: [AgentHistoryTool] = [.claude, .codex]
        var selects = true
        var search: String?
        var codexSearches = true
        /// 记录里的项目都在这个目录下（SSH 主机是 `/home/deploy`，本机是一个假的用户目录）。
        var root = UICatalogCodeMode.sshRoot
        /// 置顶的会话（会话 ID，按这个顺序）。
        var pinned: [String] = []
        /// 置顶存在哪（画廊那一次的一次性设置）；nil = 这个列表不能置顶。
        var pinDefaults: UserDefaults?
    }

    nonisolated static let sshRoot = "/home/deploy"
    nonisolated static let localRoot = "/Users/demo/code"
    /// 本机的假主目录（`localRoot` 在它下面）。
    nonisolated static let localHome = "/Users/demo"
    static var shop: String { sshRoot + "/shop-api" }
    static var localShop: String { localRoot + "/shop-api" }

    private typealias Session = AgentHistoryFakeSource.Session

    static func model(_ setup: Setup) async -> AgentHistoryModel {
        let shop = setup.root + "/shop-api", infra = setup.root + "/infra"
        let blog = setup.root + "/blog", dotfiles = setup.root + "/dotfiles"
        let now = UICatalogFixtures.now
        func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }
        let claude = AgentHistoryFakeSource(tool: .claude, sessions: [
            Session(id: "c-login", projectID: ClaudeProjectPath.encode(shop), resumeDirectory: shop,
                    title: "登录接口偶发 500", modifiedAt: ago(60 * 4), branch: "fix/login-timeout",
                    items: conversation(at: ago(60 * 4)),
                    hits: [AgentHistoryFakeSource.hit("c-login.u2", before: "顺便看看", match: "订单", after: "列表的慢查询")]),
            Session(id: "c-page", projectID: ClaudeProjectPath.encode(shop), resumeDirectory: shop,
                    title: "给订单接口加分页", modifiedAt: ago(86_400 * 3 + 600), branch: "feat/paging",
                    hits: [AgentHistoryFakeSource.hit("c-page.u", before: "", match: "订单", after: "列表接口加上分页参数"),
                           AgentHistoryFakeSource.hit("c-page.a", before: "已经给", match: "订单", after: "列表加了 page 与 size",
                                                      role: .assistant)]),
            Session(id: "c-nginx", projectID: ClaudeProjectPath.encode(infra), resumeDirectory: infra,
                    title: "升级 nginx 到 1.27", modifiedAt: ago(86_400 + 3600 * 2), branch: "main"),
            Session(id: "c-blog", projectID: ClaudeProjectPath.encode(blog), resumeDirectory: blog,
                    title: "改首页的字体", modifiedAt: ago(86_400 * 12), branch: nil),
            Session(id: "c-dots", projectID: ClaudeProjectPath.encode(dotfiles), resumeDirectory: dotfiles,
                    title: "整理 zsh 配置", modifiedAt: ago(86_400 * 45), branch: "main"),
        ])
        let codex = AgentHistoryFakeSource(tool: .codex, sessions: [
            Session(id: "x-tests", projectID: "2026-11-20", projectDirectory: shop, resumeDirectory: shop,
                    title: "订单服务测试与慢查询", modifiedAt: ago(3600 * 2), branch: "main",
                    hits: [AgentHistoryFakeSource.hit("x-tests.u", before: "给", match: "订单", after: "服务补上集成测试")]),
            Session(id: "x-502", projectID: "2026-11-18", projectDirectory: shop, resumeDirectory: shop,
                    title: "排查 502", modifiedAt: ago(86_400 * 5), branch: "main"),
            Session(id: "x-cert", projectID: "2026-11-15", projectDirectory: infra, resumeDirectory: infra,
                    title: "证书续期脚本", modifiedAt: ago(86_400 * 8), branch: nil),
        ], supportsSearch: setup.codexSearches)
        // 侧栏底部的账号额度：Claude Code 经状态栏转接存下的 5 小时 / 每周。
        await claude.setStatusLine(AgentStatusLineSnapshot(rateLimits: AgentRateLimits(
            primary: .init(usedPercent: 16, windowMinutes: 300, resetsAt: Date().addingTimeInterval(3600 * 3)),
            secondary: .init(usedPercent: 86, windowMinutes: 7 * 24 * 60, resetsAt: Date().addingTimeInterval(86_400 * 2)),
            plan: nil, extra: [.init(usedPercent: 24, windowMinutes: 7 * 24 * 60,
                                     resetsAt: Date().addingTimeInterval(86_400 * 2), scope: "Fable")]),
            at: Date(), modelWindows: ["claude-opus-5-5": 1_000_000]))
        let sources: [any AgentHistorySource] = setup.tools.compactMap { tool in
            switch tool {
            case .claude: return claude
            case .codex: return codex
            default: return nil
            }
        }
        let source: any AgentHistorySource = sources.count == 1 ? sources[0] : AgentHistoryCompositeSource(sources)
        let history = AgentHistoryModel(source: source, preferredDirectory: shop, followsCurrentProject: false)
        await history.start()
        await history.prepareStatusLines()
        for _ in 0..<100 where history.hasMore || history.isListing {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if let defaults = setup.pinDefaults {
            let pins = AgentHistoryPins(host: .local, defaults: defaults)
            for id in setup.pinned {
                if let file = history.files.first(where: { $0.sessionID == id }) { pins.pin(AgentHistoryPinKey(file)) }
            }
            history.pins = pins
        }
        if let query = setup.search {
            history.searchText = query
            history.submitSearch()
            for _ in 0..<200 where history.search?.isRunning == true {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        if setup.selects, let first = history.visibleFiles.first {
            history.select(first)
            for _ in 0..<100 where history.transcript?.reachedStart != true {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        return history
    }

    private static func conversation(at date: Date) -> [AgentTranscriptItem] {
        let output = "--- FAIL: TestLoginTimeout (2.01s)\n    handler_test.go:88: context deadline exceeded\nFAIL"
        let call = AgentToolCall(toolUseID: "t1", name: "Bash", summary: "go test ./internal/auth/... -run TestLogin",
                                 result: AgentToolResult(toolUseID: "t1", content: AgentClippedText(output, limit: 4000),
                                                         isError: true, imageCount: 0))
        let read = AgentToolCall(toolUseID: "t0", name: "Read", summary: "internal/auth/handler.go",
                                 result: AgentToolResult(toolUseID: "t0", content: AgentClippedText("func Login(w http.ResponseWriter, r *http.Request) {\n\tdb, err := sql.Open(\"postgres\", dsn)", limit: 4000),
                                                         isError: false, imageCount: 0))
        let grep = AgentToolCall(toolUseID: "t0b", name: "Grep", summary: "MaxOpenConns",
                                 result: AgentToolResult(toolUseID: "t0b", content: AgentClippedText("internal/db/pool.go:14:\tdb.SetMaxOpenConns(5)", limit: 4000),
                                                         isError: false, imageCount: 0))
        return [
            AgentTranscriptItem(id: "c-login.u1", kind: .userText("登录接口偶尔返回 500，日志里是 `context deadline exceeded`。帮我找找原因。"),
                                timestamp: date.addingTimeInterval(-600)),
            AgentTranscriptItem(id: "c-login.a1", kind: .assistantText("先看一下登录的处理函数和连接池的设置。"),
                                timestamp: date.addingTimeInterval(-590)),
            AgentTranscriptItem(id: "c-login.th", kind: .thinking(AgentClippedText("超时在高峰期才出现，先看连接是怎么建的，再看池子的上限。", limit: 4000)),
                                timestamp: date.addingTimeInterval(-588)),
            AgentTranscriptItem(id: "c-login.t0", kind: .toolCall(read), timestamp: date.addingTimeInterval(-586)),
            AgentTranscriptItem(id: "c-login.t0b", kind: .toolCall(grep), timestamp: date.addingTimeInterval(-584)),
            AgentTranscriptItem(id: "c-login.t1", kind: .toolCall(call), timestamp: date.addingTimeInterval(-580)),
            AgentTranscriptItem(id: "c-login.a2", kind: .assistantText("""
                原因找到了：`Login` 每次请求都新建数据库连接，连接池上限只有 **5**，高峰时排队超过 2 秒就超时。

                1. 复用 `db.Pool`，不要在 handler 里 `Open`；
                2. 把 `MaxOpenConns` 调到 20。
                """), timestamp: date.addingTimeInterval(-500)),
            AgentTranscriptItem(id: "c-login.u2", kind: .userText("按第一条改吧，顺便看看订单列表的慢查询。"),
                                timestamp: date.addingTimeInterval(-120)),
            // 带表格（格里有行内代码）与代码块：看表格的圆角、格里代码的圆角小块、代码块只描边不垫灰底。
            AgentTranscriptItem(id: "c-login.a3", kind: .assistantText("""
                改好了，`TestLoginTimeout` 现在能过。订单列表慢是因为 `orders.created_at` 没有索引：

                | 查询 | 耗时 | 用到的索引 |
                |---|---|---|
                | `ListOrders` | 1.8 s | 无 |
                | `ListOrders`（加索引后） | 12 ms | `idx_orders_created_at` |
                | `CountOrders` | 40 ms | `orders_pkey`, `idx_orders_user` |

                ```sql
                CREATE INDEX CONCURRENTLY idx_orders_created_at ON orders (created_at DESC);
                ```
                """),
                                timestamp: date),
            // 最后一次回答的用量：标题旁「上下文 …」（Claude Code 的记录不写窗口多大，只有 token 数）。
            AgentTranscriptItem(id: "c-login.a3u", kind: .usage(AgentTurnUsage(model: "claude-opus-5-5", contextTokens: 232_006,
                                                                               outputTokens: 1_208)),
                                timestamp: date),
        ]
    }
}

/// bot 的过程：点卡片、写答复、改消息的几轮。
private struct PressesSample: View {
    let feed: AgentdSessionFeed
    let host: AgentdHost
    let agentd: FakeAgentd
    @State private var control = AgentTranscriptMetalControl()

    static func make() async throws -> PressesSample {
        func press(_ action: String, _ key: String, option: String? = nil, text: String? = nil, plan: String = "p1") -> ConsoleEvent {
            ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.planAction, text: text, planID: plan, itemKey: key, action: action, option: option)
        }
        let edit = ConsoleEvent(seq: 1, kind: ConsoleWire.EventKind.messageRevision, text: "先别合并，等我看完", action: ConsoleWire.MessageRevision.edit, original: "可以合并")
        let prompts = [
            BotPrompt.text(for: [press("approve", "fix:failed-manual-stops-renewal", plan: "20261225T0921Z-f17")]),
            BotPrompt.text(for: [press("approve", "ghsa:GHSA-vm25-xp7v-4m5m")]),
            BotPrompt.text(for: [press("approve", "pr#123"), press("skip", "issue#121"), press("choose", "issue#130", option: "csv")]),
            ConsoleWire.planAnswerText(key: "orders_export", planID: "p1", answer: "先加分页，流式导出下个版本再做。"),
            BotPrompt.text(for: [edit]),
            "普通的一句话：CI 过了吗？",
        ].compactMap(\.self)
        let replies = ["修复子代理已开工。", "已回复 @kats1123，请对方复核。", "合并了 #123，跳过 #121，CSV 导出开始做。", "好，先加分页。", "好，停在这里等你。", "过了，全绿。"]
        let agentd = FakeAgentd()
        agentd.states = [FakeAgentd.state("s1", ["nativeSessionId": "n1"])]
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { try agentd.connect() })
        await host.start()
        let session = try XCTUnwrap(host.sessions.first)
        for (index, prompt) in prompts.enumerated() {
            agentd.send("turn.started", turn: "t\(index)", data: ["prompt": prompt, "startedAt": "2026-12-27T12:0\(index):00Z"])
            agentd.send("turn.finished", turn: "t\(index)", data: ["status": "completed", "finishedAt": "2026-12-27T12:0\(index):11Z", "transcript": ["parts": [
                FakeAgentd.tool(["id": "b\(index)", "name": "Bash", "status": "completed", "command": "gh pr view"], id: "b\(index)"), FakeAgentd.text(replies[index], id: "r\(index)")]]])
        }
        await waitFor("都到了") { session.turns.count == prompts.count && session.phase == .idle }
        let feed = AgentdSessionFeed(session: session)
        let plan = ConsolePlanCard(planID: "p1", title: "待处理", items: [
            ConsolePlanItem(key: "ghsa:GHSA-vm25-xp7v-4m5m", summary: "回复 @kats1123：修复已在 dev，请对方复核"), ConsolePlanItem(key: "pr#123", summary: "合并依赖升级（CI 全绿）"),
            ConsolePlanItem(key: "issue#121", summary: "关闭：判为重复"), ConsolePlanItem(key: "orders_export", summary: "订单导出一次拉全表，高峰时超时：怎么处理？"),
            ConsolePlanItem(key: "issue#130", summary: "issue#130 要的导出格式：先做哪个？", options: [ConsolePlanOption(id: "csv", label: "先做 CSV"), ConsolePlanOption(id: "xlsx", label: "先做 Excel")]),
        ])
        feed.cards = { ["p1": ("card", plan)] }
        return PressesSample(feed: feed, host: host, agentd: agentd)
    }

    var body: some View { AgentTranscriptMetalMessages(transcript: feed, style: .console, behavior: .chat(), control: control) }
}

/// 展开着的过程：成功、出错、跳过的步骤，待办清单，五种状态的子代理，常驻条。
/// bot 派出的任务，每种状态一行，长标题的也有；「已解决」展开着。
private struct OverviewSample: View {
    let code: CodeTabModel
    let host: AgentdHost
    let agentd: FakeAgentd
    @State private var model: AgentOverviewModel = {
        let model = AgentOverviewModel()
        model.collapsed = []
        return model
    }()

    private static let bot = UUID()
    private static let scope = AgentOverviewScope.bot(id: bot, name: "发布助手", sessionIDs: ["bot"])

    static func make(defaults: UserDefaults) async throws -> OverviewSample {
        let formatter = ISO8601DateFormatter()
        func at(_ minutes: Double) -> String { formatter.string(from: Date().addingTimeInterval(-minutes * 60)) }
        func state(_ id: String, _ title: String, _ status: String, minutes: Double, turn: [String: Any], files: Int = 0) -> [String: Any] {
            let edit = FakeAgentd.tool(["id": "e", "name": "Edit", "status": "completed", "fileChanges": (0..<files).map { ["path": "f\($0)"] }], id: "e")
            var turn = turn
            var transcript = turn["transcript"] as? [String: Any] ?? [:]
            transcript["parts"] = (files > 0 ? [edit] : []) + (transcript["parts"] as? [[String: Any]] ?? [])
            turn["transcript"] = transcript
            let base: [String: Any] = ["turnId": id, "prompt": title, "status": status, "startedAt": at(minutes), "finishedAt": at(minutes)]
            let task = FakeAgentd.task(id, session: id, status: status == "running" ? "running" : status, parent: "gone",
                                       ["title": title, "parentNativeSessionId": "bot", "directory": "/srv/shop-api", "branch": "agent/" + id])
            return FakeAgentd.state(id, provider: "codex", ["nativeSessionId": "n-" + id, "task": task, "turn": base.merging(turn) { $1 }])
        }
        func run(_ id: String, _ kind: String, _ status: String, _ name: String, _ minutes: Double, _ more: [String: Any] = [:]) -> [String: Any] {
            ["id": id, "kind": kind, "status": status, "description": name, "startedAt": at(minutes)].merging(more) { $1 }
        }
        func said(_ text: String) -> [String: Any] { ["transcript": ["parts": [FakeAgentd.text(text)]]] }
        let agentd = FakeAgentd()
        agentd.states = [
            state("t1", "更新有安全问题的依赖，并确认每个平台都还能编译", "running", minutes: 3, turn: ["approvals": [
                ["approvalId": "q", "request": ["kind": "approval", "params": ["tool": "Bash", "details": "npm install --save-exact"]]]]], files: 2),
            state("t2", "排查夜间备份失败", "failed", minutes: 20, turn: ["error": ["code": "x", "message": "连不上备份主机"]]),
            state("t3", "修启动时崩溃", "running", minutes: 1, turn: ["transcript": ["parts": [
                FakeAgentd.tool(["id": "r", "name": "Bash", "status": "running", "command": "go test ./..."])]]], files: 1),
            state("t4", "写更新说明", "completed", minutes: 12, turn: said("初稿写好了，等另外两项完成后再补上。"), files: 1),
            state("t5", "整理部署说明", "completed", minutes: 60 * 26, turn: said("补上了回滚步骤")),
            FakeAgentd.state("b1", ["nativeSessionId": "bot", "tag": "uterm-bot:" + bot.uuidString, "background": [
                run("w", "other", "running", "调查 3 个新 issue", 14), run("w1", "subagent", "running", "复现 #2341", 13, ["parentId": "w", "step": "Running go test ./internal/cert"]),
                run("w2", "subagent", "running", "看看 #2342 的翻译", 12, ["parentId": "w", "step": "Reading README.ar.md"]),
                run("c", "command", "running", "Sentinel: wait for new community events", 34),
                run("d", "command", "completed", "等 PR 2341 的 CI", 40, ["completedAt": at(22), "summary": "全部通过"]),
                run("e", "subagent", "failed", "自动续期修复：独立审查", 31, ["completedAt": at(18), "summary": "超过时限，没有给出结论"]),
                run("f", "command", "interrupted", "本地预览服务", 90, ["completedAt": at(50), "stopped": true]),
            ]]),
            state("t6", "清理旧样式", "completed", minutes: 60 * 80, turn: said("删掉了没用到的样式"), files: 14),
        ]
        let history = await UICatalogCodeMode.model(.init())
        let marks = AgentOverviewMarks(host: .local, defaults: defaults, now: { Date().addingTimeInterval(-3600) })
        history.overviewMarks = marks
        let code = CodeTabModel(hostName: "Mac", directory: nil)
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { try agentd.connect() })
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, use: { _ in .free }, defaults: defaults)
        code.install(AgentHistoryConnection(history: history))
        await host.start()
        marks.setResolved("codex:n-t6", true, activity: nil)
        return OverviewSample(code: code, host: host, agentd: agentd)
    }

    var body: some View {
        AgentOverviewList(source: code, scope: Self.scope, entries: code.overviewEntries(in: Self.scope), model: model,
                          selection: code.chats.first { $0.remoteID == "t3" }.map { .chat($0.id) }, onBack: {}) { _ in }
    }
}

private struct ModelSample: View {
    let code: CodeTabModel
    let host: AgentdHost
    let agentd: FakeAgentd

    static func make() async -> ModelSample {
        let agentd = FakeAgentd()
        agentd.capabilities += [AgentdWire.modelInUseCapability, AgentdWire.turnOptionsCapability]
        let efforts = ["low", "medium", "high", "xhigh", "max"].map { ["id": $0] }
        agentd.models = [["id": "claude-opus-5-6", "name": "Opus 5.6", "reasoningLevels": efforts], ["id": "claude-sonnet-5-6", "name": "Sonnet 5.6", "reasoningLevels": efforts],
                         ["id": "claude-haiku-4-5", "name": "Haiku 4.5"]]
        agentd.modelDefault = { params in
            if params["directory"] as? String == "/unknown" { return nil }
            if params["model"] as? String == "claude-haiku-4-5" { return ["model": "claude-haiku-4-5"] }
            return ["model": params["model"] ?? "claude-opus-5-6", "reasoningEffort": params["reasoningEffort"] ?? "high"]
        }
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { try agentd.connect() })
        let code = CodeTabModel(hostName: "Mac", directory: nil)
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, use: { _ in .free })
        await host.start()
        await host.loadModels(for: .claude)
        for place in [Self.place(), Self.place("/unknown")] {
            for options in Self.options { await host.askModel(options, at: place) }
        }
        return ModelSample(code: code, host: host, agentd: agentd)
    }

    private static let options = [AgentdTurnOptions(approvalMode: .ai), AgentdTurnOptions(model: "claude-sonnet-5-6", effort: "max"), AgentdTurnOptions(model: "claude-haiku-4-5", approvalMode: .fullAccess)]
    private static func place(_ directory: String = "/srv/shop", inUse: AgentdModelInUse? = nil) -> AgentModelPlace {
        AgentModelPlace(tool: .claude, directory: directory, inUse: inUse)
    }

    var body: some View {
        let replaced = AgentdModelInUse(model: "claude-sonnet-5-6", effort: "medium", askedModel: "claude-opus-5-6", askedEffort: "high")
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(0..<3, id: \.self) { menus(Self.place(), Self.options[$0]) }
                menus(Self.place(inUse: replaced), Self.options[0])
                menus(Self.place("/unknown"), Self.options[0])
                Divider()
                ForEach([230, 170, 130] as [CGFloat], id: \.self) { menus(Self.place(), Self.options[1]).frame(width: $0, alignment: .leading).border(UD.border) }
            }
            .frame(width: 290, alignment: .leading)
            VStack(alignment: .leading, spacing: 12) {
                AgentTurnModelMenu(place: Self.place(), code: code, options: .constant(Self.options[0]))
                AgentTurnModelMenu(place: Self.place(), code: code, options: .constant(Self.options[1]))
            }
        }
    }

    private func menus(_ place: AgentModelPlace, _ options: AgentdTurnOptions) -> some View {
        AgentTurnMenus(place: place, code: code, options: .constant(options))
    }
}

private struct ApprovalSample: View {
    private static let command = "docker compose -f deploy/compose.staging.yml run --rm api go test ./internal/... -run TestLogin -count=1 -v 2>&1 | tail -n 200"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AgentLiveRows(work: AgentLiveWork(retry: AgentdRetry(json: ["attempt": 2, "maxAttempts": 10, "reason": "overloaded"])), state: AgentProcessState())
            card("Bash", "npm run build", ["Bash(npm run *)"])
            card("Bash", Self.command, ["Bash(\(Self.command))"])
            card("Edit", "internal/auth/login.go", ["Edit(./**)"])
            AgentApprovalCard(title: "Claude Code 请求权限", toolName: "执行计划", reason: nil, detail: "1. 看现状\n2. 改登录接口\n3. 跑测试", takesFeedback: true) { _ in }
        }
    }

    private func card(_ tool: String, _ detail: String, _ rules: [String]) -> some View {
        var approval = AgentdApproval(id: detail, kind: .tool, toolName: tool, detail: detail)
        approval.session = rules
        return AgentApprovalCard(title: "Claude Code 请求权限", toolName: AgentSessionText.toolName(of: approval), reason: nil, detail: detail,
                                 sessionScope: AgentSessionText.sessionScope(of: approval, tool: .claude, directory: "/Users/dev/shop-api")) { _ in }
    }
}

private struct ProcessSample: View {
    @State private var state: AgentProcessState = {
        let state = AgentProcessState()
        for id in ["fail", "plan", "run:g0"] { state.toggle(id) }
        return state
    }()

    private static let start = Date(timeIntervalSinceNow: -83)

    private static func step(_ id: String, _ name: String, _ summary: String, caption: String? = nil, output: String = "", error: String? = nil,
                             seconds: Double = 3) -> AgentTranscriptItem {
        var call = AgentToolCall(toolUseID: id, name: name, summary: summary, caption: caption)
        call.result = AgentToolResult(toolUseID: id, content: AgentClippedText(output, limit: 1000), isError: error != nil, imageCount: 0)
        call.errorLabel = error
        return AgentTranscriptItem(id: id, kind: .toolCall(call), timestamp: start, endedAt: start.addingTimeInterval(seconds))
    }

    private static let runs: [AgentRun] = [
        AgentRun(id: "g0", name: "查登录接口的 500", prompt: "找出登录接口偶发 500 的原因，给出改法，不要改表结构。", status: .running, step: "运行测试 internal/auth", startedAt: start,
                 steps: [step("s1", "Read", "internal/auth/login.go", seconds: 1), step("s2", "Bash", "go test ./internal/auth", error: "退出码 1", seconds: 14)], failedSteps: 1),
        AgentRun(id: "g1", name: "给证书签发加测试", status: .waiting, step: "运行命令 git push", startedAt: start, approvalSlot: "x"),
        AgentRun(id: "g2", name: "核对数据库迁移", status: .completed, startedAt: start, completedAt: start.addingTimeInterval(59)),
        AgentRun(id: "g3", name: "更新部署脚本", status: .failed, step: "没有权限写 deploy/", startedAt: start, completedAt: start.addingTimeInterval(40)),
        AgentRun(id: "g4", name: "整理发布说明", status: .interrupted, startedAt: start, completedAt: start.addingTimeInterval(50)),
    ]

    private static let items: [AgentTranscriptItem] = {
        var plan = AgentToolCall(toolUseID: "plan", name: "TodoWrite", summary: "1/3 · 改登录接口")
        plan.input = "✓ 看现状\n▸ 改登录接口\n○ 跑测试"
        let items = [step("read", "Read", "internal/auth/login.go", seconds: 1),
                     step("fail", "Bash", "go vet ./...", output: "vet: undefined: Token", error: "退出码 1", seconds: 12),
                     step("msg", "SendMessage", "reviewer: 先看登录接口", seconds: 0),
                     AgentTranscriptItem(id: "plan", kind: .toolCall(plan)),
                     AgentTranscriptItem(id: "said", kind: .assistantText("原因找到了，分头改。"))] + runs.map { run in
            var call = AgentToolCall(toolUseID: run.id, name: "Agent", summary: run.name)
            call.run = run
            return AgentTranscriptItem(id: "c" + run.id, kind: .toolCall(call))
        }
        return items
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AgentProcessSteps(items: Self.items, state: state)
            AgentBackgroundBar(runs: Array(Self.runs.prefix(2)), state: AgentProcessState())
            AgentBackgroundBar(runs: [0, 3, 4].map { Self.runs[$0] }, state: AgentProcessState(), updateWaits: true)
        }
        .environment(\.agentRunActions, AgentRunActions(record: { $0.id == "g0" ? {} : nil }))
    }
}

/// 有输出、还没有输出、拿不到。
private struct RunOutputSample: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            AgentRunOutputView(run: AgentRun(id: "b1", kind: .command, name: "跑一遍测试", status: .running, startedAt: Date().addingTimeInterval(-3422)),
                               model: AgentRunOutputModel(command: "cd backend && go test ./... -count=1 2>&1 | tee /tmp/test.log\nexport API_TOKEN=\(AgentSecretMask.mask)\nfor i in 1 2 3; do\n  ./scripts/wait-ready.sh --timeout 60\ndone",
                                                          output: .text("ok  \tshop/auth\t0.412s\nok  \tshop/orders\t1.870s\n--- FAIL: TestRefund (0.02s)\n    refund_test.go:41: got 402, want 200", isClipped: true)),
                               state: AgentProcessState())
            AgentRunOutputView(run: AgentRun(id: "b2", kind: .command, name: "Sentinel", status: .running, startedAt: Date().addingTimeInterval(-75)),
                               model: AgentRunOutputModel(command: "scripts/sentinel.sh", output: .empty), state: AgentProcessState())
            AgentRunOutputView(run: AgentRun(id: "b3", kind: .command, name: "旧的", status: .interrupted, startedAt: Date().addingTimeInterval(-9000), completedAt: Date().addingTimeInterval(-8000)),
                               model: AgentRunOutputModel(command: "gh run watch 123", output: .unavailable("输出文件已经不在了")), state: AgentProcessState())
            Spacer(minLength: 0)
        }
    }
}

/// 一台 SSH 主机在 Tolo 里的几种状态；最上面是还没用过的。
private struct ToloHostSample: View {
    @State private var hosts: ToloSSHHosts = {
        let hosts = ToloSSHHosts(environment: .init(server: ToloServerClient(connect: { throw CancellationError() }), connect: { _ in throw CancellationError() },
                                                    consent: RemoteInstallConsentCenter(store: RemoteInstallConsentStore(defaults: UserDefaults(suiteName: "tolo-gallery")!)),
                                                    target: { .server($0, name: "web-1") }, manifest: nil, binary: { _ in nil }, openRuntime: { throw CancellationError() },
                                                    defaults: UserDefaults(suiteName: "tolo-gallery")!, idle: {}))
        for (index, one) in phases.enumerated() { hosts.pose(ids[index], name: "web-1", one.0, isUpdateWaiting: one.1) }
        return hosts
    }()
    private static let phases: [(ToloSSHHost.Phase, Bool)] = [(.connected, false), (.connected, true), (.installing, false), (.reconnecting, false), (.idle, false), (.unsupported(.libc), false),
                                                              (.failed("这台主机的密钥还没有被信任，或者和已信任的不一致，已停止连接。请先在终端里连接这台主机，核对它的密钥。"), false)]
    private static let ids = phases.map { _ in UUID() }

    var body: some View {
        VStack(spacing: 9) {
            DetailActionButton(title: "在 Code 中打开", systemImage: CodeTabButton.icon, shortcutHint: "⇧↵") {}
            DetailActionButton(title: "在 Tolo 中使用", systemImage: "server.rack") {}
            ForEach(Self.ids, id: \.self) { ToloHostControl(server: $0, name: "web-1", hosts: hosts) }
            Spacer(minLength: 0)
        }
    }
}

/// 内嵌 Tolo 的后台：忙着、有定时任务、等着换新；没在跑但登记着。
private struct ToloDaemonGroupSample: View {
    private static func daemon(_ report: ToloReport, _ work: ToloDaemon.Work = .init()) -> ToloDaemon {
        ToloDaemon(environment: .init(status: { report }, work: { _ in work }, willStop: {}, stop: { _ in }))
    }
    @State private var busy = daemon(.init(pid: 9, isDetached: true, isOutdated: true, address: "http://127.0.0.1:1", key: "", isInstalled: true), .init(active: ["修登录", "跑测试"], background: .init(schedules: 1)))
    @State private var stopped = daemon(.init(isInstalled: true))

    var body: some View {
        VStack { ToloDaemonGroup(daemon: busy); ToloDaemonGroup(daemon: stopped); Spacer(minLength: 0) }.task { await busy.refresh(); await stopped.refresh() }
    }
}

/// App 更新过，旧的后台程序还在忙。
private struct DaemonGroupSample: View {
    @State private var daemon: AgentdDaemon = {
        let agentd = FakeAgentd()
        agentd.states = [FakeAgentd.state("s1", ["turn": ["turnId": "t1", "prompt": "一", "status": "running"]])]
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], bundledBuild: 99, connect: { try agentd.connect() })
        return AgentdDaemon(host: host, environment: .init(isAvailable: { true }, status: { (.init(pid: 9, isDetached: true, startedAt: Date()), true) }, stop: { _ in }, stopBeforeQuit: {}))
    }()

    var body: some View {
        VStack { SettingsGroup(title: "退出与重启") { HeldTerminalsRow(terminals: HeldTerminalsStatus(environment: .init(status: { (5, 2) }, endAll: {}, names: { ["npm run dev", "web-1"] }))) }; AgentdDaemonGroup(daemon: daemon); Spacer(minLength: 0) }.task { await daemon.host.start() }
    }
}
