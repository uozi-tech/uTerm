import Foundation
import LocalAuthentication
import Observation

/// 用户添加的 Provider 与它们的目标，界面读的那一份。两端共用，经环境注入。
@MainActor @Observable
final class ProviderDirectory {
    /// 列表里的一行：哪个账户的哪个目标。
    struct Row: Identifiable, Equatable {
        let account: ProviderAccount
        let entry: ProviderCatalogSnapshot.Entry
        let status: String
        let canOpen: Bool

        var id: String { account.id.uuidString + "/" + entry.id }
        var target: ProviderTarget { entry.target }
        /// 在 uTerm 里当作主机时的编号（命令行 `-H`、终端标签、连接池），见 `ProviderHostID`。
        var hostID: UUID { ProviderHostID.make(base: account.baseURL, targetID: entry.id) }

        /// 卡片上名字下面那一行。能打开时是分组与说明，只能观看的在最前面说一声；打不开时是原因。
        /// 可不可用本身由图标上的角标表示，这里不写「可用」。
        var cardCaption: String? {
            guard canOpen else { return status }
            var parts: [String] = []
            if !target.canControl { parts.append(ProviderCopy.viewOnly(target)) }
            parts += [target.group, target.detail]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// 一个账户在列表里的一段。
    struct Section: Identifiable, Equatable {
        let account: ProviderAccount
        let rows: [Row]
        /// 最近一次取目录没成：目标都留着，但打不开。
        let unreachable: Bool

        var id: UUID { account.id }
    }

    private(set) var accounts: [ProviderAccount] = []
    private(set) var catalogs: [UUID: ProviderCatalogSnapshot] = [:]
    /// 最近一次取目录时发现要用户处理的问题（授权没了、需要更新的 uTerm）。
    private(set) var problems: [UUID: String] = [:]
    /// 正在取目录（刷新按钮转圈用）。
    private(set) var isRefreshing = false
    /// 打开可控制的会话之前要不要验这台设备的主人。默认要；这是本机自己的保护，Provider 验证不了。
    /// 存成属性而不是每次读偏好：界面上的开关要跟着它变。
    var requiresLocalConfirm: Bool {
        didSet { defaults.set(!requiresLocalConfirm, forKey: DefaultsKey.providerSkipsLocalConfirm) }
    }

    @ObservationIgnored private let store: ProviderAccountStore
    @ObservationIgnored private let cache: ProviderCatalogCache
    @ObservationIgnored private let transport: any ProviderHTTPTransport
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let authenticator: (any BiometricAuthenticator)?
    @ObservationIgnored private var clients: [UUID: ProviderAccountClient] = [:]
    /// 每个目标一个，终端、文件、命令共用（键是 `Row.id`）。
    @ObservationIgnored private var shells: [String: (account: UUID, shell: ProviderShell)] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var lastConfirmed: Date?

    /// 列表开着时至多每这么久取一次目录（协议第 4 节）。
    static let refreshInterval: TimeInterval = 60
    /// 本机验证通过后这么久内不再验。
    static let confirmGrace: TimeInterval = 5 * 60

    init(store: ProviderAccountStore = .shared, cache: ProviderCatalogCache = ProviderCatalogCache(),
         transport: any ProviderHTTPTransport = ProviderURLSessionTransport(),
         defaults: UserDefaults = RemoteLocalState.defaults,
         authenticator: (any BiometricAuthenticator)? = ProviderLocalState.isIsolated ? nil : SystemBiometricAuthenticator()) {
        self.store = store
        self.cache = cache
        self.transport = transport
        self.defaults = defaults
        self.authenticator = authenticator
        requiresLocalConfirm = !defaults.bool(forKey: DefaultsKey.providerSkipsLocalConfirm)
        reload()
    }

    var isEmpty: Bool { accounts.isEmpty }

    var sections: [Section] {
        accounts.map { account in
            let snapshot = catalogs[account.id] ?? ProviderCatalogSnapshot()
            return Section(account: account, rows: snapshot.entries.map { entry in
                Row(account: account, entry: entry, status: ProviderCopy.status(of: entry, in: snapshot),
                    canOpen: account.isAuthorized && snapshot.canOpen(entry))
            }, unreachable: snapshot.unreachable)
        }
    }

    func row(id: String) -> Row? {
        sections.lazy.flatMap(\.rows).first { $0.id == id }
    }

    /// 按主机编号（`Row.hostID`）找目标。
    func row(hostID: UUID) -> Row? {
        sections.lazy.flatMap(\.rows).first { $0.hostID == hostID }
    }

    /// 这个目标此刻可不可用（目录连不上时一律不可用，原因是 `offline`）。和 `Row.canOpen` 不同，不看有没有画面：
    /// 只有终端、文件、命令的目标（协议第 14 节）也要能用。
    func availability(of row: Row) -> ProviderTarget.Availability {
        (catalogs[row.account.id] ?? ProviderCatalogSnapshot()).availability(of: row.entry)
    }

    /// 从存储重读账户名单，并把还没读过的目录快照从磁盘取出来。
    func reload() {
        accounts = store.accounts().sorted { $0.addedAt < $1.addedAt }
        let ids = Set(accounts.map(\.id))
        for id in ids where catalogs[id] == nil { catalogs[id] = cache.load(id) }
        catalogs = catalogs.filter { ids.contains($0.key) }
        clients = clients.filter { ids.contains($0.key) }
        problems = problems.filter { ids.contains($0.key) }
        closeShells { row in accounts.contains { $0.id == row.account && $0.isAuthorized } }
    }

    func client(for accountID: UUID) -> ProviderAccountClient? {
        if let client = clients[accountID] { return client }
        guard let account = accounts.first(where: { $0.id == accountID }),
              let client = ProviderAccountClient(account: account, store: store, transport: transport, client: .current) else {
            return nil
        }
        clients[accountID] = client
        return client
    }

    // MARK: - 目录

    /// 打开列表、回到前台时调；`force` 是用户手动刷新。同一时刻只取一轮。
    func refresh(force: Bool = false) async {
        if let refreshing { return await refreshing.value }
        guard force || Date().timeIntervalSince(lastRefresh) >= Self.refreshInterval else { return }
        lastRefresh = Date()
        let task = Task { await self.refreshAll() }
        refreshing = task
        isRefreshing = true
        await task.value
        refreshing = nil
        isRefreshing = false
    }

    private func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for account in accounts where account.isAuthorized {
                group.addTask { await self.refresh(account.id) }
            }
        }
    }

    private func refresh(_ accountID: UUID) async {
        guard let client = client(for: accountID) else { return }
        let before = catalogs[accountID] ?? ProviderCatalogSnapshot()
        do {
            let after = try await before.refreshed(using: client)
            guard accounts.contains(where: { $0.id == accountID }) else { return }
            catalogs[accountID] = after
            problems[accountID] = nil
            if after != before { cache.save(after, for: accountID) }
            // 目录里没有了的目标：它的终端、文件、命令一起关掉。
            let listed = Set(after.entries.map(\.id))
            closeShells { $0.account != accountID || listed.contains($0.target) }
        } catch {
            problems[accountID] = ProviderCopy.error(error)
            if error as? ProviderError == .needsAuthorization { reload() }
        }
    }

    // MARK: - 添加与移除

    /// 开始添加（或给已有账户重新授权）：取 `meta`、申请设备码。界面随后显示核对码、打开浏览器，
    /// 再调 `finish`。
    func begin(endpoint: ProviderEndpoint, reauthorizing account: ProviderAccount? = nil) async throws -> ProviderAuthorization {
        try await ProviderAuthorization.begin(endpoint: endpoint, existing: account, client: .current, store: store,
                                              transport: transport)
    }

    /// 等用户在浏览器里批准。批准后账户进名单，并立即取一次目录。
    @discardableResult
    func finish(_ authorization: ProviderAuthorization) async throws -> ProviderAccount {
        let account = try await authorization.waitForApproval()
        clients[account.id] = nil
        // 重新授权换了令牌与密钥：旧的会话是用旧凭据开的，关掉，下次用新的重开。
        closeShells { $0.account != account.id }
        reload()
        await refresh(account.id)
        return account
    }

    /// 已经添加过这个地址的账户（同一个 Provider 不重复添加，改走重新授权）。
    func account(for endpoint: ProviderEndpoint) -> ProviderAccount? {
        accounts.first { $0.endpoint == endpoint }
    }

    /// 移除一个 Provider：告诉它这台设备不再用了，然后删掉本机的账户、密钥、令牌与目录。
    func remove(_ account: ProviderAccount) async {
        if let client = client(for: account.id) {
            await client.revokeAndRemove()
        } else {
            try? store.remove(account.id)
        }
        cache.remove(account.id)
        reload()
    }

    // MARK: - 命令行自动 sudo

    /// 这个账户的「命令行自动 sudo」（`ProviderSudoSettings`）。读不出来时抛错。
    func sudoSettings(for accountID: UUID) throws -> ProviderSudoSettings {
        try store.sudoSettings(for: accountID)
    }

    /// 改这个账户的「命令行自动 sudo」。只有界面调：命令行没有能改它的动作。
    func updateSudoSettings(for accountID: UUID, _ change: (inout ProviderSudoSettings) -> Void) throws {
        try store.updateSudoSettings(for: accountID, change)
    }

    // MARK: - 打开之前的本机验证

    /// 这个目标现在能不能打开：只看的不验；能控制的验一次，五分钟内不再验。设备上什么验证方式都没有时放行。
    /// 屏幕、终端、文件共用这一次验证：终端等于在目标上跑任意命令，文件能改目标上的东西。
    func confirmOpening(_ target: ProviderTarget, for entry: ProviderEntryPoint = .screen) async -> Bool {
        guard target.canControl, requiresLocalConfirm, let authenticator else { return true }
        if let lastConfirmed, (0..<Self.confirmGrace).contains(Date().timeIntervalSince(lastConfirmed)) { return true }
        switch await authenticator.authenticate(policy: .deviceOwnerAuthentication,
                                                reason: ProviderCopy.localConfirm(target: target.name, entry: entry)) {
        case .success:
            lastConfirmed = Date()
            return true
        case .unavailable:
            return true
        case .failed, .canceled, .biometryLockout:
            return false
        }
    }

    /// 这个目标的终端、文件、命令（同一个目标只有一个，同一个会话与链路）。账户没了、还没授权、目标没有这几种通道时返回 nil。
    func shell(for row: Row) -> ProviderShell? {
        guard row.account.isAuthorized, availability(of: row).isReady, let client = client(for: row.account.id) else {
            return nil
        }
        let channels = ProviderShell.channels(for: row.target)
        if let shell = shells[row.id]?.shell {
            if shell.channels == channels { return shell }
            // 目标的 `features` 变了：会话要的通道不同了，换一个。
            shells[row.id] = nil
            Task { await shell.close() }
        }
        guard !channels.isEmpty else { return nil }
        let shell = ProviderShell(target: row.target, broker: client)
        shells[row.id] = (row.account.id, shell)
        return shell
    }

    /// 关掉 `keep` 说不留的那些。
    private func closeShells(keeping keep: (_ key: (account: UUID, target: String)) -> Bool) {
        for (id, entry) in shells where !keep((entry.account, entry.shell.target.id)) {
            shells[id] = nil
            Task { await entry.shell.close() }
        }
    }

    /// 给一个目标建查看器。账户没了、或还没授权时返回 nil。
    func makeViewer(for row: Row, options: ProviderStreamOptions = .init(),
                    initialGrant: ProviderSessionGrant? = nil) -> ProviderViewerModel? {
        guard row.account.isAuthorized, let client = client(for: row.account.id) else { return nil }
        return ProviderViewerModel(target: row.target, broker: client, options: options, initialGrant: initialGrant)
    }

    /// 打开一个 Provider 目标的远程桌面会话：
    /// - Mac 目标优先向 Provider 协商 `uterm-native-v1`，命中后直接复用原生 `RemoteMacClient` + `RemoteDesktopSession`
    ///   （窗口模式、声音、系统指标 HUD、原生打洞/UDP 快道、锁屏验证框）；
    /// - 若目标未运行 `uTermRemoteHost` 或 Provider 回落到 `framed-ws-v1`，复用该份凭据无感退回 `ProviderDesktopSource`；
    /// - iOS 虚拟机（`ios-vm`）直接走 `ProviderDesktopSource`。
    func openDesktopSession(rowID: String, maxWidth: Int, maxHeight: Int, pointScale: Double? = nil,
                            displayTextScale: Double = RemoteDesktopTextScale.stored(),
                            maxFrameRate: Int?, cursorImages: Bool = false,
                            adjustOptions: (@MainActor (ProviderStreamOptions) -> ProviderStreamOptions)? = nil) async -> RemoteDesktopSession? {
        guard let row = row(id: rowID), row.offers(.screen) else { return nil }
        var fallbackGrant: ProviderSessionGrant?
        if row.target.knownKind == .mac, row.account.isAuthorized, let client = client(for: row.account.id) {
            let channels: [ProviderChannelKind] = row.target.acceptsInput ? [.screen, .input] : [.screen]
            if let grant = try? await client.openSession(targetID: row.target.id, channels: channels,
                                                         transports: ProviderProtocol.transports) {
                if grant.transport == ProviderProtocol.utermNative,
                   let coordinator = ProviderNativeDesktopCoordinator(target: row.target, grant: grant, broker: client) {
                    let session = RemoteDesktopSession(client: coordinator.client, maxWidth: maxWidth,
                                                       maxHeight: maxHeight, pointScale: pointScale,
                                                       displayTextScale: displayTextScale,
                                                       maxFrameRate: maxFrameRate, cursorImages: cursorImages)
                    session.nativeLifecycle = coordinator
                    session.providerUnlock = coordinator.makeUnlockHandler()
                    return session
                }
                if grant.transport == ProviderProtocol.framedWebSocket {
                    fallbackGrant = grant
                }
            }
        }
        var consumedInitial = fallbackGrant
        return ProviderDesktopSource.session(target: row.target, maxWidth: maxWidth, maxHeight: maxHeight,
                                             maxFrameRate: maxFrameRate) { [weak self] rawOptions in
            guard let self else { return nil }
            let options = adjustOptions?(rawOptions) ?? rawOptions
            let initial = consumedInitial
            consumedInitial = nil
            return self.row(id: rowID).flatMap { self.makeViewer(for: $0, options: options, initialGrant: initial) }
        }
    }
}

/// 添加一个 Provider 的那几步，设置页照着它画。
@MainActor @Observable
final class ProviderEnrollment {
    enum Step: Equatable {
        case idle
        /// 从链接或命令行来的：先让用户看清是哪台主机，点了「添加」才联系它。
        case confirming(host: String)
        /// 正在取 `meta`、申请设备码。
        case contacting
        /// 等用户在浏览器里批准：显示核对码，给一个打开浏览器的地址。
        case awaitingApproval(userCode: String, url: URL?, host: String, name: String)
        case failed(String)
        case done
    }

    enum Outcome: Equatable {
        case added(UUID)
        case canceled
        case failed(String)
    }

    private(set) var step: Step = .idle
    /// 最近一次添加的结果，开始下一次时清掉。界面看到 `.done` 会马上把 `step` 收回 `.idle`，
    /// 在旁边等结果的（命令行）只能看这里。
    @ObservationIgnored private(set) var outcome: Outcome?
    /// 正在添加的那个地址。
    @ObservationIgnored private(set) var endpoint: ProviderEndpoint?
    @ObservationIgnored private let directory: ProviderDirectory
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var confirmed: (@MainActor () -> Void)?
    /// 换了一次添加之后，上一次的任务收尾时不能再动 `step`。
    @ObservationIgnored private var run = 0

    init(directory: ProviderDirectory) {
        self.directory = directory
    }

    var isBusy: Bool {
        switch step {
        case .confirming, .contacting, .awaitingApproval: return true
        default: return false
        }
    }

    /// 有一步要用户看着界面做：确认主机，或核对代码。
    var needsAttention: Bool {
        switch step {
        case .confirming, .awaitingApproval: return true
        default: return false
        }
    }

    /// - Parameter openBrowser: 拿到批准页的地址时调一次。
    func start(address: String, openBrowser: @escaping @MainActor (URL) -> Void) {
        guard let endpoint = ProviderEndpoint(address, allowsLoopbackHTTP: ProviderLocalState.isIsolated) else {
            step = .failed(String(localized: "地址要以 https:// 开头。"))
            return
        }
        start(endpoint: endpoint, openBrowser: openBrowser)
    }

    /// 不是用户自己在 uTerm 里填的地址（链接、命令行）：停在确认那一步，`confirm()` 之后才开始。
    ///
    /// 已经在联系 Provider、或等用户在浏览器里批准时不理：链接谁都能发，不能不经用户就把正在进行的添加取消掉
    /// （界面上那一次还在，用户取消了再点链接即可）。只是停在确认上、还没开始的那一次，换成新的。
    func ask(endpoint: ProviderEndpoint, openBrowser: @escaping @MainActor (URL) -> Void) {
        switch step {
        case .contacting, .awaitingApproval: return
        case .idle, .confirming, .done, .failed: break
        }
        cancel()
        outcome = nil
        self.endpoint = endpoint
        step = .confirming(host: endpoint.host)
        confirmed = { [weak self] in self?.start(endpoint: endpoint, openBrowser: openBrowser) }
    }

    func confirm() {
        guard case .confirming = step, let confirmed else { return }
        confirmed()
    }

    func start(endpoint: ProviderEndpoint, openBrowser: @escaping @MainActor (URL) -> Void) {
        task?.cancel()
        confirmed = nil
        outcome = nil
        self.endpoint = endpoint
        run += 1
        let run = run
        step = .contacting
        task = Task { [directory] in
            do {
                let authorization = try await directory.begin(endpoint: endpoint,
                                                              reauthorizing: directory.account(for: endpoint))
                try Task.checkCancellation()
                guard run == self.run else { return }
                let url = authorization.grant.verificationURL
                self.step = .awaitingApproval(userCode: authorization.grant.userCode, url: url, host: endpoint.host,
                                              name: authorization.meta.name)
                if let url { openBrowser(url) }
                let account = try await directory.finish(authorization)
                self.settle(run, .done, .added(account.id))
            } catch is CancellationError {
                self.settle(run, .idle, .canceled)
            } catch ProviderError.canceled {
                self.settle(run, .idle, .canceled)
            } catch {
                let message = ProviderCopy.error(error)
                self.settle(run, .failed(message), .failed(message))
            }
        }
    }

    private func settle(_ run: Int, _ step: Step, _ outcome: Outcome) {
        guard run == self.run else { return }
        self.outcome = outcome
        self.step = step
    }

    func cancel() {
        if isBusy { outcome = .canceled }
        run += 1
        confirmed = nil
        task?.cancel()
        task = nil
        step = .idle
    }

    func reset() {
        if !isBusy { step = .idle }
    }
}
