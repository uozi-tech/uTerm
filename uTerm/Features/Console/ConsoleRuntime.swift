import CryptoKit
import Foundation
import Observation
import OSLog

/// 控制台的运行时：每个控制台一个常驻的 `claude`，跑在 holder 持有的本机 shell 里（App 重启、更新都不断），
/// 带着 uTerm 的聊天桥接（channel MCP 服务），聊天窗口经 `console.sock` 和它收发。
///
/// - **起**：写一份只登记桥接的 MCP 配置（`~/.claude/channels/uterm/<id>/mcp.json`，真实主目录，entitlements 里
///   `/.claude/` 有读写例外），开一个本机 shell，敲 `claude --mcp-config … --dangerously-load-development-channels …`。
///   Claude Code 第一次加载开发中的 channel 会在终端里弹确认，要用户自己点（App 不替用户答安全确认）。
/// - **持有**：会话在 holder 的独立命名空间里（`consoleNamespace`），本机终端的恢复（`LocalShellRestorer`）看不到它们，
///   不会把控制台开成普通标签；holder 里存 `ConsoleSessionAttributes`，重启后按它接回、认出是哪个控制台。
/// - **结束**：Claude 退出由跟踪命令的结束标记认出（同 Code 标签页，`codeCommandHasEnded`），聊天里记一条，
///   界面给「重新启动」。
@MainActor
@Observable
final class ConsoleRuntime {
    static let shared = ConsoleRuntime()

    enum State: Equatable {
        case stopped
        case starting
        /// Claude 在跑。`program` 是 OSC 7501 报的状态（在忙、等确认……），没报过为 nil。
        case running
        /// Claude 退出了（shell 还在，终端留着最后的画面）。
        case ended
        case failed(String)
    }

    /// 一个跑着（或刚结束）的控制台。
    final class Instance {
        let profileID: UUID
        let pane: LocalShellPane
        let startedAt: Date
        var watcher: Task<Void, Never>?

        init(profileID: UUID, pane: LocalShellPane, startedAt: Date) {
            self.profileID = profileID
            self.pane = pane
            self.startedAt = startedAt
        }
    }

    /// 界面画廊直接放一个假的进来（拍「运行中」），App 里只有本类型改它。
    var instances: [UUID: Instance] = [:]
    private(set) var failures: [UUID: String] = [:]
    private(set) var starting: Set<UUID> = []
    @ObservationIgnored private var hubs: [UUID: ConsoleChatHub] = [:]
    @ObservationIgnored private var didRestore = false
    @ObservationIgnored private let store: ConsoleProfileStore
    @ObservationIgnored private let makeHub: (UUID) -> ConsoleChatHub
    private static let logger = Logger(subsystem: "com.uozi.uTerm", category: "ConsoleRuntime")

    /// `makeHub`：界面画廊换成写临时目录的聊天，不碰 App 容器里真的记录。
    init(store: ConsoleProfileStore = .shared, makeHub: @escaping (UUID) -> ConsoleChatHub = { ConsoleChatHub(consoleID: $0) }) {
        self.store = store
        self.makeHub = makeHub
    }

    /// holder 的命名空间：本机终端那个加后缀。Debug 构建各自分开（同 `LocalShellNamespace`）。
    nonisolated static var consoleNamespace: String { LocalShellNamespace.current + "-console" }

    /// 当前 App 包里自带的 `uterm-console-bridge` 脚本内容摘要（SHA-256 前 16 位十六进制，同桥接的 `script_digest`）。
    /// 进程生命周期内包内容不变，算一次缓存。
    nonisolated static let bundledBridgeDigest: String? = {
        guard let url = Bundle.main.url(forResource: "uterm-console-bridge", withExtension: nil),
              let data = try? Data(contentsOf: url) else { return nil }
        return bridgeDigest(of: data)
    }()

    nonisolated static func bridgeDigest(of data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 查询

    func hub(for id: UUID) -> ConsoleChatHub? {
        if let hub = hubs[id] { return hub }
        guard store.profile(id) != nil else { return nil }
        let hub = makeHub(id)
        hub.typeCompact = { [weak self] keep in self?.typeCompact(keep, into: id) ?? false }
        hub.typeSteer = { [weak self] text, hold in
            await self?.typeSteer(text, into: id, hold: hold) ?? .notTyped(.terminalGone)
        }
        hub.interruptTurn = { [weak self] in self?.interruptTurn(in: id) ?? false }
        hub.terminalAwaitsAnswer = { [weak self] in
            guard let session = self?.instances[id]?.pane.session else { return false }
            return Self.awaitsAnswer(session)
        }
        hubs[id] = hub
        return hub
    }

    /// Claude 要压缩上下文（桥接的 `compact` 工具）：往控制台的终端里敲 `/compact <留下什么>`。桥接只在 Claude 停在
    /// 提示符上时交来。文字和回车分两次送、中间隔一会儿：一次送到时整段可能被当成粘贴，回车成了换行（实测 Claude Code
    /// 两种都认，分开送更稳）。返回有没有终端可敲。
    func typeCompact(_ keep: String, into id: UUID) -> Bool {
        guard let instance = instances[id], state(for: id) == .running else { return false }
        let session = instance.pane.session
        Task {
            do {
                try await session.injectInput("/compact " + keep)
                try await Task.sleep(for: Self.compactEnterDelay)
                try await session.injectInput("\r")
            } catch {
                Self.logger.error("typing /compact failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    /// 引导：把用户排着的一条敲进控制台的终端，插进 Claude 正在做的这一轮（Claude Code 把这一轮里敲的话当成用户说的，
    /// 在两次工具调用之间交给它）。文字按粘贴送（括号粘贴），多行也不会被回车提前送出；再隔一会儿按回车，同 `/compact`。
    ///
    /// **绝不替用户答任何确认**：桥接说可以敲的那一刻 Claude 在做主线那一轮，但之后随时可能弹出权限确认——那时敲的字落进
    /// 确认框，回车选中默认的「Yes」。所以粘贴之前、回车之前各核一次，核完紧接着按（中间不让出主线程）：终端画面
    /// （`awaitsAnswer`）、聊天里没答的权限确认与 Claude Code 自己记的会话状态（`hold`，hub 那一半），有一样不对就不按。
    /// 粘贴之前不对：什么都没敲，这条照旧排着。粘贴之后、回车之前不对：文字留在输入框里不动——清它要再按键，那些键这时
    /// 同样会落进确认框——交给用户在终端里发出或清掉（hub 记下，在那之前不再往终端里敲别的）。
    ///
    /// 剩下的窗口：核完到 Claude Code 读到这一下之间（本机进程间转一手，毫秒级），以及 Claude Code 弹出确认到它把
    /// OSC 7501 / 会话文件写出来之间。这两段里弹出的确认，这一下仍会落进去。
    func typeSteer(_ text: String, into id: UUID,
                   hold: @escaping @MainActor () -> ConsoleSteerHold?) async -> ConsoleSteerOutcome {
        guard let instance = instances[id], state(for: id) == .running else { return .notTyped(.terminalGone) }
        let session = instance.pane.session
        let check: @MainActor () -> ConsoleSteerHold? = { [weak self] in
            guard let self, self.instances[id]?.pane.session === session, self.state(for: id) == .running else {
                return .terminalGone
            }
            if Self.awaitsAnswer(session) { return .awaitingAnswer }
            return hold()
        }
        if let reason = check() { return .notTyped(reason) }
        do {
            try await session.injectInput("\u{1b}[200~" + text + "\u{1b}[201~")
        } catch {
            Self.logger.error("typing a steer failed: \(error.localizedDescription, privacy: .public)")
            return .notTyped(.terminalGone)
        }
        try? await Task.sleep(for: Self.compactEnterDelay)
        if let reason = check() { return .leftInInput(reason) }
        do {
            try await session.injectInput("\r")
        } catch {
            Self.logger.error("pressing Enter for a steer failed: \(error.localizedDescription, privacy: .public)")
            return .leftInInput(.terminalGone)
        }
        return .sent
    }

    /// 终端此刻停在等回答的提示上：Claude Code 用 OSC 7501 报了 `blocked`（权限、问题、登录），或者画面上是它的选项菜单
    /// （`screenShowsChoice`，没报 7501 时的兜底）。这时按下去的键都落进那个提示。
    static func awaitsAnswer(_ session: TerminalSession) -> Bool {
        session.programStatus?.state == .blocked || screenShowsChoice(session.shadow.viewportText())
    }

    /// 画面上有 Claude Code 的选项菜单：某一行是指针 + 编号的选项（`❯ 1. Yes`，前面可能带框线）。权限确认、问题、
    /// 计划确认、启动时的开发 channel 确认都是这个样子。宁可认错（不按），不可漏认。
    nonisolated static func screenShowsChoice(_ text: String) -> Bool {
        text.split(separator: "\n").contains { line in
            let trimmed = line.drop { " \t│┃║|".contains($0) }
            guard let pointer = trimmed.first, "❯›".contains(pointer) else { return false }
            let rest = trimmed.dropFirst().drop { $0 == " " }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard (1...2).contains(digits.count) else { return false }
            let after = rest.dropFirst(digits.count)
            guard let mark = after.first, ".)".contains(mark) else { return false }
            return after.dropFirst().first == " "
        }
    }

    /// 打断：在控制台的终端里按一下 Esc，Claude Code 停下这一轮（只按一下：连按两下是回退菜单）。
    func interruptTurn(in id: UUID) -> Bool {
        guard let instance = instances[id], state(for: id) == .running else { return false }
        let session = instance.pane.session
        Task {
            do {
                try await session.injectInput("\u{1b}")
            } catch {
                Self.logger.error("sending Esc failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    /// 敲完 `/compact …` 之后隔多久再按回车。
    nonisolated static let compactEnterDelay: Duration = .milliseconds(500)

    func instance(for id: UUID) -> Instance? { instances[id] }

    func state(for id: UUID) -> State {
        if starting.contains(id) { return .starting }
        if let failure = failures[id] { return .failed(failure) }
        guard let instance = instances[id] else { return .stopped }
        switch instance.pane.session.connectionState {
        case .idle, .connecting:
            return .starting
        case .failed(let message):
            return .failed(message)
        case .disconnected:
            return .ended
        case .connected:
            return instance.pane.session.codeCommandHasEnded ? .ended : .running
        }
    }

    // MARK: - 起停

    /// 起一个控制台。已经在跑就什么都不做；上次结束了的先收掉再起。
    func start(_ profileID: UUID) async {
        guard let profile = store.profile(profileID), !starting.contains(profileID) else { return }
        if instances[profileID] != nil, state(for: profileID) == .running { return }
        starting.insert(profileID)
        failures[profileID] = nil
        defer { starting.remove(profileID) }
        stopInstance(profileID)

        ConsoleChatService.shared.startIfNeeded()
        if let error = ConsoleChatService.shared.startupError {
            failures[profileID] = error
            return
        }
        let command: String
        do {
            command = try prepareLaunch(profile)
        } catch {
            failures[profileID] = error.localizedDescription
            return
        }

        let pane = LocalShellPane(ordinal: 1, directory: profile.directory, namespace: Self.consoleNamespace)
        let instance = Instance(profileID: profileID, pane: pane, startedAt: Date())
        instances[profileID] = instance
        await pane.start()
        guard pane.session.connectionState == .connected else {
            if case .failed(let message) = pane.session.connectionState { failures[profileID] = message }
            return
        }
        pane.session.startCodeCommand(command)
        await writeAttributes(instance)
        hub(for: profileID)?.note(String(localized: "控制台已启动：\(profile.name)", comment: "控制台聊天里的系统提示"))
        watch(instance)
    }

    /// 结束控制台：连 shell 一起结束（holder 里的会话也收掉）。
    func stop(_ profileID: UUID) {
        guard instances[profileID] != nil else { return }
        stopInstance(profileID)
        hub(for: profileID)?.note(String(localized: "控制台已停止", comment: "控制台聊天里的系统提示"))
    }

    func restart(_ profileID: UUID) async {
        stopInstance(profileID)
        await start(profileID)
    }

    /// 删掉控制台：先停，再删聊天记录和 MCP 配置。
    func remove(_ profileID: UUID) {
        stopInstance(profileID)
        hubs.removeValue(forKey: profileID)
        ConsoleChatStorage(consoleID: profileID).removeAll()
        try? FileManager.default.removeItem(at: Self.channelDirectory(for: profileID))
        store.remove(profileID)
    }

    private func stopInstance(_ profileID: UUID) {
        guard let instance = instances.removeValue(forKey: profileID) else { return }
        instance.watcher?.cancel()
        instance.pane.dispose()
        // 桥接跑在这个 shell 里的 Claude 下面，跟着没了：当场算断开（不等 75 秒没联系），设备与状态点马上看到。
        hubs[profileID]?.bridgeEnded()
    }

    /// 测试用：当成这个控制台已经起了一个 shell（没连 holder、不起 Claude），之后的停止 / 重新启动照常走收掉的那条路。
    func adoptInstanceForTesting(_ profileID: UUID) {
        instances[profileID] = Instance(profileID: profileID, pane: LocalShellPane(namespace: Self.consoleNamespace),
                                        startedAt: Date())
    }

    // MARK: - 重启后接回

    /// App 启动时调一次：holder 里还活着的控制台按归属接回，已经退出的收掉。
    func restoreIfNeeded() {
        guard !didRestore, !BackgroundLaunchMode.isRunningInTestHost else { return }
        didRestore = true
        ConsoleChatService.shared.startIfNeeded()
        Task { await restore() }
    }

    private func restore() async {
        let client = LocalShellService.shared.client
        let namespace = Self.consoleNamespace
        guard let ids = try? await client.listSessions(namespace: namespace) else { return }
        for id in ids {
            guard let reply = await HolderProbe.hello(id, client: client, namespace: namespace) else { continue }
            let attributes = try? JSONDecoder().decode(ConsoleSessionAttributes.self, from: Data(reply.attributes))
            guard reply.exitStatus == nil, let attributes, store.profile(attributes.console) != nil,
                  instances[attributes.console] == nil else {
                await HolderProbe.terminate(id, client: client, namespace: namespace)
                continue
            }
            let profile = store.profile(attributes.console)
            let pane = LocalShellPane(id: id, ordinal: 1, directory: profile?.directory, namespace: namespace)
            let instance = Instance(profileID: attributes.console, pane: pane, startedAt: attributes.startedAt)
            instances[attributes.console] = instance
            await pane.start()
            pane.session.restoreCodeCommand(marker: attributes.marker, startedAt: attributes.startedAt)
            watch(instance)
        }
    }

    // MARK: - 内部

    /// 写 MCP 配置、拼命令。失败给能显示给用户的原因。
    private func prepareLaunch(_ profile: ConsoleProfile) throws -> String {
        guard let bridge = Bundle.main.url(forResource: "uterm-console-bridge", withExtension: nil)?.path,
              FileManager.default.isExecutableFile(atPath: bridge) else {
            throw ConsoleLaunchError(String(localized: "App 包里缺少聊天桥接（uterm-console-bridge），请重新安装 uTerm"))
        }
        let directory = Self.channelDirectory(for: profile.id)
        let config = directory.appending(path: "mcp.json")
        let inbox = directory.appending(path: "inbox", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = ConsoleLaunchCommand.mcpConfig(bridgePath: bridge, consoleID: profile.id,
                                                       socketPath: ConsoleChatService.shared.socketURL.path,
                                                       inboxPath: inbox.path)
            try data.write(to: config, options: .atomic)
        } catch {
            throw ConsoleLaunchError(String(localized: "写不进 MCP 配置（\(config.path)）：\(error.localizedDescription)"))
        }
        switch ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config.path, bridgePath: bridge) {
        case .success(let command):
            return command
        case .failure(let failure):
            throw ConsoleLaunchError(failure.message)
        }
    }

    /// `~/.claude/channels/uterm/<id>/`：MCP 配置与桥接收附件的目录（同官方 channel 插件放状态的位置）。
    nonisolated static func channelDirectory(for id: UUID) -> URL {
        SkillTarget.realHomeDirectoryURL
            .appending(path: ".claude/channels/uterm", directoryHint: .isDirectory)
            .appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    private func writeAttributes(_ instance: Instance) async {
        guard let backend = instance.pane.session.backend as? LocalShellBackend else { return }
        let attributes = ConsoleSessionAttributes(console: instance.profileID, startedAt: instance.startedAt,
                                                  marker: instance.pane.session.codeCommandMarker)
        guard let data = try? JSONEncoder().encode(attributes) else { return }
        await backend.setAttributes(data)
    }

    /// 看着 Claude 什么时候退出，退出了在聊天里记一条（只记一次）。
    private func watch(_ instance: Instance) {
        instance.watcher?.cancel()
        instance.watcher = Task { [weak self, weak instance] in
            var noted = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let instance, self.instances[instance.profileID] === instance else { return }
                let ended = self.state(for: instance.profileID) == .ended
                if ended, !noted {
                    noted = true
                    self.hub(for: instance.profileID)?.note(
                        String(localized: "Claude 已退出。可以在控制台里重新启动。", comment: "控制台聊天里的系统提示"))
                } else if !ended {
                    noted = false
                }
            }
        }
    }
}

/// 存进 holder 的归属：这个会话属于哪个控制台、什么时候起的、跟踪命令的编号（重启后照旧认出 Claude 退出）。
nonisolated struct ConsoleSessionAttributes: Codable, Equatable, Sendable {
    var console: UUID
    var startedAt: Date
    var marker: String?
}

nonisolated struct ConsoleLaunchError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension ConsoleLaunchCommand.Failure {
    var message: String {
        switch self {
        case .directory: String(localized: "工作目录必须是绝对路径，且不能含换行等控制字符")
        case .configPath: String(localized: "MCP 配置的路径不合规矩")
        case .startPrompt: String(localized: "开场白只能是一行，不能以「-」开头")
        case .model: String(localized: "模型名只能含字母、数字和 -._[]")
        case .tooLong: String(localized: "启动命令太长（上限 4096 字节），请缩短开场白")
        }
    }
}
