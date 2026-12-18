import Foundation
import UPaneGroups

/// App 启动时把上次留下的本机终端接回来：向 XPC 服务要会话列表，读每个 holder 里存的归属，放回原来的窗口。
///
/// 会话的真值在 holder 那边（socket 目录），不依赖容器里的文件。窗格 id 就是会话 id，所以接回后手机还能接到同一个会话。
/// Code 里的会话回这台 Mac 的 Code 窗口，其余回终端窗口（`HeldCodeWindowSplit`）。
@MainActor
final class LocalShellRestorer {
    static let shared = LocalShellRestorer()

    private struct PendingPane {
        let id: UUID
        let ordinal: Int
        let layout: HeldSessionLayout?
    }

    private struct PendingWindow {
        /// 按序号排好。
        let panes: [PendingPane]
        /// 窗口里各会话存的布局中最新的一份（回 Code 窗口与回终端窗口的各自拆过）；全是旧版写的归属时为 nil。
        let layout: HeldSessionLayout?

        var firstPaneID: UUID? { panes.first?.id }

        func adopt(into model: LocalShellWindowModel) {
            model.adopt(panes.map { (id: $0.id, ordinal: $0.ordinal) }, layout: layout)
        }
    }

    private let client: LocalShellAgentClient
    private let namespace: String
    /// 手机等接回完成的上限。超过之后按现状回答，比一直不回好。
    private let gateTimeout: Duration
    private let reopenDelay: Duration
    private var openWindow: (@MainActor (UUID, UUID) -> Void)?
    private var openCodeWindow: (@MainActor (CodeWindowHost, UUID) -> Void)?
    private var didStart = false
    private var isDone = false
    /// 清点完了，`pending` 里是全部要接回的窗口。
    private var didTakeInventory = false
    private var pending: [UUID: PendingWindow] = [:]
    /// 回 Code 窗口的（按 Code 窗口的 id）。和终端窗口的分开放：两边可能用同一个窗口 id（拆开之前是同一个窗口）。
    private var pendingCode: [UUID: (host: CodeWindowHost, window: PendingWindow)] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// 等开窗口入口装好的（`finished` 来得比 Scene 环境早，例如后台唤起时远控进程马上来要会话）。
    private var installWaiters: [CheckedContinuation<Void, Never>] = []

    init(client: LocalShellAgentClient = LocalShellService.shared.client, namespace: String = LocalShellNamespace.current,
         gateTimeout: Duration = .seconds(15), reopenDelay: Duration = .milliseconds(500)) {
        self.reopenDelay = reopenDelay
        self.client = client
        self.namespace = namespace
        self.gateTimeout = gateTimeout
    }

    /// 开窗口入口已经装好（Scene 环境就绪）。
    var isInstalled: Bool { openWindow != nil }

    /// `openCodeWindow`：开（或并进已经开着的）那台主机的 Code 窗口，用这个窗口 id（`CodeWindowRouter.open`）。
    func install(openWindow: @escaping @MainActor (_ windowID: UUID, _ firstPaneID: UUID) -> Void,
                 openCodeWindow: @escaping @MainActor (_ host: CodeWindowHost, _ windowID: UUID) -> Void = { _, _ in }) {
        self.openWindow = openWindow
        self.openCodeWindow = openCodeWindow
        for waiter in installWaiters { waiter.resume() }
        installWaiters = []
    }

    /// 幂等。在 Scene 环境还没好（`install` 之前）时不开始，装好之后会再调一次。
    func restoreIfNeeded() {
        guard !didStart, openWindow != nil, !BackgroundLaunchMode.isRunningInTestHost else { return }
        didStart = true
        Task { await restore() }
    }

    /// 窗口出现时领走属于自己的标签。这一步放在窗口的 `.task` 里，SwiftUI 自己恢复的窗口也走这条路。返回领到了没有。
    @discardableResult
    func adoptPending(windowID: UUID, into model: LocalShellWindowModel) -> Bool {
        guard let window = pending.removeValue(forKey: windowID) else { return false }
        window.adopt(into: model)
        return true
    }

    /// Code 窗口出现（或并进已经开着的 Code 窗口）时领走 Code 里的会话。返回领到了没有。
    @discardableResult
    func adoptPendingCode(windowID: UUID, into model: LocalShellWindowModel) -> Bool {
        guard let entry = pendingCode.removeValue(forKey: windowID) else { return false }
        entry.window.adopt(into: model)
        return true
    }

    /// 等着 Code 窗口领走的（测试看拆出来的是哪个窗口 id）。
    var pendingCodeWindows: [UUID: CodeWindowHost] { pendingCode.mapValues(\.host) }

    /// 接回完成（或确定没有要接回的）后返回。手机接入前等它，否则会看到一份缺了本机终端的列表。
    func finished() async {
        guard !isDone else { return }
        // 入口还没装好不等于「没有要接回的」：等它装好（最多 `gateTimeout`），否则会把还没接回的会话当成已经没了。
        if openWindow == nil, !BackgroundLaunchMode.isRunningInTestHost { await waitForInstall() }
        if isRunningWithoutRestoration { return }
        restoreIfNeeded()
        await withCheckedContinuation { waiters.append($0) }
    }

    /// 上次留下的会话都有窗口领走了（不等它们接完）。`timeout` 到了也返回。还没装入口时立刻返回。
    func windowsOpened(timeout: Duration = .seconds(3)) async {
        guard !isRunningWithoutRestoration else { return }
        restoreIfNeeded()
        let deadline = ContinuousClock.now + timeout
        while !(didTakeInventory && pending.isEmpty && pendingCode.isEmpty), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitForInstall() async {
        let timeout = gateTimeout
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            guard let self else { return }
            for waiter in self.installWaiters { waiter.resume() }
            self.installWaiters = []
        }
        await withCheckedContinuation { continuation in
            if openWindow != nil { continuation.resume() } else { installWaiters.append(continuation) }
        }
        timer.cancel()
    }

    private var isRunningWithoutRestoration: Bool {
        BackgroundLaunchMode.isRunningInTestHost || openWindow == nil
    }

    func restore() async {
        var found: [(id: UUID, attributes: LocalShellSessionAttributes?)] = []
        if let ids = try? await client.listSessions(namespace: namespace) {
            for id in ids {
                switch await Self.inspect(id, client: client, namespace: namespace) {
                case .live(let attributes): found.append((id, attributes))
                case .gone: break
                }
            }
        }
        distribute(found)
        for (windowID, window) in pending {
            if let model = LocalShellWindowRouter.shared.model(forWindow: windowID) {
                adoptPending(windowID: windowID, into: model)
            } else if let first = window.firstPaneID {
                openWindow?(windowID, first)
            }
        }
        for (windowID, entry) in pendingCode { openCodeWindow?(entry.host, windowID) }
        await reopenUnclaimedWindows()
        await waitForPanes(found.map(\.id))
        isDone = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    /// 把还活着的会话按窗口分好，等窗口来领：Code 里的交给这台 Mac 的 Code 窗口（`HeldCodeWindowSplit`），其余回原来的
    /// 终端窗口。没有归属的会话（没来得及写归属就崩了）单独开一个窗口，不丢。不开窗口（`restore` 开；测试直接调它）。
    func distribute(_ sessions: [(id: UUID, attributes: LocalShellSessionAttributes?)]) {
        var byWindow: [UUID: [PendingPane]] = [:]
        for (id, attributes) in sessions {
            byWindow[attributes?.windowID ?? UUID(), default: []]
                .append(PendingPane(id: id, ordinal: attributes?.ordinal ?? 1, layout: attributes?.layout))
        }
        var codeParts: [HeldCodeWindowSplit.CodePart] = []
        var allPanes: [UUID: PendingPane] = [:]
        for (windowID, panes) in byWindow {
            for pane in panes { allPanes[pane.id] = pane }
            let window = Self.pendingWindow(panes)
            let split = HeldCodeWindowSplit.split(windowID: windowID, live: window.panes.map(\.id), layout: window.layout,
                                                  host: { _ in .local })
            codeParts += split.code
            guard let terminal = split.terminal else { continue }
            pending[terminal.windowID] = PendingWindow(panes: window.panes.filter { terminal.sessions.contains($0.id) },
                                                       layout: terminal.layout)
        }
        for part in HeldCodeWindowSplit.merge(codeParts) {
            pendingCode[part.windowID] = (part.host, PendingWindow(
                panes: part.sessions.compactMap { allPanes[$0] }.sorted { $0.ordinal < $1.ordinal }, layout: part.layout))
        }
        didTakeInventory = true
    }

    /// `open(value:)` 遇到同值的窗口只是带到前台。系统恢复的旧窗口正在关闭时会抢走这次打开，标签就没人领了，
    /// 等它关完再开一次。
    private func reopenUnclaimedWindows() async {
        for _ in 0..<3 where !pending.isEmpty || !pendingCode.isEmpty {
            try? await Task.sleep(for: reopenDelay)
            for (windowID, window) in pending {
                if let first = window.firstPaneID { openWindow?(windowID, first) }
            }
            for (windowID, entry) in pendingCode { openCodeWindow?(entry.host, windowID) }
        }
    }

    private static func pendingWindow(_ panes: [PendingPane]) -> PendingWindow {
        PendingWindow(panes: panes.sorted { $0.ordinal < $1.ordinal },
                      layout: HeldSessionLayout.newest(panes.map(\.layout)))
    }

    /// 把读到的归属交给窗口模型，不经 holder、也不拆 Code（测试用，看窗口模型自己怎么接回一份布局）。
    static func adopt(_ sessions: [(id: UUID, attributes: LocalShellSessionAttributes)], windowID: UUID,
                      into model: LocalShellWindowModel) {
        pendingWindow(sessions.filter { $0.attributes.windowID == windowID }.map {
            PendingPane(id: $0.id, ordinal: $0.attributes.ordinal, layout: $0.attributes.layout)
        }).adopt(into: model)
    }

    /// 等接回的会话都走完回放。之后它们才进注册表，手机才看得到。
    private func waitForPanes(_ ids: [UUID]) async {
        let deadline = ContinuousClock.now + gateTimeout
        while ContinuousClock.now < deadline {
            let panes = LocalShellWindowRouter.shared.allPanes
            let settled = ids.allSatisfy { id in
                guard let pane = panes.first(where: { $0.id == id }) else { return false }
                return pane.session.connectionState != .connecting && pane.session.connectionState != .idle
            }
            if settled { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private enum Inspection: Sendable {
        case live(LocalShellSessionAttributes?)
        case gone
    }

    /// 只问 hello，不接入。shell 已经退出的（App 不在时用户的命令结束了）顺手结束掉，不开窗口：
    /// 恢复出一个只写着「已退出」的标签没有用。
    private nonisolated static func inspect(_ id: UUID, client: LocalShellAgentClient, namespace: String) async -> Inspection {
        guard let reply = await HolderProbe.hello(id, client: client, namespace: namespace) else { return .gone }
        if reply.exitStatus != nil {
            await HolderProbe.terminate(id, client: client, namespace: namespace)
            return .gone
        }
        return .live(try? JSONDecoder().decode(LocalShellSessionAttributes.self, from: Data(reply.attributes)))
    }
}
