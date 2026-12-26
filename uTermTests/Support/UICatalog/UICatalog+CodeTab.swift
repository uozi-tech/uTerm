import Foundation
import SwiftUI
import UPaneGroups
@testable import uTerm

/// Code 窗口（每台主机一扇，`CodeWindowView`）：标题栏「Code · 主机」，下面左边一直在的会话侧栏（置顶、分组；一组里混着
/// 几种工具时行上写工具名），右边看记录或者跑着的那个会话的终端，没有标签条。
/// 数据是内存里的假数据源（`AgentHistoryFakeSource`），Claude Code 与 Codex 混排，内容全是手写的；终端接假后端，喂写好的输出。
@MainActor
extension UICatalog {
    static var codeTab: [UICatalogEntry] {
        let src = "uTerm/Features/ClaudeHistory/Views/CodeTabView.swift"
        let page = "uTerm/Features/ClaudeHistory/Views/CodeTabNewSessionPage.swift"
        let window = "uTerm/Features/CodeWindow/CodeWindowView.swift"
        let chat = "uTerm/Features/AgentSession/Views/AgentdSessionView.swift"
        let size = CGSize(width: 1180, height: 760)
        let localSize = CGSize(width: 1100, height: 700)
        let minimum = CGSize(width: CodeWindowView.minimumWidth, height: CodeWindowView.minimumHeight)
        return [
            // 按项目分组：同一个目录下 Claude Code 与 Codex 的会话在一组里，行上第二行最前面写工具名；只有一种工具的组不写。
            // 另一个会话在这里跑着：就在它那一组里自己那一行上，标着它此刻的状态（没报过状态就不写），
            // 顶上没有单独一块。没有置顶：顶上不多出东西。
            UICatalogEntry("Code 窗口/SSH 主机", source: window, symbol: "CodeWindowView", size: size) { stage in
                try await codeTabRender(stage, .init(running: ["x-tests"], runStates: ["x-tests": "working"]))
            },
            // 选中的就是跑着的那个：右边是它的终端，顶上「终端 / 记录」。
            UICatalogEntry("Code 窗口/SSH 主机_活终端", source: src, symbol: "CodeTabView", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(running: ["c-login", "x-tests"], showsRun: "c-login"))
            },
            // 鼠标悬在跑着的会话那几行上（各在自己那一组里）：右端一个 ×（结束会话，上下居中），盖在行上、不挤字。
            UICatalogEntry("Code 窗口/SSH 主机_跑着的会话悬停", source: src, symbol: "AgentHistoryRowMoreButton", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(running: ["c-login", "x-tests"],
                                                     runStates: ["c-login": "idle", "x-tests": "working"],
                                                     showsRun: "c-login", hoversRuns: true))
            },
            // 看着一个仍在跑的会话的记录：记录标题行上「继续这个会话」换成「返回终端」。
            UICatalogEntry("Code 窗口/SSH 主机_跑着的会话看记录", source: src, symbol: "AgentHistoryTranscriptStack",
                           size: size) { stage in
                try await codeTabRender(stage, .init(running: ["c-login"], showsRun: "c-login", showsRecord: true))
            },
            // 还没对上记录的新会话：列表最顶上一行「新会话」（带「运行中」），右边是它的终端。
            UICatalogEntry("Code 窗口/SSH 主机_新会话", source: src, symbol: "CodeTabModel", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(selects: false, newSession: true))
            },
            // 新会话没说话就退出了（没有对话记录）：右边不跳走，终端留着最后的画面，顶上「会话已结束」与「重新开始」「关闭」；
            // 侧栏顶上那一行写「已结束」（没有记录，没有组可放）。另一个会话在跑：它在自己那一组里那一行上，不在顶上。
            UICatalogEntry("Code 窗口/SSH 主机_会话已结束", source: src, symbol: "CodeTabEndedBanner", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(selects: false, running: ["x-tests"], runStates: ["x-tests": "working"],
                                                     newSession: true, newSessionEnded: true))
            },
            // 置顶了两个（一个 Codex、一个 Claude Code）：最上面一组「置顶」，原来那几组里不再出现；组里混着两种工具，写工具名。
            UICatalogEntry("Code 窗口/SSH 主机_置顶", source: src, symbol: "AgentHistorySessionList", size: size) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(pinned: ["x-502", "c-nginx"]), running: ["x-tests"]))
            },
            // 置顶了一个跑着的会话：它在「置顶」里（行上标着状态、右键 / 悬停是跑着的会话那几样），不在原来那一组、也不在顶上；
            // 另一个跑着的（右边是它的终端）在它自己那一组里。
            UICatalogEntry("Code 窗口/SSH 主机_跑着的会话置顶", source: src, symbol: "AgentHistorySessionList",
                           size: size, live: true) { stage in
                try await codeTabRender(stage, .init(fixtures: .init(pinned: ["x-tests", "c-nginx"]),
                                                     running: ["x-tests", "c-login"],
                                                     runStates: ["x-tests": "idle", "c-login": "working"],
                                                     showsRun: "c-login"))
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
            // 本机的记录：下面就是输入框，直接说话就能续接；标题行上没有「继续这个会话」。
            UICatalogEntry("Code 窗口/本机_记录_直接续接", source: chat, symbol: "AgentRecordComposer", size: localSize) { stage in
                try await localCodeTabRender(stage, .init(chat: .offered))
            },
            // 主会话派出三个任务：侧栏里缩进在它下面，行尾是工具与状态；右边派活的地方是任务卡，最下面是一个任务的审批。
            UICatalogEntry("Code 窗口/本机_主会话_任务与审批", source: chat, symbol: "AgentdSessionView", size: localSize, live: true) { stage in
                try await localCodeTabRender(stage, .init(chat: .tasks))
            },
            // 点开一个任务：看得到过程，能说话；顶上能回主会话。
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
                try await codeTabRender(stage, .init(running: ["x-tests"]))
            },
            UICatalogEntry("Code 窗口/SSH 主机_侧栏收起", source: src, symbol: "CodeTabRail", size: size,
                           live: true) { stage in
                try await codeTabRender(stage, .init(running: ["c-login"], showsRun: "c-login", sidebarHidden: true))
            },
            // 这台 Mac 的 Code 窗口：列这台 Mac 上的记录，右边的终端是本机 shell；侧栏顶上是控制台（这里一个都没有）。
            UICatalogEntry("Code 窗口/本机", source: window, symbol: "CodeWindowView", size: localSize) { stage in
                try await localCodeTabRender(stage, .init(running: ["x-tests"]))
            },
            UICatalogEntry("Code 窗口/本机_活终端", source: window, symbol: "CodeWindowView", size: localSize,
                           live: true) { stage in
                try await localCodeTabRender(stage, .init(running: ["c-login"], showsRun: "c-login"))
            },
            UICatalogEntry("Code 窗口/本机_置顶", source: window, symbol: "CodeWindowView", size: localSize) { stage in
                try await localCodeTabRender(stage, .init(fixtures: .init(pinned: ["c-login", "c-dots"]), running: ["x-tests"]))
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
            // Code 窗口的最小尺寸：侧栏照常在左边，右边是跑着的那个会话。
            UICatalogEntry("Code 窗口/本机_最小窗口", source: window, symbol: "CodeWindowView",
                           size: minimum, live: true) { stage in
                try await localCodeTabRender(stage, .init(running: ["c-login"], showsRun: "c-login"))
            },
            // 最小尺寸下收起侧栏：一条窄轨（带着在跑的个数），点开盖在右边上面。
            UICatalogEntry("Code 窗口/本机_最小窗口_侧栏展开", source: src, symbol: "CodeTabBrowser",
                           size: minimum, live: true) { stage in
                try await localCodeTabRender(stage, .init(running: ["c-login"], showsRun: "c-login", sidebarHidden: true,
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
        var fixtures = UICatalogCodeMode.Setup()
        var grouping: AgentHistoryGrouping = .project
        var selects = true
        /// 在 Code 里跑着的会话（会话 ID）。
        var running: [String] = []
        /// 跑着的会话里的程序经 OSC 7501 报的状态（会话 ID → `working` / `idle` / `blocked`…）：侧栏那一行上写它。
        /// 不在这里的没报过，行上不写状态。
        var runStates: [String: String] = [:]
        /// 右边显示这个跑着的会话的终端。
        var showsRun: String?
        /// 起一个还没对上记录的新会话，右边显示它。
        var newSession = false
        /// 那个新会话里的程序退出了（没说话就退出、没有对话记录）：终端留着，顶上「会话已结束」。
        var newSessionEnded = false
        var sidebarHidden = false
        var overlay = false
        /// 跑着的那个会话切到「查看记录」。
        var showsRecord = false
        /// 顶上跑着的会话那几行摆成鼠标悬在上面的样子（右端的 ×）。
        var hoversRuns = false
        /// 摆成「正拖着这个会话（会话 ID）、落在这里」的样子。
        var pinDrag: (session: String, target: AgentHistoryPinDrop)?
        /// Code「新会话」的目录；nil = 照默认（项目 shop-api），`.some(nil)` = 不知道。
        var directory: String?? = nil
        /// 本机 Code 侧栏顶上的控制台（假的，见 `UICatalog+Console`）；nil = 一个控制台都没有。
        var consoles: ConsoleCatalogFixture? = nil
        /// 右边显示这个控制台（`consoles` 里的 id）。
        var showsConsole: UUID?
        /// 会话经 `agentd` 跑（只有本机的 Code 有），执行程序是假的。
        var chat: ChatStage?
    }

    enum ChatStage {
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
    }

    /// 接着选中的那份记录说一句，照着协议演到 `stage` 那一步。
    private static func prepareChat(_ code: CodeTabModel, _ stage: ChatStage, defaults: UserDefaults) async {
        let agentd = FakeAgentd()
        agentd.capabilities += [AgentdWire.queueCapability, AgentdWire.attachmentsCapability, AgentdWire.turnOptionsCapability]
        // 「断开」那一张：之后再连也连不上，不然标签页一出来就自己接上了。
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: {
            guard agentd.connections == 0 || stage != .disconnected else { throw AgentdWire.Failure.disconnected }
            return try agentd.connect()
        })
        code.chatHost = CodeTabChatHost(isAvailable: { true }, host: host, isOpenInProcess: { _ in false }, defaults: defaults)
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
        let terminals = await prepare(code, setup, fixtures: fixtures, home: UICatalogCodeMode.sshRoot)
        let view = s.wrap(CodeWindowView(windowID: CodeWindowID(host: host), catalogModel: window))
        return UICatalogRender(view, after: { _ in
            await feed(terminals)
            if setup.newSessionEnded { await endNewSession(code) }
        }, cleanup: {
            AgentHistoryPinDragModel.catalogPreset = nil
            AgentHistoryRowActionsCatalog.hover = .none
            window.dispose(registry: nil, windowID: nil)
        })
    }

    /// 这台 Mac 的 Code 窗口。
    static func localCodeTabRender(_ stage: UICatalogStage, _ setup: CodeTabSetup) async throws -> UICatalogRender {
        let s = try stage.session()
        s.defaults.set(setup.grouping.rawValue, forKey: DefaultsKey.agentHistoryGrouping)
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }), role: .code(.local))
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
        let terminals = await prepare(code, setup, fixtures: fixtures, home: UICatalogCodeMode.localHome)
        if let console = setup.showsConsole { code.selectBot(console) }
        code.chatHost = nil // 不碰真的执行程序。
        if let chat = setup.chat { await prepareChat(code, chat, defaults: s.defaults) }
        let view = s.wrap(CodeWindowView(windowID: CodeWindowID(host: .local), catalogModel: window))
        return UICatalogRender(view, after: { _ in
            await feed(terminals)
        }, cleanup: {
            AgentHistoryPinDragModel.catalogPreset = nil
            AgentHistoryRowActionsCatalog.hover = .none
            CodeTabBots.catalog = nil
            consoles.cleanup()
            window.dispose(registry: nil, windowID: nil)
        })
    }

    /// 装上假数据的连接，起好跑着的会话（终端接假后端），选好右边显示什么。返回要喂输出的终端。
    private static func prepare(_ code: CodeTabModel, _ setup: CodeTabSetup,
                                fixtures: UICatalogCodeMode.Setup, home: String) async -> [(TerminalSession, String)] {
        var fixtures = fixtures
        fixtures.selects = setup.selects && setup.showsRun == nil && !setup.newSession
        let history = await UICatalogCodeMode.model(fixtures)
        code.install(AgentHistoryConnection(history: history, home: home))
        AgentHistoryPinDragModel.catalogPreset = setup.pinDrag.flatMap { drag in
            history.files.first { $0.sessionID == drag.session }.map { (AgentHistoryPinKey($0), drag.target) }
        }
        AgentHistoryRowActionsCatalog.hover = setup.hoversRuns ? .runs : .none
        code.sidebarHidden = setup.sidebarHidden
        code.sidebarOverlayShown = setup.overlay
        var terminals: [(TerminalSession, String)] = []
        let selected = history.selectedFile
        for id in setup.running {
            guard let file = history.files.first(where: { $0.sessionID == id }), let run = code.resume(file) else { continue }
            let report = setup.runStates[id].map { "\u{1b}]7501;state=\($0):app=claude-code\u{1b}\\" } ?? ""
            if let session = session(of: run.terminal) {
                terminals.append((session, UICatalogTerminalScripts.claude + report))
            }
        }
        if setup.newSession, let directory = code.newSessionDirectory,
           let run = code.startNewSession(tool: .claude, command: "claude", directory: directory) {
            if let session = session(of: run.terminal) { terminals.append((session, UICatalogTerminalScripts.claude)) }
        }
        // 继续会把右边换成那个会话：要看的不是它就选回去。
        if let id = setup.showsRun, let file = history.files.first(where: { $0.sessionID == id }) {
            history.select(file)
            if setup.showsRecord, let run = code.run(for: file.path) {
                code.showRecord(of: run.id)
                for _ in 0..<100 where history.transcript?.reachedStart != true {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        } else if !setup.newSession {
            history.select(selected)
            for _ in 0..<100 where selected != nil && history.transcript?.reachedStart != true {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        for (session, _) in terminals {
            session.attentionSink = { _ in }
            await session.connect(using: MockBackend())
        }
        return terminals
    }

    private static func session(of terminal: any CodeTabTerminal) -> TerminalSession? {
        (terminal as? PaneModel)?.session ?? (terminal as? LocalShellPane)?.session
    }

    /// 尺寸停稳之后再喂：影子终端按真实列数排版。
    private static func feed(_ terminals: [(TerminalSession, String)]) async {
        try? await Task.sleep(for: .milliseconds(400))
        for (session, script) in terminals { session.feedOutput(text: script) }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// 新会话里的程序退出了：结束标记到（同 shell 里打出来的那样），Code 把它标成已结束。
    private static func endNewSession(_ code: CodeTabModel) async {
        guard let run = code.runs.last, let session = session(of: run.terminal) else { return }
        session.feedOutput(text: "\r\n\u{1B}[2m（Claude Code 已退出）\u{1B}[0m\r\n$ ")
        session.trackedRun?.phase = .finished(0)
        code.checkRuns()
        try? await Task.sleep(for: .milliseconds(300))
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
