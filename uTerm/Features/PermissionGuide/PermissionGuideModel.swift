import Foundation
import Observation

/// 授权引导窗口的标识，以及「启动时自动弹一次」的判定。
nonisolated enum PermissionGuideWindow {
    static let id = "permission-guide"
    /// 引导内容的版本。以后加了新的授权项就 +1，升级上来的用户会再看到一次。
    static let revision = 2
    static let presentedRevisionKey = DefaultsKey.permissionGuidePresentedRevision

    /// 后台启动（CLI 按需唤起、登录项）不弹：那时用户不在看屏幕，等下次正常打开再说。
    static func shouldPresentAtLaunch(presentedRevision: Int, startsHidden: Bool, isTestHost: Bool) -> Bool {
        !startsHidden && !isTestHost && presentedRevision < revision
    }
}

enum PermissionKind: CaseIterable, Identifiable {
    /// `control`：键盘与鼠标。系统里的名称随版本变，见 `SystemControlPermission`。
    case notifications, localNetwork, screenCapture, control

    var id: Self { self }

    /// 只有开了远程控制才需要的几项。
    var isForRemoteControl: Bool { self == .screenCapture || self == .control }
}

enum PermissionStatus: Equatable {
    case checking
    /// 还没问过。只有通知分得清这一态，其余几项系统不告诉我们。
    case notAsked
    case granted
    /// 拒绝过，或系统还在等用户去设置里打开。
    case notGranted
    /// 只授权了部分 App，控制不了整台 Mac（macOS 27.3 起）。
    case partial
}

/// 引导窗口依赖的系统能力。生产用 `live`，测试换成假的。
///
/// 几项查询都是 async：每次都要同步等 tccd 15–40 ms，`live` 把它们放到后台线程，窗口打开和切回前台时主线程不卡。
struct PermissionGuideEnvironment {
    /// 这台 Mac 的系统怎么给「控制」授权。
    var controlPermission: SystemControlPermission
    var notificationStatus: @MainActor () async -> PermissionStatus
    var requestNotifications: @MainActor () async -> Void
    /// 被控端（远控进程，没有时是 uTerm 自己）的屏幕录制与控制授权。远控进程还没起来时为 nil。
    var hostPermissions: @MainActor () async -> RemoteHostAgentPermissions?
    var requestScreenCapture: @MainActor () async -> Void
    /// 以被控端的身份申请控制授权。远控进程起不来时回 false，不改用 uTerm 的身份申请：给错了还得再授权一次。
    var requestControl: @MainActor () async -> Bool
    /// 重启远控进程，让它重新读授权。
    var restartHost: @MainActor () async -> RemoteHostAgentBridge.PermissionRestart
    /// 开始观察本地网络授权，返回停止观察的闭包。
    var observeLocalNetwork: @MainActor (_ update: @escaping @MainActor (PermissionStatus) -> Void) -> @MainActor () -> Void
    var openSettings: @MainActor (PermissionKind) -> Void
    var relaunch: @MainActor () -> Void
}

@MainActor
@Observable
final class PermissionGuideModel {
    private(set) var statuses: [PermissionKind: PermissionStatus] = [:]
    /// 这次运行里点过「去授权」、还没给成的。
    private(set) var pending: Set<PermissionKind> = []
    /// 远控打开着、也允许远程桌面：这时才需要（也才查）屏幕录制与控制授权。
    private(set) var needsRemotePermissions = false
    /// 最近一次为重读授权而重启远控进程的结果。
    private(set) var lastRestart: RemoteHostAgentBridge.PermissionRestart?
    /// 远控进程没起来，控制授权没申请成。
    private(set) var hostUnavailable = false

    @ObservationIgnored private let environment: PermissionGuideEnvironment
    @ObservationIgnored private var stopObservingLocalNetwork: (@MainActor () -> Void)?
    /// 切回前台、轮询和点按钮都会触发刷新，可能叠在一起；只认最后一次发起的结果。
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var isRestartingHost = false

    init(environment: PermissionGuideEnvironment) {
        self.environment = environment
    }

    var controlPermission: SystemControlPermission { environment.controlPermission }

    var visibleKinds: [PermissionKind] {
        PermissionKind.allCases.filter { needsRemotePermissions || !$0.isForRemoteControl }
    }

    /// 确实没给的（检测中的不算）。
    var missingKinds: [PermissionKind] {
        visibleKinds.filter { ![.granted, .checking].contains(status(of: $0)) }
    }

    /// 在等用户去系统设置里打开，行里展开步骤。只授权了部分 App 的一进来就算：用户要做的事已经很明确。
    func isWaiting(for kind: PermissionKind) -> Bool {
        status(of: kind) == .partial || pending.contains(kind) && status(of: kind) != .granted
    }

    /// 要不要给「重新启动 uTerm」这条退路：切回来之后先自动重启远控进程重读授权，还是没变才给。
    ///
    /// 旧值只缓存在单个进程里，换一个新的远控进程通常就够了，用不着重启整个 uTerm（15.7.7、26.6.2、27.3
    /// 实测，2026-12-25；27.0–27.2 没有真的授权过，所以留着这条）。有了更新过的远控进程仍查不到，多半是用户还没打开开关，
    /// 27.3 起不再给；更早的系统照给。远控进程重启不了时（远控在 App 里跑、进程没起来）各版本都给，
    /// 只有 27.3 起的控制授权例外：它即时生效。
    func offersRelaunch(for kind: PermissionKind) -> Bool {
        guard isWaiting(for: kind), kind.isForRemoteControl, !isAlwaysLive(kind) else { return false }
        switch lastRestart {
        case .unavailable: return true
        case .restarted: return !controlPermission.takesEffectImmediately
        case .busy, .tooSoon, nil: return false
        }
    }

    /// 有设备正连着，没敢重启远控进程：断开后才能更新状态。
    func isHeldByConnectedDevice(_ kind: PermissionKind) -> Bool {
        isWaiting(for: kind) && lastRestart == .busy && !isAlwaysLive(kind)
    }

    func status(of kind: PermissionKind) -> PermissionStatus {
        statuses[kind] ?? .checking
    }

    func start() {
        if stopObservingLocalNetwork == nil {
            stopObservingLocalNetwork = environment.observeLocalNetwork { [weak self] status in
                self?.set(.localNetwork, status)
            }
        }
        Task { await refresh() }
    }

    func stop() {
        stopObservingLocalNetwork?()
        stopObservingLocalNetwork = nil
    }

    /// 远控开关变了。关掉时把那两项收起来，状态作废（下次打开重新查）。
    func setNeedsRemotePermissions(_ needed: Bool) async {
        guard needed != needsRemotePermissions else { return }
        needsRemotePermissions = needed
        lastRestart = nil
        hostUnavailable = false
        for kind in PermissionKind.allCases where kind.isForRemoteControl {
            statuses[kind] = nil
            pending.remove(kind)
        }
        await refresh()
    }

    /// 本地网络由观察者实时推送，这里不碰。
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        async let notifications = environment.notificationStatus()
        let host = needsRemotePermissions ? await environment.hostPermissions() : nil
        let notificationStatus = await notifications
        guard generation == refreshGeneration else { return }
        set(.notifications, notificationStatus)
        guard needsRemotePermissions, let host else { return }
        set(.screenCapture, host.screenCapture ? .granted : .notGranted)
        set(.control, host.postEvents ? .granted : host.postEventsPartial == true ? .partial : .notGranted)
    }

    /// 从系统设置切回来：先看一眼；还没变就重启远控进程再看一次。
    ///
    /// 27.3 起的控制授权平时靠轮询就能看到，但它要等系统发「授权变了」的通知才换新值（虚拟机里漏掉通知就一直是旧的），
    /// 所以也在这里兜一次。只授权了部分 App 的除外：那是确切的结果，换进程读到的还是它。
    func appBecameActive() async {
        await refresh()
        guard !isRestartingHost, visibleKinds.contains(where: {
            $0.isForRemoteControl && isWaiting(for: $0) && status(of: $0) != .partial
        }) else { return }
        isRestartingHost = true
        defer { isRestartingHost = false }
        let result = await environment.restartHost()
        // 刚重启过、这次没动：上一次的结论照旧。
        if result != .tooSoon { lastRestart = result }
        if result == .restarted { await refresh() }
    }

    /// 等着控制授权时隔一会儿问一次：系统设置在前台、uTerm 没被激活，状态也能自己变。
    /// 只在授权即时生效的系统上有用；屏幕录制问多少遍都是旧值，等切回来再说。
    var shouldPoll: Bool {
        controlPermission.takesEffectImmediately && isWaiting(for: .control)
    }

    func request(_ kind: PermissionKind) async {
        switch kind {
        case .notifications:
            await environment.requestNotifications()
        case .screenCapture:
            pending.insert(kind)
            // 上一项授权留下的重启结果不能算在这一项头上，否则一点就冒出「重新启动」。
            lastRestart = nil
            await environment.requestScreenCapture()
        case .control:
            hostUnavailable = false
            lastRestart = nil
            guard await environment.requestControl() else {
                hostUnavailable = true
                return
            }
            pending.insert(kind)
            // 会弹框的系统，框里自带「打开系统设置」，再开一次两个窗口会叠在一起。
            if !controlPermission.promptsOnRequest { environment.openSettings(kind) }
        case .localNetwork:
            environment.openSettings(kind)
        }
        await refresh()
    }

    func openSettings(_ kind: PermissionKind) {
        environment.openSettings(kind)
    }

    func relaunch() {
        environment.relaunch()
    }

    /// 授权后跑着的进程自己就查得到，不用提重启。
    private func isAlwaysLive(_ kind: PermissionKind) -> Bool {
        kind == .control && controlPermission.takesEffectImmediately
    }

    /// 值没变就不写：`@Observable` 对同值赋值也会通知，整个窗口会白白重算一遍。
    private func set(_ kind: PermissionKind, _ status: PermissionStatus) {
        if status == .granted, pending.contains(kind) { pending.remove(kind) }
        guard statuses[kind] != status else { return }
        statuses[kind] = status
    }
}
