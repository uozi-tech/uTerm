import Foundation
import OSLog

/// 旧版的「控制台」迁成 bot：名称、目录、开场白、模型、聊天记录（含附件）和正在聊的那个 Claude 会话。
///
/// 只加不改：旧的列表（`DefaultsKey.consoleProfiles`）与 `Console/<id>/` 原样留着，旧版 App 还能照常打开。每个控制台只迁一次
///（`DefaultsKey.botMigratedConsoles`），删掉的 bot 不会再冒出来；迁到一半退出了，下次接着迁，结果一样。
@MainActor
enum BotMigration {
    /// 旧版存的一个控制台（`ConsoleProfile` 的 JSON）。
    nonisolated struct Console: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var directory: String
        var startPrompt: String
        var model: String?
    }

    private static let logger = Logger(subsystem: "com.uozi.uTerm", category: "BotMigration")

    static func consoles(in defaults: UserDefaults) -> [Console] {
        defaults.data(forKey: DefaultsKey.consoleProfiles).flatMap { try? JSONDecoder().decode([Console].self, from: $0) } ?? []
    }

    static func run(store: BotStore, base: URL = ConsoleChatStorage.defaultBase) {
        var migrated = Set(store.defaults.stringArray(forKey: DefaultsKey.botMigratedConsoles) ?? [])
        for console in consoles(in: store.defaults) where !migrated.contains(console.id.uuidString) {
            do {
                let sessionID = try copyChat(of: console.id, base: base)
                if store.profile(console.id) == nil {
                    var profile = BotProfile(id: console.id, name: console.name, directory: console.directory,
                                             startPrompt: console.startPrompt, model: console.model, sessionID: sessionID)
                    // 要不要自己开始由用户点一次；审批方式照旧控制台的（`BotDriver.settleApproval`）。
                    (profile.runsAlone, profile.approvalSource) = (nil, .console)
                    store.upsert(profile)
                }
                migrated.insert(console.id.uuidString)
                store.defaults.set(migrated.sorted(), forKey: DefaultsKey.botMigratedConsoles)
            } catch {
                // 下次启动再试；旧的都还在。
                logger.error("migrating console failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 把聊天记录整个拷过去（同一个卷上是写时复制，附件不多占地方），返回该接着聊的会话 ID。
    /// 先拷到旁边、改好了再挪到位：中途退出不会留下半份。
    private static func copyChat(of id: UUID, base: URL) throws -> String? {
        let files = FileManager.default
        let source = ConsoleChatStorage.legacyConsole(id, base: base)
        let target = ConsoleChatStorage(botID: id, base: base)
        if !files.fileExists(atPath: target.directory.path), files.fileExists(atPath: source.directory.path) {
            let parent = target.directory.deletingLastPathComponent()
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            let partial = parent.appending(path: ".migrating-" + target.directory.lastPathComponent, directoryHint: .isDirectory)
            if files.fileExists(atPath: partial.path) { try files.removeItem(at: partial) }
            try files.copyItem(at: source.directory, to: partial)
            let copy = ConsoleChatStorage(directory: partial)
            // 读不懂的记录原样留着，不拿空的盖掉。
            if let archive = copy.loadIfReadable() { try copy.save(settled(archive)) }
            try files.moveItem(at: partial, to: target.directory)
        }
        return target.load().sessionIDs?.last
    }

    /// 旧控制台里没了结的事在 bot 里怎么算。那些事件当时要交给旧的 Claude 进程，它可能还在、也可能已经收到了，这里不替用户再交一遍：
    /// - 没交出去的消息：标成「没交出去，请重新发送」；
    /// - 没交出去的卡片按钮：按钮放回来，可以再按；
    /// - 没答的权限确认：那个进程才认得，收起来。
    static func settled(_ archive: ConsoleChatArchive) -> ConsoleChatArchive {
        var archive = archive
        let pending = archive.inbox.pending
        let unsent = Set(pending.compactMap { $0.kind == ConsoleWire.EventKind.message ? $0.messageID : nil })
        for index in archive.items.indices {
            let item = archive.items[index]
            if item.isQueued || item.leftInTerminal == true || unsent.contains(item.id), item.recalled != true {
                archive.items[index].receipt = nil
                archive.items[index].leftInTerminal = nil
                archive.items[index].dropped = true
            }
            if item.kind == .permission, item.verdict == nil { archive.items[index].verdict = "resolved" }
        }
        for event in pending where event.kind == ConsoleWire.EventKind.planAction {
            guard let index = archive.items.firstIndex(where: { $0.id == event.messageID }), let key = event.itemKey,
                  event.action != ConsoleWire.PlanAction.edit.rawValue else { continue }
            archive.items[index].itemStates?[key] = nil
        }
        archive.inbox = ConsoleInbox()
        return archive
    }
}

/// 还在跑着的旧控制台：Claude 跑在 holder 持有的 shell 里，更新 App 不会结束它。App 不替用户结束；在它结束之前 bot 不碰那个会话。
@MainActor
enum LegacyConsole {
    /// 旧版存进 holder 的归属。
    private nonisolated struct Attributes: Decodable { var console: UUID }

    private static var namespace: String { LocalShellNamespace.current + "-console" }

    /// 这个控制台的 shell；没有了为 nil。
    static func shell(of id: UUID) async -> UUID? {
        let client = LocalShellService.shared.client
        guard let ids = try? await client.listSessions(namespace: namespace) else { return nil }
        for shell in ids {
            guard let reply = await HolderProbe.hello(shell, client: client, namespace: namespace), reply.exitStatus == nil,
                  let attributes = try? JSONDecoder().decode(Attributes.self, from: Data(reply.attributes)),
                  attributes.console == id else { continue }
            return shell
        }
        return nil
    }

    /// 用户点了「结束旧控制台」。
    static func end(_ id: UUID) async {
        guard let shell = await shell(of: id) else { return }
        await HolderProbe.terminate(shell, client: LocalShellService.shared.client, namespace: namespace)
    }
}
