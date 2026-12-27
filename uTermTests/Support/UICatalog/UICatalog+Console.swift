import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// bot 在这台 Mac 的 Code 窗口里：侧栏顶上 bot 一组，选中后右边是聊天。聊天是假的（临时目录里的记录，
/// 事件不发给任何人），不起会话、不连执行程序；历史列表是 Code 窗口画廊同一份假数据。
extension UICatalog {
    /// 编辑面板要一个标签页读模型列表；画廊里没有执行程序，读不到。
    private static func editorCode() -> CodeTabModel { CodeTabModel(hostName: "Mac", directory: "/Users/demo") }

    static var console: [UICatalogEntry] {
        let src = "uTerm/Features/Bots/Views/BotCodeTab.swift"
        let size = CGSize(width: 1180, height: 780)
        return [
            UICatalogEntry("Code 窗口/bot_聊天", source: src, symbol: "BotDetailView", size: size) { stage in
                let fixture = try ConsoleCatalogFixture()
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 跑着、Claude 连着聊天：用户的消息都送到了（宣传用图也取这一张）。
            UICatalogEntry("Code 窗口/bot_聊天_运行中", source: src, symbol: "BotDetailView",
                           size: CGSize(width: 1180, height: 900)) { stage in
                let fixture = try ConsoleCatalogFixture()
                fixture.markRunning()
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 计划卡片和权限确认之后又来了一串消息，卡片被顶到视口上面：顶部出「待你处理 ↑」。
            UICatalogEntry("Code 窗口/bot_聊天_上面有待处理", source: "uTerm/Features/Console/Views/ConsoleChatView.swift",
                           symbol: "ConsolePendingCards", size: size) { stage in
                let fixture = try ConsoleCatalogFixture(trailingReplies: 8)
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 有 bot、选的是历史会话：bot 一组在列表上面，历史照常。
            UICatalogEntry("Code 窗口/bot_侧栏", source: src, symbol: "BotSidebarSection", size: size) { stage in
                try await localCodeTabRender(stage, .init(consoles: try ConsoleCatalogFixture()))
            },
            // 会话还被旧控制台占着：横幅说清楚，话排着。
            UICatalogEntry("Code 窗口/bot_会话被占着", source: src, symbol: "BotDetailView", size: size) { stage in
                let fixture = try ConsoleCatalogFixture()
                if let selected = fixture.selected { fixture.runtime.catalogStates[selected] = .occupied }
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture, showsConsole: fixture.selected))
            },
            // 输入框里的审批方式菜单打开的样子：迁移后和原来不一样 + 正在跑；三种工具能选的。
            UICatalogEntry("Bot/审批方式菜单", source: "uTerm/Features/AgentSession/Views/AgentTurnMenus.swift", symbol: "AgentApprovalNote",
                           size: CGSize(width: 780, height: 420)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(HStack(alignment: .top, spacing: 16) {
                    ForEach([AgentHistoryTool.claude, .codex, .antigravity], id: \.self) { tool in
                        VStack(alignment: .leading, spacing: 4) {
                            AgentApprovalNote(original: tool == .claude ? .ai : nil, isBusy: tool != .antigravity) { _ in }
                            UDMenu(width: AgentApprovalNote.width, items: tool.approvalModes.map {
                                UDMenuItem(key: $0.rawValue, label: AgentSessionText.name($0), active: $0 == .ask) {}
                            })
                        }
                    }
                }.padding(20)))
            },
            // 从旧控制台迁来的：审批方式变了（菜单按钮上有个点）、自动运行没开（顶上问一次）。
            UICatalogEntry("Code 窗口/bot_迁移后的提示", source: src, symbol: "BotDetailView", size: size) { stage in
                let fixture = try ConsoleCatalogFixture()
                fixture.markRunning()
                if let selected = fixture.selected {
                    fixture.store.update(selected) { ($0.runsAlone, $0.approvalSource) = (nil, nil) }
                    fixture.runtime.driver(for: selected)?.originalApproval = .ai
                }
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture, showsConsole: fixture.selected))
            },
            // 窄窗口：模型名截短，不挤压。
            UICatalogEntry("Bot/输入框_窄", source: "uTerm/Features/AgentSession/Views/AgentTurnMenus.swift", symbol: "AgentTurnMenus",
                           size: CGSize(width: 330, height: 460)) { stage in
                let s = try stage.session()
                let fixture = try ConsoleCatalogFixture()
                let hub = try XCTUnwrap(fixture.selected.flatMap { fixture.runtime.hub(for: $0) })
                let menus = AgentTurnMenus(place: AgentModelPlace(tool: .claude, directory: "/tmp"), code: editorCode(), options: .constant(.init(model: "claude-opus-5-5[1m]", effort: "high")),
                                           offersPlan: false, isBusy: true, originalApproval: .ai)
                return UICatalogRender(s.wrap(ConsoleChatView(hub: hub, menus: AnyView(menus)).background(UD.bg)), cleanup: { fixture.cleanup() })
            },
            // 新建：只有工作目录必填，空着时「创建」灰着，不先报错。
            UICatalogEntry("Bot/新建", source: src, symbol: "BotEditor",
                           size: CGSize(width: 480, height: 600)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(BotEditor(profile: BotProfile(name: "", directory: ""),
                                                                   isNew: true, code: editorCode()) { _ in }))
            },
            // 编辑：目录写成了相对路径，错误就在那一栏下面；目录变了，底下说会开始新的会话。
            UICatalogEntry("Bot/编辑_出错", source: src, symbol: "BotEditor",
                           size: CGSize(width: 480, height: 640)) { stage in
                let s = try stage.session()
                let profile = BotProfile(name: "nginx-ui", directory: "Workspace/nginx-ui", startPrompt: "/triage", tool: .codex)
                return UICatalogRender(s.wrap(BotEditor(profile: profile, isNew: false, code: editorCode()) { _ in }))
            },
            // 输入框里带着两个待发的附件（一张图、一个文件）：缩略图一排在文字上面，文字从卡片左边开始。
            UICatalogEntry("Bot/输入框_带附件", source: "uTerm/Features/Console/Views/ConsoleChatView.swift",
                           symbol: "ConsolePendingAttachmentTile", size: CGSize(width: 760, height: 420)) { stage in
                let s = try stage.session()
                let fixture = try ConsoleCatalogFixture()
                let hub = try XCTUnwrap(fixture.selected.flatMap { fixture.runtime.hub(for: $0) })
                let files = try ConsoleCatalogFixture.pendingFiles()
                return UICatalogRender(s.wrap(ConsoleChatView(hub: hub,
                                                              catalogPendingFiles: files)),
                                       cleanup: { fixture.cleanup() })
            },
            // 计划卡片的「其他」就地展开成输入框：一项带选项（写了字），一项不带（空着）。
            UICatalogEntry("Bot/计划卡片_自己写答复", source: "uTerm/Features/Console/Views/ConsoleCardViews.swift",
                           symbol: "ConsoleAnswerField", size: CGSize(width: 760, height: 1180)) { stage in
                let s = try stage.session()
                let fixture = try ConsoleCatalogFixture()
                let hub = try XCTUnwrap(fixture.selected.flatMap { fixture.runtime.hub(for: $0) })
                let feed = ConsoleChatFeed(items: { [weak hub] in hub?.items ?? [] })
                let card = try XCTUnwrap(hub.items.first { $0.kind == .plan }).id
                let choice = ConsolePlanAnswers.ID(itemID: card, key: "orders_export")
                feed.planAnswers.text(choice).wrappedValue = "先加分页，导出接口下个版本再改。"
                feed.planAnswers.open(.init(itemID: card, key: "pr#123"))
                feed.planAnswers.open(choice)
                return UICatalogRender(s.wrap(ConsoleChatView(hub: hub, chatFeed: feed)
                    .background(UD.bg)),
                                       cleanup: { fixture.cleanup() })
            },
            // 一个 bot 都没有：侧栏顶上没有这一组。
            UICatalogEntry("Code 窗口/bot_空", source: src, symbol: "BotSidebarSection", size: size) { stage in
                try await localCodeTabRender(stage, .init(selects: false))
            },
        ]
    }
}

@MainActor
final class ConsoleCatalogFixture {
    let store: BotStore
    let runtime: BotRuntime
    let selected: UUID?
    var bots: CodeTabBots { CodeTabBots(store: store, runtime: runtime) }
    private let suite = "ui-catalog-console-\(UUID().uuidString)"
    private let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appending(path: "ui-catalog-console-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)

    /// `trailingReplies`：卡片后面再接几轮问答（把卡片顶到视口上面）。
    init(empty: Bool = false, trailingReplies: Int = 0) throws {
        let defaults = UserDefaults(suiteName: suite)!
        store = BotStore(defaults: defaults)
        let base = directory
        runtime = BotRuntime(store: store, environment: .fake(), makeHub: { id in
            ConsoleChatHub(consoleID: id, storage: ConsoleChatStorage(directory: base.appending(path: id.uuidString)))
        })
        guard !empty else {
            selected = nil
            return
        }
        let acme = BotProfile(name: "acme-api", directory: "/Users/demo/Workspace/acme-api",
                                  startPrompt: "/triage")
        store.upsert(acme)
        let other = BotProfile(name: "uTerm", directory: "/Users/demo/Workspace/uTerm", tool: .codex)
        store.upsert(other)
        runtime.catalogStates = [acme.id: .stopped, other.id: .running]
        selected = acme.id
        let hub = runtime.hub(for: acme.id)!
        try fill(hub)
        for index in 0 ..< trailingReplies {
            try hub.send(text: "第 \(index + 1) 个 PR 的 CI 怎么样了？", files: [])
            try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply,
                                     text: "CI 全绿，改动只涉及 `go.mod` 与 `go.sum`。还差你在上面的计划卡片里批准，批了我就合并。"),
                         files: [])
        }
    }

    private func fill(_ hub: ConsoleChatHub) throws {
        hub.isConnected = true
        try hub.send(text: "今天有什么要我处理的？顺便看看这个报错截图。", files: [("error.png", Self.samplePNG)])
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: """
            截图里是 **1.4.2** 的旧问题，1.4.3 已经修了（`issue#96`）。

            今天有三项要你决定，计划卡片在下面。
            """), files: [("plan-20261127.md", nil, Data("# Triage\n".utf8))])
        let plan = ConsolePlanCard(planID: "20261127T1500Z", title: "acme-api：5 项待处理", items: [
            ConsolePlanItem(key: "pr#123", summary: "合并依赖升级（CI 全绿）",
                            detail: "只改 `go.mod` / `go.sum`。", draft: "Thanks! Merging."),
            ConsolePlanItem(key: "issue#118", summary: "回复：请补充复现步骤",
                            draft: "Thanks for the report. Could you share the exact steps and your config…"),
            ConsolePlanItem(key: "issue#121", summary: "关闭：判为重复", contested: true),
            ConsolePlanItem(key: "orders_export", summary: "订单导出一次拉全表，高峰时超时：怎么处理？",
                            detail: "**是什么**：`GET /api/orders/export` 没有分页，一次查全表。",
                            options: [
                                ConsolePlanOption(id: "stream", label: "改成流式导出",
                                                  detail: "接口不变；要改查询和写响应两处", recommended: true),
                                ConsolePlanOption(id: "job", label: "改成后台任务",
                                                  detail: "导出完发通知；前端要加一个下载入口"),
                            ]),
            ConsolePlanItem(key: "issue#130", summary: "issue#130 要的导出格式：先做哪个？", options: [
                ConsolePlanOption(id: "csv", label: "先做 CSV", detail: "改动小，下个版本能带上", recommended: true),
                ConsolePlanOption(id: "xlsx", label: "先做 Excel", detail: "要加依赖，约两周"),
            ]),
        ])
        let card = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: [])
        if let card {
            hub.planAction(itemID: card.id, key: "issue#118", action: .approve)
            hub.planAction(itemID: card.id, key: "issue#130", action: .choose, option: "csv")
        }
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: plan.planID, itemKey: "issue#118", status: ConsoleWire.ItemStatus.executed,
            note: "已回复 https://github.com/example/acme-api/issues/118#issuecomment-1")), files: [])
        hub.postPermission(ConsolePermissionRequest(requestID: "abcde", toolName: "Bash", description: "Merge PR #123",
                                                    inputPreview: "gh pr merge 123 --squash"))
    }

    /// 选中的显示成待命，排着的消息都交出去了。
    func markRunning() {
        guard let selected, let hub = runtime.hub(for: selected) else { return }
        hub.complete(hub.pendingEvents)
        runtime.catalogStates[selected] = .running
    }

    func cleanup() {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    /// 输入框里待发的两个附件：一张截图、一个 Markdown 文件（写在临时目录里）。
    static func pendingFiles() throws -> [URL] {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "ui-catalog-console-pending", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let image = directory.appending(path: "image-2026-11-29-1758-A45F.png")
        try samplePNG.write(to: image)
        let notes = directory.appending(path: "release-notes-draft.md")
        try Data("# Draft\n".utf8).write(to: notes)
        return [image, notes]
    }

    /// 一张 160×100 的渐变图，当截图附件。
    static var samplePNG: Data {
        let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in
            NSGradient(starting: .systemIndigo, ending: .systemTeal)?.draw(in: rect, angle: 30)
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return Data() }
        return png
    }
}
