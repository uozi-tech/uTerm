import Darwin
import Foundation
import Observation

/// 发命令的是谁：从 `utermctl` 的对端进程往上找到的第一个「真正的程序」（跳过 shell、`utermctl` 本身与脚本解释器）。
/// 授权绑定到它的 pid + 启动时刻：它退出了授权就结束；换了一个程序来，就当新的调用方重新问。
nonisolated struct ControlScreenCaller: Equatable, Sendable {
    var pid: Int32
    /// 可执行文件名（`claude`、`Terminal`）。给人看的面板与指示条用它。
    var name: String
    /// 进程的启动时刻（微秒）：pid 会被复用，靠它认出是不是同一个进程。
    var startTime: UInt64
    /// 调用方自称的名字（`--agent` / `UTERM_AGENT_NAME`），只作参考。
    var claimedName: String?
}

/// 进程表里的一行。
nonisolated struct ControlProcessRecord: Equatable, Sendable {
    var pid: Int32
    var parent: Int32
    var name: String
    var startTime: UInt64
}

nonisolated enum ControlScreenCallerResolver {
    /// 透明的一层：shell、登录、`utermctl` 与脚本解释器（`utermctl` 是 Python 脚本，Claude Code 可能跑在 node 上）。
    static let transparent: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "xonsh", "elvish",
        "login", "env", "sudo", "su", "nohup", "timeout", "script", "tmux", "screen",
        "utermctl", "python", "python3", "node", "bun", "deno", "ruby", "perl",
    ]

    /// `python3.12`、`Python`、`-zsh`（登录 shell）都算透明。
    static func isTransparent(_ name: String) -> Bool {
        var lower = name.lowercased()
        if lower.hasPrefix("-") { lower.removeFirst() }
        if transparent.contains(lower) { return true }
        return lower.hasPrefix("python") || lower.hasPrefix("node")
    }

    /// 从 `pid`（`utermctl` 那个进程）往上找。全是透明的就取最靠上的那个透明进程（launchd 不算）。
    static func resolve(pid: Int32, claimedName: String?, lookup: (Int32) -> ControlProcessRecord?) -> ControlScreenCaller? {
        var current = lookup(pid)
        var fallback: ControlProcessRecord?
        var seen: Set<Int32> = []
        while let record = current, record.pid > 1, !seen.contains(record.pid) {
            seen.insert(record.pid)
            if !isTransparent(record.name) {
                return ControlScreenCaller(pid: record.pid, name: record.name, startTime: record.startTime,
                                           claimedName: claimedName)
            }
            fallback = record
            current = lookup(record.parent)
        }
        return fallback.map {
            ControlScreenCaller(pid: $0.pid, name: $0.name, startTime: $0.startTime, claimedName: claimedName)
        }
    }

    /// 给人看的程序名：可执行文件名，去掉 `.exe`（npm 装的 Claude Code 的原生程序就叫 `claude.exe`）。
    static func executableName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        guard name.count > 4, name.lowercased().hasSuffix(".exe") else { return name }
        return String(name.dropLast(4))
    }

    /// 读真实的进程表（沙盒里也读得到同一用户的进程）。
    static func liveRecord(_ pid: Int32) -> ControlProcessRecord? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        var name = ""
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            name = executableName(path)
        }
        if name.isEmpty {
            // 沙盒里常读不到别的进程的路径（2026-12-08 真机：Claude Code 就是），退回内核记的进程名，它同样带 `.exe`。
            name = executableName(withUnsafeBytes(of: info.pbi_comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            })
        }
        return ControlProcessRecord(pid: pid, parent: Int32(info.pbi_ppid), name: name,
                                    startTime: UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec))
    }
}

/// 命令行操作配对过的 Mac 的屏幕（`mac screen` / `mac click` …）的授权：每次会话由坐在这台 Mac 前的人点一次「允许」。
///
/// 没有设置开关、没有「总是允许」。授权只在内存里（不落盘、不进 iCloud），键是被控 Mac 的设备 ID，绑定批准时的调用方
/// 进程。结束条件（任一）：15 分钟没有屏幕请求、`mac release`、两头指示条上点了「停止」、调用方进程退出、uTerm 退出。
/// 结束后再来的请求重新问。同一台 Mac 同时有几个请求在等时只问一次，批复对它们一起生效。
///
/// 授权之外还有一种待批：那台 Mac 屏上有系统授权框（`consent_prompt`）时，程序的每一个输入动作都要人再确认一次
/// （`confirm`）。和开会话的授权排同一个队列、用同一个面板；确认只放行那一个动作，不记下来、不放宽后面的动作。
///
/// 面板（`ControlScreenGrantPanel`）只是显示 `pending` 的视图，点「允许 / 拒绝」调 `respond`；测试里直接调 `respond`。
/// 别给命令行加任何能代替这一下点击的参数或动作。
@MainActor
@Observable
final class ControlScreenGrants {
    static let idleLimit: TimeInterval = 15 * 60
    static let approvalTimeout: Duration = .seconds(90)

    struct Grant: Equatable, Identifiable {
        /// 被控 Mac 的 id（`ControlMacSession.id`）。
        let id: String
        let macName: String
        let caller: ControlScreenCaller
        let approvedAt: Date
        var lastUsed: Date
    }

    /// 等人批的一次请求。
    struct Request: Equatable, Identifiable {
        enum Kind: Equatable {
            /// 开会话：允许这个程序查看并操作那台 Mac 的屏幕。
            case session
            /// 屏上有系统授权框：确认这一个动作。`action` 是给人看的动作描述，`image` 是那块框的截图（截不到为 nil）。
            case consent(action: String, image: Data?)
        }

        let id: UUID
        let macID: String
        let macName: String
        let caller: ControlScreenCaller
        var kind: Kind = .session
    }

    /// 确认系统授权框上的一个动作的结果（拒绝、超时抛错）。
    enum ConsentOutcome: Equatable {
        case allowed
        /// 等的时候授权结束了（停止、放掉、调用方退出……）。
        case ended(EndReason)
    }

    /// 一次请求的批复。
    private enum Decision {
        case allow, deny, timeout
        case ended(EndReason)
    }

    enum EndReason: Equatable {
        case idle
        case released
        /// 这台 Mac 上的指示条点了停止。
        case stoppedHere
        /// 被控 Mac 上点了停止。
        case stoppedOnMac
        case callerGone
    }

    private(set) var grants: [String: Grant] = [:]
    /// 排着队等批的请求；面板只显示第一个。
    private(set) var requests: [Request] = []
    var pending: Request? { requests.first }

    /// 一份授权结束了：命令行这头关掉那台 Mac 的屏幕会话。
    @ObservationIgnored var onEnded: (@MainActor (_ macID: String, _ reason: EndReason) -> Void)?
    /// 人点的是「允许并观看」：授权生效后在本机打开那台 Mac 的屏幕窗口，从旁观起步（`RemoteDesktopWatchRouter.watch`）。
    @ObservationIgnored var onWatch: (@MainActor (_ macID: String) -> Void)?
    /// 一份授权结束了（任何原因）：还在旁观的那扇屏幕窗口随之关掉（`RemoteDesktopWatchRouter.grantEnded`）。
    @ObservationIgnored var onWatchEnded: (@MainActor (_ macID: String) -> Void)?
    /// 点「允许」之前要过的一关：uTerm 锁着（应用锁）时先解锁。返回 false 不放行。
    @ObservationIgnored var confirmUnlocked: @MainActor () async -> Bool = { true }
    /// 进程表（测试换成假的）。
    @ObservationIgnored var processLookup: @Sendable (Int32) -> ControlProcessRecord? = ControlScreenCallerResolver.liveRecord
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var approvalTimeout: Duration = ControlScreenGrants.approvalTimeout
    @ObservationIgnored private var waiters: [UUID: [CheckedContinuation<Decision, Never>]] = [:]
    @ObservationIgnored private var reaper: Task<Void, Never>?

    init() {}

    /// 找出调用方（`peerPID` 是 `utermctl` 进程）。读不到进程表时退回只认 pid。
    func caller(peerPID: Int32?, claimedName: String?) -> ControlScreenCaller {
        let claimed = claimedName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let peerPID, let found = ControlScreenCallerResolver.resolve(pid: peerPID, claimedName: claimed, lookup: processLookup) {
            return found
        }
        return ControlScreenCaller(pid: peerPID ?? 0, name: String(localized: "未知程序"), startTime: 0, claimedName: claimed)
    }

    /// 这台 Mac 对这个调用方有没有有效的授权；没有就问人、等批复。批了返回授权，拒绝 / 超时抛对应的错误码。
    func authorize(macID: String, macName: String, caller: ControlScreenCaller) async throws(ControlFailure) -> Grant {
        while true {
            expireStale()
            // 换了调用方：旧的授权不给它用，重新问；批了就换成新的调用方。
            if let grant = grants[macID], grant.caller.pid == caller.pid, grant.caller.startTime == caller.startTime {
                touch(macID)
                return grants[macID] ?? grant
            }
            let request: Request
            if let waiting = requests.first(where: { $0.macID == macID && $0.kind == .session }) {
                request = waiting
            } else {
                request = Request(id: UUID(), macID: macID, macName: macName, caller: caller)
                requests.append(request)
                startTimeout(for: request)
                AppLogger.notice("命令行：\(caller.name)（进程 \(caller.pid)）要操作「\(macName)」的屏幕，等用户允许",
                                 category: "control")
            }
            ControlRequestContext.current?.postNotice(ControlNotice.awaitingApproval)
            let decision = await waitWithHeartbeat(for: request.id)
            switch decision {
            case .allow:
                // 批的是同一个调用方就放行；等的是别人的请求（另一个程序先来的），回头再看一遍。
                if let grant = grants[macID], grant.caller.pid == caller.pid, grant.caller.startTime == caller.startTime {
                    return grant
                }
                continue
            case .deny, .ended:
                if request.caller.pid != caller.pid || request.caller.startTime != caller.startTime { continue }
                throw ControlFailure(code: .authorization_denied,
                                     message: String(localized: "用户在 uTerm 里拒绝了「\(caller.name)」操作「\(macName)」的屏幕。不要自动重试，先问用户"))
            case .timeout:
                throw ControlFailure(code: .authorization_timeout,
                                     message: String(localized: "等了 90 秒，没有人在 uTerm 里允许操作「\(macName)」的屏幕。请用户回到这台 Mac 前，再试一次"))
            }
        }
    }

    /// 那台 Mac 屏上有系统授权框：程序的这一个动作（`action` 是给人看的描述）先问人。批了返回 `.allowed`，只放行这一次；
    /// 拒绝抛 `consent_denied`，90 秒没人点抛 `authorization_timeout`；等的时候授权结束了返回 `.ended`。
    /// 每次都新开一条请求，不和别的请求合并，也不记住批复。
    func confirm(macID: String, macName: String, caller: ControlScreenCaller, action: String,
                 image: Data?) async throws(ControlFailure) -> ConsentOutcome {
        let request = Request(id: UUID(), macID: macID, macName: macName, caller: caller,
                              kind: .consent(action: action, image: image))
        requests.append(request)
        startTimeout(for: request)
        AppLogger.notice("命令行：「\(macName)」屏上有系统授权框，\(caller.name)（进程 \(caller.pid)）的动作等用户确认",
                         category: "control")
        ControlRequestContext.current?.postNotice(ControlNotice.awaitingConsent)
        switch await waitWithHeartbeat(for: request.id) {
        case .allow:
            return .allowed
        case .ended(let reason):
            return .ended(reason)
        case .deny:
            throw ControlFailure(code: .consent_denied,
                                 message: String(localized: "「\(macName)」屏上有系统授权框，用户在 uTerm 里拒绝了「\(caller.name)」这次操作。不要自动重试，先问用户"))
        case .timeout:
            throw ControlFailure(code: .authorization_timeout,
                                 message: String(localized: "「\(macName)」屏上有系统授权框，等了 90 秒没有人在 uTerm 里确认这次操作。请用户回到这台 Mac 前，再试一次"))
        }
    }

    /// 人点了「允许」「允许并观看」或「拒绝」。只有人能调到这里（面板、测试）。`watch`（「允许并观看」）只对开会话的
    /// 授权有效：批了之后在本机打开那台 Mac 的屏幕窗口旁观；确认系统授权框上的动作不看它。
    func respond(_ id: UUID, allow: Bool, watch: Bool = false) async {
        guard let request = requests.first(where: { $0.id == id }) else { return }
        if allow, case .consent = request.kind {
            guard await confirmUnlocked() else { return }
            guard requests.contains(where: { $0.id == id }) else { return }
            AppLogger.notice("命令行：用户确认 \(request.caller.name) 在「\(request.macName)」的系统授权框上做这一次操作",
                             category: "control")
            resolve(id, .allow)
            return
        }
        if allow {
            guard await confirmUnlocked() else { return }
            // 解锁的这会儿请求可能已经超时被收走了。
            guard requests.contains(where: { $0.id == id }) else { return }
            let stamp = now()
            if let previous = grants[request.macID], previous.caller != request.caller {
                end(request.macID, reason: .callerGone)
            }
            grants[request.macID] = Grant(id: request.macID, macName: request.macName, caller: request.caller,
                                          approvedAt: stamp, lastUsed: stamp)
            AppLogger.notice("命令行：用户允许 \(request.caller.name)（进程 \(request.caller.pid)）操作「\(request.macName)」的屏幕"
                             + (watch ? "，并在本机旁观" : ""), category: "control")
            startReaper()
            if watch { onWatch?(request.macID) }
        } else {
            AppLogger.notice("命令行：用户拒绝 \(request.caller.name) 操作「\(request.macName)」的屏幕", category: "control")
        }
        resolve(id, allow ? .allow : .deny)
    }

    /// 又用了一次（截图、动作）：重新算 15 分钟。
    func touch(_ macID: String) {
        grants[macID]?.lastUsed = now()
    }

    /// 结束一份授权（`mac release`、指示条上的停止、被控端停止、调用方退出、闲太久）。
    func end(_ macID: String, reason: EndReason) {
        guard let grant = grants.removeValue(forKey: macID) else { return }
        AppLogger.notice("命令行：\(grant.caller.name) 对「\(grant.macName)」的屏幕授权结束（\(String(describing: reason))）",
                         category: "control")
        // 授权都没了，还在等确认的动作作废（面板一起收起）。
        for request in requests where request.macID == macID {
            if case .consent = request.kind { resolve(request.id, .ended(reason)) }
        }
        onEnded?(macID, reason)
        onWatchEnded?(macID)
        if grants.isEmpty {
            reaper?.cancel()
            reaper = nil
        }
    }

    func endAll(reason: EndReason) {
        for id in Array(grants.keys) { end(id, reason: reason) }
    }

    /// 闲太久的、调用方已经退出的授权收掉。
    func expireStale() {
        let stamp = now()
        for (id, grant) in grants {
            if stamp.timeIntervalSince(grant.lastUsed) >= Self.idleLimit {
                end(id, reason: .idle)
            } else if grant.caller.startTime != 0, processLookup(grant.caller.pid)?.startTime != grant.caller.startTime {
                end(id, reason: .callerGone)
            }
        }
    }

    private func wait(for id: UUID) async -> Decision {
        await withCheckedContinuation { continuation in
            waiters[id, default: []].append(continuation)
        }
    }

    /// 等的这段时间命令行接口按静默判超时（120 秒）：隔一会儿打一个点，告诉它还在等。
    private func waitWithHeartbeat(for id: UUID) async -> Decision {
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                IOActivity.touch()
            }
        }
        defer { ticker.cancel() }
        return await wait(for: id)
    }

    private func resolve(_ id: UUID, _ decision: Decision) {
        requests.removeAll { $0.id == id }
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: decision) }
    }

    private func startTimeout(for request: Request) {
        let timeout = approvalTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, self.requests.contains(where: { $0.id == request.id }) else { return }
            AppLogger.notice("命令行：操作「\(request.macName)」屏幕的请求 90 秒没人批，作废", category: "control")
            self.resolve(request.id, .timeout)
        }
    }

    private func startReaper() {
        guard reaper == nil else { return }
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                self.expireStale()
            }
        }
    }
}

/// 命令行在等结果期间先收到的提示行（`{"event":"notice","notice":…}`）。
nonisolated enum ControlNotice {
    /// 在等用户在 uTerm 里允许操作屏幕。
    static let awaitingApproval = "awaiting_approval"
    /// 那台 Mac 屏上有系统授权框：在等用户在 uTerm 里确认这一个动作。
    static let awaitingConsent = "awaiting_consent"
    /// 在等用户在 uTerm 里确认要不要添加这个 Provider。
    static let awaitingProviderConfirm = "awaiting_provider_confirm"
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
