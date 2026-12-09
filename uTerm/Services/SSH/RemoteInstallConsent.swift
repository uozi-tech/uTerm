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

    /// 历史会话列表所在的那台。这台 Mac 自己（`.local`）不是别人的主机，不用问，返回 nil。
    init?(_ pin: AgentHistoryPinHost, name: String) {
        if case .local = pin { return nil }
        self.init(key: pin.stored, name: name)
    }

    init(key: String, name: String) {
        self.key = key
        self.name = name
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
        }
    }

    var message: String {
        switch item {
        case .sessionHolder:
            return String(localized: "会话保持程序可在连接中断或 App 进入后台时保持 shell 运行，重新连接后即可恢复会话。程序（uterm-holder）将安装至该主机的 ~/.local/share/uterm/bin/，无需 root 权限。若不安装，将使用普通连接，连接中断时 shell 随之结束。此选择将被保存。")
        case .agentStatusLine:
            return String(localized: "用于在侧栏显示 Claude Code 与 Antigravity 的账号额度及上下文窗口。脚本与配置文件将部署至该主机的 ~/.local/share/uterm/statusline/，不会修改 settings.json。若不部署，将不显示账号额度。此选择将被保存。")
        }
    }

    var allowTitle: String {
        switch item {
        case .sessionHolder: return String(localized: "安装")
        case .agentStatusLine: return String(localized: "部署", comment: "确认在主机上部署状态栏转接脚本的按钮")
        }
    }

    var declineTitle: String {
        switch item {
        case .sessionHolder: return String(localized: "不安装")
        case .agentStatusLine: return String(localized: "不部署", comment: "拒绝在主机上部署状态栏转接脚本的按钮")
        }
    }
}

/// 记住的一条回答（设置里列出来、可以重置）。
nonisolated struct RemoteInstallConsentEntry: Identifiable, Equatable, Sendable {
    let item: RemoteInstallItem
    let host: RemoteInstallHost
    let allowed: Bool

    var id: String { RemoteInstallConsentStore.entryKey(item, host) }

    /// 「会话保持程序 · 已允许」。
    var summary: String {
        let what = item.displayName
        return allowed ? String(localized: "\(what) · 已允许") : String(localized: "\(what) · 已拒绝")
    }
}

extension RemoteInstallItem {
    /// 设置里列回答时的名字。
    nonisolated var displayName: String {
        switch self {
        case .sessionHolder: return String(localized: "会话保持程序")
        case .agentStatusLine: return String(localized: "状态栏转接脚本")
        }
    }
}

/// 记住的回答（只存本机：同一台主机在另一台设备上另问一次）。键是 `<东西>|<主机>`，值是同不同意和当时的主机名
/// （设置里列出来用；主机后来改了名字，列表里还是当时的名字）。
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

    /// 全部记住的回答，按主机名、再按东西排。
    func entries() -> [RemoteInstallConsentEntry] {
        stored().compactMap { entry, fields -> RemoteInstallConsentEntry? in
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let item = RemoteInstallItem(rawValue: parts[0]),
                  let allowed = fields[Self.allowedField] as? Bool else { return nil }
            let name = (fields[Self.nameField] as? String) ?? parts[1]
            return RemoteInstallConsentEntry(item: item, host: RemoteInstallHost(key: parts[1], name: name), allowed: allowed)
        }
        .sorted {
            let order = $0.host.name.localizedStandardCompare($1.host.name)
            if order != .orderedSame { return order == .orderedAscending }
            if $0.host.key != $1.host.key { return $0.host.key < $1.host.key }
            return $0.item.rawValue < $1.item.rawValue
        }
    }

    /// 忘掉一条回答：下次要放这样东西时重新问。
    func forget(_ item: RemoteInstallItem, on host: RemoteInstallHost) {
        var all = stored()
        all[Self.entryKey(item, host)] = nil
        defaults.set(all, forKey: key)
    }

    /// 忘掉一台主机的全部回答。
    func forget(_ host: RemoteInstallHost) {
        let suffix = "|" + host.key
        defaults.set(stored().filter { !$0.key.hasSuffix(suffix) }, forKey: key)
    }

    /// 全部忘掉。
    func forgetAll() {
        defaults.removeObject(forKey: key)
    }

    private func stored() -> [String: [String: Any]] {
        (defaults.dictionary(forKey: key) as? [String: [String: Any]]) ?? [:]
    }

    static func entryKey(_ item: RemoteInstallItem, _ host: RemoteInstallHost) -> String {
        item.rawValue + "|" + host.key
    }
}

/// 设置里那一组「主机组件授权」：列出记住的回答，逐条或全部重置。两端共用，平台只画。
@MainActor
@Observable
final class RemoteInstallConsentList {
    private(set) var entries: [RemoteInstallConsentEntry] = []
    @ObservationIgnored private let store: RemoteInstallConsentStore

    init(store: RemoteInstallConsentStore = RemoteInstallConsentCenter.shared.store) {
        self.store = store
        reload()
    }

    /// 页面出现时重读（别处刚回答过）。
    func reload() {
        entries = store.entries()
    }

    func reset(_ entry: RemoteInstallConsentEntry) {
        store.forget(entry.item, on: entry.host)
        reload()
    }

    func resetAll() {
        store.forgetAll()
        reload()
    }

    static var footer: String {
        String(localized: "uTerm 在主机上安装组件前会请求确认，此处列出已保存的选择。重置后，下次需要时将重新确认。")
    }

    static var emptyText: String { String(localized: "暂无已保存的选择") }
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
        var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)]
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

    /// 能不能往这台主机上放这样东西：回答过的照旧，没回答过的问用户。
    nonisolated func approve(_ item: RemoteInstallItem, on host: RemoteInstallHost) async -> Bool {
        if let decided = store.decision(item, on: host) { return decided }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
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

    /// 弹框不是被用户点掉的（窗口没了）：这一问按「不放」结束，不记，下次再问。
    func dismiss(_ id: UUID) {
        guard let head = queue.first, head.request.id == id else { return }
        advance(answering: false)
    }

    private func advance(answering allowed: Bool) {
        let head = queue.removeFirst()
        pending = queue.first?.request
        for waiter in head.waiters { waiter.continuation.resume(returning: allowed) }
        presentHeadIfNeeded()
    }

    private func enqueue(_ item: RemoteInstallItem, _ host: RemoteInstallHost, waiter: UUID,
                         _ continuation: CheckedContinuation<Bool, Never>) {
        if cancelledBeforeQueued.remove(waiter) != nil { return continuation.resume(returning: false) }
        // 排队的这一会儿别处可能已经答了。
        if let decided = store.decision(item, on: host) { return continuation.resume(returning: decided) }
        guard isPresented else { return continuation.resume(returning: false) }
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
        removed.continuation.resume(returning: false)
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
