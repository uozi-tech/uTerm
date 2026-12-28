import Foundation
import Observation

/// uTerm 会自己往主机上放的东西。维护者定：**往主机上放任何东西之前都要用户确认**，一台主机一样东西问一次，记住回答。
///
/// 往 shell 配置里加真彩那一行另有自己的确认横幅（`RemoteTrueColor`），不走这里。
nonisolated enum RemoteInstallItem: String, Sendable, CaseIterable {
    /// 会话保持进程 `uterm-holder`（`~/.local/share/uterm/bin/`，iOS 的终端用，`HostHolderInstaller`）。
    case sessionHolder = "holder"
    /// 状态栏转接与读额度的探针（`~/.local/share/uterm/statusline/`，`AgentStatusLineBridge`）。
    case agentStatusLine = "statusline"
    /// Code 会话的执行程序 `agentd`（`~/.local/share/uterm/agentd/`，iPhone 的 Code 用，`AgentdSSHHost`）。
    case agentRunner = "agentd"
    /// 内嵌 Tolo 的连接器（`~/.tolo-connect/`，Mac 的 Tolo 用，`ToloSSHHost`）。
    case toloConnector = "tolo"
}

/// 问的是哪台主机：`key` 用来记住回答，`name` 给人看。
nonisolated struct RemoteInstallHost: Hashable, Sendable {
    let key: String
    let name: String

    /// 已保存的主机按 ID 记（改了地址、名字也认得），和历史会话的置顶同一个键（`AgentHistoryPinHost.stored`）。
    static func server(_ id: UUID, name: String) -> RemoteInstallHost {
        RemoteInstallHost(key: AgentHistoryPinHost.server(id).stored, name: name)
    }

    /// 没存进库的临时主机：按地址记。
    static func address(host: String, port: Int, name: String) -> RemoteInstallHost {
        RemoteInstallHost(key: "addr:" + SSHAddressText.format(host: host, port: port), name: name)
    }

    /// 历史会话列表所在的那台。不用问的返回 nil：这台 Mac 自己（`.local`），和配对过的 Mac（`.pairedMac`：上面本来就装着
    /// uTerm，放的是 uTerm 自己的东西；它也没有主机设置页，点了拒绝就没处改回来）。只有 SSH 主机要问。
    init?(_ pin: AgentHistoryPinHost, name: String) {
        switch pin {
        case .local, .pairedMac: return nil
        case .server: self.init(key: pin.stored, name: name)
        }
    }

    init(key: String, name: String) {
        self.key = key
        self.name = name
    }
}

/// 一台主机上某一样东西的选择：安装前询问（没选过）、允许、拒绝。主机设置里改的就是它。
nonisolated enum RemoteInstallDecision: String, Sendable, CaseIterable, Hashable {
    case ask, allow, deny

    init(_ saved: Bool?) {
        switch saved {
        case true?: self = .allow
        case false?: self = .deny
        case nil: self = .ask
        }
    }

    var saved: Bool? {
        switch self {
        case .ask: return nil
        case .allow: return true
        case .deny: return false
        }
    }

    var label: String {
        switch self {
        case .ask: return String(localized: "安装前询问")
        case .allow: return String(localized: "允许", comment: "主机组件：允许安装")
        case .deny: return String(localized: "拒绝", comment: "主机组件：拒绝安装")
        }
    }
}

/// 会话保持进程用不用（`PersistentSSHConnection`）：`saved` 是保存过的选择（nil = 没问过），`ask` 在没问过时问用户
/// （保存过的直接照旧）。`ask` 回 nil = 这次没问到（没界面、等回答时关了标签）：不用，也不能当成拒绝去删主机上的东西。
nonisolated struct HostHolderConsent: Sendable {
    let saved: @Sendable () -> Bool?
    let ask: @Sendable () async -> Bool?

    /// 测试用：当作用户同意过。
    static let granted = HostHolderConsent(saved: { true }, ask: { true })
    /// 测试用：当作用户拒绝过。
    static let denied = HostHolderConsent(saved: { false }, ask: { false })

    /// 产品里用的：按这台主机保存的选择，没问过就问用户。
    static func asking(_ center: RemoteInstallConsentCenter, host: RemoteInstallHost) -> HostHolderConsent {
        let store = center.store
        return HostHolderConsent(saved: { store.decision(.sessionHolder, on: host) },
                                 ask: { await center.decide(.sessionHolder, on: host) })
    }
}

/// 一次确认：放什么、放到哪台主机。文案由它自己给，两端的弹框照着画。
nonisolated struct RemoteInstallRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let item: RemoteInstallItem
    let host: RemoteInstallHost

    init(id: UUID = UUID(), item: RemoteInstallItem, host: RemoteInstallHost) {
        self.id = id
        self.item = item
        self.host = host
    }

    var title: String {
        switch item {
        case .sessionHolder:
            return String(localized: "在「\(host.name)」上安装会话保持程序？")
        case .agentStatusLine:
            return String(localized: "在「\(host.name)」上部署状态栏转接脚本？")
        case .agentRunner:
            return String(localized: "在「\(host.name)」上安装执行程序？")
        case .toloConnector:
            return String(localized: "在「\(host.name)」上安装 Tolo 连接器？")
        }
    }

    var message: String {
        switch item {
        case .sessionHolder:
            return String(localized: "会话保持程序可在连接中断或 App 进入后台时保持 shell 运行，重新连接后即可恢复会话。程序（uterm-holder）将安装至该主机的 ~/.local/share/uterm/bin/，无需 root 权限。若不安装，将使用普通连接，连接中断时 shell 随之结束。此选择将被保存。")
        case .agentStatusLine:
            return String(localized: "用于在侧栏显示 Claude Code 与 Antigravity 的账号额度及上下文窗口。脚本与配置文件将部署至该主机的 ~/.local/share/uterm/statusline/，不会修改 settings.json。若不部署，将不显示账号额度。此选择将被保存。")
        case .agentRunner:
            #if os(macOS)
            // Mac 上没有 Code 了，只有 iPhone 经这台 Mac 来用时才问。
            return String(localized: "iPhone 要经这台 Mac 在这台主机上使用 Code。程序（约 10 MB）将安装至该主机的 ~/.local/share/uterm/agentd/，仅当前用户可访问，无需 root 权限，空闲 10 分钟后自动退出，之后随 uTerm 更新。若不安装，iPhone 上只能看记录。此选择将被保存。")
            #else
            return String(localized: "安装后可以在 Code 里直接和这台主机上的 Claude Code、Codex 聊天、审批，断线后任务继续运行，重新连接后接回。程序（约 10 MB）将安装至该主机的 ~/.local/share/uterm/agentd/，仅当前用户可访问，无需 root 权限，空闲 10 分钟后自动退出，之后随 uTerm 更新。若不安装，只能在 Code 里看记录。此选择将被保存。")
            #endif
        case .toloConnector:
            return String(localized: "安装后，Tolo 可以在这台主机上运行 Agent。连接器以你登录这台主机的用户身份运行，可以读写该用户的文件、执行任何命令；审批只约束 Agent，不限制连接器本身。程序（约 120 MB，另有约 90 MB 缓存）将安装至该主机的 ~/.tolo-connect/，仅当前用户可访问，无需 root 权限，不开放端口。断线后任务继续运行。可以随时在 Tolo 里移除。此选择将被保存。")
        }
    }

    var allowTitle: String {
        switch item {
        case .sessionHolder, .agentRunner, .toloConnector: return String(localized: "安装")
        case .agentStatusLine: return String(localized: "部署", comment: "确认在主机上部署状态栏转接脚本的按钮")
        }
    }

    var declineTitle: String {
        switch item {
        case .sessionHolder, .agentRunner, .toloConnector: return String(localized: "不安装")
        case .agentStatusLine: return String(localized: "不部署", comment: "拒绝在主机上部署状态栏转接脚本的按钮")
        }
    }
}

extension RemoteInstallItem {
    /// 主机设置里这一项下面的说明。
    nonisolated var settingsHint: String {
        switch self {
        case .sessionHolder: return String(localized: "连接中断或进入后台时保持 shell 运行")
        case .agentStatusLine: return String(localized: "用于在侧栏显示账号额度与上下文窗口")
        case .agentRunner:
            #if os(macOS)
            return String(localized: "iPhone 经这台 Mac 在 Code 里聊天、审批时用")
            #else
            return String(localized: "在 Code 里直接聊天、审批，断线后任务继续运行")
            #endif
        case .toloConnector: return String(localized: "让 Tolo 在这台主机上运行 Agent")
        }
    }

    /// 主机设置里「主机组件」一节的脚注。
    nonisolated static var settingsFootnote: String {
        String(localized: "设为「拒绝」后，已安装的组件将在下次使用时从该主机上删除。此设置仅对本设备生效。")
    }

    /// 主机设置里这一项的名字。
    nonisolated var displayName: String {
        switch self {
        case .sessionHolder: return String(localized: "会话保持程序")
        case .agentStatusLine: return String(localized: "状态栏转接脚本")
        case .agentRunner: return String(localized: "Code 执行程序", comment: "主机组件：agentd 的名字")
        case .toloConnector: return String(localized: "Tolo 连接器")
        }
    }
}

/// 保存的选择（只存本机：同一台主机在另一台设备上另问一次）。键是 `<东西>|<主机>`，值是同不同意和当时的主机名。
/// 在每台主机的设置里看和改（`HostDraft.installDecisions`）；删主机时一起忘掉（`ServerProfileStore.delete`）。
nonisolated final class RemoteInstallConsentStore: @unchecked Sendable {
    // UserDefaults 本身线程安全。
    private let defaults: UserDefaults
    private let key: String

    private static let allowedField = "allowed"
    private static let nameField = "name"

    init(defaults: UserDefaults = .standard, key: String = DefaultsKey.remoteInstallConsent) {
        self.defaults = defaults
        self.key = key
    }

    /// 回答过的；没问过为 nil。
    func decision(_ item: RemoteInstallItem, on host: RemoteInstallHost) -> Bool? {
        stored()[Self.entryKey(item, host)]?[Self.allowedField] as? Bool
    }

    func record(_ allowed: Bool, _ item: RemoteInstallItem, on host: RemoteInstallHost) {
        var all = stored()
        all[Self.entryKey(item, host)] = [Self.allowedField: allowed, Self.nameField: host.name]
        defaults.set(all, forKey: key)
    }

    /// 主机设置里显示的选择。
    func decision(for item: RemoteInstallItem, on host: RemoteInstallHost) -> RemoteInstallDecision {
        RemoteInstallDecision(decision(item, on: host))
    }

    /// 主机设置里改的：「安装前询问」= 忘掉，之后要放时重新问。
    func set(_ decision: RemoteInstallDecision, _ item: RemoteInstallItem, on host: RemoteInstallHost) {
        if let saved = decision.saved { record(saved, item, on: host) } else { forget(item, on: host) }
    }

    /// 忘掉一条回答：下次要放这样东西时重新问。
    func forget(_ item: RemoteInstallItem, on host: RemoteInstallHost) {
        var all = stored()
        guard all.removeValue(forKey: Self.entryKey(item, host)) != nil else { return }
        defaults.set(all, forKey: key)
    }

    /// 忘掉一台主机的全部回答。
    func forget(_ host: RemoteInstallHost) {
        let suffix = "|" + host.key
        let all = stored()
        let kept = all.filter { !$0.key.hasSuffix(suffix) }
        guard kept.count != all.count else { return }
        defaults.set(kept, forKey: key)
    }

    private func stored() -> [String: [String: Any]] {
        (defaults.dictionary(forKey: key) as? [String: [String: Any]]) ?? [:]
    }

    static func entryKey(_ item: RemoteInstallItem, _ host: RemoteInstallHost) -> String {
        item.rawValue + "|" + host.key
    }
}

/// 往主机上放东西之前问用户，全 App 一份（`shared`）。
///
/// - 回答过的直接照旧（同意和拒绝都记）；没回答过的排队弹框，一次弹一个，同一台主机同一样东西同时在问的几处并成一问。
/// - 没有界面能弹（测试宿主、iOS 根视图还没挂上、Mac 上还没装弹框的出口）：这一次按「不放」，**不记**，下次再问。
/// - 等回答的任务被取消（关了标签）：它那一份按「不放」结束；一问里所有人都走了，弹框也撤掉，不记。
///
/// 弹框的出口：iOS 是根视图的 `.alert`（读 `pending`，`presenterAppeared` / `presenterDisappeared` 记有没有人看）；
/// Mac 是 `presentHandler`（`RemoteInstallConsentAlert`，NSAlert 挂在当前窗口上）。
@MainActor
@Observable
final class RemoteInstallConsentCenter {
    static let shared = RemoteInstallConsentCenter()

    /// 正在问的那一问（队首）。
    private(set) var pending: RemoteInstallRequest?

    nonisolated let store: RemoteInstallConsentStore

    /// Mac 的弹框出口：队首换成新的一问时调，弹完由它 `resolve`。
    @ObservationIgnored var presentHandler: ((RemoteInstallRequest) -> Void)? {
        didSet { presentHeadIfNeeded() }
    }

    private struct Ask {
        let request: RemoteInstallRequest
        var waiters: [(id: UUID, continuation: CheckedContinuation<Bool?, Never>)]
    }

    @ObservationIgnored private var queue: [Ask] = []
    @ObservationIgnored private var cancelledBeforeQueued: Set<UUID> = []
    @ObservationIgnored private var presenters = 0
    /// 交给 `presentHandler` 弹过的那一问，不重复弹。
    @ObservationIgnored private var handedOut: UUID?

    init(store: RemoteInstallConsentStore = RemoteInstallConsentStore()) {
        self.store = store
    }

    /// 有没有地方能把问题弹给用户看。
    var isPresented: Bool { presenters > 0 || presentHandler != nil }

    func presenterAppeared() { presenters += 1 }
    func presenterDisappeared() { presenters = max(0, presenters - 1) }

    /// 能不能往这台主机上放这样东西：回答过的照旧，没回答过的问用户。没问到（没界面、取消了）算不能。
    nonisolated func approve(_ item: RemoteInstallItem, on host: RemoteInstallHost) async -> Bool {
        await decide(item, on: host) ?? false
    }

    /// 同 `approve`，但分得清「用户拒绝了」（false）和「这次没问到」（nil）：拒绝时要把主机上已有的删掉，没问到时不能动。
    nonisolated func decide(_ item: RemoteInstallItem, on host: RemoteInstallHost) async -> Bool? {
        if let decided = store.decision(item, on: host) { return decided }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
                Task { @MainActor in self.enqueue(item, host, waiter: waiter, continuation) }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(waiter) }
        }
    }

    /// 用户在弹框上点了：记下回答，回给这一问里所有在等的，再弹下一问。
    /// 那一问在等的人都已经走了（关了标签）也照样记：用户确实答了。
    func resolve(_ allowed: Bool, for request: RemoteInstallRequest) {
        store.record(allowed, request.item, on: request.host)
        guard let head = queue.first, head.request.id == request.id else { return }
        advance(answering: allowed)
    }

    /// 弹框不是被用户点掉的（窗口没了）：这一问按「没问到」结束，不记，下次再问。
    func dismiss(_ id: UUID) {
        guard let head = queue.first, head.request.id == id else { return }
        advance(answering: nil)
    }

    private func advance(answering allowed: Bool?) {
        let head = queue.removeFirst()
        pending = queue.first?.request
        for waiter in head.waiters { waiter.continuation.resume(returning: allowed) }
        presentHeadIfNeeded()
    }

    private func enqueue(_ item: RemoteInstallItem, _ host: RemoteInstallHost, waiter: UUID,
                         _ continuation: CheckedContinuation<Bool?, Never>) {
        if cancelledBeforeQueued.remove(waiter) != nil { return continuation.resume(returning: nil) }
        // 排队的这一会儿别处可能已经答了。
        if let decided = store.decision(item, on: host) { return continuation.resume(returning: decided) }
        guard isPresented else { return continuation.resume(returning: nil) }
        if let index = queue.firstIndex(where: { $0.request.item == item && $0.request.host.key == host.key }) {
            queue[index].waiters.append((waiter, continuation))
            return
        }
        queue.append(Ask(request: RemoteInstallRequest(item: item, host: host), waiters: [(waiter, continuation)]))
        if queue.count == 1 {
            pending = queue[0].request
            presentHeadIfNeeded()
        }
    }

    private func cancel(_ waiter: UUID) {
        guard let index = queue.firstIndex(where: { $0.waiters.contains { $0.id == waiter } }) else {
            cancelledBeforeQueued.insert(waiter)
            return
        }
        let position = queue[index].waiters.firstIndex { $0.id == waiter }!
        let removed = queue[index].waiters.remove(at: position)
        removed.continuation.resume(returning: nil)
        guard queue[index].waiters.isEmpty else { return }
        queue.remove(at: index)
        if index == 0 {
            pending = queue.first?.request
            presentHeadIfNeeded()
        }
    }

    private func presentHeadIfNeeded() {
        guard let presentHandler, let head = queue.first?.request, handedOut != head.id else { return }
        handedOut = head.id
        presentHandler(head)
    }
}

#if canImport(AppKit)
import AppKit

/// Mac 的弹框出口：NSAlert 挂在当前窗口上（没有可见窗口时弹成独立的模态框）。启动时装一次（测试宿主不装：没人点）。
@MainActor
enum RemoteInstallConsentAlert {
    static func install(on center: RemoteInstallConsentCenter = .shared) {
        center.presentHandler = { [weak center] request in
            Task { @MainActor in
                let allowed = await ask(request)
                center?.resolve(allowed, for: request)
            }
        }
    }

    private static func ask(_ request: RemoteInstallRequest) async -> Bool {
        let alert = NSAlert()
        alert.messageText = request.title
        alert.informativeText = request.message
        alert.addButton(withTitle: request.allowTitle)
        alert.addButton(withTitle: request.declineTitle)
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible, window.attachedSheet == nil else {
            return alert.runModal() == .alertFirstButtonReturn
        }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}
#endif
