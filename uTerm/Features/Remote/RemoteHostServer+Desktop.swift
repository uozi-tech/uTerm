import CoreGraphics
import Foundation

extension RemoteHostServer {
    // MARK: - 桌面

    /// 某个连接开了桌面流：之前在看的另一台设备收到「已被接管」并结束它的全部桌面流；
    /// 同一条连接并发开多个窗口流时互不挤掉，共享同一位 `desktopViewer`。
    func claimDesktop(connection: RemoteHostConnection, channel: UInt32, canControl: Bool, watching: Bool = false) {
        if let previous = desktopViewer, previous.connection != connection.id {
            activeDesktopChannels.removeAll()
            if let holder = connections[previous.connection] {
                // 新的流接着就用屏幕：不报「没人看了」，免得无头 Mac 的虚拟屏在这一下被拆掉。
                holder.stopAllDesktops(notify: true, reason: String(localized: "已被 \(connection.peerName) 接管"),
                                       handsOff: true)
            }
        }
        let existing = desktopViewer?.connection == connection.id ? desktopViewer : nil
        activeDesktopChannels.insert(channel)
        desktopViewer = DesktopViewer(
            connection: connection.id,
            channel: existing?.channel ?? channel,
            deviceName: connection.peerName,
            canControl: (existing?.canControl ?? false) || canControl,
            isControlling: existing?.isControlling ?? false,
            hasAudio: existing?.hasAudio ?? false,
            isWatching: (existing?.isWatching ?? true) && watching)
        desktopEnvironment.displaysInUse(true)
        updateActivity()
    }

    /// 窗口没能放回 `frame`：解锁后再放。同一个窗口已经排着时留着先排的那个（那才是它最初的位置）。
    func restoreWindowLater(_ id: UInt32, frame: CGRect) {
        if pendingWindowRestores[id] == nil { pendingWindowRestores[id] = frame }
        AppLogger.notice("远程桌面：窗口没能放回 \(Int(frame.width))×\(Int(frame.height)) 点（Mac 锁着屏？），解锁后再放",
                         category: RemoteLog.category)
        guard windowRestoreRetry == nil else { return }
        windowRestoreRetry = Task { [weak self] in
            await self?.retryWindowRestores()
            self?.windowRestoreRetry = nil
        }
    }

    func hasPendingWindowRestore(_ id: UInt32) -> Bool { pendingWindowRestores[id] != nil }

    /// 又有设备要看这个窗口、还要调它的大小：不再替它放回去，交给那条流（结束时放回这个位置）。
    func takePendingWindowRestore(_ id: UInt32) -> CGRect? {
        pendingWindowRestores.removeValue(forKey: id)
    }

    /// 和开流时等着调大小（`RemoteHostConnection.awaitWindowFit`）同一个节奏：锁着时隔一阵试一次，
    /// 解锁后每次都试，试够 `RemoteWindowFitWait.unlockGrace` 还放不回去就算了（App 不让改）。
    private func retryWindowRestores() async {
        let clock = ContinuousClock()
        var lastTry = clock.now
        var unlockedAt: ContinuousClock.Instant?
        while !Task.isCancelled, !pendingWindowRestores.isEmpty {
            try? await Task.sleep(for: RemoteHostConnection.windowFitPollInterval)
            guard !Task.isCancelled else { return }
            let environment = desktopEnvironment
            if environment.isScreenLocked() {
                unlockedAt = nil
                guard clock.now - lastTry >= RemoteHostConnection.windowFitLockedRetry else { continue }
            } else if unlockedAt == nil {
                unlockedAt = clock.now
            }
            lastTry = clock.now
            for id in Array(pendingWindowRestores.keys) {
                // 等着的时候可能被新开的流接走了。
                guard let frame = pendingWindowRestores[id] else { continue }
                guard await windowMoves.run(id, { await environment.restoreWindow(id, frame) }) else { continue }
                guard pendingWindowRestores[id] == frame else { continue }
                pendingWindowRestores[id] = nil
                AppLogger.notice("远程桌面：窗口放回了 \(Int(frame.width))×\(Int(frame.height)) 点", category: RemoteLog.category)
            }
            if let unlockedAt, clock.now - unlockedAt >= RemoteWindowFitWait.unlockGrace, !pendingWindowRestores.isEmpty {
                AppLogger.notice("远程桌面：解锁后还是放不回 \(self.pendingWindowRestores.count) 个窗口，不再试",
                                 category: RemoteLog.category)
                for id in pendingWindowRestores.keys where !hasActiveWindowStream(windowID: id) {
                    environment.abandonWindow(id)
                }
                pendingWindowRestores.removeAll()
            }
        }
    }

    /// 一条连接收尾时，它调过大小的窗口正被另一条连接看着（手机重连得快，旧连接过几秒才判断）：不放回去，
    /// 把原来的位置交给那条连接，由它看完再放。以前旧连接会把新连接刚调好的窗口放回原来的大尺寸。
    func adoptWindowRestore(_ id: UInt32, frame: CGRect, from connectionID: UUID) -> Bool {
        guard let viewer = connections.values.first(where: { connection in
            connection.id != connectionID && !connection.isClosed
                && connection.desktops.values.contains { $0.windowID == id && $0.wantedFit != nil }
        }) else { return false }
        viewer.desktopWindowRestores[id] = frame
        return true
    }

    /// 除了 `windowID`，还有没有别的窗口正被看着。`replacing` 那条连接上的流马上会被换掉，不算。
    func isWatchingOtherWindow(than windowID: UInt32, replacing connectionID: UUID?) -> Bool {
        connections.values.contains { connection in
            connection.id != connectionID
                && connection.desktops.values.contains { $0.windowID != nil && $0.windowID != windowID }
        }
    }

    /// 跨连接检查是否还有其他活跃桌面流正在看同一窗口，供 `abandonWindow` 前校验，避免多连接误撤虚拟舞台。
    func hasActiveWindowStream(windowID: UInt32, excluding connectionID: UUID? = nil) -> Bool {
        connections.values.contains { connection in
            guard connection.id != connectionID else { return false }
            return connection.hasActiveWindowStream(windowID: windowID)
        }
    }

    // MARK: - 服务端级自动解锁与幕帘协调

    /// 确保服务端统一挂好本机解除幕帘回调与外部锁屏通知监听（幂等，绝不由单条连接互相覆盖）。
    func ensureScreenControlWired() {
        guard let controller = screenController else { return }
        if controller.onLocalCurtainRelease == nil {
            controller.onLocalCurtainRelease = { [weak self] in
                self?.handleLocalCurtainRelease()
            }
        }
        if externalLockObserver == nil {
            externalLockObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleExternalScreenLocked()
                }
            }
        }
    }

    /// 登记一个幕帘 / 远控解锁持有者。
    func registerCurtainHolder(_ id: UUID, unlocked: Bool) {
        curtainHolders.insert(id)
        if unlocked { serverRemotelyUnlocked = true }
        ensureScreenControlWired()
    }

    /// 释放一个持有者：仅当最后一个持有者离开且曾远程解锁或幕帘仍开着时才锁屏并撤幕帘。
    func releaseCurtainHolder(_ id: UUID) {
        guard curtainHolders.remove(id) != nil, curtainHolders.isEmpty else { return }
        if let controller = _screenController, serverRemotelyUnlocked || controller.isCurtained {
            lockAndDisableCurtainFromServer(controller)
        }
        serverRemotelyUnlocked = false
    }

    /// 重新查一次「锁屏接入」插件。返回给主控端看的原因（`autoUnlockIssue`）变没变。
    @discardableResult
    func refreshAutoUnlockIssue() async -> Bool {
        let state = await screenController?.passwordlessUnlockState
        autoUnlockReady = state == .installed
        let issue: RemoteDesktopAutoUnlockIssue? = switch state {
        case .notInstalled: .pluginMissing
        case .outdated: .pluginOutdated
        case .installed, nil: nil
        }
        defer { autoUnlockIssue = issue }
        return issue != autoUnlockIssue
    }

    /// Single-Flight 自动解锁入口：多个并发桌面流 / Computer Use 请求同时遇到锁屏时共用同一次 `autoUnlock`，
    /// 绝不互相踩踏撤幕帘；若当前已处于远控解锁或幕帘态，也把 `holderID` 登记进持有者集合共享生命周期。
    /// 返回 `true` 表示 `holderID` 已登记，调用方早退或结束时必须调用 `releaseCurtainHolder(holderID)`。
    func acquireAutoUnlockIfNeeded(holderID: UUID, controllerName: String) async -> Bool {
        guard let controller = screenController else { return false }
        ensureScreenControlWired()
        await waitForPendingSelfLock()

        func awaitInFlight(_ task: Task<RemoteUnlockAttempt, Never>) async -> Bool {
            inFlightAutoUnlockWaiters += 1
            let attempt = await task.value
            inFlightAutoUnlockWaiters -= 1
            guard attempt == .unlocked else { return false }
            guard !Task.isCancelled, !inLocalCurtainReleaseCooldown, !controller.isLocked else {
                if curtainHolders.isEmpty, inFlightAutoUnlockWaiters == 0,
                   serverRemotelyUnlocked || controller.isCurtained {
                    lockAndDisableCurtainFromServer(controller)
                    serverRemotelyUnlocked = false
                }
                return false
            }
            registerCurtainHolder(holderID, unlocked: true)
            return true
        }

        if let existing = inFlightAutoUnlock {
            return await awaitInFlight(existing)
        }
        if !controller.isLocked {
            if serverRemotelyUnlocked || controller.isCurtained {
                registerCurtainHolder(holderID, unlocked: false)
                return true
            }
            return false
        }
        guard desktopEnvironment.isUnlockEnabled(), !inLocalCurtainReleaseCooldown else { return false }
        await refreshAutoUnlockIssue()
        guard autoUnlockReady else {
            AppLogger.notice("远程桌面：锁屏授权插件未安装或需更新，跳过免密码自动解锁", category: RemoteLog.category)
            return false
        }
        guard !Task.isCancelled else { return false }

        // await 期间可能有并发请求已启动 single-flight 或已解锁，重新核对。
        if let existing = inFlightAutoUnlock {
            return await awaitInFlight(existing)
        }
        if !controller.isLocked {
            if serverRemotelyUnlocked || controller.isCurtained {
                registerCurtainHolder(holderID, unlocked: false)
                return true
            }
            return false
        }
        guard desktopEnvironment.isUnlockEnabled(), !inLocalCurtainReleaseCooldown else { return false }

        inFlightAutoUnlockGeneration &+= 1
        let generation = inFlightAutoUnlockGeneration
        let task = Task<RemoteUnlockAttempt, Never> { @MainActor [weak self] in
            let attempt = await controller.autoUnlock {
                _ = controller.enableCurtain(controllerName: controllerName)
            }
            guard let self else { return attempt }
            if attempt == .unlocked {
                if !controller.isCurtained {
                    _ = controller.enableCurtain(controllerName: controllerName)
                }
                self.serverRemotelyUnlocked = true
                AppLogger.info("远程桌面：已通过锁屏授权插件免密码解锁并进入幕帘", category: RemoteLog.category)
            } else if controller.isCurtained, self.curtainHolders.isEmpty {
                controller.setCurtain(false)
            }
            if self.inFlightAutoUnlockGeneration == generation {
                self.inFlightAutoUnlock = nil
            }
            return attempt
        }
        inFlightAutoUnlock = task
        return await awaitInFlight(task)
    }

    func lockAndDisableCurtainFromServer(_ controller: any RemoteScreenController) {
        let now = ContinuousClock().now
        lastSelfLockInitiatedAt = now
        pendingSelfLockSince = now
        controller.lockAndDisableCurtain()
    }

    /// 自己刚发出的锁屏还没生效时，等它生效再判断锁没锁。
    ///
    /// 换显示器时主控端先停旧流再开新流：停流让最后一个持有者离开，Mac 开始锁屏，约 0.1 秒后才真的锁上；新流几毫秒就到，
    /// 看到「没锁」便跳过免密解锁，紧接着锁屏生效，人就被要求输密码（2026-12-29 实测：锁屏发出 5 ms 后收到开流）。
    /// 只是等，不取消也不推迟锁屏。
    func waitForPendingSelfLock() async {
        guard let since = pendingSelfLockSince, let controller = screenController else { return }
        let clock = ContinuousClock()
        let asked = clock.now
        let deadline = since + Self.selfLockSettleLimit
        while pendingSelfLockSince == since, !controller.isLocked, clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: Self.selfLockSettlePoll)
        }
        guard !Task.isCancelled else { return }
        if pendingSelfLockSince == since { pendingSelfLockSince = nil }
        AppLogger.notice("远程桌面：等刚发出的锁屏生效 \(RemoteConnectTrace.millis(clock.now - asked)) ms，\(controller.isLocked ? "已锁上" : "没锁上")",
                         category: RemoteLog.category)
    }

    /// 服务端级本机解除幕帘广播：记冷却、断开全部连接的桌面流并终止全部活跃 Computer Use 会话。
    private func handleLocalCurtainRelease() {
        noteLocalCurtainRelease()
        lastSelfLockInitiatedAt = ContinuousClock().now
        screenBridge.handleLocalCurtainRelease()
        for connection in Array(connections.values) {
            connection.stopAllDesktops(notify: true, reason: String(localized: "已在 Mac 上解除帘幕"))
        }
        for viewer in agentViewers {
            connections[viewer.connection]?.stopComputerUse(channel: viewer.channel, reason: .stoppedOnMac, notify: true)
        }
        agentViewers.removeAll()
        updateActivity()
        curtainHolders.removeAll()
        if let controller = _screenController, serverRemotelyUnlocked || controller.isCurtained {
            lockAndDisableCurtainFromServer(controller)
        }
        serverRemotelyUnlocked = false
    }

    /// 监听外部锁屏通知（如 Apple Silicon 实体 Touch ID 锁屏键）：若在远控存活期间收到非本进程发起的锁屏，
    /// 立即安全撤掉幕帘并记入 15 秒冷却期，防止黑屏挡住系统登录界面或远端重连立即再次自动解锁。
    private func handleExternalScreenLocked() {
        pendingSelfLockSince = nil
        guard let controller = _screenController else { return }
        let selfInitiated = lastSelfLockInitiatedAt.map { ContinuousClock().now - $0 < Self.selfLockSuppressionWindow } ?? false
        guard !selfInitiated else { return }
        let remoteActive = !curtainHolders.isEmpty || desktopViewer != nil || !agentViewers.isEmpty
            || controller.isCurtained || serverRemotelyUnlocked
        guard remoteActive else { return }
        AppLogger.notice("远程桌面：检测到外部锁屏，安全撤掉幕帘并进入冷却期", category: RemoteLog.category)
        noteLocalCurtainRelease()
        controller.teardownCurtainIfLocked()
        curtainHolders.removeAll()
        serverRemotelyUnlocked = false
        for connection in connections.values {
            connection.sendScreenState()
        }
    }

    /// 旁观请求先看一眼：别的连接正看着这台 Mac 时回它的设备名（开了会把它挤掉）；没人、或就是这条连接自己时回 nil。
    func otherDesktopViewer(than connection: RemoteHostConnection) -> String? {
        guard let viewer = desktopViewer, viewer.connection != connection.id else { return nil }
        return viewer.deviceName
    }

    /// `handsOff`：换流，新的流紧接着 `claimDesktop`。这时不告诉显示器「没人看了」：会话中接上过真显示器的
    /// 无头 Mac 一听到就立刻拆虚拟屏，而新流正建在那块屏上（`RemoteHeadlessDisplay.scheduleRelease`）。
    func releaseDesktop(connection: RemoteHostConnection, channel: UInt32, handsOff: Bool = false) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.remove(channel) != nil || viewer.channel == channel else { return }
        if activeDesktopChannels.isEmpty {
            desktopViewer = nil
            if !handsOff { desktopEnvironment.displaysInUse(false) }
            updateActivity()
        } else if viewer.channel == channel, let remaining = activeDesktopChannels.first {
            desktopViewer?.channel = remaining
        }
    }

    func desktopInputStarted(connection: RemoteHostConnection, channel: UInt32) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.contains(channel) || viewer.channel == channel,
              !viewer.isControlling else { return }
        desktopViewer?.isControlling = true
    }

    /// 远控设置变了（如打开 / 关闭「允许远程解锁」）：把最新的锁屏状态推给正在看屏幕的手机，解锁入口立刻随之变化。
    func desktopSettingsChanged() {
        if let agent { return agent.post(.desktopSettingsChanged) }
        screenBridge.desktopAvailabilityChanged()
        connections.values.forEach { $0.shareGateChanged() }
        guard let viewer = desktopViewer else { return }
        connections[viewer.connection]?.lockSituationChanged()
    }

    func desktopAudioChanged(connection: RemoteHostConnection, channel: UInt32, on: Bool) {
        guard let viewer = desktopViewer, viewer.connection == connection.id,
              activeDesktopChannels.contains(channel) || viewer.channel == channel,
              viewer.hasAudio != on else { return }
        desktopViewer?.hasAudio = on
    }

    /// Mac 上关了「允许传输声音」：正在送的声音停掉（画面不受影响）。
    func endDesktopAudio(reason: String) {
        if let agent { return agent.post(.endDesktopAudio(reason)) }
        guard let viewer = desktopViewer, let holder = connections[viewer.connection] else { return }
        holder.stopAllAudio(notify: reason)
    }

    /// 在 Mac 上结束桌面流（指示条上的「断开」、关掉开关）。
    func endDesktop(reason: String) {
        if let agent { return agent.post(.endDesktop(reason)) }
        if !desktopEnvironment.isEnabled() {
            // 关掉了远程桌面：所有连接的窗口拓扑推送一起停（不只是正在看的那条）。
            for connection in connections.values { connection.stopWindowTopology() }
        }
        guard let viewer = desktopViewer, let holder = connections[viewer.connection] else {
            activeDesktopChannels.removeAll()
            desktopViewer = nil
            updateActivity()
            return
        }
        holder.stopAllDesktops(notify: true, reason: reason)
    }

    // MARK: - 程序的屏幕会话（computer use）

    func claimAgentViewer(connection: RemoteHostConnection, channel: UInt32, agentName: String, canControl: Bool) {
        agentViewers.removeAll { $0.connection == connection.id }
        agentViewers.append(AgentViewer(connection: connection.id, channel: channel, deviceName: connection.peerName,
                                        agentName: agentName, canControl: canControl))
        updateActivity()
        onStateChange?()
    }

    func releaseAgentViewer(connection: RemoteHostConnection, channel: UInt32) {
        let before = agentViewers.count
        agentViewers.removeAll { $0.connection == connection.id && $0.channel == channel }
        guard agentViewers.count != before else { return }
        updateActivity()
        onStateChange?()
    }

    /// 在 Mac 上结束一个程序会话（指示条上的「停止」）：主控端收到 `stoppedOnMac`，人的远程桌面不受影响。
    func endComputerUse(connection: UUID, channel: UInt32) {
        if let agent { return agent.post(.endComputerUseSession(connection: connection, channel: channel)) }
        guard let holder = connections[connection] else {
            agentViewers.removeAll { $0.connection == connection && $0.channel == channel }
            updateActivity()
            return
        }
        holder.stopComputerUse(channel: channel, reason: .stoppedOnMac, notify: true)
    }

    /// 结束全部程序会话（Mac 上关了「允许远程桌面」）。
    func endComputerUse(reason: RemoteComputerUseClose.Reason = .stoppedOnMac) {
        if let agent { return agent.post(.endComputerUse) }
        for viewer in agentViewers {
            connections[viewer.connection]?.stopComputerUse(channel: viewer.channel, reason: reason, notify: true)
        }
        agentViewers.removeAll()
        updateActivity()
    }

    /// 当前桌面流的发送端读数（探针用）。
    var desktopStats: RemoteDesktopStreamerStats? {
        guard let viewer = desktopViewer else { return nil }
        return connections[viewer.connection]?.desktopStats
    }
}

/// 每台设备上次开屏时要的画面（`RemoteHostServer.prewarmDesktop` 用）。`defaults` 为 nil 时只留在内存里。
struct RemoteDesktopViewerMemory {
    struct Request: Codable, Equatable {
        var width: Int
        var height: Int
        var pointScale: Double?
        /// 文字缩放与刷新率也决定虚拟屏的模式，要一起记。
        var textScale: Double?
        var maxFrameRate: Int?
    }

    private struct Entry: Codable {
        var request: Request
        var usedAt: Date
    }

    /// 最多落盘几台，超出的丢最久没用的。
    static let limit = 8

    private let defaults: UserDefaults?
    private var entries: [UUID: Entry] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: DefaultsKey.remoteDesktopViewerSizes),
              let saved = try? JSONDecoder().decode([UUID: Entry].self, from: data) else { return }
        // 本机存储可能被改坏：尺寸不像话的不拿去建屏。
        entries = saved.filter { (2...16_384).contains($0.value.request.width) && (2...16_384).contains($0.value.request.height) }
    }

    func request(for peerID: UUID) -> Request? { entries[peerID]?.request }

    /// `persisting`：哪些设备可以落盘，其余的只留在内存里。
    mutating func remember(_ request: Request, for peerID: UUID, persisting: Set<UUID>, now: Date = Date()) {
        entries[peerID] = Entry(request: request, usedAt: now)
        save(persisting)
    }

    mutating func forget(_ peerID: UUID, persisting: Set<UUID>) {
        guard entries.removeValue(forKey: peerID) != nil else { return }
        save(persisting)
    }

    private func save(_ persisting: Set<UUID>) {
        guard let defaults else { return }
        let kept = entries.filter { persisting.contains($0.key) }.sorted { $0.value.usedAt > $1.value.usedAt }.prefix(Self.limit)
        guard let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })) else { return }
        defaults.set(data, forKey: DefaultsKey.remoteDesktopViewerSizes)
    }
}
