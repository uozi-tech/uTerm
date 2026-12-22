#if canImport(AppKit)
import AppKit
#endif
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif
import UIPSecKit
import USSHKit

/// 主机列表头像角标用的「服务器在线吗」：对 `host:port` 做一次裸 TCP 握手，握上即在线。
///
/// 两端（macOS 欢迎页列表 / iOS 主机页）共用。设计约束：
///
/// - **只探可见行**：行用 `.task { await monitor.watch(key) }` 登记，滚出屏幕 task 被取消即注销。
///   排队中的探测出队时若已没人看，直接跳过 —— 2000 台的列表快速滚过去不会排出 2000 次握手。
/// - **频率很低**：可见期间每 `refreshInterval`（5 分钟）重探一次；重新出现时结果比
///   `staleAfter`（2 分钟）旧才补探。sshd 会把「握手后立刻断开」记成一条 preauth 日志，
///   fail2ban 的 aggressive / ddos 模式会数这类日志（默认 10 分钟内 5 次封 IP）。
///   别把间隔调到分钟级以下。
/// - **不登录、不发 SSH 标识**：只证明端口开着，不碰认证，也就不会累计认证失败。
/// - **按端点去重**：多个主机指向同一 `host:port` 共用一个结果、一次探测。
/// - **走跳板机的主机不探**：内网地址从本机直连没有意义，角标保持「未知」。
/// - **经前置 VPN 的主机经隧道探**：握手走那条 VPN 的隧道（没建就先建，探完空闲 30 秒自己断开，
///   同 `VPNConnector.idleTimeout`）。所以列表开着时，可见的 VPN 主机每 5 分钟会让 uTerm 登录一次网关。
/// - **从后台回来 / 睡醒后尽快改对**：先丢掉没人用的 VPN 隧道（多半已经死了），等网络稳定再把可见行里离线的、
///   陈旧的重探一遍，不等下一个 5 分钟。
/// - **真连上了就是在线**：SSH 连接成功直接回写（`connectionSucceeded`），不必等下一次探测。
/// - **每行只观察自己的那一格**：状态挂在每个端点自己的 `@Observable` 对象上，
///   一台主机状态变了只让那一行重求 body，不会让整屏可见行一起失效。
@MainActor
@Observable
final class HostReachabilityEntry {
    enum Status: Equatable, Sendable {
        /// 还没探过 / 走跳板机 / 探测被关闭。
        case unknown
        case online
        case offline
    }

    fileprivate(set) var status: Status = .unknown
    @ObservationIgnored fileprivate var lastProbe: Date?
    @ObservationIgnored fileprivate var watchers = 0
    @ObservationIgnored fileprivate var queued = false
    /// 排队或探测途中 App 从后台回来了：这一次的失败可能只是网络还没恢复，探完要是离线就再探一次。
    @ObservationIgnored fileprivate var recheckIfOffline = false
    /// 最近一次真连上的时刻：比它早开始的探测失败了不算数。
    @ObservationIgnored fileprivate var lastConnected: Date?
}

nonisolated struct HostEndpointKey: Hashable, Sendable {
    let host: String
    let port: Int
    /// 经这个前置 VPN 的隧道探（nil = 本机直接探）。同一个地址经不同 VPN 是不同的端点。
    let vpn: VPNSnapshot?

    /// 走跳板机、地址为空、或引用的 VPN 不存在（删了 / 还没从 iCloud 同步过来）→ nil（不探）。
    @MainActor
    init?(_ profile: ServerProfile) {
        let host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        // 经跳板机的主机，本机直接探测的结果不说明问题（地址只在跳板机那边可达）。
        guard profile.jumpHost == nil, !host.isEmpty, (1...65535).contains(profile.port) else { return nil }
        var vpn: VPNSnapshot?
        if profile.vpnID != nil {
            guard let snapshot = VPNSnapshot.forHost(profile) else { return nil }
            vpn = snapshot
        }
        self.init(host: host.lowercased(), port: profile.port, vpn: vpn)
    }

    /// 建连时的快照 → 端点，和同一台主机的列表行是同一个键。经跳板机 → nil。
    init?(_ snapshot: SSHConnection.ProfileSnapshot) {
        guard snapshot.jumpHost == nil else { return nil }
        self.init(host: snapshot.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  port: snapshot.port, vpn: snapshot.vpn)
    }

    init(host: String, port: Int, vpn: VPNSnapshot? = nil) {
        self.host = host
        self.port = port
        self.vpn = vpn
    }
}

/// 经 VPN 隧道握一次手。复用的旧隧道可能已经死了（App 挂起过、换过网络），而存活检测要一分多钟才发现，
/// 所以复用隧道失败时换一条新的再试一次，仍失败才算离线。
nonisolated struct VPNReachabilityProbe: Sendable {
    /// 握一次手；失败抛原因。
    let dial: @Sendable () async throws -> Void
    /// 现在有没有建好的隧道（有 = 接下来是复用）。
    let hasTunnel: @Sendable () async -> Bool
    /// 没有连接在用就关掉隧道；`true` = 下次拨号会新建。
    let dropIdleTunnel: @Sendable () async -> Bool
    let log: @Sendable (String) -> Void

    func run() async -> Bool {
        let reused = await hasTunnel()
        do {
            try await dial()
            return true
        } catch {
            log("经 VPN 探测失败（\(reused ? "复用隧道" : "新建隧道")）：\(FriendlyError.describe(error))")
            // 对端回了 RST：路是通的，只是端口没人听，换隧道也一样。有连接在用的隧道不动，免得断掉用户的终端。
            if (error as? LwIPError)?.isConnectionReset == true { return false }
            guard reused, await dropIdleTunnel() else { return false }
        }
        do {
            try await dial()
            return true
        } catch {
            log("换新隧道后仍失败：\(FriendlyError.describe(error))")
            return false
        }
    }
}

@MainActor
final class HostReachabilityMonitor {
    typealias Probe = @Sendable (HostEndpointKey) async -> Bool

    /// 正式进程用的实例。XCTest 宿主里不发真实握手（列表探针 / 快照用例会挂几十上百行假主机）。
    static let shared: HostReachabilityMonitor = {
        let monitor = HostReachabilityMonitor(probe: TestHostEnvironment.isActive ? nil : tcpProbe)
        monitor.observeResume()
        return monitor
    }()

    /// 裸 TCP 握手，4 秒内握上即在线。不发 SSH 标识、不登录。经 VPN 的主机经隧道握手（建隧道另算时间）。
    nonisolated static func tcpProbe(_ key: HostEndpointKey) async -> Bool {
        guard let vpn = key.vpn else {
            return await ConnectProbe.tcpConnect(host: key.host, port: key.port, timeout: .seconds(4)) != nil
        }
        let dialer = VPNConnector.firstHop(for: vpn).dialer
        return await VPNReachabilityProbe(
            dial: { close(try await dialer.dial(host: key.host, port: key.port, timeout: .seconds(4))) },
            hasTunnel: { await IPSecTunnelRegistry.shared.hasEstablishedTunnel(key: vpn.tunnelKey) },
            dropIdleTunnel: { await IPSecTunnelRegistry.shared.closeIfIdle(key: vpn.tunnelKey) },
            log: { message in AppLogger.warn("\(vpn.name) → \(key.host):\(key.port) \(message)", category: "reachability") }
        ).run()
    }

    let refreshInterval: Duration
    let staleAfter: TimeInterval
    let maxConcurrent: Int

    private let probe: Probe?
    private let allowsProbe: (HostEndpointKey) -> Bool
    private let now: () -> Date
    private var entries: [HostEndpointKey: HostReachabilityEntry] = [:]
    private var pending: [HostEndpointKey] = []
    private var running = 0
    private var pendingResume: Task<Void, Never>?

    init(probe: Probe?,
         refreshInterval: Duration = .seconds(300),
         staleAfter: TimeInterval = 120,
         maxConcurrent: Int = 6,
         now: @escaping () -> Date = Date.init,
         allowsProbe: @escaping (HostEndpointKey) -> Bool = {
             // 经 VPN 时本机连的是 VPN 服务器，局域网授权看它而不是隧道里的内网地址。
             LocalNetworkUse.allowsBackgroundProbe(host: $0.vpn?.server ?? $0.host)
         }) {
        self.probe = probe
        self.allowsProbe = allowsProbe
        self.refreshInterval = refreshInterval
        self.staleAfter = staleAfter
        self.maxConcurrent = maxConcurrent
        self.now = now
    }

    /// 取（必要时建）某端点的状态格。只读、不触发探测，可以在 body 里调。
    func entry(for key: HostEndpointKey) -> HostReachabilityEntry {
        if let entry = entries[key] { return entry }
        let entry = HostReachabilityEntry()
        entries[key] = entry
        return entry
    }

    /// 某主机当前的在线状态格；跳板机主机 / 空地址 / 引用的 VPN 不存在返回 nil。
    func entry(for profile: ServerProfile) -> HostReachabilityEntry? {
        HostEndpointKey(profile).map(entry(for:))
    }

    /// 行可见期间挂着：登记观察者、按需探测、每 `refreshInterval` 重探；task 取消即注销。
    func watch(_ key: HostEndpointKey) async {
        let entry = entry(for: key)
        entry.watchers += 1
        defer { entry.watchers -= 1 }
        enqueueIfStale(key, entry: entry, maxAge: staleAfter)
        while !Task.isCancelled {
            // 每一行各自一个 5 分钟的定时器，各行出现的时刻不同，准点触发就是一行一次单独唤醒、一次单独的射频
            // 起落。给 10% 的余量，系统能把相近的几行并成一次唤醒；重探本来就只求「几分钟内」新鲜。
            try? await Task.sleep(for: refreshInterval, tolerance: refreshInterval / 10)
            if Task.isCancelled { break }
            // 周期重探：只要上一次不是刚刚（别的行同端点刚探过）就再探。
            enqueueIfStale(key, entry: entry, maxAge: refreshInterval / .seconds(1) * 0.5)
        }
    }

    /// 刚和这台主机真连上了：直接标在线，正在途中的探测再失败也不改回去。
    func connectionSucceeded(_ key: HostEndpointKey) {
        let entry = entry(for: key)
        let moment = now()
        entry.lastConnected = moment
        entry.lastProbe = moment
        if entry.status != .online { entry.status = .online }
    }

    /// 建连代码（任意隔离域）用：连上了就告诉 `shared`。经跳板机的不记（本来就不显示圆点）。
    nonisolated static func noteConnected(_ profile: SSHConnection.ProfileSnapshot) async {
        guard let key = HostEndpointKey(profile) else { return }
        await MainActor.run { shared.connectionSucceeded(key) }
    }

    /// 重探可见行：离线的一律再探，其余只补陈旧的（在线的主机不因为来回切 App 多挨握手）。
    func refreshVisible() {
        for (key, entry) in entries where entry.watchers > 0 {
            if entry.queued { entry.recheckIfOffline = true }
            enqueueIfStale(key, entry: entry, maxAge: entry.status == .offline ? 0 : staleAfter)
        }
    }

    /// App 从后台回来 / Mac 睡醒：立刻丢掉没人用的 VPN 隧道，等网络稳定 `settleDelay` 后重探可见行。
    func resumed(settleDelay: Duration = .seconds(3),
                 dropIdleTunnels: @escaping @Sendable () async -> Void = {
                     await IPSecTunnelRegistry.shared.closeIdleTunnels()
                 }) {
        guard pendingResume == nil else { return }
        pendingResume = Task { [weak self] in
            await dropIdleTunnels()
            try? await Task.sleep(for: settleDelay)
            guard let self else { return }
            pendingResume = nil
            refreshVisible()
        }
    }

    private func observeResume() {
        #if canImport(AppKit)
        let center = NSWorkspace.shared.notificationCenter
        let name = NSWorkspace.didWakeNotification
        #else
        let center = NotificationCenter.default
        let name = UIApplication.willEnterForegroundNotification
        #endif
        // 只有 `shared` 会挂，和进程同寿命，不用撤。
        _ = center.addObserver(forName: name, object: nil, queue: nil) { @Sendable [weak self] _ in
            Task { @MainActor in self?.resumed() }
        }
    }

    private func enqueueIfStale(_ key: HostEndpointKey, entry: HostReachabilityEntry, maxAge: TimeInterval) {
        guard probe != nil, !entry.queued else { return }
        // iOS：用户还没用过本地网络时不碰局域网地址，否则首启一出主机列表就弹「本地网络」授权。
        // 下一轮周期重探（或行重新出现）时再看。
        guard allowsProbe(key) else { return }
        if let last = entry.lastProbe, now().timeIntervalSince(last) < maxAge { return }
        entry.queued = true
        pending.append(key)
        drain()
    }

    private func drain() {
        guard let probe else { return }
        while running < maxConcurrent, !pending.isEmpty {
            let key = pending.removeFirst()
            guard let entry = entries[key] else { continue }
            // 排队期间滚出屏幕了：不探，下次出现时按陈旧度重新入队。
            guard entry.watchers > 0 else {
                entry.queued = false
                entry.recheckIfOffline = false
                continue
            }
            running += 1
            let started = now()
            Task {
                let reachable = await probe(key)
                // 探测途中真连上了：以那次为准。
                let connectedMeanwhile = entry.lastConnected.map { $0 >= started } ?? false
                entry.status = reachable || connectedMeanwhile ? .online : .offline
                entry.lastProbe = now()
                entry.queued = false
                running -= 1
                let recheck = entry.recheckIfOffline && entry.status == .offline
                entry.recheckIfOffline = false
                if recheck { enqueueIfStale(key, entry: entry, maxAge: 0) }
                drain()
            }
        }
    }
}
