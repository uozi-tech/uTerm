import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

/// 控制台在这台 Mac 的 Code 窗口里：侧栏顶上「控制台」一组，选中后右边是聊天。聊天是假的（临时目录里的记录，
/// 事件不发给任何人），不起 Claude、不连桥接；历史列表是 Code 窗口画廊同一份假数据。
extension UICatalog {
    static var console: [UICatalogEntry] {
        let src = "uTerm/Features/Console/Views/ConsoleCodeTab.swift"
        let size = CGSize(width: 1180, height: 780)
        return [
            UICatalogEntry("Code 窗口/控制台_聊天", source: src, symbol: "ConsoleDetailView", size: size) { stage in
                let fixture = try ConsoleCatalogFixture()
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 跑着、Claude 连着聊天：用户的消息都送到了（宣传用图也取这一张）。
            UICatalogEntry("Code 窗口/控制台_聊天_运行中", source: src, symbol: "ConsoleDetailView",
                           size: CGSize(width: 1180, height: 900)) { stage in
                let fixture = try ConsoleCatalogFixture()
                try await fixture.markRunning()
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 计划卡片和权限确认之后又来了一串消息，卡片被顶到视口上面：顶部出「待你处理 ↑」。
            UICatalogEntry("Code 窗口/控制台_聊天_上面有待处理", source: "uTerm/Features/Console/Views/ConsoleChatView.swift",
                           symbol: "ConsolePendingCards", size: size) { stage in
                let fixture = try ConsoleCatalogFixture(trailingReplies: 8)
                return try await localCodeTabRender(stage, .init(selects: false, consoles: fixture,
                                                                 showsConsole: fixture.selected))
            },
            // 有控制台、选的是历史会话：控制台一组在列表上面，历史照常。
            UICatalogEntry("Code 窗口/控制台_侧栏", source: src, symbol: "ConsoleCodeSidebarSection", size: size) { stage in
                try await localCodeTabRender(stage, .init(running: ["x-tests"], consoles: try ConsoleCatalogFixture()))
            },
            // 新建：只有工作目录必填，空着时「创建」灰着，不先报错。
            UICatalogEntry("控制台/新建控制台", source: src, symbol: "ConsoleProfileEditor",
                           size: CGSize(width: 480, height: 600)) { stage in
                let s = try stage.session()
                return UICatalogRender(s.wrap(ConsoleProfileEditor(profile: ConsoleProfile(name: "", directory: ""),
                                                                   isNew: true) { _ in }))
            },
            // 编辑：开场白写成了选项（以「-」开头），错误就在那一栏下面。
            UICatalogEntry("控制台/编辑控制台_出错", source: src, symbol: "ConsoleProfileEditor",
                           size: CGSize(width: 480, height: 640)) { stage in
                let s = try stage.session()
                let profile = ConsoleProfile(name: "nginx-ui", directory: "/Users/demo/Workspace/nginxui/console",
                                             startPrompt: "--resume", model: "opus")
                return UICatalogRender(s.wrap(ConsoleProfileEditor(profile: profile, isNew: false) { _ in }))
            },
            // 输入框里带着两个待发的附件（一张图、一个文件）：缩略图一排在文字上面，文字从卡片左边开始。
            UICatalogEntry("控制台/输入框_带附件", source: "uTerm/Features/Console/Views/ConsoleChatView.swift",
                           symbol: "ConsolePendingAttachmentTile", size: CGSize(width: 760, height: 420)) { stage in
                let s = try stage.session()
                let fixture = try ConsoleCatalogFixture()
                let hub = try XCTUnwrap(fixture.selected.flatMap { fixture.runtime.hub(for: $0) })
                let files = try ConsoleCatalogFixture.pendingFiles()
                return UICatalogRender(s.wrap(ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {},
                                                              catalogPendingFiles: files)),
                                       cleanup: { fixture.cleanup() })
            },
            // 计划卡片的「其他」就地展开成输入框：一项带选项（写了字），一项不带（空着）。
            UICatalogEntry("控制台/计划卡片_自己写答复", source: "uTerm/Features/Console/Views/ConsoleCardViews.swift",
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
                return UICatalogRender(s.wrap(ConsoleChatView(hub: hub, isRunning: true, onShowTerminal: {}, chatFeed: feed)
                    .background(UD.bg)),
                                       cleanup: { fixture.cleanup() })
            },
            // 一个控制台都没有：只有一行「控制台 ＋」。
            UICatalogEntry("Code 窗口/控制台_空", source: src, symbol: "ConsoleCodeSidebarSection", size: size) { stage in
                try await localCodeTabRender(stage, .init(selects: false))
            },
        ]
    }
}

@MainActor
final class ConsoleCatalogFixture {
    let store: ConsoleProfileStore
    let runtime: ConsoleRuntime
    let selected: UUID?
    var consoles: CodeTabConsoles { CodeTabConsoles(store: store, runtime: runtime) }
    private let suite = "ui-catalog-console-\(UUID().uuidString)"
    private let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appending(path: "ui-catalog-console-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)

    /// `trailingReplies`：卡片后面再接几轮问答（把卡片顶到视口上面）。
    init(empty: Bool = false, trailingReplies: Int = 0) throws {
        let defaults = UserDefaults(suiteName: suite)!
        store = ConsoleProfileStore(defaults: defaults)
        let base = directory
        runtime = ConsoleRuntime(store: store, makeHub: { id in
            ConsoleChatHub(consoleID: id, storage: ConsoleChatStorage(directory: base.appending(path: id.uuidString)))
        })
        guard !empty else {
            selected = nil
            return
        }
        let acme = ConsoleProfile(name: "acme-api", directory: "/Users/demo/Workspace/acme-api",
                                  startPrompt: "/triage")
        store.upsert(acme)
        store.upsert(ConsoleProfile(name: "uTerm", directory: "/Users/demo/Workspace/uTerm"))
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
        hub.note("控制台已启动：acme-api")
        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: ConsoleRuntime.bundledBridgeDigest))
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
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.permissionRequest, permission: ConsolePermissionRequest(
            requestID: "abcde", toolName: "Bash", description: "Merge PR #123",
            inputPreview: "gh pr merge 123 --squash")), files: [])
    }

    /// 选中的控制台显示成「运行中」：一个接着 `MockBackend` 的假终端；排着的消息当作 Claude 都取走了。
    func markRunning() async throws {
        guard let selected, let hub = runtime.hub(for: selected) else { return }
        let pane = LocalShellPane(ordinal: 1, directory: "/Users/demo/Workspace/acme-api",
                                  namespace: ConsoleRuntime.consoleNamespace)
        pane.session.attentionSink = { _ in }
        await pane.session.connect(using: MockBackend())
        runtime.instances[selected] = ConsoleRuntime.Instance(profileID: selected, pane: pane, startedAt: Date())
        let pending = await hub.poll(cursor: 0, waitSeconds: 0)
        _ = await hub.poll(cursor: pending.cursor, waitSeconds: 0)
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
